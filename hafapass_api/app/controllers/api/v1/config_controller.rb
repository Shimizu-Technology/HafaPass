# frozen_string_literal: true

class Api::V1::ConfigController < ApplicationController
  skip_before_action :authenticate_user!
  before_action :disable_caching
  before_action :optional_authenticate_user!, if: :requested_organization_id

  # GET /api/v1/config
  # Global frontend configuration with an optional authorized organization override.
  def show
    settings = SiteSetting.instance
    policy_approval = PolicyRegistry::ProductionApproval.new

    config = {
      server_now: Time.current.utc.iso8601(3),
      payment_mode: settings.payment_mode,
      # Production test mode: only platform admins may complete paid checkout.
      paid_checkout_admin_only: Rails.env.production? && settings.test_mode?,
      environment: Rails.env.to_s,
      provider_rehearsal: ProviderRehearsal.enabled?,
      launch_capabilities: LaunchCapabilities.configuration(policy_approval: policy_approval),
      stripe_publishable_key: settings.stripe_publishable_key,
      platform_name: settings.platform_name,
      support_email: settings.public_support_email,
      support_phone: settings.platform_phone.presence,
      service_fee_percent: settings.service_fee_percent,
      service_fee_flat_cents: settings.service_fee_flat_cents,
      processing_fee_bearer: settings.processing_fee_bearer,
      payout_schedule_text: settings.payout_schedule_text,
      organizer_payout_terms: PolicyRegistry.organizer_payout_terms(policy_approval: policy_approval),
      public_web_url: PublicSiteUrl.base,
      buyer_terms_version: PolicyRegistry.buyer_terms[:version],
      policy_effective_date: PolicyRegistry.effective_date,
      policies: PolicyRegistry.public_documents,
      policy_status: PolicyRegistry.status,
      event_categories: Event::CATEGORY_LABELS.map { |value, label| { value: value, label: label } }
    }
    organization_id = requested_organization_id
    if organization_id && current_user && current_user.organization_memberships.effective.exists?(organization_id: organization_id)
      config[:organization_capabilities] = {
        organization_id: organization_id,
        capabilities: LaunchCapabilities.configuration(organization_id: organization_id, policy_approval: policy_approval)
      }
    end
    render json: config
  end

  private

  def disable_caching
    response.headers["Cache-Control"] = "private, no-store"
  end

  def requested_organization_id
    value = request.headers["X-Organization-Id"] || params[:organization_id]
    return unless value.is_a?(String) && value.match?(/\A[1-9][0-9]{0,18}\z/)

    id = value.to_i
    id if id <= (2**63 - 1)
  end
end
