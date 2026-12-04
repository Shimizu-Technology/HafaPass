# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Phase 1 p1.03 privacy persistence rework", :webmock do
  include ActiveSupport::Testing::TimeHelpers

  let(:admin) { create(:user, :admin) }
  let(:http) { instance_double(Net::HTTP) }

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return("true")
    SiteSetting.instance.update_columns(retention_purge_enabled: true)
    allow(ClerkIdentity).to receive(:delete_user).and_return(true)
    allow(S3Service).to receive(:delete_upload!)
  end

  def provider_response(status, body)
    response = Net::HTTPResponse::CODE_TO_OBJ.fetch(status.to_s).new("1.1", status.to_s, "Fixture")
    response["content-type"] = "application/json"
    response.body = body
    response.instance_variable_set(:@read, true)
    response
  end

  describe "Finding 1: synchronous deletion audit atomicity and retry recovery" do
    let(:buyer) { create(:user, email: "sync-audit-buyer@example.test", first_name: "Ana", last_name: "Cruz") }
    let!(:order) { create(:order, user: buyer, buyer_email: buyer.email, buyer_name: "Ana Cruz", event: create(:event, :past)) }
    let(:privacy_request) do
      PrivacyRequest.create!(
        kind: "deletion",
        user: buyer,
        requester_email: buyer.email,
        status: "verified",
        verified_at: Time.current,
        verified_by: admin
      )
    end

    it "keeps recovery markers, manual steps, and affected confirmation IDs when synchronous audit fails, then recovers with exact audit count and metadata" do
      upload = ImageUploadReceipt.create!(
        user: buyer,
        organization: order.event.organization,
        event: order.event,
        final_key: "uploads/final-sync-audit.jpg",
        source_key: "uploads/source-sync-audit.jpg",
        public_url: "https://cdn.example.test/final-sync-audit.jpg"
      )
      allow(S3Service).to receive(:delete_upload!).and_raise(S3Service::UploadError, "simulated s3 timeout")
      allow(EmailService).to receive(:configured?).and_return(false)

      audit_attempts = 0
      allow(AuditLogger).to receive(:record!).and_wrap_original do |original, **attributes|
        if attributes[:action] == "privacy_request.executed"
          audit_attempts += 1
          raise AuditLogger::WriteError, "transient audit outage" if audit_attempts == 1
        end
        original.call(**attributes)
      end

      expect do
        PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      end.to raise_error(AuditLogger::WriteError, "transient audit outage")

      privacy_request.reload
      confirmation = MessageDelivery.find_by!(idempotency_key: "privacy-confirmation/#{privacy_request.id}")

      # Earlier committed irreversible side effects stayed committed.
      expect(order.reload.buyer_email).to end_with("@privacy.invalid")
      expect(buyer.reload.email).to be_nil
      expect(ClerkIdentity).to have_received(:delete_user).once
      expect(ImageUploadReceipt.exists?(upload.id)).to be(true)
      expect(confirmation).to have_attributes(
        recipient: "deleted@privacy.invalid",
        status: "sent",
        content_replay_block_reason: "privacy_redacted"
      )

      # Recovery markers, manual step, and affected confirmation ID survived the rolled-back audit.
      expect(privacy_request.status).to eq("partially_completed")
      expect(privacy_request.result["confirmation_cleanup_pending"]).to be(true)
      expect(privacy_request.result["manual_steps"]).to include("S3 upload deletion")
      expect(AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).count).to eq(0)

      # Recovery completes settlement + audit once without losing manual steps or confirmation IDs.
      PrivacyRequestConfirmationCleanupJob.perform_now(privacy_request.id)

      privacy_request.reload
      expect(privacy_request.status).to eq("partially_completed")
      expect(privacy_request.requester_email).to eq("deleted+request-#{privacy_request.id}@privacy.invalid")
      expect(privacy_request.result).to eq("manual_steps" => ["S3 upload deletion"])

      audits = AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).order(:id).to_a
      expect(audits.size).to eq(1)
      expect(audits.sole.metadata).to include(
        "kind" => "deletion",
        "status" => "partially_completed",
        "manual_steps" => ["S3 upload deletion"],
        "redacted_delivery_ids" => [confirmation.id],
        "protected_delivery_ids" => []
      )

      # Re-running cleanup is an idempotent no-op with zero duplicate audits.
      expect do
        PrivacyRequestConfirmationCleanupJob.perform_now(privacy_request.id)
      end.not_to change { AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).count }
    end

    it "completes cleanly after a synchronous audit failure when no manual steps remain and emits exactly one audit" do
      allow(EmailService).to receive(:configured?).and_return(false)

      failed_once = false
      allow(AuditLogger).to receive(:record!).and_wrap_original do |original, **attributes|
        if attributes[:action] == "privacy_request.executed" && !failed_once
          failed_once = true
          raise AuditLogger::WriteError, "transient audit failure"
        end
        original.call(**attributes)
      end

      expect do
        PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      end.to raise_error(AuditLogger::WriteError, "transient audit failure")

      confirmation = MessageDelivery.find_by!(idempotency_key: "privacy-confirmation/#{privacy_request.id}")
      expect(privacy_request.reload.result["confirmation_cleanup_pending"]).to be(true)
      expect(AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).count).to eq(0)

      PrivacyRequestConfirmationCleanupJob.perform_now(privacy_request.id)

      privacy_request.reload
      expect(privacy_request.status).to eq("completed")
      expect(privacy_request.result).to eq({})
      expect(privacy_request.requester_email).to eq("deleted+request-#{privacy_request.id}@privacy.invalid")

      audits = AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).order(:id).to_a
      expect(audits.size).to eq(1)
      expect(audits.sole.metadata).to include(
        "kind" => "deletion",
        "status" => "completed",
        "redacted_delivery_ids" => [confirmation.id],
        "protected_delivery_ids" => []
      )

      expect do
        PrivacyRequestConfirmationCleanupJob.perform_now(privacy_request.id)
      end.not_to change { AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).count }
    end

    it "preserves affected confirmation IDs across an audit write failure on the deferred cleanup path" do
      confirmation = create(:message_delivery,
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
        send_lease_token: "deferred-lease-1",
        send_lease_expires_at: 3.minutes.from_now,
        outbound_payload: { "from" => "tickets@example.test", "to" => buyer.email, "subject" => "Done", "html" => "<p>Done</p>" },
        outbound_wire_body: %({"from":"tickets@example.test","to":"#{buyer.email}","subject":"Done","html":"<p>Done</p>"}),
        wire_body_digest: Digest::SHA256.hexdigest(%({"from":"tickets@example.test","to":"#{buyer.email}","subject":"Done","html":"<p>Done</p>"})))
      allow(EmailService).to receive(:send_privacy_request_confirmation_async).and_return(confirmation)
      allow(MessageDeliveryJob).to receive(:perform_now)

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      expect(AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).count).to eq(1)

      confirmation.update!(status: :sent, provider_id: "re_deferred_audit_1", sent_at: Time.current,
        provider_outcome_unknown: false, send_lease_token: nil, send_lease_expires_at: nil)

      audit_fail_once = true
      allow(AuditLogger).to receive(:record!).and_wrap_original do |original, **attributes|
        if audit_fail_once && attributes.dig(:metadata, :phase) == "confirmation_cleanup"
          audit_fail_once = false
          raise AuditLogger::WriteError, "deferred audit write failure"
        end
        original.call(**attributes)
      end

      expect do
        PrivacyRequestProcessor.finish_confirmation_cleanup!(privacy_request)
      end.to raise_error(AuditLogger::WriteError, "deferred audit write failure")

      expect(confirmation.reload.recipient).to eq("deleted@privacy.invalid")
      expect(privacy_request.reload.status).to eq("partially_completed")
      expect(privacy_request.result["confirmation_cleanup_pending"]).to be(true)

      PrivacyRequestConfirmationCleanupJob.perform_now(privacy_request.id)

      audits = AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).order(:id).to_a
      expect(audits.size).to eq(2)
      expect(audits.last.metadata).to include(
        "status" => "completed",
        "phase" => "confirmation_cleanup",
        "redacted_delivery_ids" => [confirmation.id],
        "protected_delivery_ids" => []
      )
    end
  end

  describe "Finding 2: crash-safe confirmation handoff before cleanup becomes eligible" do
    around do |example|
      previous_profile = ENV["HAFAPASS_RUNTIME"]
      previous_adapter = ActiveJob::Base.queue_adapter
      ENV["HAFAPASS_RUNTIME"] = "embedded"
      ActiveJob::Base.queue_adapter = :solid_queue
      example.run
    ensure
      ENV["HAFAPASS_RUNTIME"] = previous_profile
      ActiveJob::Base.queue_adapter = previous_adapter
    end

    it "prevents overlapping recovery from scrubbing the requester before confirmation persistence and delivers to the real synthetic recipient" do
      synthetic_email = "synthetic-real-buyer@example.test"
      buyer = create(:user, email: synthetic_email, first_name: "Maria", last_name: "Santos")
      create(:order, user: buyer, buyer_email: synthetic_email, buyer_name: "Maria Santos", event: create(:event, :past))
      privacy_request = PrivacyRequest.create!(
        kind: "deletion",
        user: buyer,
        requester_email: synthetic_email,
        status: "verified",
        verified_at: Time.current,
        verified_by: admin
      )

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_synthetic_handoff_key")
      allow(HTTParty::ConnectionAdapter).to receive(:call).and_return(http)

      sent_recipients = []
      allow(http).to receive(:request) do |req|
        parsed = JSON.parse(req.body)
        sent_recipients << parsed["to"]
        provider_response(200, '{"id":"re_confirm_real_1"}')
      end

      # Overlap 1: recovery sweep + direct finish_confirmation_cleanup! run during external Clerk deletion
      # (after DB deletion transaction commits, before confirmation handoff).
      allow(ClerkIdentity).to receive(:delete_user) do
        RuntimeRecoveryJob.perform_now
        PrivacyRequestProcessor.finish_confirmation_cleanup!(PrivacyRequest.find(privacy_request.id), schedule_retry: false)
        expect(PrivacyRequest.find(privacy_request.id).requester_email).to eq(synthetic_email)
        true
      end

      # Overlap 2: recovery sweep + direct finish_confirmation_cleanup! run after confirmation handoff commits
      # and BEFORE MessageDeliveryJob.perform_now delivers the confirmation email.
      pre_send_delivery = nil
      pre_send_result = nil
      allow(MessageDeliveryJob).to receive(:perform_now).and_wrap_original do |original, delivery_id|
        pre_send_delivery = MessageDelivery.find(delivery_id)
        pre_send_result = PrivacyRequest.find(privacy_request.id).result.deep_dup

        RuntimeRecoveryJob.perform_now
        PrivacyRequestProcessor.finish_confirmation_cleanup!(PrivacyRequest.find(privacy_request.id), schedule_retry: false)

        # Confirmation delivery must NOT be cancelled/redacted before it has been sent.
        expect(pre_send_delivery.reload.recipient).to eq(synthetic_email)
        expect(pre_send_delivery.status).to eq("queued")
        original.call(delivery_id)
      end

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      expect(pre_send_delivery).to be_present
      expect(pre_send_delivery.idempotency_key).to eq("privacy-confirmation/#{privacy_request.id}")
      expect(pre_send_result.to_json).not_to include(synthetic_email)
      expect(sent_recipients).to eq([synthetic_email])

      confirmation = MessageDelivery.find_by!(idempotency_key: "privacy-confirmation/#{privacy_request.id}")
      expect(confirmation).to have_attributes(
        recipient: "deleted@privacy.invalid",
        status: "sent",
        provider_id: "re_confirm_real_1",
        content_replay_block_reason: "privacy_redacted"
      )
      expect(privacy_request.reload).to have_attributes(
        status: "completed",
        requester_email: "deleted+request-#{privacy_request.id}@privacy.invalid",
        result: {}
      )
    end

    it "handles the no-delivery failure branch durably without fabricating a delivery or dropping the manual step" do
      synthetic_email = "synthetic-nodelivery@example.test"
      guest_order = create(:order, user: nil, buyer_email: synthetic_email, buyer_name: "Guest Buyer", event: create(:event, :past))
      privacy_request = PrivacyRequest.create!(
        kind: "deletion",
        order: guest_order,
        requester_email: synthetic_email,
        status: "verified",
        verified_at: Time.current,
        verified_by: admin,
        guest_challenge_passed_at: Time.current
      )

      allow(EmailService).to receive(:send_privacy_request_confirmation_async)
        .and_raise(ActiveRecord::StatementInvalid, "simulated delivery creation failure")

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      expect(MessageDelivery.where(privacy_request_id: privacy_request.id)).to be_empty
      privacy_request.reload
      expect(privacy_request.status).to eq("partially_completed")
      expect(privacy_request.requester_email).to eq("deleted+request-#{privacy_request.id}@privacy.invalid")
      expect(privacy_request.result).to eq("manual_steps" => ["Confirmation email"])

      audits = AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).order(:id).to_a
      expect(audits.size).to eq(1)
      expect(audits.sole.metadata).to include(
        "kind" => "deletion",
        "status" => "partially_completed",
        "manual_steps" => ["Confirmation email"]
      )
    end

    it "supports retry after a crash right after handoff commit for a guest deletion request" do
      synthetic_email = "synthetic-guest-retry@example.test"
      guest_order = create(:order, user: nil, buyer_email: synthetic_email, buyer_name: "Guest Retry", event: create(:event, :past))
      privacy_request = PrivacyRequest.create!(
        kind: "deletion",
        order: guest_order,
        requester_email: synthetic_email,
        status: "verified",
        verified_at: Time.current,
        verified_by: admin,
        guest_challenge_passed_at: Time.current
      )

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_synthetic_guest_retry_key")
      allow(HTTParty::ConnectionAdapter).to receive(:call).and_return(http)
      sent_recipients = []
      allow(http).to receive(:request) do |req|
        sent_recipients << JSON.parse(req.body)["to"]
        provider_response(200, '{"id":"re_guest_retry_ok"}')
      end

      # Simulate a process crash right when MessageDeliveryJob.perform_now is about to run.
      allow(MessageDeliveryJob).to receive(:perform_now).and_raise(StandardError, "simulated worker crash before sync send")

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      confirmation = MessageDelivery.find_by!(idempotency_key: "privacy-confirmation/#{privacy_request.id}")
      expect(confirmation.status).to eq("queued")
      expect(confirmation.recipient).to eq(synthetic_email)
      expect(privacy_request.reload.status).to eq("partially_completed")
      expect(privacy_request.result["confirmation_cleanup_pending"]).to be(true)

      # Now the queued MessageDeliveryJob runs on retry and delivers to the real synthetic recipient.
      allow(MessageDeliveryJob).to receive(:perform_now).and_call_original
      MessageDeliveryJob.perform_now(confirmation.id)
      expect(sent_recipients).to eq([synthetic_email])
      expect(confirmation.reload).to have_attributes(status: "sent", provider_id: "re_guest_retry_ok")

      # Cleanup job redacts confirmation while keeping the "Confirmation email" manual step from the sync crash
      # or completing cleanup cleanly.
      PrivacyRequestConfirmationCleanupJob.perform_now(privacy_request.id)
      expect(confirmation.reload).to have_attributes(
        recipient: "deleted@privacy.invalid",
        content_replay_block_reason: "privacy_redacted"
      )
      expect(privacy_request.reload.result["confirmation_cleanup_pending"]).to be_nil
      expect(privacy_request.result["pending_confirmation_redaction_delivery_ids"]).to be_nil
    end

    it "recovers through RuntimeRecoveryJob when interrupted after DB commit and before handoff without repeating S3/Clerk or leaking identifiers" do
      synthetic_email = "synthetic-crash-before-handoff@example.test"
      synthetic_clerk_id = "user_clerk_secret_crash_123"
      buyer = create(:user, email: synthetic_email, clerk_id: synthetic_clerk_id, first_name: "Rosa", last_name: "Leon")
      order = create(:order, user: buyer, buyer_email: synthetic_email, buyer_name: "Rosa Leon", event: create(:event, :past))
      upload = ImageUploadReceipt.create!(
        user: buyer,
        organization: order.event.organization,
        event: order.event,
        final_key: "uploads/final-crash-secret-key.jpg",
        source_key: "uploads/source-crash-secret-key.jpg",
        public_url: "https://cdn.example.test/final-crash-secret-key.jpg"
      )
      privacy_request = PrivacyRequest.create!(
        kind: "deletion",
        user: buyer,
        requester_email: synthetic_email,
        status: "verified",
        verified_at: Time.current,
        verified_by: admin
      )

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_synthetic_crash_handoff_key")
      allow(HTTParty::ConnectionAdapter).to receive(:call).and_return(http)
      sent_payloads = []
      allow(http).to receive(:request) do |req|
        sent_payloads << {
          body: JSON.parse(req.body),
          idempotency_key: req["Idempotency-Key"]
        }
        provider_response(200, '{"id":"re_confirm_recovered_1"}')
      end

      s3_calls = 0
      allow(S3Service).to receive(:delete_upload!) do |_key|
        s3_calls += 1
        raise RuntimeError, "simulated worker interruption after db deletion commit"
      end
      clerk_calls = 0
      allow(ClerkIdentity).to receive(:delete_user) do |_id|
        clerk_calls += 1
        true
      end

      expect do
        PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      end.to raise_error(RuntimeError, "simulated worker interruption after db deletion commit")

      privacy_request.reload
      expect(privacy_request.executed_at).to be_present
      expect(privacy_request.status).to eq("partially_completed")
      expect(privacy_request.requester_email).to eq(synthetic_email)
      expect(MessageDelivery.where(privacy_request_id: privacy_request.id)).to be_empty
      expect(AuditLog.where(action: "privacy_request.executed", auditable: privacy_request)).to be_empty
      expect(privacy_request.result.to_json).not_to include(
        synthetic_email,
        synthetic_clerk_id,
        upload.final_key,
        upload.source_key,
        upload.public_url,
        "token"
      )

      # Re-entering execute! is rejected because DB deletion already committed.
      expect do
        PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      end.to raise_error(PrivacyRequestProcessor::Blocked, /already been completed/)

      # Resume ONLY through the normal recovery entry point (RuntimeRecoveryJob -> enqueued cleanup job).
      RuntimeRecoveryJob.perform_now
      cleanup_jobs = SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob")
        .where("arguments::jsonb -> 'arguments' = ?::jsonb", [privacy_request.id].to_json)
      expect(cleanup_jobs.count).to eq(1)

      cleanup_jobs.each do |sq_job|
        PrivacyRequestConfirmationCleanupJob.perform_now(*sq_job.arguments.fetch("arguments"))
        sq_job.update!(finished_at: Time.current)
      end

      # External side effects with unknown outcomes were NOT retried automatically.
      expect(s3_calls).to eq(1)
      expect(clerk_calls).to eq(0)

      # One valid confirmation was sent with the original idempotency key and partially_completed copy.
      expect(sent_payloads.size).to eq(1)
      expect(sent_payloads.sole[:body]["to"]).to eq(synthetic_email)
      expect(sent_payloads.sole[:body]["subject"]).to eq("Update on your HåfaPass privacy request")
      expect(sent_payloads.sole[:idempotency_key]).to eq("privacy-confirmation/#{privacy_request.id}")

      confirmation = MessageDelivery.find_by!(idempotency_key: "privacy-confirmation/#{privacy_request.id}")
      expect(confirmation).to have_attributes(
        recipient: "deleted@privacy.invalid",
        status: "sent",
        provider_id: "re_confirm_recovered_1",
        content_replay_block_reason: "privacy_redacted"
      )

      privacy_request.reload
      expect(privacy_request.status).to eq("partially_completed")
      expect(privacy_request.requester_email).to eq("deleted+request-#{privacy_request.id}@privacy.invalid")
      expect(privacy_request.verified_emails).to eq([])
      expect(privacy_request.result).to eq("manual_steps" => ["S3 upload deletion", "Clerk user deletion"])
      expect(privacy_request.result.to_json).not_to include(
        synthetic_email,
        synthetic_clerk_id,
        upload.final_key,
        upload.source_key,
        upload.public_url
      )

      audits = AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).order(:id).to_a
      expect(audits.size).to eq(1)
      expect(audits.sole.actor_user_id).to eq(admin.id)
      expect(audits.sole.metadata).to include(
        "kind" => "deletion",
        "status" => "partially_completed",
        "order_count" => 1,
        "manual_steps" => ["S3 upload deletion", "Clerk user deletion"],
        "redacted_delivery_ids" => [confirmation.id],
        "protected_delivery_ids" => []
      )

      # Repeated recovery is an idempotent no-op (no duplicate confirmation, no duplicate audit).
      expect do
        RuntimeRecoveryJob.perform_now
        PrivacyRequestConfirmationCleanupJob.perform_now(privacy_request.id)
      end.not_to change { AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).count }
      expect(sent_payloads.size).to eq(1)
    end

    it "protects an active post-commit flow during the handoff lease, recovers after hard-crash lease expiry, and fences a delayed synchronous continuation" do
      synthetic_email = "synthetic-delayed-sync@example.test"
      buyer = create(:user, email: synthetic_email, clerk_id: "user_clerk_delayed_456", first_name: "Diego", last_name: "Taitano")
      create(:order, user: buyer, buyer_email: synthetic_email, buyer_name: "Diego Taitano", event: create(:event, :past))
      privacy_request = PrivacyRequest.create!(
        kind: "deletion",
        user: buyer,
        requester_email: synthetic_email,
        status: "verified",
        verified_at: Time.current,
        verified_by: admin
      )

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_synthetic_delayed_sync_key")
      allow(HTTParty::ConnectionAdapter).to receive(:call).and_return(http)
      sent_payloads = []
      allow(http).to receive(:request) do |req|
        sent_payloads << {
          body: JSON.parse(req.body),
          idempotency_key: req["Idempotency-Key"]
        }
        provider_response(200, '{"id":"re_confirm_delayed_1"}')
      end

      # Simulate a synchronous worker that stalls inside ClerkIdentity.delete_user past the
      # handoff lease so normal recovery takes over, then the delayed synchronous worker wakes up
      # and returns true from ClerkIdentity.delete_user and continues through execute!.
      allow(ClerkIdentity).to receive(:delete_user) do
        # While the handoff lease is still fresh, an overlapping recovery sweep does NOT take over.
        RuntimeRecoveryJob.perform_now
        expect(
          SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob")
            .where("arguments::jsonb -> 'arguments' = ?::jsonb", [privacy_request.id].to_json)
        ).to be_empty
        expect(PrivacyRequest.find(privacy_request.id).requester_email).to eq(synthetic_email)

        # Now time passes beyond the handoff lease (simulating a stalled/crashed worker)
        # and normal recovery takes over and completes confirmation + audit.
        travel(PrivacyRequestProcessor::CONFIRMATION_HANDOFF_LEASE + 5.seconds) do
          RuntimeRecoveryJob.perform_now
          sq_job = SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob")
            .where("arguments::jsonb -> 'arguments' = ?::jsonb", [privacy_request.id].to_json).sole
          PrivacyRequestConfirmationCleanupJob.perform_now(*sq_job.arguments.fetch("arguments"))
          sq_job.update!(finished_at: Time.current)
        end

        # The old synchronous worker now wakes up late and returns true!
        true
      end

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      # Recovery outcome must NOT be overwritten by the delayed synchronous continuation.
      expect(sent_payloads.size).to eq(1)
      expect(sent_payloads.sole[:body]["to"]).to eq(synthetic_email)
      expect(sent_payloads.sole[:body]["subject"]).to eq("Update on your HåfaPass privacy request")
      expect(sent_payloads.sole[:idempotency_key]).to eq("privacy-confirmation/#{privacy_request.id}")

      confirmation = MessageDelivery.find_by!(idempotency_key: "privacy-confirmation/#{privacy_request.id}")
      expect(confirmation).to have_attributes(
        recipient: "deleted@privacy.invalid",
        status: "sent",
        provider_id: "re_confirm_delayed_1",
        content_replay_block_reason: "privacy_redacted"
      )

      privacy_request.reload
      expect(privacy_request.status).to eq("partially_completed")
      expect(privacy_request.requester_email).to eq("deleted+request-#{privacy_request.id}@privacy.invalid")
      expect(privacy_request.result).to eq("manual_steps" => ["Clerk user deletion"])

      audits = AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).order(:id).to_a
      expect(audits.size).to eq(1)
      expect(audits.sole.metadata).to include(
        "kind" => "deletion",
        "status" => "partially_completed",
        "manual_steps" => ["Clerk user deletion"],
        "redacted_delivery_ids" => [confirmation.id]
      )
    end

    it "recovers a guest deletion interrupted after DB commit and before handoff with completed confirmation copy and one audit" do
      synthetic_email = "synthetic-guest-prehandoff@example.test"
      guest_order = create(:order, user: nil, buyer_email: synthetic_email, buyer_name: "Guest Prehandoff", event: create(:event, :past))
      privacy_request = PrivacyRequest.create!(
        kind: "deletion",
        order: guest_order,
        requester_email: synthetic_email,
        status: "verified",
        verified_at: Time.current,
        verified_by: admin,
        guest_challenge_passed_at: Time.current
      )

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_synthetic_guest_prehandoff_key")
      allow(HTTParty::ConnectionAdapter).to receive(:call).and_return(http)
      sent_payloads = []
      allow(http).to receive(:request) do |req|
        sent_payloads << {
          body: JSON.parse(req.body),
          idempotency_key: req["Idempotency-Key"]
        }
        provider_response(200, '{"id":"re_guest_prehandoff_1"}')
      end

      processor = PrivacyRequestProcessor.new(privacy_request)
      allow(processor).to receive(:handoff_deletion_confirmation!)
        .and_raise(RuntimeError, "simulated interruption right before handoff")

      expect do
        processor.execute!(actor: admin)
      end.to raise_error(RuntimeError, "simulated interruption right before handoff")

      expect(MessageDelivery.where(privacy_request_id: privacy_request.id)).to be_empty
      expect(AuditLog.where(action: "privacy_request.executed", auditable: privacy_request)).to be_empty

      # Resume ONLY through RuntimeRecoveryJob -> enqueued cleanup job.
      RuntimeRecoveryJob.perform_now
      sq_job = SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob")
        .where("arguments::jsonb -> 'arguments' = ?::jsonb", [privacy_request.id].to_json).sole
      PrivacyRequestConfirmationCleanupJob.perform_now(*sq_job.arguments.fetch("arguments"))
      sq_job.update!(finished_at: Time.current)

      expect(sent_payloads.size).to eq(1)
      expect(sent_payloads.sole[:body]["to"]).to eq(synthetic_email)
      expect(sent_payloads.sole[:body]["subject"]).to eq("Your HåfaPass privacy request is complete")
      expect(sent_payloads.sole[:idempotency_key]).to eq("privacy-confirmation/#{privacy_request.id}")

      confirmation = MessageDelivery.find_by!(idempotency_key: "privacy-confirmation/#{privacy_request.id}")
      expect(confirmation).to have_attributes(
        recipient: "deleted@privacy.invalid",
        status: "sent",
        provider_id: "re_guest_prehandoff_1",
        content_replay_block_reason: "privacy_redacted"
      )
      expect(privacy_request.reload).to have_attributes(
        status: "completed",
        requester_email: "deleted+request-#{privacy_request.id}@privacy.invalid",
        result: {}
      )
      audits = AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).order(:id).to_a
      expect(audits.size).to eq(1)
      expect(audits.sole.metadata).to include(
        "kind" => "deletion",
        "status" => "completed",
        "order_count" => 1,
        "redacted_delivery_ids" => [confirmation.id]
      )
    end

    it "records exact manual steps and one audit when confirmation creation fails during post-commit crash recovery" do
      synthetic_email = "synthetic-recovery-mail-fail@example.test"
      buyer = create(:user, email: synthetic_email, clerk_id: "user_clerk_recovery_fail_789")
      create(:order, user: buyer, buyer_email: synthetic_email, event: create(:event, :past))
      privacy_request = PrivacyRequest.create!(
        kind: "deletion",
        user: buyer,
        requester_email: synthetic_email,
        status: "verified",
        verified_at: Time.current,
        verified_by: admin
      )

      allow(ClerkIdentity).to receive(:delete_user).and_raise(RuntimeError, "simulated crash during clerk cleanup")
      expect do
        PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      end.to raise_error(RuntimeError, "simulated crash during clerk cleanup")

      # During recovery, confirmation delivery creation also fails.
      allow(EmailService).to receive(:send_privacy_request_confirmation_async)
        .and_raise(ActiveRecord::StatementInvalid, "simulated delivery creation failure during recovery")

      RuntimeRecoveryJob.perform_now
      sq_job = SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob")
        .where("arguments::jsonb -> 'arguments' = ?::jsonb", [privacy_request.id].to_json).sole
      PrivacyRequestConfirmationCleanupJob.perform_now(*sq_job.arguments.fetch("arguments"))
      sq_job.update!(finished_at: Time.current)

      expect(MessageDelivery.where(privacy_request_id: privacy_request.id)).to be_empty
      privacy_request.reload
      expect(privacy_request.status).to eq("partially_completed")
      expect(privacy_request.requester_email).to eq("deleted+request-#{privacy_request.id}@privacy.invalid")
      expect(privacy_request.result).to eq("manual_steps" => ["Clerk user deletion", "Confirmation email"])

      audits = AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).order(:id).to_a
      expect(audits.size).to eq(1)
      expect(audits.sole.metadata).to include(
        "kind" => "deletion",
        "status" => "partially_completed",
        "manual_steps" => ["Clerk user deletion", "Confirmation email"]
      )
    end

    it "prevents a delayed synchronous continuation paused before finalization from overwriting recovery or duplicating the audit" do
      synthetic_email = "synthetic-delayed-finalize@example.test"
      guest_order = create(:order, user: nil, buyer_email: synthetic_email, buyer_name: "Delayed Finalize", event: create(:event, :past))
      privacy_request = PrivacyRequest.create!(
        kind: "deletion",
        order: guest_order,
        requester_email: synthetic_email,
        status: "verified",
        verified_at: Time.current,
        verified_by: admin,
        guest_challenge_passed_at: Time.current
      )

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_synthetic_delayed_finalize_key")
      allow(HTTParty::ConnectionAdapter).to receive(:call).and_return(http)
      sent_count = 0
      allow(http).to receive(:request) do |_req|
        sent_count += 1
        provider_response(200, '{"id":"re_delayed_finalize_1"}')
      end

      processor = PrivacyRequestProcessor.new(privacy_request)
      allow(processor).to receive(:finalize_synchronous_deletion!).and_wrap_original do |original, **kwargs|
        # Before the delayed synchronous worker reaches finalize_synchronous_deletion!,
        # normal recovery runs and completes settlement + audit.
        RuntimeRecoveryJob.perform_now
        sq_job = SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob")
          .where("arguments::jsonb -> 'arguments' = ?::jsonb", [privacy_request.id].to_json).sole
        PrivacyRequestConfirmationCleanupJob.perform_now(*sq_job.arguments.fetch("arguments"))
        sq_job.update!(finished_at: Time.current)

        # Now the delayed synchronous continuation runs with stale cleanup_failed: true.
        original.call(**kwargs.merge(cleanup_failed: true))
      end

      processor.execute!(actor: admin)

      expect(sent_count).to eq(1)
      expect(privacy_request.reload).to have_attributes(
        status: "completed",
        requester_email: "deleted+request-#{privacy_request.id}@privacy.invalid",
        result: {}
      )
      expect(AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).count).to eq(1)
    end
  end

  describe "Finding 3: MessageProviderEventProcessor error-branch locking and retention respect" do
    let(:delivery) { create(:message_delivery, provider: "resend", provider_id: "re_err_lock_1", status: :sent) }

    it "does not overwrite processing_error on already-processed, retention-anonymized, or privacy-redacted receipts in reconcile_for!" do
      processed_receipt = MessageProviderEvent.create!(
        message_delivery: delivery,
        provider: "resend",
        provider_event_id: "evt_already_processed",
        provider_message_id: delivery.provider_id,
        event_type: "email.delivered",
        occurred_at: 2.minutes.ago,
        received_at: 2.minutes.ago,
        processed_at: nil,
        payload: { "provenance" => { "application" => "hafapass" } }
      )
      allow_any_instance_of(MessageProviderEventProcessor).to receive(:process_receipt!) do |_, rec, _|
        MessageProviderEvent.where(id: rec.id).update_all(processed_at: Time.current)
        raise RuntimeError, "late race failure"
      end
      allow(Sentry).to receive(:capture_exception)

      MessageProviderEventProcessor.reconcile_for!(delivery)

      expect(processed_receipt.reload.processing_error).to be_nil
      expect(processed_receipt.processed_at).to be_present

      anonymized_receipt = MessageProviderEvent.create!(
        message_delivery: delivery,
        provider: "resend",
        provider_event_id: "evt_retention_anon",
        provider_message_id: delivery.provider_id,
        event_type: "email.sent",
        occurred_at: 1.minute.ago,
        received_at: 1.minute.ago,
        processed_at: nil,
        retention_anonymized_at: 1.minute.ago,
        payload: {}
      )
      allow_any_instance_of(MessageProviderEventProcessor).to receive(:process_receipt!).and_raise(RuntimeError, "anon failure")

      MessageProviderEventProcessor.reconcile_for!(delivery)
      expect(anonymized_receipt.reload.processing_error).to be_nil
    end
  end

  describe "Finding 4: preserve transient-vs-definitive bounce classification across diagnostic redaction" do
    let(:event_record) { create(:event, :past) }

    def bounce_event(email_id:, bounce_type:, at:, recipient: "bounce-buyer@example.test", subtype: nil, message: nil)
      bounce = {
        "type" => bounce_type,
        "message" => message || "#{bounce_type} bounce for #{recipient}"
      }
      bounce["subType"] = subtype if subtype
      {
        "type" => "email.bounced",
        "created_at" => at.iso8601,
        "data" => { "email_id" => email_id, "bounce" => bounce }
      }
    end

    def delivered_event(email_id:, at:)
      {
        "type" => "email.delivered",
        "created_at" => at.iso8601,
        "data" => { "email_id" => email_id }
      }
    end

    it "settles a transient bounce as delivered after diagnostic redaction while keeping a definitive bounce terminal (new rows)" do
      t1 = Time.utc(2026, 12, 4, 10, 0, 0)
      t2 = Time.utc(2026, 12, 4, 10, 5, 0)

      transient_delivery = create(:message_delivery, event: event_record, provider: "resend",
        provider_id: "re_transient_new", recipient: "transient-new@example.test", status: :sent)
      transient_receipt = MessageProviderEventProcessor.call(
        provider_event_id: "evt_transient_new_1",
        event: bounce_event(email_id: "re_transient_new", bounce_type: "Transient", at: t1,
          recipient: transient_delivery.recipient, message: "Mailbox temporarily full for transient-new@example.test")
      )
      expect(transient_delivery.reload.status).to eq("bounced")

      # Diagnostic redaction wipes payload and last_error without retaining diagnostic text.
      DataRetention.anonymize_message_delivery!(transient_delivery)
      MessageProviderEvent.where(id: transient_receipt.id).update_all(payload: {}, processing_error: nil)
      expect(transient_receipt.reload.payload).to eq({})
      expect(transient_delivery.reload.last_error).to be_nil
      expect(transient_delivery.metadata.to_json).not_to include("Mailbox temporarily full", "transient-new@example.test")

      # Normal delivered event after redaction must settle as delivered.
      MessageProviderEventProcessor.call(
        provider_event_id: "evt_transient_new_delivered",
        event: delivered_event(email_id: "re_transient_new", at: t2)
      )
      expect(transient_delivery.reload).to be_delivered
      expect(transient_delivery.delivered_at).to be_within(1.second).of(t2)

      # Definitive bounce stays terminal after redaction.
      hard_delivery = create(:message_delivery, event: event_record, provider: "resend",
        provider_id: "re_hard_new", recipient: "hard-new@example.test", status: :sent)
      hard_receipt = MessageProviderEventProcessor.call(
        provider_event_id: "evt_hard_new_1",
        event: bounce_event(email_id: "re_hard_new", bounce_type: "Permanent", subtype: "General", at: t1,
          recipient: hard_delivery.recipient, message: "Permanent delivery rejection")
      )
      expect(hard_delivery.reload.status).to eq("bounced")
      DataRetention.anonymize_message_delivery!(hard_delivery)
      MessageProviderEvent.where(id: hard_receipt.id).update_all(payload: {}, processing_error: nil)

      MessageProviderEventProcessor.call(
        provider_event_id: "evt_hard_new_delivered",
        event: delivered_event(email_id: "re_hard_new", at: t2)
      )
      expect(hard_delivery.reload).to be_bounced
      expect(hard_delivery.delivered_at).to be_nil
    end

    it "preserves transient vs definitive classification for already-redacted deliveries receiving late bounce then delivered" do
      t1 = Time.utc(2026, 12, 4, 11, 0, 0)
      t2 = Time.utc(2026, 12, 4, 11, 5, 0)

      redacted_transient = create(:message_delivery, event: event_record, provider: "resend",
        provider_id: "re_already_redacted_transient", recipient: "deleted@privacy.invalid", status: :sent,
        content_replay_blocked_at: 1.hour.ago, content_replay_block_reason: "privacy_redacted")
      receipt = MessageProviderEventProcessor.call(
        provider_event_id: "evt_late_redacted_transient",
        event: bounce_event(email_id: "re_already_redacted_transient", bounce_type: "Transient", at: t1,
          message: "Soft bounce for secret@example.test")
      )
      expect(receipt.reload.payload).to eq({})
      expect(redacted_transient.reload).to be_bounced
      expect(redacted_transient.last_error).to be_nil

      MessageProviderEventProcessor.call(
        provider_event_id: "evt_late_redacted_transient_delivered",
        event: delivered_event(email_id: "re_already_redacted_transient", at: t2)
      )
      expect(redacted_transient.reload).to be_delivered

      redacted_hard = create(:message_delivery, event: event_record, provider: "resend",
        provider_id: "re_already_redacted_hard", recipient: "deleted@privacy.invalid", status: :sent,
        content_replay_blocked_at: 1.hour.ago, content_replay_block_reason: "privacy_redacted")
      hard_receipt = MessageProviderEventProcessor.call(
        provider_event_id: "evt_late_redacted_hard",
        event: bounce_event(email_id: "re_already_redacted_hard", bounce_type: "Permanent", at: t1,
          message: "Hard bounce for secret@example.test")
      )
      expect(hard_receipt.reload.payload).to eq({})
      expect(redacted_hard.reload).to be_bounced

      MessageProviderEventProcessor.call(
        provider_event_id: "evt_late_redacted_hard_delivered",
        event: delivered_event(email_id: "re_already_redacted_hard", at: t2)
      )
      expect(redacted_hard.reload).to be_bounced
    end

    it "supports existing pre-change bounced rows without bounce_classification across redaction and preserves waitlist/subscriber behavior" do
      t1 = Time.utc(2026, 12, 4, 12, 0, 0)
      t2 = Time.utc(2026, 12, 4, 12, 5, 0)

      # Existing pre-change transient bounce row (metadata has NO bounce_classification yet).
      legacy_transient = create(:message_delivery, event: event_record, provider: "resend",
        provider_id: "re_legacy_transient", recipient: "legacy-transient@example.test",
        status: :bounced, bounced_at: t1, last_event_at: t1, metadata: {})
      legacy_receipt = MessageProviderEvent.create!(
        message_delivery: legacy_transient,
        provider: "resend",
        provider_event_id: "evt_legacy_transient",
        provider_message_id: "re_legacy_transient",
        event_type: "email.bounced",
        occurred_at: t1,
        received_at: t1,
        processed_at: t1,
        payload: { "bounce" => { "type" => "Transient", "message" => "Mailbox full" } }
      )
      subscriber = PlatformSubscriber.create!(email: legacy_transient.recipient, source: "footer", status: "confirmed")

      # Redact via DataRetention.anonymize_message_delivery! + receipt wipe.
      DataRetention.anonymize_message_delivery!(legacy_transient)
      DataRetention.anonymize!(legacy_receipt)

      expect(legacy_receipt.reload.payload).to eq({})
      expect(WaitlistDelivery.transient_bounce?(legacy_transient.reload)).to be(true)
      expect(WaitlistDelivery.definitive_failure?(legacy_transient)).to be(false)
      expect(subscriber.reload.status).to eq("confirmed")

      # Later delivered event succeeds on the redacted existing row.
      MessageProviderEventProcessor.call(
        provider_event_id: "evt_legacy_transient_delivered",
        event: delivered_event(email_id: "re_legacy_transient", at: t2)
      )
      expect(legacy_transient.reload).to be_delivered

      # Existing pre-change transient bounce whose receipt is anonymized directly via DataRetention.anonymize!(receipt) first.
      legacy_direct_receipt_delivery = create(:message_delivery, event: event_record, provider: "resend",
        provider_id: "re_legacy_receipt_first", recipient: "legacy-receipt-first@example.test",
        status: :bounced, bounced_at: t1, last_event_at: t1, metadata: {})
      direct_receipt = MessageProviderEvent.create!(
        message_delivery: legacy_direct_receipt_delivery,
        provider: "resend",
        provider_event_id: "evt_legacy_receipt_first",
        provider_message_id: "re_legacy_receipt_first",
        event_type: "email.bounced",
        occurred_at: t1,
        received_at: t1,
        processed_at: t1,
        payload: { "bounce" => { "type" => "Transient", "message" => "Temp deferral" } }
      )
      DataRetention.anonymize!(direct_receipt)
      expect(direct_receipt.reload.payload).to eq({})
      expect(WaitlistDelivery.transient_bounce?(legacy_direct_receipt_delivery.reload)).to be(true)

      # Non-redacted transient bounce does NOT suppress recipient; hard bounce DOES suppress recipient.
      followup = create(:message_delivery, event: event_record, recipient: "legacy-receipt-first@example.test",
        template: "order_confirmation")
      expect(followup.suppressed_recipient?).to be(false)

      legacy_hard = create(:message_delivery, event: event_record, provider: "resend",
        provider_id: "re_legacy_hard", recipient: "legacy-hard@example.test",
        status: :bounced, bounced_at: t1, last_event_at: t1, metadata: {})
      legacy_hard_receipt = MessageProviderEvent.create!(
        message_delivery: legacy_hard,
        provider: "resend",
        provider_event_id: "evt_legacy_hard",
        provider_message_id: "re_legacy_hard",
        event_type: "email.bounced",
        occurred_at: t1,
        received_at: t1,
        processed_at: t1,
        payload: { "bounce" => { "type" => "Permanent", "message" => "Permanent error" } }
      )
      DataRetention.anonymize_message_delivery!(legacy_hard)
      DataRetention.anonymize!(legacy_hard_receipt)
      MessageProviderEventProcessor.call(
        provider_event_id: "evt_legacy_hard_delivered",
        event: delivered_event(email_id: "re_legacy_hard", at: t2)
      )
      expect(legacy_hard.reload).to be_bounced
    end
  end
end

RSpec.describe "Phase 1 p1.03 concurrency proofs (two-connection)", :non_transactional do
  self.use_transactional_tests = false

  before do
    clean_test_data
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return("true")
    SiteSetting.instance.update_columns(retention_purge_enabled: true)
  end

  after { clean_test_data }

  def clean_test_data
    unless Rails.env.test? && ActiveRecord::Base.connection_db_config.database.end_with?("_test")
      raise "Isolated test database required"
    end

    ActiveRecord::Base.connection.execute(<<~SQL)
      TRUNCATE TABLE
        solid_queue_blocked_executions,
        solid_queue_claimed_executions,
        solid_queue_failed_executions,
        solid_queue_pauses,
        solid_queue_processes,
        solid_queue_ready_executions,
        solid_queue_recurring_executions,
        solid_queue_scheduled_executions,
        solid_queue_semaphores,
        solid_queue_jobs,
        message_provider_events,
        message_deliveries,
        privacy_requests,
        audit_logs,
        audit_write_failures,
        organizations,
        users,
        organizer_profiles,
        events,
        site_settings,
        webhook_events,
        checkout_attempts
      RESTART IDENTITY CASCADE
    SQL
  end

  describe "Finding 3 (two-connection): concurrent initial receipt insertion and error branch vs privacy redaction" do
    it "prevents initial receipt diagnostics from surviving concurrent delivery redaction when processing fails" do
      order = create(:order, completed_at: 8.years.ago)
      synthetic_recipient = "race-receipt@example.test"
      delivery = create(:message_delivery,
        order: order,
        event: order.event,
        recipient: synthetic_recipient,
        provider: "resend",
        provider_id: "re_race_insert_1",
        status: :sent,
        outbound_payload: { "to" => synthetic_recipient, "subject" => "Hi", "html" => "<p>Hi</p>" })

      cleanup_locked = Queue.new
      webhook_pid = Queue.new
      webhook_result = Queue.new
      webhook_thread = nil

      # Connection 1 holds delivery lock while redacting it; connection 2 runs MessageProviderEventProcessor.call
      # (which already saw delivery before redaction) and fails inside process_receipt!.
      allow(Sentry).to receive(:capture_exception)
      allow_any_instance_of(MessageProviderEventProcessor).to receive(:process_receipt!)
        .and_raise(RuntimeError, "simulated failure for #{synthetic_recipient}")

      LegalHold.with_retention_lock do
        MessageDelivery.transaction do
          locked = MessageDelivery.lock.find(delivery.id)
          webhook_thread = Thread.new do
            ActiveRecord::Base.connection_pool.with_connection do |conn|
              conn.execute("SET lock_timeout = '5000ms'")
              webhook_pid << conn.select_value("SELECT pg_backend_pid()")
              Timeout.timeout(5) { cleanup_locked.pop }
              MessageProviderEventProcessor.call(
                provider_event_id: "evt_race_insert_1",
                event: {
                  "type" => "email.bounced",
                  "created_at" => Time.current.iso8601,
                  "data" => {
                    "email_id" => "re_race_insert_1",
                    "bounce" => { "type" => "Permanent", "message" => "550 unknown #{synthetic_recipient}" }
                  }
                }
              )
              webhook_result << :unexpected_ok
            rescue StandardError => error
              webhook_result << error
            ensure
              conn.execute("SET lock_timeout = DEFAULT")
            end
          end

          pid = Timeout.timeout(5) { webhook_pid.pop }
          cleanup_locked << true

          # Wait until connection 2 is actually blocked on the delivery row lock before committing redaction.
          Timeout.timeout(5) do
            loop do
              waiting = ActiveRecord::Base.connection.select_value(
                "SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(pid)}"
              )
              break if waiting == "Lock"

              sleep 0.01
            end
          end

          DataRetention.anonymize_message_delivery!(locked)
        end
      end

      Timeout.timeout(10) { webhook_thread.join }
      err = webhook_result.pop
      expect(err).to be_a(RuntimeError)
      expect(err.message).to include("simulated failure")

      receipt = MessageProviderEvent.find_by!(provider: "resend", provider_event_id: "evt_race_insert_1")
      expect(receipt.payload).to eq({})
      expect(receipt.processing_error).to be_nil
      expect(receipt.provider_message_id).to eq("re_race_insert_1")
    ensure
      webhook_thread&.kill if webhook_thread&.alive?
      webhook_thread&.join
    end

    it "serializes reconcile_for! error diagnostics under delivery -> receipt locks against concurrent privacy cleanup" do
      admin = create(:user, :admin)
      buyer = create(:user, email: "race-error-branch@example.test")
      privacy_request = PrivacyRequest.create!(
        kind: "deletion",
        user: buyer,
        requester_email: "deleted+request-err-race@privacy.invalid",
        status: "partially_completed",
        verified_at: 5.minutes.ago,
        verified_by: admin,
        executed_at: 4.minutes.ago,
        executed_by: admin,
        result: {
          "manual_steps" => [PrivacyRequestProcessor::CONFIRMATION_CLEANUP_MANUAL_STEP],
          "confirmation_cleanup_pending" => true
        }
      )
      confirmation = create(:message_delivery,
        privacy_request: privacy_request,
        order: nil,
        event: nil,
        template: "privacy_request_confirmation",
        recipient: buyer.email,
        provider: "resend",
        status: :sent,
        provider_id: "re_err_race_1",
        outbound_payload: { "from" => "tickets@example.test", "to" => buyer.email, "subject" => "Done", "html" => "<p>Done</p>" },
        outbound_wire_body: %({"from":"tickets@example.test","to":"#{buyer.email}","subject":"Done","html":"<p>Done</p>"}),
        wire_body_digest: Digest::SHA256.hexdigest(%({"from":"tickets@example.test","to":"#{buyer.email}","subject":"Done","html":"<p>Done</p>"})))
      receipt = MessageProviderEvent.create!(
        message_delivery: confirmation,
        provider: "resend",
        provider_event_id: "evt_err_race_1",
        provider_message_id: "re_err_race_1",
        event_type: "email.delivered",
        occurred_at: 1.minute.ago,
        received_at: 1.minute.ago,
        processed_at: nil,
        payload: { "error" => { "message" => "diagnostic for #{buyer.email}" } }
      )

      allow(Sentry).to receive(:capture_exception)
      cleanup_holding = Queue.new
      err_pid = Queue.new
      err_outcome = Queue.new
      err_thread = nil

      LegalHold.with_retention_lock do
        confirmation.with_lock do
          err_thread = Thread.new do
            ActiveRecord::Base.connection_pool.with_connection do |conn|
              conn.execute("SET lock_timeout = '5000ms'")
              err_pid << conn.select_value("SELECT pg_backend_pid()")
              Timeout.timeout(5) { cleanup_holding.pop }
              MessageProviderEventProcessor.record_processing_error!(
                receipt: MessageProviderEvent.find(receipt.id),
                delivery: MessageDelivery.find(confirmation.id),
                error: RuntimeError.new("diagnostic leak #{buyer.email}")
              )
              err_outcome << :ok
            rescue StandardError => error
              err_outcome << error
            ensure
              conn.execute("SET lock_timeout = DEFAULT")
            end
          end

          pid = Timeout.timeout(5) { err_pid.pop }
          cleanup_holding << true
          Timeout.timeout(5) do
            loop do
              waiting = ActiveRecord::Base.connection.select_value(
                "SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(pid)}"
              )
              break if waiting == "Lock"

              sleep 0.01
            end
          end

          DataRetention.anonymize_message_delivery!(confirmation, recipient: "deleted@privacy.invalid", stamp_retention: false)
          MessageProviderEvent.where(id: receipt.id).update_all(payload: {}, processing_error: nil, updated_at: Time.current)
        end
      end

      Timeout.timeout(10) { err_thread.join }
      expect(err_outcome.pop).to eq(:ok)
      expect(receipt.reload).to have_attributes(payload: {}, processing_error: nil)
    ensure
      err_thread&.kill if err_thread&.alive?
      err_thread&.join
    end
  end

  describe "Finding 5 (two-connection): serialized per-request decisions in RuntimeRecoveryJob" do
    around do |example|
      previous_profile = ENV["HAFAPASS_RUNTIME"]
      previous_adapter = ActiveJob::Base.queue_adapter
      ENV["HAFAPASS_RUNTIME"] = "embedded"
      ActiveJob::Base.queue_adapter = :solid_queue
      example.run
    ensure
      ENV["HAFAPASS_RUNTIME"] = previous_profile
      ActiveJob::Base.queue_adapter = previous_adapter
    end

    def create_pending_privacy_request(admin:, label:)
      PrivacyRequest.create!(
        kind: "deletion",
        user: create(:user),
        requester_email: "deleted+request-#{label}@privacy.invalid",
        status: "partially_completed",
        verified_at: 10.minutes.ago,
        verified_by: admin,
        executed_at: 9.minutes.ago,
        executed_by: admin,
        result: {
          "manual_steps" => [PrivacyRequestProcessor::CONFIRMATION_CLEANUP_MANUAL_STEP],
          "confirmation_cleanup_pending" => true
        }
      )
    end

    it "requeues an old-worker failure once without aborting other requests, enqueues newly eligible requests once, and leaves unrelated failures untouched" do
      admin = create(:user, :admin)

      # Request A: old worker ActiveJob::UnknownJobClassError for PrivacyRequestConfirmationCleanupJob
      req_old_worker = create_pending_privacy_request(admin: admin, label: "old-worker")
      old_aj = PrivacyRequestConfirmationCleanupJob.perform_later(req_old_worker.id)
      old_sq_job = SolidQueue::Job.find_by!(active_job_id: old_aj.job_id)
      old_sq_job.ready_execution.destroy!
      old_sq_job.failed_with(ActiveJob::UnknownJobClassError.new("uninitialized constant PrivacyRequestConfirmationCleanupJob"))

      # Request B: newly eligible pending cleanup (no SolidQueue job yet)
      req_new_1 = create_pending_privacy_request(admin: admin, label: "new-1")

      # Request C: unrelated RuntimeError failure (must remain untouched)
      req_unrelated = create_pending_privacy_request(admin: admin, label: "unrelated")
      unrelated_aj = PrivacyRequestConfirmationCleanupJob.perform_later(req_unrelated.id)
      unrelated_sq_job = SolidQueue::Job.find_by!(active_job_id: unrelated_aj.job_id)
      unrelated_sq_job.ready_execution.destroy!
      unrelated_sq_job.failed_with(RuntimeError.new("unrelated bug"))

      # Request D: second newly eligible request AFTER Request A (proves losing sweep on A does not abort D)
      req_new_2 = create_pending_privacy_request(admin: admin, label: "new-2")

      # Deterministic two-connection contention: sweep 0 pauses right after acquiring
      # the per-request advisory lock on req_old_worker and req_new_1 until sweep 1 is
      # visibly blocked in pg_stat_activity waiting on that exact lock.
      sweep_pids = {}
      pid_mutex = Mutex.new
      pids_ready = ConditionVariable.new
      contended_ids = Set.new([req_old_worker.id, req_new_1.id])
      observed_lock_waits = Set.new
      first_holder = {}
      holder_mutex = Mutex.new

      allow_any_instance_of(RuntimeRecoveryJob).to receive(:acquire_privacy_cleanup_recovery_lock!).and_wrap_original do |original, req_id|
        result = original.call(req_id)
        if contended_ids.include?(req_id)
          should_wait_for_peer = holder_mutex.synchronize do
            if first_holder.key?(req_id)
              false
            else
              first_holder[req_id] = Thread.current
              true
            end
          end
          if should_wait_for_peer
            peer_pid = pid_mutex.synchronize do
              other = sweep_pids.find { |thr, _pid| thr != Thread.current }
              other&.last
            end
            if peer_pid
              Timeout.timeout(5) do
                loop do
                  waiting_for_request = ActiveRecord::Base.connection.select_value(<<~SQL.squish)
                    SELECT EXISTS (
                      SELECT 1 FROM pg_locks
                      WHERE pid = #{Integer(peer_pid)} AND locktype = 'advisory' AND NOT granted
                        AND classid = #{RuntimeRecoveryJob::PRIVACY_CLEANUP_RECOVERY_LOCK_NAMESPACE}
                        AND objid = #{Integer(req_id)} AND objsubid = 2
                    )
                  SQL
                  if waiting_for_request
                    holder_mutex.synchronize { observed_lock_waits << req_id }
                    break
                  end
                  sleep 0.01
                end
              end
            end
          end
        end
        result
      end

      results = Queue.new
      threads = 2.times.map do |idx|
        Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do |conn|
            conn.execute("SET lock_timeout = '5000ms'")
            pid = conn.select_value("SELECT pg_backend_pid()")
            pid_mutex.synchronize do
              sweep_pids[Thread.current] = pid
              if sweep_pids.size == 2
                pids_ready.broadcast
              else
                pids_ready.wait(pid_mutex, 5)
              end
            end
            RuntimeRecoveryJob.new.send(:recover_privacy_confirmation_cleanups)
            results << [idx, :ok]
          rescue StandardError => error
            results << [idx, error]
          ensure
            conn.execute("SET lock_timeout = DEFAULT")
          end
        end
      end

      Timeout.timeout(15) { threads.each(&:join) }
      outcomes = 2.times.map { results.pop }
      expect(outcomes.map(&:last)).to eq([:ok, :ok])
      expect(observed_lock_waits).to include(req_old_worker.id, req_new_1.id)

      # Request A: requeued exactly once, ready, no failed execution left.
      expect(old_sq_job.reload.failed_execution).to be_nil
      expect(old_sq_job.ready_execution).to be_present
      expect(
        SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob")
          .where("arguments::jsonb -> 'arguments' = ?::jsonb", [req_old_worker.id].to_json).count
      ).to eq(1)

      # Request B & D: each enqueued exactly once (never duplicated, never aborted).
      [req_new_1, req_new_2].each do |req|
        jobs = SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob")
          .where("arguments::jsonb -> 'arguments' = ?::jsonb", [req.id].to_json)
        expect(jobs.count).to eq(1)
        expect(jobs.sole.ready_execution).to be_present
      end

      # Request C: unrelated failure untouched.
      expect(unrelated_sq_job.reload.failed_execution).to be_present
      expect(
        SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob")
          .where("arguments::jsonb -> 'arguments' = ?::jsonb", [req_unrelated.id].to_json).count
      ).to eq(1)
    ensure
      threads&.each do |t|
        t.kill if t.alive?
        t.join
      end
    end
  end
end
