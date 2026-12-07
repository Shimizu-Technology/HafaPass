# frozen_string_literal: true

class MessageProviderEventProcessor
  class InvalidMessageId < ResendWebhookVerifier::VerificationError; end

  STATUS_BY_EVENT = {
    "email.sent" => :sent,
    "email.delivered" => :delivered,
    "email.delivery_delayed" => :delayed,
    "email.failed" => :failed,
    "email.bounced" => :bounced,
    "email.complained" => :complained,
    "email.suppressed" => :suppressed
  }.freeze

  # docs/LOCKING.md: only these forward transitions may change a delivery.
  # Hard bounce, invalid address, complaint, and suppression are terminal even
  # when a contradictory receipt carries a newer provider timestamp.
  ALLOWED_TRANSITIONS = {
    "queued" => %i[sent delivered delayed failed bounced complained suppressed],
    "sent" => %i[delivered delayed failed bounced complained suppressed],
    "delayed" => %i[delivered failed bounced complained suppressed],
    "failed" => %i[delivered delayed failed bounced complained suppressed],
    "delivered" => %i[failed bounced complained suppressed], # failed only for an invalid address
    "bounced" => %i[delivered bounced complained suppressed], # only a transient bounce can recover
    "complained" => [], "suppressed" => [], "cancelled" => []
  }.freeze

  def self.call(provider_event_id:, event:)
    new(provider_event_id: provider_event_id, event: event).call
  end

  def self.reconcile_for!(delivery)
    return unless delivery.provider_id.is_a?(String) && delivery.provider_id.present?

    MessageProviderEvent.where(provider: delivery.provider, provider_message_id: delivery.provider_id,
      processed_at: nil).order(:id).find_each do |receipt|
      new(provider_event_id: receipt.provider_event_id, event: nil).process_receipt!(receipt, delivery)
    rescue InvalidMessageId
      next
    rescue StandardError => e
      record_processing_error!(receipt: receipt, delivery: delivery, error: e)
      Sentry.capture_exception(e, extra: { provider: delivery.provider, provider_event_id: receipt.provider_event_id })
    end
  end

  # Compatible lock order (docs/LOCKING.md): delivery -> receipt. Rereads
  # persisted state under both locks so diagnostics are never applied after
  # concurrent privacy redaction, retention anonymization, or settlement.
  def self.record_processing_error!(receipt:, delivery:, error:)
    return unless receipt&.id

    message = "#{error.class}: #{error.message}".first(1000)
    resolved_delivery_id = delivery&.id || receipt.message_delivery_id ||
      (receipt.provider_message_id.present? ? MessageDelivery.where(provider: receipt.provider, provider_id: receipt.provider_message_id).pick(:id) : nil)

    if resolved_delivery_id
      apply_processing_error_with_delivery_lock!(delivery_id: resolved_delivery_id, receipt_id: receipt.id, message: message)
    else
      discovered_delivery_id = nil
      MessageProviderEvent.transaction do
        locked_receipt = MessageProviderEvent.lock.find_by(id: receipt.id)
        next unless locked_receipt
        next if locked_receipt.processed_at.present? || locked_receipt.retention_anonymized_at.present?

        if locked_receipt.message_delivery_id.present?
          discovered_delivery_id = locked_receipt.message_delivery_id
          next
        end
        MessageProviderEvent.where(id: locked_receipt.id).update_all(
          processing_error: message,
          updated_at: Time.current
        )
      end
      if discovered_delivery_id
        apply_processing_error_with_delivery_lock!(delivery_id: discovered_delivery_id, receipt_id: receipt.id, message: message)
      end
    end
  rescue StandardError => tracking_error
    Rails.logger.error("[MessageProviderEvent] Unable to record processing error receipt=#{receipt.id}: #{tracking_error.class}")
  end

  def self.apply_processing_error_with_delivery_lock!(delivery_id:, receipt_id:, message:)
    MessageDelivery.transaction do
      locked_delivery = MessageDelivery.lock.find_by(id: delivery_id)
      locked_receipt = MessageProviderEvent.lock.find_by(id: receipt_id)
      next unless locked_receipt

      if locked_delivery&.privacy_redacted?
        target_payload = DataRetention.redacted_receipt_payload(
          event_type: locked_receipt.event_type,
          payload: locked_receipt.payload,
          processed: locked_receipt.processed_at.present?
        )
        if (locked_receipt.payload != target_payload || locked_receipt.processing_error.present?) &&
            !RetentionGuard.protected?(locked_receipt)
          MessageProviderEvent.where(id: locked_receipt.id).update_all(
            payload: target_payload,
            processing_error: nil,
            updated_at: Time.current
          )
        end
        next
      end
      next if locked_receipt.processed_at.present? || locked_receipt.retention_anonymized_at.present?

      MessageProviderEvent.where(id: locked_receipt.id).update_all(
        processing_error: message,
        updated_at: Time.current
      )
    end
  end
  private_class_method :apply_processing_error_with_delivery_lock!

  def initialize(provider_event_id:, event:)
    @provider_event_id = provider_event_id
    @event = event
  end

  def call
    message_id = provider_message_id
    delivery = MessageDelivery.find_by(provider: "resend", provider_id: message_id)
    raw_payload = safe_payload
    receipt = find_or_create_receipt!(delivery: delivery, message_id: message_id, raw_payload: raw_payload)
    validate_receipt_identity!(receipt, provider: "resend", message_id: message_id)
    return receipt if receipt.processed_at.present?

    delivery ||= MessageDelivery.find_by(provider: "resend", provider_id: message_id)
    return receipt unless delivery

    process_receipt!(receipt, delivery, raw_payload: raw_payload)
  rescue InvalidMessageId
    raise
  rescue StandardError => e
    self.class.record_processing_error!(receipt: receipt, delivery: delivery, error: e) if receipt
    Sentry.capture_exception(e, extra: { provider: "resend", provider_event_id: provider_event_id })
    raise
  end

  # Compatible lock order (docs/LOCKING.md): EmailPreferences -> delivery
  # (via WaitlistLocks.for_delivery) -> receipt. This matches privacy redaction
  # and retention paths so concurrent receipt settlement and cleanup never deadlock.
  def process_receipt!(receipt, delivery, raw_payload: nil)
    EmailPreferences.with_platform_locks(delivery.recipient, create_preference: false) do
      WaitlistLocks.for_delivery(delivery) do
        receipt.lock!
        validate_receipt_identity!(receipt, provider: delivery.provider, message_id: delivery.provider_id)
        return receipt if receipt.processed_at.present?

        redacted = delivery.privacy_redacted?
        classification_payload = raw_payload || receipt.payload
        apply_to_delivery_locked!(delivery, receipt, classification_payload: classification_payload, redacted: redacted)
        receipt.update!(message_delivery: delivery, processed_at: Time.current, processing_error: nil)
        if redacted && (receipt.payload != {} || receipt.processing_error.present?) && !RetentionGuard.protected?(receipt)
          MessageProviderEvent.where(id: receipt.id).update_all(payload: {}, processing_error: nil, updated_at: Time.current)
          receipt.reload
        end
        receipt
      end
    end
  end

  private

  attr_reader :provider_event_id, :event

  # Lock the known delivery around initial receipt insertion so concurrent
  # redaction either completes first (and the new receipt stores `{}`) or
  # observes the inserted receipt under its own delivery -> receipt lock.
  def find_or_create_receipt!(delivery:, message_id:, raw_payload:)
    if delivery
      MessageDelivery.transaction do
        locked_delivery = MessageDelivery.lock.find_by(id: delivery.id)
        redacted_delivery = locked_delivery&.privacy_redacted?
        MessageProviderEvent.find_or_create_by!(provider: "resend", provider_event_id: provider_event_id) do |record|
          stored_payload = if redacted_delivery
            DataRetention.redacted_receipt_payload(event_type: event_type, payload: raw_payload, processed: false)
          else
            raw_payload
          end
          record.assign_attributes(
            message_delivery: locked_delivery, provider_message_id: message_id, event_type: event_type,
            occurred_at: occurred_at, received_at: Time.current,
            payload: stored_payload
          )
        end
      end
    else
      MessageProviderEvent.find_or_create_by!(provider: "resend", provider_event_id: provider_event_id) do |record|
        record.assign_attributes(
          message_delivery: nil, provider_message_id: message_id, event_type: event_type,
          occurred_at: occurred_at, received_at: Time.current,
          payload: raw_payload
        )
      end
    end
  end

  def event_type
    event.fetch("type")
  end

  def data
    value = event.fetch("data")
    raise ArgumentError, "Webhook data must be an object" unless value.is_a?(Hash)

    value
  end

  def provider_message_id
    validate_message_id!(data["email_id"])
  end

  def validate_message_id!(value)
    unless value.is_a?(String) && value.present?
      raise InvalidMessageId, "Webhook email_id must be a nonblank string"
    end

    value
  end

  def validate_receipt_identity!(receipt, provider:, message_id:)
    validate_message_id!(receipt.provider_message_id)
    return if receipt.provider == provider && receipt.provider_message_id == message_id

    raise InvalidMessageId, "Webhook email_id does not match the stored receipt identity"
  end

  def occurred_at
    Time.iso8601(event.fetch("created_at"))
  end

  def safe_payload
    {
      "bounce" => data["bounce"].is_a?(Hash) ? data["bounce"].slice("type", "subType", "message", "code", "diagnosticCode") : nil,
      "failed" => data["failed"].is_a?(Hash) ? data["failed"].slice("reason") : nil,
      "error" => data["error"].is_a?(Hash) ? data["error"].slice("code", "message") : nil,
      "tags" => safe_category,
      "provenance" => MessageReceiptProvenance.application(data["tags"])&.then { |application| { "application" => application } }
    }.compact
  end

  def safe_category
    category = data["tags"]["category"] if data["tags"].is_a?(Hash)
    { "category" => category } if category.is_a?(String) && category.match?(/\A[a-z0-9_-]{1,64}\z/)
  end

  def apply_to_delivery_locked!(delivery, receipt, classification_payload: receipt.payload, redacted: false)
    status = STATUS_BY_EVENT[receipt.event_type]
    return unless status

    invalid_address = %i[failed bounced].include?(status) && MessageAddressFailure.payload?(classification_payload)
    status = :suppressed if status == :failed && invalid_address
    # Only settled receipts describe the prior state. The incoming receipt is
    # still pending here and can strengthen an earlier transient bounce.
    terminal_failure = delivery.complained? || delivery.suppressed? ||
      (delivery.bounced? && !WaitlistDelivery.transient_bounce?(delivery, settled_only: true)) ||
      delivery.metadata["provider_address_invalid"] == true
    return if terminal_failure || !ALLOWED_TRANSITIONS.fetch(delivery.status).include?(status)
    return if delivery.delivered? && status == :failed && !invalid_address
    # A definitive failure wins even when its webhook arrives after a newer
    # success receipt. Nonterminal provider updates still follow event time.
    definitive = %i[complained suppressed].include?(status) ||
      (status == :bounced && classification_payload.dig("bounce", "type") != "Transient")
    return if !definitive && delivery.last_event_at.present? && receipt.occurred_at < delivery.last_event_at

    attributes = { status: status, last_event_at: receipt.occurred_at,
      last_error: redacted ? nil : failure_message(receipt), reconciled_at: nil }
    metadata = delivery.metadata.is_a?(Hash) ? delivery.metadata.dup : {}
    metadata["provider_address_invalid"] = true if invalid_address
    if status == :bounced
      metadata["bounce_classification"] = definitive ? "definitive" : "transient"
    else
      metadata = metadata.except("bounce_classification")
    end
    attributes[:metadata] = metadata if metadata != delivery.metadata
    attributes[timestamp_column(status)] = receipt.occurred_at if timestamp_column(status)
    if delivery.content_finalized_at.nil? && status != :delayed && !(status == :bounced && !definitive)
      attributes[:replay_requested_at] = nil
      delivery.update_with_finalization!(attributes, now: Time.current)
    else
      delivery.update!(attributes)
    end
    if !redacted && %w[bounced complained].include?(delivery.status) &&
        (delivery.complained? || classification_payload.dig("bounce", "type") != "Transient")
      PlatformSubscriber.where(email: delivery.recipient.to_s.strip.downcase).update_all(status: delivery.status, updated_at: Time.current)
    end
    WaitlistDelivery.reconcile_success_locked!(delivery) if status == :delivered
    WaitlistDelivery.reconcile_failure!(delivery) if %i[failed bounced complained suppressed].include?(status)
  end

  def timestamp_column(status)
    {
      delivered: :delivered_at,
      failed: :failed_at,
      bounced: :bounced_at,
      complained: :complained_at,
      suppressed: :suppressed_at
    }[status]
  end

  def failure_message(receipt)
    return unless %i[failed bounced complained suppressed].include?(STATUS_BY_EVENT[receipt.event_type])

    receipt.payload.dig("error", "message") || receipt.payload.dig("bounce", "message") ||
      receipt.payload.dig("failed", "reason") ||
      "Provider reported #{receipt.event_type.delete_prefix('email.')}"
  end
end
