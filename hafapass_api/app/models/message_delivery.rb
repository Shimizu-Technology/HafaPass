# frozen_string_literal: true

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
  has_many :message_provider_events, dependent: :nullify

  enum :status, {
    queued: 0, sent: 1, failed: 2, suppressed: 3, delivered: 4, delayed: 5, bounced: 6, complained: 7, cancelled: 8
  }

  validates :channel, :template, :recipient, :provider, :idempotency_key, presence: true
  validates :idempotency_key, uniqueness: true, length: { maximum: 256 }
  validates :attempts, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validate :subject_present
  validate :immutable_provider_request
  validate :consistent_wire_body

  attr_accessor :preparing_outbound_payload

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
    "verification_request" => :transactional, "verification_decision" => :transactional,
    "payout_method_decision" => :transactional,
    "organization_invitation" => :transactional,
    "platform_invitation" => :transactional, "fee_change_notice" => :transactional,
    "waitlist_notification" => :commercial,
    "audience_mailing" => :commercial, "audience_test" => :commercial,
    "platform_confirmation" => :transactional, "waitlist_offer" => :commercial, "communication_campaign" => :commercial
  }.freeze
  EVENT_NOTICE_TEMPLATES = %w[event_change pass_event_change event_update].freeze
  PROMOTIONAL_TEMPLATES = EMAIL_TEMPLATE_CLASSIFICATION.select { |_, kind| kind == :commercial }.keys.freeze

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
  scope :unconfirmed_provider_result, -> {
    where(provider_outcome_unknown: true).or(
      where(provider: "resend", provider_attempted_at: nil)
        .where("provider_id IS NULL OR provider_id ~ '^[[:space:]]*$'").where("attempts > 0")
    )
  }

  PROVIDER_REPLAY_WINDOW = 23.hours
  # A replay already queued this recently is still in flight; a repeated bulk
  # re-send skips it instead of queueing it twice.
  REPLAY_COOLDOWN = 15.minutes

  scope :provider_accepted, -> { where.not("provider_id IS NULL OR provider_id ~ '^[[:space:]]*$'") }
  # SQL form of retryable?: failed, never accepted by the provider, and not past
  # the replay window when the provider outcome is unknown.
  scope :retryable, ->(now = Time.current) {
    failed.where("provider_id IS NULL OR provider_id ~ '^[[:space:]]*$'").where.not(<<~SQL.squish, cutoff: now - PROVIDER_REPLAY_WINDOW)
      (provider_outcome_unknown OR (provider = 'resend' AND provider_attempted_at IS NULL AND attempts > 0))
        AND COALESCE(provider_attempted_at, created_at) <= :cutoff
    SQL
  }
  scope :not_recently_replayed, ->(now = Time.current) {
    where("replay_requested_at IS NULL OR replay_requested_at <= ?", now - REPLAY_COOLDOWN)
  }

  before_validation :assign_idempotency_key, on: :create

  def ticket_email?
    channel == "email" && TICKET_EMAIL_TEMPLATES.include?(template)
  end

  def unconfirmed_provider_result?
    provider_outcome_unknown? || (provider == "resend" && provider_id.blank? &&
      provider_attempted_at.nil? && attempts.positive?)
  end

  def retryable?
    failed? && provider_id.blank? && !provider_replay_expired?
  end

  def provider_replay_expired?
    # Legacy attempted rows have no marker: a crash may have followed acceptance.
    unknown = provider_outcome_unknown? || (provider == "resend" && provider_attempted_at.nil? && attempts.positive?)
    unknown && (provider_attempted_at || created_at) <= PROVIDER_REPLAY_WINDOW.ago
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
    hard_bounces = history.where(status: :bounced).where.not(id: transient_bounces)
    provider_suppressions = history.where(status: :suppressed).where.not(provider_id: [nil, ""])
      .or(history.where("metadata ->> 'provider_address_invalid' = 'true'"))
    [hard_bounces.or(provider_suppressions), history.where(status: :complained)]
  end

  private

  def immutable_provider_request
    %w[outbound_wire_body wire_body_digest].each do |field|
      if attribute_in_database(field).present? && will_save_change_to_attribute?(field)
        errors.add(field, "cannot change after the provider wire request is prepared")
      end
    end
    if transport_context_digest_in_database.present? && will_save_change_to_transport_context_digest?
      errors.add(:transport_context_digest, "cannot change after the provider context is prepared")
    end
    return if outbound_payload_in_database.blank?

    %w[outbound_payload recipient idempotency_key].each do |field|
      errors.add(field, "cannot change after the provider request is prepared") if will_save_change_to_attribute?(field)
    end
  end

  def consistent_wire_body
    return if outbound_wire_body.nil? && wire_body_digest.nil?

    unless outbound_wire_body.present? && wire_body_digest == Digest::SHA256.hexdigest(outbound_wire_body) &&
        JSON.parse(outbound_wire_body) == outbound_payload
      errors.add(:outbound_wire_body, "must match the frozen payload and wire digest")
    end
  rescue JSON::ParserError
    errors.add(:outbound_wire_body, "must be valid JSON")
  end

  def subject_present
    subjects = [audience_mailing_id, platform_subscriber_id, order_id, ticket_id, event_id, organization_membership_id, platform_invitation_id, privacy_request_id]
    errors.add(:base, "Order, ticket, event, or invitation is required") if subjects.all?(&:blank?)
  end

  def assign_idempotency_key
    self.idempotency_key ||= "message/#{SecureRandom.uuid}"
  end
end
