# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Encrypted delivery privacy redaction, lease fencing, and RetentionGuard (p1.03)" do
  include ActiveSupport::Testing::TimeHelpers

  let(:admin) { create(:user, :admin) }
  let(:buyer) { create(:user, first_name: "Alice", last_name: "Cruz") }
  let(:order) { create(:order, user: buyer, buyer_email: buyer.email, buyer_name: "Alice Cruz", event: create(:event, :past)) }
  let(:privacy_request) do
    PrivacyRequest.create!(kind: "deletion", user: buyer, requester_email: buyer.email,
      status: "verified", verified_at: Time.current, verified_by: admin)
  end

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return("true")
    SiteSetting.instance.update_columns(retention_purge_enabled: true)
    allow(ClerkIdentity).to receive(:delete_user).and_return(true)
    allow(EmailService).to receive(:send_privacy_request_confirmation_async).and_return(
      build_stubbed(:message_delivery, id: 1))
    allow(MessageDeliveryJob).to receive(:perform_now)
  end

  def raw_row(delivery_id)
    ActiveRecord::Base.connection.select_one(<<~SQL.squish)
      SELECT outbound_payload::text AS outbound_payload,
             outbound_wire_body,
             encrypted_outbound_payload,
             encrypted_outbound_wire_body,
             wire_body_digest,
             content_replay_blocked_at,
             content_replay_block_reason
      FROM message_deliveries
      WHERE id = #{Integer(delivery_id)}
    SQL
  end

  def create_encrypted_delivery(order:, template: "order_confirmation", recipient: order&.buyer_email || admin.email,
    payload: nil, status: :sent, provider_id: "re_enc_1", provider_outcome_unknown: false,
    send_lease_token: nil, send_lease_expires_at: nil, metadata: {})
    body_hash = payload || {
      "from" => "tickets@example.test",
      "to" => recipient,
      "subject" => "Your HåfaPass order",
      "html" => "<p>Hello #{buyer.first_name} #{buyer.last_name} (#{buyer.email})</p>"
    }
    wire = JSON.generate(body_hash)
    create(:message_delivery,
      order: order,
      event: order&.event || create(:event, :past),
      template: template,
      recipient: recipient,
      provider: "resend",
      status: status,
      attempts: 1,
      provider_id: provider_id,
      provider_attempted_at: 10.minutes.ago,
      provider_outcome_unknown: provider_outcome_unknown,
      send_lease_token: send_lease_token,
      send_lease_expires_at: send_lease_expires_at,
      sent_at: status == :sent ? 9.minutes.ago : nil,
      outbound_payload: {},
      outbound_wire_body: nil,
      encrypted_outbound_payload: wire,
      encrypted_outbound_wire_body: wire,
      wire_body_digest: Digest::SHA256.hexdigest(wire),
      payload_digest: Digest::SHA256.hexdigest(JSON.generate(body_hash.sort.to_h)),
      transport_context_digest: EmailService.transport_context_digest,
      metadata: metadata)
  end

  describe "provider receipts during privacy redaction" do
    def create_bounce_receipt(delivery, event_id:, payload:, processed_at: nil)
      MessageProviderEvent.create!(provider: "resend", provider_event_id: event_id,
        provider_message_id: delivery.provider_id, message_delivery: delivery, event_type: "email.bounced",
        occurred_at: delivery.last_event_at || Time.current, received_at: Time.current,
        processed_at: processed_at, payload: payload)
    end

    it "redacts the linked receipt after changing the selected recipient without touching a different recipient" do
      target = create_encrypted_delivery(order: order)
      other = create_encrypted_delivery(order: order, recipient: "other@example.test", provider_id: "re_other")
      receipt = create_bounce_receipt(target, event_id: "target", processed_at: Time.current,
        payload: { "bounce" => { "message" => "Synthetic target diagnostic" } })
      other_receipt = create_bounce_receipt(other, event_id: "other", processed_at: Time.current,
        payload: { "bounce" => { "message" => "Synthetic other diagnostic" } })

      expect(DataRetention.anonymize_order!(order, privacy_emails: [buyer.email])).to be(true)

      expect(target.reload).to be_privacy_redacted
      expect(receipt.reload.payload).to eq({})
      expect(receipt.retention_anonymized_at).to be_present
      expect(other.reload.recipient).to eq("other@example.test")
      expect(other_receipt.reload.payload.dig("bounce", "message")).to eq("Synthetic other diagnostic")
    end

    it "keeps the invalid-address classification of a pending bounce without its diagnostic text" do
      delivery = create_encrypted_delivery(order: order)
      receipt = create_bounce_receipt(delivery, event_id: "invalid-pending", payload: {
        "bounce" => { "type" => "Permanent", "subType" => "NoEmail", "message" => "Synthetic private diagnostic" }
      })

      expect(DataRetention.anonymize_order!(order, privacy_emails: [buyer.email])).to be(true)
      expect(receipt.reload.payload).to eq("bounce" => { "type" => "Permanent", "subType" => "NoEmail" })
      MessageProviderEventProcessor.reconcile_for!(delivery.reload)

      expect(delivery.reload).to be_bounced
      expect(delivery.metadata).to include("provider_address_invalid" => true, "bounce_classification" => "definitive")
      expect(receipt.reload.payload).to eq({})
    end

    it "preserves a settled definitive bounce at the same time as a legacy recorded transient bounce" do
      delivery = create_encrypted_delivery(order: order, status: :bounced,
        metadata: { "bounce_classification" => "transient" })
      delivery.update!(last_event_at: 1.minute.ago)
      receipt = create_bounce_receipt(delivery, event_id: "same-time-hard", processed_at: Time.current,
        payload: { "bounce" => { "type" => "Permanent" } })

      expect(DataRetention.anonymize_order!(order, privacy_emails: [buyer.email])).to be(true)

      expect(receipt.reload.payload).to eq({})
      expect(delivery.reload.metadata["bounce_classification"]).to eq("definitive")
      expect(WaitlistDelivery.transient_bounce?(delivery)).to be(false)
    end
  end

  it "excludes a replay-blocked failed row that otherwise qualifies for runtime recovery" do
    delivery = create(:message_delivery, status: :failed, attempts: 1, provider: "resend",
      provider_id: nil, provider_attempted_at: 1.minute.ago)
    scope = MessageDelivery.where(id: delivery.id)
    expect(RuntimeRecoveryJob.recoverable_deliveries(scope)).to exist

    delivery.update!(content_replay_blocked_at: Time.current, content_replay_block_reason: "privacy_redacted")

    expect(RuntimeRecoveryJob.recoverable_deliveries(scope)).not_to exist
  end

  describe "model-level immutability and narrow redaction bypass" do
    it "keeps prepared encrypted content immutable on normal writes and requires terminal no-replay under bypass" do
      delivery = create_encrypted_delivery(order: order)

      expect(delivery.update(encrypted_outbound_wire_body: '{"changed":true}',
        wire_body_digest: Digest::SHA256.hexdigest('{"changed":true}'))).to be(false)
      expect(delivery.reload.update(recipient: "other@example.test")).to be(false)
      expect(delivery.reload.update(idempotency_key: "new-key")).to be(false)

      # Bypass without setting content_replay_blocked_at is rejected
      delivery.reload
      expect do
        delivery.with_content_redaction_bypass(reason: "privacy_redacted") do
          delivery.update!(encrypted_outbound_payload: nil, encrypted_outbound_wire_body: nil, wire_body_digest: nil)
        end
      end.to raise_error(ActiveRecord::RecordInvalid, /terminal no-replay disposition/)

      # Bypass still refuses changing idempotency_key
      delivery.reload
      expect do
        delivery.with_content_redaction_bypass(reason: "privacy_redacted") do
          delivery.update!(idempotency_key: "tampered-key", content_replay_blocked_at: Time.current,
            content_replay_block_reason: "privacy_redacted")
        end
      end.to raise_error(ActiveRecord::RecordInvalid, /Idempotency key cannot change/)

      # Valid bypass clears content atomically with terminal no-replay disposition
      delivery.reload
      delivery.with_content_redaction_bypass(reason: "privacy_redacted") do
        delivery.update!(encrypted_outbound_payload: nil, encrypted_outbound_wire_body: nil, wire_body_digest: nil,
          content_replay_blocked_at: Time.current, content_replay_block_reason: "privacy_redacted")
      end
      expect(delivery.reload).to be_content_replay_blocked

      # Terminal no-replay disposition cannot be cleared later, even under bypass
      expect do
        delivery.with_content_redaction_bypass(reason: "privacy_redacted") do
          delivery.update!(content_replay_blocked_at: nil, content_replay_block_reason: nil)
        end
      end.to raise_error(ActiveRecord::RecordInvalid, /cannot be cleared/)
    end

    it "rejects raw DataRetention.update_unheld calls against MessageDelivery" do
      delivery = create_encrypted_delivery(order: order)
      expect do
        DataRetention.update_unheld(MessageDelivery.where(id: delivery.id), recipient: "deleted@privacy.invalid")
      end.to raise_error(ArgumentError, /anonymize_message_delivery!/)
    end
  end

  describe "PrivacyRequestProcessor encrypted redaction and rollback-floor behavior" do
    it "re-encrypts a shared digest with matching wire/digest, preserves encryption with toggle off, and blocks replay" do
      allow(ENV).to receive(:[]).with("HAFAPASS_ENCRYPTED_DELIVERY_WRITES").and_return("false")
      bob = create(:user, first_name: "Bob", last_name: "Santos")
      bob_order = create(:order, buyer_email: bob.email, buyer_name: "Bob Santos", event: order.event)

      digest_payload = {
        "from" => "tickets@example.test",
        "to" => admin.email,
        "subject" => "Refund reconciliation",
        "html" => "<p>#{order.reference} Alice Cruz #{buyer.email}</p><p>#{bob_order.reference} Bob Santos #{bob.email}</p>"
      }
      digest = create_encrypted_delivery(
        order: nil,
        template: "refund_reconciliation_digest",
        recipient: admin.email,
        payload: digest_payload,
        status: :failed,
        provider_id: nil,
        provider_outcome_unknown: true,
        metadata: {
          "items" => [
            { "order_reference" => order.reference, "buyer_email" => buyer.email, "name" => "Alice Cruz",
              "reason" => "Alice reason" },
            { "order_reference" => bob_order.reference, "buyer_email" => bob.email, "name" => "Bob Santos",
              "reason" => "Bob reason" }
          ]
        }
      )
      original_buyer_email = buyer.email.dup
      original_key = digest.idempotency_key
      original_attempted_at = digest.provider_attempted_at

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      digest.reload
      raw = raw_row(digest.id)
      # Stays ciphertext-only even with write toggle OFF (rollback floor)
      expect(digest.content_format).to eq(:encrypted)
      expect(raw["outbound_payload"]).to eq("{}")
      expect(raw["outbound_wire_body"]).to be_nil
      expect(raw["encrypted_outbound_payload"]).to be_present
      expect(raw["encrypted_outbound_wire_body"]).to be_present
      expect(raw["encrypted_outbound_payload"]).not_to include("Bob Santos", bob.email, "Alice", original_buyer_email)
      expect(raw["encrypted_outbound_wire_body"]).not_to include("Bob Santos", bob.email, "Alice", original_buyer_email)

      # Decrypted content redacts Alice while keeping Bob and matching wire/digest atomically
      decrypted_payload = digest.effective_outbound_payload
      decrypted_wire = digest.effective_outbound_wire_body
      expect(decrypted_payload.fetch("html")).not_to include("Alice", original_buyer_email)
      expect(decrypted_payload.fetch("html")).to include("Bob Santos", bob.email)
      expect(JSON.parse(decrypted_wire)).to eq(decrypted_payload)
      expect(digest.wire_body_digest).to eq(Digest::SHA256.hexdigest(decrypted_wire))

      # Terminal no-replay disposition, old-worker-compatible cancelled status,
      # and preserved reconciliation metadata
      expect(digest.status).to eq("cancelled")
      expect(digest.content_replay_blocked?).to be(true)
      expect(digest.content_replay_block_reason).to eq("privacy_redacted")
      expect(digest.idempotency_key).to eq(original_key)
      expect(digest.provider_outcome_unknown).to be(true)
      expect(digest.provider_attempted_at).to be_within(1.second).of(original_attempted_at)
      expect(digest.retryable?).to be(false)
      expect(MessageDelivery.retryable.where(id: digest.id)).not_to exist
      expect(RuntimeRecoveryJob.recoverable_deliveries(MessageDelivery.where(id: digest.id))).not_to exist

      # Direct send and job both refuse replay and preserve unknown outcome
      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend::Emails).to receive(:send)
      expect { EmailService.send_delivery_payload(digest) }
        .to raise_error(MessageWirePayload::Unavailable, /privacy_redacted/)
      MessageDeliveryJob.new.perform(digest.id)
      expect(Resend::Emails).not_to have_received(:send)
      expect(digest.reload).to have_attributes(status: "cancelled", provider_outcome_unknown: true)
    end

    it "marks redacted legacy prepared ambiguous digests cancelled so mixed old workers never resend changed bytes (Item 4)" do
      allow(ENV).to receive(:[]).with("HAFAPASS_ENCRYPTED_DELIVERY_WRITES").and_return("false")
      bob = create(:user, first_name: "Bob", last_name: "Santos")
      bob_order = create(:order, buyer_email: bob.email, buyer_name: "Bob Santos", event: order.event)

      legacy_payload = {
        "from" => "tickets@example.test",
        "to" => admin.email,
        "subject" => "Refund reconciliation",
        "html" => "<p>#{order.reference} Alice Cruz #{buyer.email}</p><p>#{bob_order.reference} Bob Santos #{bob.email}</p>"
      }
      legacy_wire = JSON.generate(legacy_payload)
      digest = create(:message_delivery,
        order: nil,
        event: order.event,
        template: "refund_reconciliation_digest",
        recipient: admin.email,
        provider: "resend",
        status: :failed,
        attempts: 1,
        provider_id: nil,
        provider_attempted_at: 10.minutes.ago,
        provider_outcome_unknown: true,
        outbound_payload: legacy_payload,
        outbound_wire_body: legacy_wire,
        wire_body_digest: Digest::SHA256.hexdigest(legacy_wire),
        payload_digest: MessageWirePayload.payload_digest_for(legacy_payload),
        transport_context_digest: EmailService.transport_context_digest,
        metadata: {
          "items" => [
            { "order_reference" => order.reference, "buyer_email" => buyer.email, "name" => "Alice Cruz",
              "reason" => "Alice reason" },
            { "order_reference" => bob_order.reference, "buyer_email" => bob.email, "name" => "Bob Santos",
              "reason" => "Bob reason" }
          ]
        }
      )

      original_buyer_email = buyer.email.dup
      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      digest.reload
      expect(digest).to have_attributes(
        status: "cancelled",
        content_replay_block_reason: "privacy_redacted",
        provider_outcome_unknown: true,
        send_lease_token: nil
      )
      expect(digest.content_format).to eq(:legacy)
      expect(digest.outbound_wire_body).not_to include("Alice", original_buyer_email)
      expect(digest.outbound_wire_body).to include("Bob Santos")
      expect(digest.wire_body_digest).to eq(Digest::SHA256.hexdigest(digest.outbound_wire_body))
      expect(digest.retryable?).to be(false)
      expect(MessageDelivery.retryable.where(id: digest.id)).not_to exist
      expect(RuntimeRecoveryJob.recoverable_deliveries(MessageDelivery.where(id: digest.id))).not_to exist
    end
  end

  describe "Confirmation cleanup overlap, legal holds, and idempotent recovery (Item 5)" do
    it "records durable partially_completed + truthful audit when confirmation has an active lease, then finishes idempotently after settlement" do
      confirmation_delivery = create(:message_delivery,
        privacy_request: privacy_request,
        order: nil,
        event: nil,
        template: "privacy_request_confirmation",
        recipient: buyer.email,
        provider: "resend",
        status: :queued,
        attempts: 1,
        provider_attempted_at: 1.minute.ago,
        provider_outcome_unknown: true,
        send_lease_token: "live-confirm-lease",
        send_lease_expires_at: 3.minutes.from_now,
        outbound_payload: { "from" => "tickets@example.test", "to" => buyer.email, "subject" => "Done", "html" => "<p>Done</p>" },
        outbound_wire_body: '{"from":"tickets@example.test","to":"' + buyer.email + '","subject":"Done","html":"<p>Done</p>"}',
        wire_body_digest: Digest::SHA256.hexdigest('{"from":"tickets@example.test","to":"' + buyer.email + '","subject":"Done","html":"<p>Done</p>"}'))
      receipt = MessageProviderEvent.create!(
        message_delivery: confirmation_delivery,
        provider: "resend",
        provider_event_id: "evt_confirm_overlap",
        provider_message_id: "re_confirm_overlap",
        event_type: "email.sent",
        occurred_at: 30.seconds.ago,
        received_at: 20.seconds.ago,
        payload: { "error" => { "message" => "transient" } }
      )
      allow(EmailService).to receive(:send_privacy_request_confirmation_async).and_return(confirmation_delivery)
      allow(MessageDeliveryJob).to receive(:perform_now) # simulates worker still holding active lease

      expect do
        PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      end.to have_enqueued_job(PrivacyRequestConfirmationCleanupJob).with(privacy_request.id)

      privacy_request.reload
      confirmation_delivery.reload
      receipt.reload

      # Active confirmation lease and its receipt are untouched while in flight.
      expect(confirmation_delivery.recipient).not_to eq("deleted@privacy.invalid")
      expect(confirmation_delivery.send_lease_token).to eq("live-confirm-lease")
      expect(confirmation_delivery.outbound_wire_body).to be_present
      expect(receipt.payload).to eq("error" => { "message" => "transient" })

      # Request durably records partial status + recovery metadata while scrubbing requester PII.
      expect(privacy_request.status).to eq("partially_completed")
      expect(privacy_request.requester_email).to eq("deleted+request-#{privacy_request.id}@privacy.invalid")
      expect(privacy_request.result["manual_steps"]).to include("Confirmation delivery redaction")
      expect(privacy_request.result["pending_confirmation_redaction_delivery_ids"]).to eq([confirmation_delivery.id])

      # Audit truthfully recorded partially_completed, NOT completed.
      executed_audit = AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).order(:id).last
      expect(executed_audit.metadata["status"]).to eq("partially_completed")
      expect(executed_audit.metadata["manual_steps"]).to include("Confirmation delivery redaction")

      # Once the lease settles, cleanup job finishes redaction and transitions request to completed.
      confirmation_delivery.update!(status: :sent, provider_id: "re_confirm_overlap", sent_at: Time.current,
        provider_outcome_unknown: false, send_lease_token: nil, send_lease_expires_at: nil)

      audit_failure_pending = true
      allow(AuditLogger).to receive(:record!).and_wrap_original do |original, **attributes|
        if audit_failure_pending && attributes.dig(:metadata, :phase) == "confirmation_cleanup"
          audit_failure_pending = false
          raise AuditLogger::WriteError, "temporary audit write failure"
        end

        original.call(**attributes)
      end
      expect do
        PrivacyRequestProcessor.finish_confirmation_cleanup!(privacy_request)
      end.to raise_error(AuditLogger::WriteError, "temporary audit write failure")
      expect(privacy_request.reload.status).to eq("partially_completed")
      expect(privacy_request.result["confirmation_cleanup_pending"]).to be(true)
      expect(AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).count).to eq(1)

      PrivacyRequestConfirmationCleanupJob.perform_now(privacy_request.id)

      confirmation_delivery.reload
      privacy_request.reload
      receipt.reload
      expect(confirmation_delivery).to have_attributes(
        recipient: "deleted@privacy.invalid",
        status: "sent",
        provider_id: "re_confirm_overlap",
        outbound_payload: {},
        outbound_wire_body: nil,
        wire_body_digest: nil,
        content_replay_block_reason: "privacy_redacted"
      )
      expect(receipt).to have_attributes(provider_event_id: "evt_confirm_overlap", payload: {}, processing_error: nil)
      expect(privacy_request.status).to eq("completed")
      expect(privacy_request.result).to eq({})
      expect(AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).count).to eq(2)
      expect(AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).order(:id).last.metadata["status"]).to eq("completed")

      # Re-running cleanup is completely idempotent (no-op, no extra audit).
      expect do
        PrivacyRequestConfirmationCleanupJob.perform_now(privacy_request.id)
      end.not_to change { AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).count }
    end

    it "preserves a legally held confirmation delivery and its receipts during confirmation cleanup" do
      confirmation_delivery = create(:message_delivery,
        privacy_request: privacy_request,
        order: nil,
        event: nil,
        template: "privacy_request_confirmation",
        recipient: "held-confirm@example.test",
        provider: "resend",
        status: :sent,
        provider_id: "re_held_confirm",
        outbound_payload: { "from" => "tickets@example.test", "to" => "held-confirm@example.test", "subject" => "Done", "html" => "<p>Done</p>" },
        outbound_wire_body: '{"from":"tickets@example.test","to":"held-confirm@example.test","subject":"Done","html":"<p>Done</p>"}',
        wire_body_digest: Digest::SHA256.hexdigest('{"from":"tickets@example.test","to":"held-confirm@example.test","subject":"Done","html":"<p>Done</p>"}'))
      receipt = MessageProviderEvent.create!(
        message_delivery: confirmation_delivery,
        provider: "resend",
        provider_event_id: "evt_held_confirm",
        provider_message_id: "re_held_confirm",
        event_type: "email.delivered",
        occurred_at: 10.seconds.ago,
        received_at: 5.seconds.ago,
        payload: { "provenance" => { "application" => "hafapass" } }
      )
      LegalHold.place!(scope_type: "buyer_email", scope_value: "held-confirm@example.test",
        reason: "Preserve confirmation evidence", actor: admin)
      allow(EmailService).to receive(:send_privacy_request_confirmation_async).and_return(confirmation_delivery)

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      expect(confirmation_delivery.reload.recipient).to eq("held-confirm@example.test")
      expect(confirmation_delivery.outbound_wire_body).to be_present
      expect(receipt.reload.payload).to eq("provenance" => { "application" => "hafapass" })
      expect(privacy_request.reload.status).to eq("partially_completed")
      expect(privacy_request.result["manual_steps"]).to include("Protected confirmation delivery")
    end
  end

  describe "active send lease fencing and unsettled expiration" do
    it "fences privacy deletion and retention anonymization while a send lease is active, then preserves unknown state once expired" do
      in_flight = create_encrypted_delivery(
        order: nil,
        template: "order_recovery",
        recipient: buyer.email,
        status: :queued,
        provider_id: nil,
        provider_outcome_unknown: true,
        send_lease_token: "live-worker-lease",
        send_lease_expires_at: 2.minutes.from_now
      )

      # Privacy deletion is blocked while the send lease is live
      expect { PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin) }
        .to raise_error(PrivacyRequestProcessor::Blocked, /currently in flight/)
      expect(in_flight.reload.encrypted_outbound_wire_body).to be_present
      expect(in_flight.content_replay_blocked?).to be(false)

      # DataRetention.anonymize! also fences live leases without mutating the row
      expect(DataRetention.anonymize!(in_flight)).to be(false)
      expect(in_flight.reload.encrypted_outbound_wire_body).to be_present

      # Once the lease expires unsettled, privacy redaction clears personal bytes
      # and retains provider_outcome_unknown=true and reconciliation metadata.
      travel 3.minutes do
        PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      end

      in_flight.reload
      expect(in_flight.recipient).to eq("deleted@privacy.invalid")
      expect(in_flight.outbound_payload).to eq({})
      expect(in_flight.encrypted_outbound_payload).to be_nil
      expect(in_flight.outbound_wire_body).to be_nil
      expect(in_flight.encrypted_outbound_wire_body).to be_nil
      expect(in_flight.wire_body_digest).to be_nil
      expect(in_flight.content_replay_block_reason).to eq("privacy_redacted")
      expect(in_flight.provider_outcome_unknown).to be(true)
      expect(in_flight.provider_attempted_at).to be_present
      expect(in_flight.send_lease_token).to be_nil
    end
  end

  describe "RetentionGuard effective decrypted references" do
    it "protects an encrypted delivery whose decrypted payload references a held or unresolved-money order" do
      held_order = create(:order, completed_at: 8.years.ago)
      LegalHold.place!(scope_type: "order", scope_value: held_order.id.to_s,
        reason: "Preserve evidence for held order", actor: admin)

      encrypted_ref_delivery = create_encrypted_delivery(
        order: nil,
        template: "refund_reconciliation_digest",
        recipient: admin.email,
        payload: {
          "from" => "tickets@example.test",
          "to" => admin.email,
          "subject" => "Digest",
          "html" => "<p>Digest</p>",
          "order_reference" => held_order.reference
        },
        status: :sent,
        provider_id: "re_held_ref"
      )

      # Legacy outbound_payload is empty; RetentionGuard MUST inspect decrypted encrypted_outbound_payload.
      expect(encrypted_ref_delivery.outbound_payload).to eq({})
      expect(RetentionGuard.protected?(encrypted_ref_delivery)).to be(true)
      expect(DataRetention.anonymize!(encrypted_ref_delivery)).to be(false)
      expect(encrypted_ref_delivery.reload.encrypted_outbound_payload).to be_present
    end

    it "fails closed in RetentionGuard when an encrypted delivery payload cannot be decrypted" do
      delivery = create_encrypted_delivery(order: nil, recipient: admin.email)
      connection = MessageDelivery.connection
      connection.exec_update("UPDATE message_deliveries SET encrypted_outbound_payload = $1 WHERE id = $2",
        "Corrupt synthetic ciphertext", [
          ActiveRecord::Relation::QueryAttribute.new("stored_payload", "corrupted-not-valid-ciphertext", ActiveRecord::Type::String.new),
          ActiveRecord::Relation::QueryAttribute.new("delivery_id", delivery.id, ActiveRecord::Type::Integer.new)
        ])
      expect { delivery.reload.effective_outbound_payload }.to raise_error(MessageWirePayload::Unavailable, /could not be decrypted/)
      expect(RetentionGuard.protected?(delivery)).to be(true)
    end
  end
end

RSpec.describe "Encrypted delivery redaction lock order (two-connection)", :non_transactional do
  self.use_transactional_tests = false

  before do
    clean_test_data
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return("true")
    SiteSetting.instance.update_columns(retention_purge_enabled: true)
  end

  after { clean_test_data }

  it "takes the retention advisory lock before the delivery row lock and serializes cleanly with a delivery lock" do
    order = create(:order, completed_at: 8.years.ago)
    payload = { "from" => "tickets@example.test", "to" => order.buyer_email, "subject" => "Hi", "html" => "<p>Hi</p>" }
    wire = JSON.generate(payload)
    delivery = create(:message_delivery, order: order, event: order.event, status: :sent, provider: "resend",
      provider_id: "re_lock_test", outbound_payload: {}, outbound_wire_body: nil,
      encrypted_outbound_payload: wire, encrypted_outbound_wire_body: wire,
      wire_body_digest: Digest::SHA256.hexdigest(wire))

    worker_pid = Queue.new
    outcome = Queue.new
    worker = nil

    # Hold the delivery row lock on connection 1 (simulating MessageDeliveryJob claiming a lease),
    # while connection 2 runs DataRetention.anonymize_message_delivery! (retention lock -> delivery lock).
    MessageDelivery.transaction do
      locked = MessageDelivery.find(delivery.id).lock!
      worker = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |connection|
          worker_pid << connection.select_value("SELECT pg_backend_pid()")
          outcome << DataRetention.anonymize_message_delivery!(MessageDelivery.find(delivery.id))
        rescue StandardError => error
          outcome << error
        end
      end

      pid = Timeout.timeout(10) { worker_pid.pop }
      Timeout.timeout(10) do
        loop do
          waiting = ActiveRecord::Base.connection.select_value(
            "SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(pid)}")
          break if waiting == "Lock"

          sleep 0.01
        end
      end

      expect(ActiveRecord::Base.connection.select_value(<<~SQL.squish)).to be(true)
        SELECT EXISTS (
          SELECT 1 FROM pg_locks
          WHERE pid = #{Integer(pid)} AND locktype = 'advisory'
            AND classid = 728314 AND objid = 0 AND objsubid = 2 AND granted
        )
      SQL

      # Connection 1 commits an active send lease before releasing the delivery lock.
      locked.update!(send_lease_token: "live-lease-committed", send_lease_expires_at: 2.minutes.from_now)
    end

    Timeout.timeout(10) { worker.join }
    # Connection 2 acquired the delivery lock after commit, reloaded the active lease, and fenced the write!
    expect(outcome.pop).to be(false)
    expect(delivery.reload.encrypted_outbound_wire_body).to eq(wire)
    expect(delivery.content_replay_blocked?).to be(false)
  ensure
    worker&.kill if worker&.alive?
    worker&.join
  end

  def clean_test_data
    unless Rails.env.test? && ActiveRecord::Base.connection_db_config.database.end_with?("_test")
      raise "Isolated test database required"
    end

    ActiveRecord::Base.connection.execute(<<~SQL)
      TRUNCATE TABLE audit_logs, audit_write_failures, organizations, users, organizer_profiles, events, site_settings, webhook_events, checkout_attempts
      RESTART IDENTITY CASCADE
    SQL
  end
end
