# frozen_string_literal: true

require "digest"
require "uri"

class PlatformCapabilities
  DEFINITIONS = {
    "stripe_live" => {
      label: "Stripe live payments",
      required_env: %w[STRIPE_LIVE_SECRET_KEY STRIPE_LIVE_PUBLISHABLE_KEY STRIPE_LIVE_PLATFORM_ACCOUNT_ID
        STRIPE_LIVE_WEBHOOK_SECRET PROVIDER_CONFIGURATION_REVISION],
      controls: %w[territory_and_entity_approved signed_webhooks_tested sandbox_matrix_complete
        reconciliation_zero_variance refunds_and_disputes_tested browser_loss_and_idempotency_tested]
    },
    "resend_production" => {
      label: "Resend production email",
      required_env: %w[RESEND_API_KEY RESEND_WEBHOOK_SECRET MAILER_FROM_EMAIL PROVIDER_CONFIGURATION_REVISION],
      controls: %w[domain_verified signed_webhooks_tested deduplication_tested delivery_and_retry_tested
        bounce_complaint_and_suppression_tested support_resend_tested]
    },
    "apple_wallet" => {
      label: "Apple Wallet",
      required_env: %w[APPLE_PASS_TYPE_IDENTIFIER APPLE_TEAM_IDENTIFIER APPLE_PASS_CERTIFICATE_BASE64
        APPLE_WWDR_CERTIFICATE_BASE64 APPLE_PASS_ICON_PATH PUBLIC_API_URL PROVIDER_CONFIGURATION_REVISION],
      controls: %w[issuer_approved signing_tested device_install_tested invalidation_behavior_tested]
    },
    "google_wallet" => {
      label: "Google Wallet",
      required_env: %w[GOOGLE_WALLET_ISSUER_ID GOOGLE_WALLET_SERVICE_ACCOUNT_EMAIL GOOGLE_WALLET_PRIVATE_KEY
        PROVIDER_CONFIGURATION_REVISION],
      controls: %w[issuer_approved class_approved signing_tested device_install_tested invalidation_behavior_tested]
    },
    "clover_card_present" => {
      label: "BOH/Clover card-present payments",
      required_env: %w[CLOVER_REST_PAY_BASE_URL PROVIDER_CONFIGURATION_REVISION],
      controls: %w[bank_merchant_contract_approved clover_app_and_rest_pay_approved device_provisioned
        oauth_scope_reviewed sandbox_matrix_complete live_low_value_tested reconciliation_zero_variance
        unknown_result_runbook_tested]
    },
    "policy_register" => {
      label: "Production policy register",
      required_env: [],
      controls: %w[policy_owner_approved effective_dates_approved reacceptance_rules_approved]
    }
  }.freeze

  class << self
    def names
      DEFINITIONS.keys
    end

    def definition(name)
      DEFINITIONS.fetch(name.to_s) { raise ArgumentError, "Unknown platform capability" }
    end

    def required_controls(name)
      definition(name).fetch(:controls)
    end

    def configured?(name)
      name = name.to_s
      return false if Rails.env.staging? && name != "policy_register"
      return true if name == "policy_register"

      definition(name).fetch(:required_env).all? { |key| ENV[key].present? } && provider_specific_configuration_valid?(name)
    end

    def configuration_digest(name, material_terms: nil, read_only: false)
      name = name.to_s
      facts = if name == "policy_register"
        { version: PolicyRegistry.version, registry_digest: material_terms ?
          PolicyRegistry.registry_digest(material_terms: material_terms) : PolicyRegistry.registry_digest(read_only: read_only) }
      else
        {
          revision: ENV["PROVIDER_CONFIGURATION_REVISION"].to_s,
          configured: configured?(name),
          credential_fingerprint: credential_fingerprint(name),
          public_identifiers: public_identifiers(name)
        }
      end
      Digest::SHA256.hexdigest(JSON.generate({ capability: name, facts: facts }))
    end

    def active_approval(name, at: Time.current, read_only: false)
      name = name.to_s
      revoked_ids = PlatformCapabilityReview.where(capability: name).revocations.select(:parent_review_id)
      digest = nil
      PlatformCapabilityReview.where(capability: name).approvals
        .where("effective_at <= ? AND expires_at > ?", at, at)
        .where.not(id: revoked_ids)
        .order(created_at: :desc)
        .detect { |review| review.configuration_digest == (digest ||= configuration_digest(name, read_only: read_only)) }
    rescue ActiveRecord::StatementInvalid
      nil
    end

    EXPIRY_WARNING = 30.days

    def expiring_soon?(approval, at: Time.current)
      approval.present? && approval.expires_at <= at + EXPIRY_WARNING
    end

    def enabled?(name, at: Time.current, read_only: false)
      configured?(name) && active_approval(name, at: at, read_only: read_only).present?
    end

    def pending_submission(name)
      decided_ids = PlatformCapabilityReview.where(capability: name, decision: [:approval, :rejection])
        .select(:parent_review_id)
      PlatformCapabilityReview.where(capability: name).decision_submission.where.not(id: decided_ids)
        .order(created_at: :desc).first
    end

    def latest_approval(name)
      PlatformCapabilityReview.where(capability: name).approvals.order(created_at: :desc).first
    end

    def status(name)
      name = name.to_s
      configured = configured?(name)
      approval = active_approval(name)
      {
        capability: name,
        label: definition(name).fetch(:label),
        configured: configured,
        approved: approval.present?,
        enabled: configured && approval.present?,
        status: capability_status(configured, approval),
        expires_at: approval&.expires_at,
        expiring_soon: expiring_soon?(approval),
        required_controls: required_controls(name),
        configuration_digest: configuration_digest(name),
        pending_submission: pending_submission(name),
        latest_approval: latest_approval(name)
      }.merge(name == "policy_register" ? { policy_documents: PolicyRegistry.review_summary } : {})
    end

    def readiness
      statuses = names.index_with { |name| status(name) }
      required = %w[resend_production policy_register]
      required << "stripe_live" if SiteSetting.instance.live_mode?
      ready = required.all? { |name| statuses.fetch(name).fetch(:enabled) }
      {
        ready: ready,
        status: ready ? "approved" : "approval_required",
        capabilities: statuses.transform_values do |item|
          item.slice(:configured, :approved, :enabled, :status, :expires_at, :expiring_soon)
        end
      }
    end

    private

    def capability_status(configured, approval)
      return "not_configured" unless configured
      return "approved" if approval

      "disabled_pending_approval"
    end

    def provider_specific_configuration_valid?(name)
      return StripeCredentials.configured?("live") if name == "stripe_live"
      return ENV["GOOGLE_WALLET_CLASS_REVIEW_STATUS"] == "APPROVED" if name == "google_wallet"
      # Saved passes can only be updated or voided through the HTTPS web service.
      return Wallet::ApplePassGenerator.web_service_url.present? if name == "apple_wallet"
      return approved_clover_endpoint? if name == "clover_card_present"

      true
    end

    def approved_clover_endpoint?
      uri = URI.parse(ENV["CLOVER_REST_PAY_BASE_URL"].to_s)
      uri.is_a?(URI::HTTPS) && (uri.host == "clover.com" || uri.host&.end_with?(".clover.com"))
    rescue URI::InvalidURIError
      false
    end

    def public_identifiers(name)
      keys = case name
      when "stripe_live" then %w[STRIPE_LIVE_PUBLISHABLE_KEY STRIPE_LIVE_PLATFORM_ACCOUNT_ID]
      when "resend_production" then %w[MAILER_FROM_EMAIL]
      when "apple_wallet" then %w[APPLE_PASS_TYPE_IDENTIFIER APPLE_TEAM_IDENTIFIER APPLE_PASS_ICON_PATH PUBLIC_API_URL]
      when "google_wallet" then %w[GOOGLE_WALLET_ISSUER_ID GOOGLE_WALLET_SERVICE_ACCOUNT_EMAIL GOOGLE_WALLET_CLASS_REVIEW_STATUS]
      when "clover_card_present" then %w[CLOVER_REST_PAY_BASE_URL]
      else []
      end
      keys.to_h { |key| [key, ENV[key].to_s] }
    end

    def credential_fingerprint(name)
      values = definition(name).fetch(:required_env).to_h { |key| [key, ENV[key].to_s] }
      Digest::SHA256.hexdigest(JSON.generate(values))
    end
  end
end
