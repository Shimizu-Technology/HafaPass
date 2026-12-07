# frozen_string_literal: true

require "digest"
require_relative "../../config/encryption_configuration"

class MessageDelivery < ApplicationRecord
  belongs_to :audience_mailing, optional: true
  belongs_to :platform_subscriber, optional: true
  belongs_to :order, optional: true
  belongs_to :ticket, optional: true
  belongs_to :event, optional: true
  belongs_to :communication_campaign, optional: true
  belongs_to :requested_by, class_name: "User", optional: true
  belongs_to :organization_membership, optional: true
  belongs_to :platform_invitation, optional: true
  belongs_to :privacy_request, optional: true
  belongs_to :roster_participant_ticket, optional: true
  belongs_to :sponsor_package, optional: true
  belongs_to :supersedes_message_delivery, class_name: "MessageDelivery", optional: true
  has_one :superseded_by_message_delivery, class_name: "MessageDelivery",
    foreign_key: :supersedes_message_delivery_id, inverse_of: :supersedes_message_delivery,
    dependent: :restrict_with_error
  has_many :message_provider_events, dependent: :nullify

  encrypts :encrypted_outbound_payload
  encrypts :encrypted_outbound_wire_body
  self.filter_attributes += [
    :outbound_payload,
    :outbound_wire_body,
    :encrypted_outbound_payload,
    :encrypted_outbound_wire_body
  ]

  enum :status, {
    queued: 0, sent: 1, failed: 2, suppressed: 3, delivered: 4, delayed: 5, bounced: 6, complained: 7, cancelled: 8
  }

  CONTENT_REPLAY_BLOCK_REASONS = %w[privacy_redacted content_purged].freeze
  CONTENT_PURGE_RETENTION_PERIOD = "30_days"
  DELIVERY_LANES = %w[standard bulk_transactional].freeze
  ENCRYPTED_WRITES_ENV = EncryptionConfiguration::ENCRYPTED_DELIVERY_WRITES_ENV
  CONTENT_ATTRIBUTES = %w[
    outbound_payload
    encrypted_outbound_payload
    outbound_wire_body
    encrypted_outbound_wire_body
    wire_body_digest
  ].freeze
  # "note" is the admin-written reason rendered into verification and payout
  # method decision emails; it is never operational metadata on a delivery.
  PURGED_METADATA_CONTENT_KEYS = %w[subject body html html_body text text_body token note].freeze

  validates :channel, :template, :recipient, :provider, :idempotency_key, presence: true
  validates :idempotency_key, uniqueness: true, length: { maximum: 256 }
  validates :attempts, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :delivery_lane, inclusion: { in: DELIVERY_LANES }
  validates :content_replay_block_reason, inclusion: { in: CONTENT_REPLAY_BLOCK_REASONS }, allow_nil: true
  validate :subject_present
  validate :consistent_content_replay_block
  validate :consistent_content_finalization_and_purge
  validate :consistent_superseded_state
  validate :single_content_format
  validate :immutable_provider_request
  validate :consistent_wire_body

  attr_accessor :preparing_outbound_payload, :rendering_under_delivery_lock,
    :dispatch_previously_unknown, :dispatch_expected_attempts, :dispatch_provider_io_started,
    :dispatch_prior_attempt_state, :dispatch_current_job_ids

  TICKET_EMAIL_TEMPLATES = %w[order_confirmation fulfillment_resend].freeze
  # Keep this classification in sync with docs/EMAIL_COMPLIANCE.md.
  EMAIL_TEMPLATE_CLASSIFICATION = {
    "order_confirmation" => :transactional, "fulfillment_resend" => :transactional,
    "door_payment_link" => :transactional,
    "ticket_delivery" => :transactional, "order_recovery" => :transactional,
    "event_change" => :transactional, "pass_event_change" => :transactional, "event_update" => :transactional,
    "refund_notification" => :transactional,
    "refund_reconciliation_digest" => :transactional, "guest_list" => :transactional,
    "ticket_transfer" => :transactional, "waiver_sign_link" => :transactional,
    "waiver_reminder" => :transactional, "event_reminder" => :transactional,
    "ticket_reminder" => :transactional, "sponsor_deadline_reminder" => :transactional,
    "verification_request" => :transactional, "verification_decision" => :transactional,
    "payout_method_decision" => :transactional,
    "organization_invitation" => :transactional,
    "platform_invitation" => :transactional, "fee_change_notice" => :transactional,
    "waitlist_notification" => :commercial,
    "audience_mailing" => :commercial, "audience_test" => :commercial,
    "platform_confirmation" => :transactional, "waitlist_offer" => :commercial, "communication_campaign" => :commercial,
    "age_restriction_notice" => :transactional,
    "pass_age_restriction_notice" => :transactional
  }.freeze
  EVENT_NOTICE_TEMPLATES = %w[event_change pass_event_change event_update age_restriction_notice pass_age_restriction_notice].freeze
  PROMOTIONAL_TEMPLATES = EMAIL_TEMPLATE_CLASSIFICATION.select { |_, kind| kind == :commercial }.keys.freeze

  def self.encrypted_writes_enabled?(env: ENV)
    EncryptionConfiguration.encrypted_delivery_writes_enabled?(env: env)
  end

  def self.encryption_usable?(env: ENV, environment: Rails.env)
    EncryptionConfiguration.usable?(env: env, environment: environment)
  end

  def self.require_usable_encryption!(env: ENV, environment: Rails.env)
    return if encryption_usable?(env: env, environment: environment)

    raise MessageWirePayload::EncryptionUnavailable,
      "Active Record encryption keys must be usable before writing encrypted delivery content"
  end

  def blocks_complaints?
    promotional? || template == "event_update"
  end

  def promotional?
    channel == "email" && PROMOTIONAL_TEMPLATES.include?(template)
  end

  # User-requested waitlist notices/offers keep their commercial consent rules,
  # but never wait behind bulk campaigns.
  def bulk_marketing?
    channel == "email" && %w[audience_mailing communication_campaign].include?(template)
  end

  def bulk_transactional?
    channel == "email" && delivery_lane == "bulk_transactional"
  end

  def paced_bulk?
    bulk_marketing? || bulk_transactional?
  end

  def paced_slot_at
    metadata_time("paced_slot_at")
  end

  # Provider dispatch start this delivery already claimed before deferring.
  def paced_dispatch_claim_at
    metadata_time("paced_dispatch_claim_at")
  end

  def superseded?
    superseded_at.present?
  end

  def transactional?
    channel == "email" && !promotional?
  end

  def requires_marketing_consent?
    channel == "email" && template == "communication_campaign"
  end

  def marketing_unsubscribed?
    return true if %w[communication_campaign audience_mailing audience_test].include?(template) && EmailPreference.blocked?(recipient)
    return audience_mailing.nil? || !audience_mailing.eligible?(recipient) if template == "audience_mailing"
    return false unless promotional? && event&.organization_id.present?

    unsubscribe = MarketingUnsubscribe.find_by(organization_id: event.organization_id, email: recipient.to_s.strip.downcase)
    return false unless unsubscribe
    return true if template == "communication_campaign"

    entry = if template == "waitlist_offer"
      WaitlistOffer.find_by(id: metadata["waitlist_offer_id"])&.waitlist_entry
    else
      WaitlistEntry.find_by(id: metadata["waitlist_entry_id"])
    end
    entry.nil? || entry.requested_at.nil? || unsubscribe.unsubscribed_at >= entry.requested_at
  end

  scope :ticket_email, -> { where(channel: "email", template: TICKET_EMAIL_TEMPLATES) }
  scope :not_content_replay_blocked, -> { where(content_replay_blocked_at: nil, content_replay_block_reason: nil) }
  scope :not_content_finalized, -> { where(content_finalized_at: nil) }
  scope :content_purge_candidates, ->(cutoff) {
    where("content_finalized_at IS NOT NULL AND content_purged_at IS NULL")
      .where("content_finalized_at <= ?", cutoff)
  }
  UNCONFIRMED_PROVIDER_RESULT_SQL = <<~SQL.squish.freeze
    (message_deliveries.provider_outcome_unknown OR (
      message_deliveries.provider = 'resend'
      AND (message_deliveries.provider_id IS NULL OR message_deliveries.provider_id ~ '^[[:space:]]*$')
      AND message_deliveries.provider_attempted_at IS NULL
      AND message_deliveries.attempts > 0
    ))
  SQL

  scope :unconfirmed_provider_result, -> { where(UNCONFIRMED_PROVIDER_RESULT_SQL) }
  scope :without_unconfirmed_provider_result, -> { where("NOT #{UNCONFIRMED_PROVIDER_RESULT_SQL}") }

  PROVIDER_REPLAY_WINDOW = 23.hours
  # A replay already queued this recently is still in flight; a repeated bulk
  # re-send skips it instead of queueing it twice.
  REPLAY_COOLDOWN = 15.minutes

  scope :without_expired_provider_replay, ->(now = Time.current) {
    where(
      "NOT (#{UNCONFIRMED_PROVIDER_RESULT_SQL} " \
      "AND COALESCE(message_deliveries.provider_attempted_at, message_deliveries.created_at) <= ?)",
      now - PROVIDER_REPLAY_WINDOW
    )
  }

  # Organizer roster reconciliation (not_sent, or rotate_only on an uncertain
  # attempt) settles an unaccepted original: only an explicit replacement may
  # follow it, never a Support replay (RosterImports::MailReleaser).
  ROSTER_RECONCILIATION_SETTLED_SQL = <<~SQL.squish.freeze
    message_deliveries.reconciled_at IS NOT NULL
      AND (message_deliveries.provider_id IS NULL OR message_deliveries.provider_id ~ '^[[:space:]]*$')
      AND (message_deliveries.delivery_lane = 'bulk_transactional' OR message_deliveries.roster_participant_ticket_id IS NOT NULL)
  SQL

  scope :provider_accepted, -> { where.not("provider_id IS NULL OR provider_id ~ '^[[:space:]]*$'") }
  # SQL form of retryable?: failed, never accepted by the provider, not blocked
  # from replay by redaction/purge/finalization, and not past the replay window
  # when the provider outcome is unknown.
  scope :retryable, ->(now = Time.current) {
    failed.not_content_replay_blocked
      .where(content_finalized_at: nil, content_purged_at: nil)
      .where(superseded_at: nil)
      .where.not(ROSTER_RECONCILIATION_SETTLED_SQL)
      .where.not(template: "guest_privacy_challenge")
      .where("provider_id IS NULL OR provider_id ~ '^[[:space:]]*$'")
      .without_expired_provider_replay(now)
  }
  scope :roster_reconciliation_settled, -> { where(ROSTER_RECONCILIATION_SETTLED_SQL) }
  scope :not_recently_replayed, ->(now = Time.current) {
    where("replay_requested_at IS NULL OR replay_requested_at <= ?", now - REPLAY_COOLDOWN)
  }

  before_validation :assign_idempotency_key, on: :create

  def ticket_email?
    channel == "email" && TICKET_EMAIL_TEMPLATES.include?(template)
  end

  def content_replay_blocked?
    content_replay_blocked_at.present? || content_replay_block_reason.present?
  end

  def content_finalized?
    content_finalized_at.present?
  end

  def content_purged?
    content_purged_at.present?
  end

  def privacy_redacted?
    content_replay_block_reason == "privacy_redacted" ||
      recipient.to_s.strip.downcase.end_with?("@privacy.invalid") ||
      retention_anonymized_at.present?
  end

  def active_send_lease?(now = Time.current)
    send_lease_expires_at.present? && send_lease_expires_at > now
  end

  def encrypted_content?
    raw_encrypted_column_present?(:encrypted_outbound_payload) ||
      raw_encrypted_column_present?(:encrypted_outbound_wire_body)
  end

  def legacy_content?
    outbound_payload.present? || outbound_wire_body.present?
  end

  def content_format
    return :encrypted if encrypted_content?
    return :legacy if legacy_content?

    :none
  end

  def prepared_payload_present?
    raw_encrypted_column_present?(:encrypted_outbound_payload) || outbound_payload.present?
  end

  def prepared_wire_present?
    raw_encrypted_column_present?(:encrypted_outbound_wire_body) || outbound_wire_body.present?
  end

  def prepared_request?
    prepared_payload_present? || prepared_wire_present? || wire_body_digest.present?
  end

  def effective_outbound_payload
    if raw_encrypted_column_present?(:encrypted_outbound_payload)
      raw_json = encrypted_outbound_payload
      parsed = JSON.parse(raw_json)
      unless parsed.is_a?(Hash) && parsed.present?
        raise MessageWirePayload::Unavailable, "The encrypted email payload is invalid"
      end

      return parsed
    end

    outbound_payload.is_a?(Hash) ? outbound_payload : {}
  rescue ActiveRecord::Encryption::Errors::Base
    raise MessageWirePayload::Unavailable, "The encrypted email payload could not be decrypted"
  rescue JSON::ParserError
    raise MessageWirePayload::Unavailable, "The encrypted email payload is invalid"
  end

  def effective_outbound_wire_body
    if raw_encrypted_column_present?(:encrypted_outbound_wire_body)
      body = encrypted_outbound_wire_body
      unless body.is_a?(String) && body.present?
        raise MessageWirePayload::Unavailable, "The encrypted email wire body is unavailable"
      end

      utf8 = body.encoding == Encoding::UTF_8 ? body : body.dup.force_encoding(Encoding::UTF_8)
      raise MessageWirePayload::Unavailable, "The encrypted email wire body must be valid UTF-8" unless utf8.valid_encoding?

      return utf8
    end

    outbound_wire_body
  rescue ActiveRecord::Encryption::Errors::Base
    raise MessageWirePayload::Unavailable, "The encrypted email wire body could not be decrypted"
  end

  def prepared_content_attributes(payload:, wire_body: nil, wire_body_digest: nil, encrypted: nil)
    use_encrypted = if !encrypted.nil?
      !!encrypted
    elsif legacy_content?
      false
    elsif encrypted_content?
      true
    else
      self.class.encrypted_writes_enabled?
    end

    if wire_body.present?
      utf8_wire = wire_body.encoding == Encoding::UTF_8 ? wire_body : wire_body.dup.force_encoding(Encoding::UTF_8)
      raise MessageWirePayload::Unavailable, "Email wire bytes must be valid UTF-8" unless utf8_wire.valid_encoding?

      wire_body = utf8_wire
    else
      wire_body = nil
      wire_body_digest = nil
    end

    if use_encrypted
      self.class.require_usable_encryption!
      {
        outbound_payload: {},
        outbound_wire_body: nil,
        encrypted_outbound_payload: payload.present? ? JSON.generate(payload) : nil,
        encrypted_outbound_wire_body: wire_body,
        wire_body_digest: wire_body_digest
      }
    else
      {
        outbound_payload: payload.presence || {},
        outbound_wire_body: wire_body,
        encrypted_outbound_payload: nil,
        encrypted_outbound_wire_body: nil,
        wire_body_digest: wire_body_digest
      }
    end
  end

  # Narrow model-level bypass for encryption-aware privacy redaction and
  # retention content clearing. Normal writes remain strictly immutable.
  def with_content_redaction_bypass(reason:)
    normalized = reason.to_s
    unless CONTENT_REPLAY_BLOCK_REASONS.include?(normalized)
      raise ArgumentError, "Unsupported content redaction reason: #{normalized.inspect}"
    end

    previous_bypass = @content_redaction_bypass
    previous_reason = @content_redaction_reason
    @content_redaction_bypass = true
    @content_redaction_reason = normalized
    yield self
  ensure
    @content_redaction_bypass = previous_bypass
    @content_redaction_reason = previous_reason
  end

  def unconfirmed_provider_result?
    provider_outcome_unknown? || (provider == "resend" && provider_id.blank? &&
      provider_attempted_at.nil? && attempts.positive?)
  end

  def retryable?(now = Time.current)
    failed? && template != "guest_privacy_challenge" && provider_id.blank? && !superseded? &&
      !roster_reconciliation_settled? && !content_replay_blocked? && !content_finalized? &&
      !content_purged? && !provider_replay_expired?(now)
  end

  def roster_reconciliation_settled?
    reconciled_at.present? && provider_id.blank? && (bulk_transactional? || roster_participant_ticket_id.present?)
  end

  def provider_replay_expired?(now = Time.current)
    # Legacy attempted rows have no marker: a crash may have followed acceptance.
    unconfirmed_provider_result? && (provider_attempted_at || created_at) <= now - PROVIDER_REPLAY_WINDOW
  end

  # Pass the executing job's IDs to exclude only that claimed execution; any
  # sibling MessageDeliveryJob for this delivery still counts as pending.
  def pending_replay?(now = Time.current, current_active_job_id: nil, current_provider_job_id: nil)
    return true if replay_requested_at.present? && replay_requested_at > now - REPLAY_COOLDOWN
    return false if id.nil?

    pending_delivery_job?(
      now: now,
      current_active_job_id: current_active_job_id,
      current_provider_job_id: current_provider_job_id
    )
  end

  def pending_delivery_job?(now: Time.current, current_active_job_id: nil, current_provider_job_id: nil)
    return false if id.nil?

    adapter = MessageDeliveryJob.queue_adapter
    if PrivacyRequestProcessor.solid_queue_message_delivery_adapter?
      live_jobs = PrivacyRequestProcessor.live_solid_queue_delivery_jobs
        .where("solid_queue_jobs.arguments::jsonb -> 'arguments' = ?::jsonb", [id].to_json)
      if current_active_job_id.present? || current_provider_job_id.present?
        claimed = live_jobs.where(id: SolidQueue::ClaimedExecution.select(:job_id))
        claimed = claimed.where(id: current_provider_job_id) if current_provider_job_id.present?
        claimed = claimed.where(active_job_id: current_active_job_id) if current_active_job_id.present?
        live_jobs = live_jobs.where.not(id: claimed.select(:id))
      end
      return live_jobs.exists?
    end

    if adapter.is_a?(ActiveJob::QueueAdapters::TestAdapter)
      return adapter.enqueued_jobs.any? do |entry|
        next false unless entry[:job] == MessageDeliveryJob || entry["job_class"] == "MessageDeliveryJob"
        next false unless Integer(Array(entry[:args] || entry["arguments"]).first, exception: false) == id
        next false if current_active_job_id.present? && entry["job_id"] == current_active_job_id

        raw_scheduled = entry[:at] || entry["at"] || entry["scheduled_at"]
        scheduled_at = if raw_scheduled.is_a?(Numeric)
          Time.zone.at(raw_scheduled)
        elsif raw_scheduled.is_a?(String) && raw_scheduled.present?
          begin
            Time.iso8601(raw_scheduled)
          rescue ArgumentError
            nil
          end
        else
          raw_scheduled
        end
        next true if scheduled_at.present? && scheduled_at >= now

        raw_enqueued = entry["enqueued_at"]
        enqueued_at = if raw_enqueued.is_a?(String) && raw_enqueued.present?
          begin
            Time.iso8601(raw_enqueued)
          rescue ArgumentError
            nil
          end
        end
        content_finalized_at.nil? || (enqueued_at.present? && enqueued_at > content_finalized_at)
      end
    end

    false
  end

  def campaign_reauthorization_pending?
    template == "communication_campaign" &&
      cancelled? &&
      last_error == CommunicationCampaign::DELIVERY_AUTHORIZATION_ERROR &&
      !content_replay_blocked? &&
      communication_campaign.present? &&
      !communication_campaign.cancelled?
  end

  def live_guest_challenge?(now = Time.current)
    template == PrivacyRequest::GUEST_CHALLENGE_TEMPLATE &&
      privacy_request&.live_guest_challenge?(at: now) == true
  end

  def eligible_for_content_finalization?(now: Time.current, current_active_job_id: nil, current_provider_job_id: nil)
    return false if queued? || delayed?
    return false if active_send_lease?(now)
    return false if unconfirmed_provider_result?
    return false if pending_replay?(
      now,
      current_active_job_id: current_active_job_id,
      current_provider_job_id: current_provider_job_id
    )
    return false if retryable?(now)
    return false if campaign_reauthorization_pending?
    return false if live_guest_challenge?(now)
    return false if bounced? && provider_id.blank? && sent_at.nil? && WaitlistDelivery.transient_bounce?(self)

    if failed?
      return provider_id.present? || content_replay_blocked? || template == PrivacyRequest::GUEST_CHALLENGE_TEMPLATE
    end

    sent? || delivered? || bounced? || complained? || suppressed? || cancelled?
  end

  # Provable historical settlement timestamp for legacy backfill. Never uses
  # updated_at or created_at; falls back to +now+ when no provable settlement
  # timestamp exists so the 30-day retention clock starts upon first verification.
  def historical_finalization_timestamp(now: Time.current)
    return content_finalized_at if content_finalized_at.present?

    evidence = case status
    when "sent"
      sent_at
    when "delivered"
      delivered_at || last_event_at
    when "bounced"
      if WaitlistDelivery.transient_bounce?(self)
        sent_at
      else
        sent_at || bounced_at || last_event_at
      end
    when "complained"
      sent_at || complained_at || last_event_at
    when "suppressed"
      suppressed_at || sent_at || last_event_at
    when "cancelled"
      content_replay_blocked_at || retention_anonymized_at || reconciled_at
    when "failed"
      if provider_id.present?
        sent_at || failed_at || last_event_at
      elsif content_replay_blocked?
        content_replay_blocked_at || retention_anonymized_at
      elsif template == PrivacyRequest::GUEST_CHALLENGE_TEMPLATE
        failed_at
      end
    end

    evidence.present? ? [evidence, now].min : now
  end

  # Without explicit job IDs, the executing MessageDeliveryJob recorded in
  # dispatch_current_job_ids (if any) is the only execution excluded.
  def update_with_finalization!(attributes, now: Time.current, current_active_job_id: nil,
    current_provider_job_id: nil)
    assign_attributes(attributes)
    current_job = dispatch_current_job_ids || {}
    if content_finalized_at.nil? &&
        eligible_for_content_finalization?(
          now: now,
          current_active_job_id: current_active_job_id || current_job[:current_active_job_id],
          current_provider_job_id: current_provider_job_id || current_job[:current_provider_job_id]
        )
      self.content_finalized_at = now
    end
    save!
  end

  # HåfaPass's own reserved placeholder addresses (e.g. guest-list entries or
  # no-email roster tickets) can never be delivered, so they are never handed to a provider.
  PLACEHOLDER_EMAIL_DOMAIN = "@hafapass.invalid"
  PLACEHOLDER_EMAIL_DOMAINS = [PLACEHOLDER_EMAIL_DOMAIN, "@privacy.invalid", "@boxoffice.local"].freeze

  def self.roster_placeholder_email?(email)
    email.to_s.strip.downcase.end_with?(PLACEHOLDER_EMAIL_DOMAIN)
  end

  def self.placeholder_email?(email)
    email.to_s.strip.downcase.end_with?(*PLACEHOLDER_EMAIL_DOMAINS)
  end

  def undeliverable_recipient?
    # Box-office walk-ins without an email get a @boxoffice.local placeholder.
    self.class.placeholder_email?(recipient)
  end

  def suppressed_recipient?
    blocked, complained = self.class.recipient_block_history(
      self.class.where("LOWER(recipient) = ?", recipient.to_s.strip.downcase)
    )
    complained = complained.where(template: EVENT_NOTICE_TEMPLATES) if template == "event_update"
    blocked = blocked.or(complained) if blocks_complaints?
    blocked.where.not(id: id).exists?
  end

  # Batched suppressed_recipient? for a set of loaded deliveries. The number
  # of queries is bounded regardless of batch size. Returns blocked delivery IDs.
  def self.suppressed_recipient_ids(deliveries)
    keys = deliveries.map { |delivery| delivery.recipient.to_s.strip.downcase }.uniq
    return Set.new if keys.empty?

    blocked, complained = recipient_block_history(where("LOWER(recipient) IN (?)", keys))
    group = ->(scope) { scope.pluck(Arel.sql("LOWER(recipient)"), :id).group_by(&:first).transform_values { |rows| rows.map(&:last) } }
    blocker_ids = group.call(blocked)
    complaint_ids = group.call(complained) if deliveries.any?(&:promotional?)
    notice_complaint_ids = group.call(complained.where(template: EVENT_NOTICE_TEMPLATES)) if deliveries.any? { |delivery| delivery.template == "event_update" }
    deliveries.each_with_object(Set.new) do |delivery, suppressed|
      key = delivery.recipient.to_s.strip.downcase
      ids = blocker_ids.fetch(key, [])
      ids += complaint_ids.fetch(key, []) if delivery.promotional?
      ids += notice_complaint_ids.fetch(key, []) if delivery.template == "event_update"
      suppressed << delivery.id if ids.any? { |other_id| other_id != delivery.id }
    end
  end

  # Rows in +history+ that suppress a recipient: [blocks every message, blocks
  # commercial messages and some broadcasts (complaints)].
  def self.recipient_block_history(history)
    # Local cancellation/propagated suppression is not provider evidence.
    transient_bounces = MessageProviderEvent.where(event_type: "email.bounced")
      .where("message_provider_events.message_delivery_id = message_deliveries.id")
      .where("occurred_at = message_deliveries.last_event_at")
      .where("payload #>> '{bounce,type}' = 'Transient'")
      .where(<<~SQL.squish)
        NOT EXISTS (
          SELECT 1 FROM message_provider_events hard_bounce
          WHERE hard_bounce.message_delivery_id = message_deliveries.id
            AND hard_bounce.event_type = 'email.bounced'
            AND hard_bounce.occurred_at = message_deliveries.last_event_at
            AND COALESCE(hard_bounce.payload #>> '{bounce,type}', '') != 'Transient'
        )
      SQL
      .select(:message_delivery_id)
    classified_transient = history.where(status: :bounced)
      .where("metadata ->> 'bounce_classification' = 'transient'")
      .where(<<~SQL.squish)
        NOT EXISTS (
          SELECT 1 FROM message_provider_events hard_bounce
          WHERE hard_bounce.message_delivery_id = message_deliveries.id
            AND hard_bounce.event_type = 'email.bounced'
            AND hard_bounce.occurred_at = message_deliveries.last_event_at
            AND (hard_bounce.processed_at IS NULL OR hard_bounce.payload ? 'bounce')
            AND COALESCE(hard_bounce.payload #>> '{bounce,type}', '') != 'Transient'
        )
      SQL
      .select(:id)
    legacy_transient = history.where(status: :bounced)
      .where("metadata ->> 'bounce_classification' IS NULL")
      .where(id: transient_bounces)
      .select(:id)
    hard_bounces = history.where(status: :bounced)
      .where.not(id: classified_transient)
      .where.not(id: legacy_transient)
    provider_suppressions = history.where(status: :suppressed).where.not(provider_id: [nil, ""])
      .or(history.where("metadata ->> 'provider_address_invalid' = 'true'"))
    [hard_bounces.or(provider_suppressions), history.where(status: :complained)]
  end

  private

  def metadata_time(key)
    raw = metadata.is_a?(Hash) ? metadata[key] : nil
    return nil if raw.blank?

    Time.iso8601(raw.to_s)
  rescue ArgumentError
    nil
  end

  def raw_encrypted_column_present?(column)
    read_attribute_before_type_cast(column.to_s).present?
  end

  def encrypted_column_in_database_present?(column)
    key = column.to_s
    return false if new_record?

    if will_save_change_to_attribute?(key)
      original = mutations_from_database.original_value(key)
      original.present?
    else
      raw_encrypted_column_present?(key)
    end
  end

  def content_columns_changed?
    CONTENT_ATTRIBUTES.any? { |field| will_save_change_to_attribute?(field) }
  end

  def consistent_content_replay_block
    if content_replay_blocked_at.present? != content_replay_block_reason.present?
      errors.add(:content_replay_blocked_at, "and content_replay_block_reason must be set together")
    end
    if !new_record? && content_replay_blocked_at_in_database.present?
      if content_replay_blocked_at.nil? || content_replay_block_reason.nil?
        errors.add(:content_replay_blocked_at, "cannot be cleared once replay is blocked")
      end
    end
  end

  def consistent_content_finalization_and_purge
    if !new_record? && content_finalized_at_in_database.present? && will_save_change_to_content_finalized_at?
      errors.add(:content_finalized_at, "cannot be changed once stamped")
    end
    if !new_record? && content_purged_at_in_database.present? && will_save_change_to_content_purged_at?
      errors.add(:content_purged_at, "cannot be changed once purged")
    end
    if will_save_change_to_content_finalized_at? && content_finalized_at.present? && campaign_reauthorization_pending?
      errors.add(:content_finalized_at, "cannot be stamped while campaign reauthorization is pending")
    end
    if (content_finalized_at.present? || content_purged_at.present?) && queued?
      errors.add(:status, "cannot be queued once delivery content is finalized or purged")
    end
    return unless content_purged_at.present?

    if content_finalized_at.nil?
      errors.add(:content_purged_at, "requires content_finalized_at to be set")
    elsif content_purged_at < content_finalized_at
      errors.add(:content_purged_at, "must be on or after content_finalized_at")
    end
    unless content_replay_blocked_at.present? && CONTENT_REPLAY_BLOCK_REASONS.include?(content_replay_block_reason)
      errors.add(:content_purged_at, "requires a terminal no-replay disposition")
    end
    if prepared_request?
      errors.add(:content_purged_at, "requires all delivery content and wire digest to be cleared")
    end
    if metadata.is_a?(Hash) && (metadata.keys & PURGED_METADATA_CONTENT_KEYS).any?
      errors.add(:content_purged_at, "requires message content keys to be cleared from metadata")
    end
  end

  def consistent_superseded_state
    if superseded_at.present? != superseded_reason.present?
      errors.add(:superseded_at, "and superseded_reason must be set together")
    end
    if id.present? && supersedes_message_delivery_id.present? && supersedes_message_delivery_id == id
      errors.add(:supersedes_message_delivery_id, "cannot reference itself")
    end
  end

  def single_content_format
    legacy_payload = outbound_payload.present?
    encrypted_payload = raw_encrypted_column_present?(:encrypted_outbound_payload)
    legacy_wire = outbound_wire_body.present?
    encrypted_wire = raw_encrypted_column_present?(:encrypted_outbound_wire_body)

    if (legacy_payload && encrypted_payload) || (legacy_wire && encrypted_wire) ||
        (legacy_payload && encrypted_wire) || (encrypted_payload && legacy_wire)
      errors.add(:base, "Delivery content must use a single storage format")
    end
  end

  def immutable_provider_request
    return if new_record?

    changing_wire = %w[outbound_wire_body encrypted_outbound_wire_body wire_body_digest].any? do |field|
      will_save_change_to_attribute?(field)
    end
    changing_payload_or_identity = %w[outbound_payload encrypted_outbound_payload recipient idempotency_key].any? do |field|
      will_save_change_to_attribute?(field)
    end
    changing_context = will_save_change_to_transport_context_digest?
    return unless changing_wire || changing_payload_or_identity || changing_context

    wire_in_db = outbound_wire_body_in_database.present? ||
      encrypted_column_in_database_present?(:encrypted_outbound_wire_body) ||
      wire_body_digest_in_database.present?
    payload_in_db = outbound_payload_in_database.present? ||
      encrypted_column_in_database_present?(:encrypted_outbound_payload)

    if @content_redaction_bypass
      if (payload_in_db || wire_in_db) && will_save_change_to_attribute?("idempotency_key")
        errors.add(:idempotency_key, "cannot change after the provider request is prepared")
      end
      prepared_bytes_or_recipient_changed = (wire_in_db && changing_wire) ||
        (payload_in_db && %w[outbound_payload encrypted_outbound_payload recipient].any? { |f| will_save_change_to_attribute?(f) })
      if prepared_bytes_or_recipient_changed &&
          !(content_replay_blocked_at.present? && CONTENT_REPLAY_BLOCK_REASONS.include?(content_replay_block_reason))
        errors.add(:content_replay_blocked_at, "must record a terminal no-replay disposition when modifying prepared content")
      end
      return
    end

    if wire_in_db
      %w[outbound_wire_body encrypted_outbound_wire_body wire_body_digest].each do |field|
        if will_save_change_to_attribute?(field)
          errors.add(field, "cannot change after the provider wire request is prepared")
        end
      end
    end
    if transport_context_digest_in_database.present? && changing_context
      errors.add(:transport_context_digest, "cannot change after the provider context is prepared")
    end
    return unless payload_in_db

    %w[outbound_payload encrypted_outbound_payload recipient idempotency_key].each do |field|
      errors.add(field, "cannot change after the provider request is prepared") if will_save_change_to_attribute?(field)
    end
  end

  def consistent_wire_body
    return unless new_record? || content_columns_changed?

    if raw_encrypted_column_present?(:encrypted_outbound_payload)
      begin
        parsed_payload = JSON.parse(encrypted_outbound_payload)
        unless parsed_payload.is_a?(Hash) && parsed_payload.present?
          errors.add(:encrypted_outbound_payload, "must be a non-empty JSON object")
          return
        end
      rescue JSON::ParserError
        errors.add(:encrypted_outbound_payload, "must be valid JSON")
        return
      rescue ActiveRecord::Encryption::Errors::Base
        errors.add(:encrypted_outbound_payload, "could not be decrypted")
        return
      end
    end

    has_encrypted_wire = raw_encrypted_column_present?(:encrypted_outbound_wire_body)
    wire_field = has_encrypted_wire ? :encrypted_outbound_wire_body : :outbound_wire_body
    return if !has_encrypted_wire && outbound_wire_body.nil? && wire_body_digest.nil?

    body = effective_outbound_wire_body
    payload = effective_outbound_payload
    utf8_body = body.is_a?(String) ? (body.encoding == Encoding::UTF_8 ? body : body.dup.force_encoding(Encoding::UTF_8)) : nil
    unless utf8_body.present? && utf8_body.valid_encoding? &&
        wire_body_digest == Digest::SHA256.hexdigest(utf8_body) &&
        JSON.parse(utf8_body) == payload
      errors.add(wire_field, "must match the frozen payload and wire digest")
    end
  rescue JSON::ParserError
    errors.add(wire_field || :outbound_wire_body, "must be valid JSON")
  rescue MessageWirePayload::Unavailable, ActiveRecord::Encryption::Errors::Base
    errors.add(wire_field || :encrypted_outbound_wire_body, "must match the frozen payload and wire digest")
  end

  def subject_present
    subjects = [audience_mailing_id, platform_subscriber_id, order_id, ticket_id, event_id, organization_membership_id,
      platform_invitation_id, privacy_request_id, sponsor_package_id]
    errors.add(:base, "Order, ticket, event, sponsor package, or invitation is required") if subjects.all?(&:blank?)
  end

  def assign_idempotency_key
    self.idempotency_key ||= "message/#{SecureRandom.uuid}"
  end
end
