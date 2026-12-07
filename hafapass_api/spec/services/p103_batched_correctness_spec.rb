# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Phase 1 p1.03 batched correctness regressions", :webmock do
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

  def create_verified_guest_deletion(order:, email:)
    PrivacyRequest.create!(
      kind: "deletion",
      order: order,
      requester_email: email,
      status: "verified",
      verified_at: Time.current,
      verified_by: admin,
      guest_challenge_passed_at: Time.current
    )
  end

  describe "Finding 1: atomic/recoverable related-request scrub on failure and resume", type: :request do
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

    it "does not strand ordinary related emails/challenges when finalization fails before commit and resumes cleanly while preserving active sibling and held rows" do
      shared_email = "finding1-shared@example.test"
      order_primary = create(:order, user: nil, buyer_email: shared_email, buyer_name: "Primary Guest", event: create(:event, :past))
      order_sibling = create(:order, user: nil, buyer_email: shared_email, buyer_name: "Sibling Guest", event: create(:event, :past))
      order_held = create(:order, user: nil, buyer_email: shared_email, buyer_name: "Held Guest", event: create(:event, :past))

      primary_req = create_verified_guest_deletion(order: order_primary, email: shared_email)
      ordinary_access = PrivacyRequest.create!(
        kind: "access",
        order: order_primary,
        requester_email: shared_email,
        status: "completed",
        verified_at: 2.hours.ago,
        verified_by: admin,
        executed_at: 1.hour.ago,
        executed_by: admin,
        guest_challenge_passed_at: 2.hours.ago,
        result: { "export_available_until" => 6.days.from_now.iso8601 }
      )
      unverified_guest = PrivacyRequest.create!(
        kind: "access",
        order: order_primary,
        requester_email: shared_email,
        status: "submitted",
        guest_challenge_digest: Digest::SHA256.hexdigest("123456"),
        guest_challenge_expires_at: 15.minutes.from_now
      )
      active_sibling = PrivacyRequest.create!(
        kind: "deletion",
        order: order_sibling,
        requester_email: shared_email,
        status: "partially_completed",
        verified_at: 10.minutes.ago,
        verified_by: admin,
        executed_at: 5.minutes.ago,
        executed_by: admin,
        guest_challenge_passed_at: 10.minutes.ago,
        result: {
          "confirmation_handoff_pending" => true,
          "confirmation_handoff_lease_expires_at" => 2.minutes.from_now.iso8601,
          "execution_audit_pending" => true
        }
      )
      held_related = PrivacyRequest.create!(
        kind: "access",
        order: order_held,
        requester_email: shared_email,
        status: "completed",
        verified_at: 3.hours.ago,
        verified_by: admin,
        executed_at: 2.hours.ago,
        executed_by: admin,
        guest_challenge_passed_at: 3.hours.ago
      )
      LegalHold.place!(scope_type: "order", scope_value: order_held.id.to_s, reason: "Preserve held related request", actor: admin)

      allow(EmailService).to receive(:configured?).and_return(false)

      ordinary_fields = ordinary_access.reload.attributes
      unverified_fields = unverified_guest.reload.attributes
      ordinary_scrub_seen = false
      fail_once = true
      allow_any_instance_of(PrivacyRequest).to receive(:update_columns).and_wrap_original do |original, *args|
        if fail_once && original.receiver.id == unverified_guest.id
          ordinary_scrub_seen = PrivacyRequest.find(ordinary_access.id).requester_email ==
            "deleted+request-#{ordinary_access.id}@privacy.invalid"
          fail_once = false
          raise ActiveRecord::StatementInvalid, "simulated crash mid related-request scrub"
        end
        original.call(*args)
      end

      expect do
        PrivacyRequestProcessor.new(primary_req).execute!(actor: admin)
      end.to raise_error(ActiveRecord::StatementInvalid, /simulated crash mid related-request scrub/)

      expect(ordinary_scrub_seen).to be(true)
      expect(ordinary_access.reload.attributes).to eq(ordinary_fields)
      expect(unverified_guest.reload.attributes).to eq(unverified_fields)

      # Primary request must NOT have prematurely claimed completed or consumed pending markers,
      # and Admin API must read partially_completed with 0 audits and no PII in recovery result.
      primary_req.reload
      expect(primary_req.status).to eq("partially_completed")
      expect(primary_req.result["confirmation_cleanup_pending"]).to be(true)
      expect(primary_req.result.to_json).not_to include(shared_email)
      expect(AuditLog.where(action: "privacy_request.executed", auditable: primary_req).count).to eq(0)

      get "/api/v1/admin/privacy_requests/#{primary_req.id}", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("request", "status")).to eq("partially_completed")

      # Resume via recovery cleanup: primary + ordinary related requests scrub atomically,
      # while active_sibling and held_related remain intact.
      PrivacyRequestConfirmationCleanupJob.perform_now(primary_req.id)

      expect(primary_req.reload).to have_attributes(
        status: "completed",
        requester_email: "deleted+request-#{primary_req.id}@privacy.invalid",
        result: {},
        verified_emails: []
      )
      expect(ordinary_access.reload).to have_attributes(
        requester_email: "deleted+request-#{ordinary_access.id}@privacy.invalid",
        result: {},
        verified_emails: []
      )
      expect(unverified_guest.reload).to have_attributes(
        requester_email: "deleted+request-#{unverified_guest.id}@privacy.invalid",
        guest_challenge_digest: nil,
        guest_challenge_expires_at: nil,
        result: {},
        verified_emails: []
      )
      expect(active_sibling.reload.requester_email).to eq(shared_email)
      expect(active_sibling.result["confirmation_handoff_pending"]).to be(true)
      expect(held_related.reload.requester_email).to eq(shared_email)
      expect(AuditLog.where(action: "privacy_request.executed", auditable: primary_req).count).to eq(1)

      get "/api/v1/admin/privacy_requests/#{primary_req.id}", headers: auth_headers(admin)
      expect(response.parsed_body.dig("request", "status")).to eq("completed")
    end

    it "rolls back primary scrub on simulated process exit mid related-request scrub and completes via RuntimeRecoveryJob" do
      shared_email = "finding1-exit@example.test"
      order_primary = create(:order, user: nil, buyer_email: shared_email, buyer_name: "Exit Guest", event: create(:event, :past))
      primary_req = create_verified_guest_deletion(order: order_primary, email: shared_email)
      unverified_guest = PrivacyRequest.create!(
        kind: "access",
        order: order_primary,
        requester_email: shared_email,
        status: "submitted",
        guest_challenge_digest: Digest::SHA256.hexdigest("654321"),
        guest_challenge_expires_at: 15.minutes.from_now
      )
      allow(EmailService).to receive(:configured?).and_return(false)

      exit_once = true
      allow_any_instance_of(PrivacyRequest).to receive(:update_columns).and_wrap_original do |original, *args|
        if exit_once && original.receiver.id == unverified_guest.id
          exit_once = false
          raise SystemExit, "simulated hard process exit"
        end
        original.call(*args)
      end

      expect { PrivacyRequestProcessor.new(primary_req).execute!(actor: admin) }.to raise_error(SystemExit)

      expect(primary_req.reload.status).to eq("partially_completed")
      expect(primary_req.requester_email).to eq(shared_email)
      expect(primary_req.result["confirmation_cleanup_pending"]).to be(true)
      expect(AuditLog.where(action: "privacy_request.executed", auditable: primary_req).count).to eq(0)

      RuntimeRecoveryJob.perform_now
      sq_job = SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob")
        .where("arguments::jsonb -> 'arguments' = ?::jsonb", [primary_req.id].to_json).sole
      PrivacyRequestConfirmationCleanupJob.perform_now(*sq_job.arguments.fetch("arguments"))
      sq_job.update!(finished_at: Time.current)

      expect(primary_req.reload).to have_attributes(
        status: "completed",
        requester_email: "deleted+request-#{primary_req.id}@privacy.invalid",
        result: {}
      )
      expect(unverified_guest.reload).to have_attributes(
        requester_email: "deleted+request-#{unverified_guest.id}@privacy.invalid",
        guest_challenge_digest: nil,
        guest_challenge_expires_at: nil
      )
      expect(AuditLog.where(action: "privacy_request.executed", auditable: primary_req).count).to eq(1)
    end
  end

  describe "Finding 2: redaction rollback safety and checkpoint evidence preservation" do
    let(:buyer) { create(:user, email: "finding2-buyer@example.test", first_name: "Tala", last_name: "Cruz") }
    let!(:order) { create(:order, user: buyer, buyer_email: buyer.email, buyer_name: "Tala Cruz", event: create(:event, :past)) }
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

    def build_confirmation(status:, lease_active: false, provider_id: "re_f2_confirm_1")
      payload = { "from" => "tickets@example.test", "to" => buyer.email, "subject" => "Done", "html" => "<p>Done</p>" }
      wire = JSON.generate(payload)
      create(:message_delivery,
        privacy_request: privacy_request,
        order: nil,
        event: nil,
        template: "privacy_request_confirmation",
        recipient: buyer.email,
        provider: "resend",
        provider_id: status == :sent ? provider_id : nil,
        status: status,
        attempts: 1,
        sent_at: status == :sent ? Time.current : nil,
        provider_attempted_at: 1.minute.ago,
        provider_outcome_unknown: lease_active,
        send_lease_token: lease_active ? "f2-lease-token" : nil,
        send_lease_expires_at: lease_active ? 3.minutes.from_now : nil,
        outbound_payload: payload,
        outbound_wire_body: wire,
        wire_body_digest: Digest::SHA256.hexdigest(wire))
    end

    it "never claims a redaction when receipt anonymization rolls back the delivery transaction, then redacts and audits once on retry" do
      original_email = buyer.email
      confirmation = build_confirmation(status: :sent, lease_active: false)
      receipt = MessageProviderEvent.create!(
        message_delivery: confirmation,
        provider: "resend",
        provider_event_id: "evt_f2_rollback",
        provider_message_id: confirmation.provider_id,
        event_type: "email.sent",
        occurred_at: 1.minute.ago,
        received_at: 1.minute.ago,
        processed_at: 1.minute.ago,
        payload: { "error" => { "message" => "diagnostic for #{original_email}" } }
      )
      allow(EmailService).to receive(:send_privacy_request_confirmation_async).and_return(confirmation)
      allow(MessageDeliveryJob).to receive(:perform_now)

      fail_receipt = true
      allow(DataRetention).to receive(:anonymize_message_provider_event_locked!).and_wrap_original do |original, event, **kwargs|
        if fail_receipt && event.id == receipt.id
          fail_receipt = false
          raise ActiveRecord::StatementInvalid, "simulated receipt write rollback"
        end
        original.call(event, **kwargs)
      end

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      # Delivery redaction rolled back with the receipt error!
      expect(confirmation.reload.recipient).to eq(original_email)
      expect(receipt.reload.payload).not_to eq({})

      privacy_request.reload
      expect(privacy_request.status).to eq("partially_completed")
      expect(privacy_request.result["pending_confirmation_redaction_delivery_ids"]).to eq([confirmation.id])
      expect(Array(privacy_request.result["redacted_confirmation_delivery_ids"])).to eq([])

      sync_audit = AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).sole
      expect(Array(sync_audit.metadata["redacted_delivery_ids"])).to eq([])
      expect(sync_audit.metadata["pending_confirmation_redaction_delivery_ids"]).to eq([confirmation.id])

      # Retry succeeds: confirmation and receipt are redacted and deferred cleanup audit claims [confirmation.id] once.
      PrivacyRequestConfirmationCleanupJob.perform_now(privacy_request.id)

      expect(confirmation.reload.recipient).to eq("deleted@privacy.invalid")
      expect(receipt.reload.payload).to eq({})
      expect(privacy_request.reload).to have_attributes(status: "completed", result: {})

      audits = AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).order(:id).to_a
      expect(audits.size).to eq(2)
      expect(audits.last.metadata).to include(
        "phase" => "confirmation_cleanup",
        "status" => "completed",
        "redacted_delivery_ids" => [confirmation.id]
      )
    end

    it "separates committed and rolled-back deliveries accurately across synchronous and deferred phases (one consistent audit per phase)" do
      original_email = buyer.email
      committed_confirm = build_confirmation(status: :sent, lease_active: false, provider_id: "re_f2_pair_1")
      rollback_confirm = build_confirmation(status: :sent, lease_active: false, provider_id: "re_f2_pair_2")
      rollback_receipt = MessageProviderEvent.create!(
        message_delivery: rollback_confirm,
        provider: "resend",
        provider_event_id: "evt_f2_pair_rollback",
        provider_message_id: rollback_confirm.provider_id,
        event_type: "email.sent",
        occurred_at: 1.minute.ago,
        received_at: 1.minute.ago,
        processed_at: 1.minute.ago,
        payload: { "error" => { "message" => "diagnostic for #{original_email}" } }
      )
      allow(EmailService).to receive(:send_privacy_request_confirmation_async).and_return(committed_confirm)
      allow(MessageDeliveryJob).to receive(:perform_now)

      fail_second = true
      allow(DataRetention).to receive(:anonymize_message_provider_event_locked!).and_wrap_original do |original, event, **kwargs|
        if fail_second && event.id == rollback_receipt.id
          fail_second = false
          raise ActiveRecord::StatementInvalid, "simulated second receipt rollback"
        end
        original.call(event, **kwargs)
      end

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      expect(committed_confirm.reload.recipient).to eq("deleted@privacy.invalid")
      expect(rollback_confirm.reload.recipient).to eq(original_email)
      expect(privacy_request.reload.result["pending_confirmation_redaction_delivery_ids"]).to eq([rollback_confirm.id])
      expect(Array(privacy_request.result["redacted_confirmation_delivery_ids"])).to eq([])

      sync_audit = AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).sole
      expect(sync_audit.metadata["redacted_delivery_ids"]).to eq([committed_confirm.id])
      expect(sync_audit.metadata["pending_confirmation_redaction_delivery_ids"]).to eq([rollback_confirm.id])

      PrivacyRequestConfirmationCleanupJob.perform_now(privacy_request.id)

      expect(rollback_confirm.reload.recipient).to eq("deleted@privacy.invalid")
      expect(privacy_request.reload).to have_attributes(status: "completed", result: {})
      audits = AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).order(:id).to_a
      expect(audits.size).to eq(2)
      expect(audits.last.metadata["redacted_delivery_ids"]).to eq([rollback_confirm.id])
    end

    it "preserves committed redacted IDs across a lost continuation plus deferred audit failure after initial execution audit" do
      confirmation = build_confirmation(status: :queued, lease_active: true)
      allow(EmailService).to receive(:send_privacy_request_confirmation_async).and_return(confirmation)
      allow(MessageDeliveryJob).to receive(:perform_now)

      # Phase 1: synchronous execution writes initial audit with pending confirmation.
      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      expect(AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).count).to eq(1)
      expect(privacy_request.reload.result["pending_confirmation_redaction_delivery_ids"]).to eq([confirmation.id])

      # Confirmation settles and worker A redacts it, then crashes before updating privacy_request (lost continuation).
      confirmation.update!(
        status: :sent,
        provider_id: "re_f2_lost_cont",
        sent_at: Time.current,
        provider_outcome_unknown: false,
        send_lease_token: nil,
        send_lease_expires_at: nil
      )
      DataRetention.anonymize_message_delivery!(confirmation, recipient: "deleted@privacy.invalid", stamp_retention: false)

      # Worker B runs deferred cleanup: delivery is already anonymized (newly_redacted_ids = []),
      # and then deferred audit fails -> checkpoint must preserve confirmation.id before clearing pending markers!
      fail_audit = true
      allow(AuditLogger).to receive(:record!).and_wrap_original do |original, **attributes|
        if fail_audit && attributes[:action] == "privacy_request.executed" &&
            attributes.dig(:metadata, :phase) == "confirmation_cleanup"
          fail_audit = false
          raise AuditLogger::WriteError, "deferred audit outage after lost continuation"
        end
        original.call(**attributes)
      end

      expect do
        PrivacyRequestProcessor.finish_confirmation_cleanup!(privacy_request, schedule_retry: false)
      end.to raise_error(AuditLogger::WriteError, /deferred audit outage/)

      privacy_request.reload
      expect(privacy_request.result["confirmation_cleanup_pending"]).to be(true)
      expect(privacy_request.result["pending_confirmation_redaction_delivery_ids"]).to be_nil
      expect(privacy_request.result["redacted_confirmation_delivery_ids"]).to eq([confirmation.id])

      # Worker C finishes cleanup -> deferred audit records [confirmation.id] accurately (1 audit per phase).
      PrivacyRequestConfirmationCleanupJob.perform_now(privacy_request.id)

      expect(privacy_request.reload).to have_attributes(status: "completed", result: {})
      audits = AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).order(:id).to_a
      expect(audits.size).to eq(2)
      expect(audits.last.metadata).to include(
        "phase" => "confirmation_cleanup",
        "status" => "completed",
        "redacted_delivery_ids" => [confirmation.id]
      )
    end

    it "preserves committed redacted IDs across a lost continuation plus initial execution audit failure (order 2)" do
      confirmation = build_confirmation(status: :sent, lease_active: false, provider_id: "re_f2_init_lost")
      privacy_request.update!(
        status: "partially_completed",
        executed_at: 1.minute.ago,
        executed_by: admin,
        result: {
          "order_count" => 1,
          "confirmation_cleanup_pending" => true,
          "execution_audit_pending" => true,
          "pending_confirmation_redaction_delivery_ids" => [confirmation.id]
        }
      )

      # Worker A redacts confirmation and loses continuation before updating privacy_request.
      DataRetention.anonymize_message_delivery!(confirmation, recipient: "deleted@privacy.invalid", stamp_retention: false)

      # Worker B fails initial audit write -> checkpoint preserves committed ID.
      fail_audit = true
      allow(AuditLogger).to receive(:record!).and_wrap_original do |original, **attributes|
        if fail_audit && attributes[:action] == "privacy_request.executed"
          fail_audit = false
          raise AuditLogger::WriteError, "initial audit outage after lost continuation"
        end
        original.call(**attributes)
      end

      expect do
        PrivacyRequestProcessor.finish_confirmation_cleanup!(privacy_request, schedule_retry: false)
      end.to raise_error(AuditLogger::WriteError)

      expect(privacy_request.reload.result["redacted_confirmation_delivery_ids"]).to eq([confirmation.id])
      expect(privacy_request.result["execution_audit_pending"]).to be(true)

      # Worker C completes with exact single audit carrying [confirmation.id].
      PrivacyRequestConfirmationCleanupJob.perform_now(privacy_request.id)
      audits = AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).order(:id).to_a
      expect(audits.size).to eq(1)
      expect(audits.sole.metadata["redacted_delivery_ids"]).to eq([confirmation.id])
    end
  end

  describe "Finding 3: post-irrevocable-erasure LegalHold preserves held row and durably audits once" do
    it "preserves the held request and writes one durable partial audit without replay duplicate or claiming completion, then completes once released" do
      held_email = "finding3-held@example.test"
      buyer = create(:user, email: held_email, first_name: "Nani", last_name: "Taitano")
      order = create(:order, user: buyer, buyer_email: held_email, buyer_name: "Nani Taitano", event: create(:event, :past))
      privacy_request = PrivacyRequest.create!(
        kind: "deletion",
        user: buyer,
        requester_email: held_email,
        status: "verified",
        verified_at: Time.current,
        verified_by: admin
      )
      allow(EmailService).to receive(:configured?).and_return(false)

      hold = nil
      # Place a legal hold right after irrevocable DB erasure commits (during external Clerk step).
      allow(ClerkIdentity).to receive(:delete_user) do
        hold = LegalHold.place!(
          scope_type: "buyer_email",
          scope_value: held_email,
          reason: "Hold placed immediately after irrevocable erasure",
          actor: admin
        )
        true
      end

      result = PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      expect(result).to be_a(PrivacyRequest)

      # Irrevocable erasure already happened, held request row is preserved untouched (not scrubbed, not completed).
      expect(order.reload.buyer_email).to end_with("@privacy.invalid")
      privacy_request.reload
      expect(privacy_request.requester_email).to eq(held_email)
      expect(privacy_request.status).to eq("partially_completed")

      audits = AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).order(:id).to_a
      expect(audits.size).to eq(1)
      expect(audits.sole.metadata).to include(
        "kind" => "deletion",
        "status" => "partially_completed",
        "protected_by_legal_hold" => true,
        "order_count" => 1
      )

      # Replaying cleanup while held produces zero duplicate audits and keeps held row preserved.
      PrivacyRequestProcessor.finish_confirmation_cleanup!(privacy_request, schedule_retry: false)
      expect(AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).count).to eq(1)
      expect(privacy_request.reload.requester_email).to eq(held_email)
      expect(privacy_request.status).to eq("partially_completed")

      # Once the hold is released and handoff lease expires, cleanup finishes and scrubs cleanly,
      # truthfully retaining the unconfirmed external step as a manual step because the held row was preserved untouched.
      hold.release!(actor: admin)
      travel(PrivacyRequestProcessor::CONFIRMATION_HANDOFF_LEASE + 5.seconds) do
        PrivacyRequestProcessor.finish_confirmation_cleanup!(privacy_request, schedule_retry: false)
      end
      expect(privacy_request.reload).to have_attributes(
        status: "partially_completed",
        requester_email: "deleted+request-#{privacy_request.id}@privacy.invalid",
        result: { "manual_steps" => ["Clerk user deletion"] }
      )

      # For a guest deletion (no unconfirmed external steps) held right before handoff,
      # releasing the hold completes cleanly to status: completed and result: {}.
      guest_held_email = "finding3-guest-held@example.test"
      guest_order = create(:order, user: nil, buyer_email: guest_held_email, buyer_name: "Guest Held", event: create(:event, :past))
      guest_req = create_verified_guest_deletion(order: guest_order, email: guest_held_email)
      guest_hold = nil
      guest_proc = PrivacyRequestProcessor.new(guest_req)
      allow(guest_proc).to receive(:handoff_deletion_confirmation!).and_wrap_original do |original, **kwargs|
        guest_hold = LegalHold.place!(
          scope_type: "buyer_email",
          scope_value: guest_held_email,
          reason: "Hold placed before guest confirmation handoff",
          actor: admin
        )
        original.call(**kwargs)
      end

      guest_proc.execute!(actor: admin)
      expect(guest_req.reload.requester_email).to eq(guest_held_email)
      expect(guest_req.status).to eq("partially_completed")
      expect(AuditLog.where(action: "privacy_request.executed", auditable: guest_req).count).to eq(1)

      guest_hold.release!(actor: admin)
      travel(PrivacyRequestProcessor::CONFIRMATION_HANDOFF_LEASE + 5.seconds) do
        PrivacyRequestProcessor.finish_confirmation_cleanup!(guest_req, schedule_retry: false)
      end
      expect(guest_req.reload).to have_attributes(
        status: "completed",
        requester_email: "deleted+request-#{guest_req.id}@privacy.invalid",
        result: {}
      )
    end
  end

  describe "Finding 4: second verified same-email deletion scrubbed before its first request lock" do
    it "fails deterministically with Blocked and zero writes/placeholder confirmation when scrubbed between preflight and first request lock" do
      shared_email = "finding4-race@example.test"
      order_a = create(:order, user: nil, buyer_email: shared_email, buyer_name: "Race Guest A", event: create(:event, :past))
      order_b = create(:order, user: nil, buyer_email: shared_email, buyer_name: "Race Guest B", event: create(:event, :past))
      req_a = create_verified_guest_deletion(order: order_a, email: shared_email)
      req_b = create_verified_guest_deletion(order: order_b, email: shared_email)

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_finding4_key")
      allow(HTTParty::ConnectionAdapter).to receive(:call).and_return(http)
      sent_recipients = []
      allow(http).to receive(:request) do |req|
        sent_recipients << JSON.parse(req.body)["to"]
        provider_response(200, %({"id":"re_f4_#{sent_recipients.size}"}))
      end

      processor_b = PrivacyRequestProcessor.new(req_b)
      interleaved = false
      # Pause processor_b right between preflight checks (verified?/executed_at?/blockers)
      # and entering execute_deletion! to acquire its first request lock.
      allow(processor_b).to receive(:execute_deletion!).and_wrap_original do |original, actor|
        if !interleaved
          interleaved = true
          # While req_b has not yet locked itself, req_a executes and finalizes, scrubbing req_b.
          PrivacyRequestProcessor.new(req_a).execute!(actor: admin)
        end
        original.call(actor)
      end

      expect do
        processor_b.execute!(actor: admin)
      end.to raise_error(PrivacyRequestProcessor::Blocked)

      expect(interleaved).to be(true)
      # req_a completed cleanly; req_b did ZERO new work on order_b and sent ZERO placeholder confirmations.
      expect(order_a.reload.buyer_email).to end_with("@privacy.invalid")
      expect(order_b.reload.buyer_email).to eq(shared_email)
      expect(order_b.retention_anonymized_at).to be_nil
      expect(req_b.reload.executed_at).to be_nil
      expect(req_b.requester_email).to eq("deleted+request-#{req_b.id}@privacy.invalid")
      expect(MessageDelivery.where(privacy_request_id: req_b.id)).to be_empty
      expect(AuditLog.where(action: "privacy_request.executed", auditable: req_b)).to be_empty
      expect(sent_recipients).to eq([shared_email])
    end

    it "preserves a second verified same-email deletion that legitimately commits deletion before the first request finalizes" do
      shared_email = "finding4-legit@example.test"
      order_a = create(:order, user: nil, buyer_email: shared_email, buyer_name: "Legit Guest A", event: create(:event, :past))
      order_b = create(:order, user: nil, buyer_email: shared_email, buyer_name: "Legit Guest B", event: create(:event, :past))
      req_a = create_verified_guest_deletion(order: order_a, email: shared_email)
      req_b = create_verified_guest_deletion(order: order_b, email: shared_email)

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_finding4_legit_key")
      allow(HTTParty::ConnectionAdapter).to receive(:call).and_return(http)
      sent_by_key = {}
      seq = 0
      allow(http).to receive(:request) do |req|
        seq += 1
        sent_by_key[req["Idempotency-Key"]] = JSON.parse(req.body)["to"]
        provider_response(200, %({"id":"re_f4_legit_#{seq}"}))
      end

      processor_b = PrivacyRequestProcessor.new(req_b)
      allow(processor_b).to receive(:handoff_deletion_confirmation!).and_wrap_original do |original, **kwargs|
        # req_b already committed its DB deletion; now req_a executes and finalizes.
        PrivacyRequestProcessor.new(req_a).execute!(actor: admin)
        original.call(**kwargs)
      end

      processor_b.execute!(actor: admin)

      expect(order_a.reload.buyer_email).to end_with("@privacy.invalid")
      expect(order_b.reload.buyer_email).to end_with("@privacy.invalid")
      expect(sent_by_key).to eq(
        "privacy-confirmation/#{req_a.id}" => shared_email,
        "privacy-confirmation/#{req_b.id}" => shared_email
      )
      expect(req_a.reload.status).to eq("completed")
      expect(req_b.reload.status).to eq("completed")
    end
  end

  describe "Finding 5: destructive Admin POST execute! return contract", type: :request do
    it "returns serialized request without preview/dry_run on destructive deletion POST, preserves access POST, and returns preview/dry_run only on real dry-run" do
      buyer = create(:user, email: "finding5-delete@example.test", first_name: "Kai", last_name: "Leon")
      create(:order, user: buyer, buyer_email: buyer.email, buyer_name: "Kai Leon", event: create(:event, :past))
      deletion_req = PrivacyRequest.create!(
        kind: "deletion",
        user: buyer,
        requester_email: buyer.email,
        status: "verified",
        verified_at: Time.current,
        verified_by: admin
      )
      allow(EmailService).to receive(:configured?).and_return(false)

      post "/api/v1/admin/privacy_requests/#{deletion_req.id}/execute", headers: auth_headers(admin)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.keys).to eq(["request"])
      expect(response.parsed_body["dry_run"]).to be_nil
      expect(response.parsed_body["preview"]).to be_nil
      expect(response.parsed_body.dig("request", "id")).to eq(deletion_req.id)
      expect(response.parsed_body.dig("request", "status")).to eq("completed")

      # Access path preserved
      access_buyer = create(:user, email: "finding5-access@example.test")
      access_req = PrivacyRequest.create!(
        kind: "access",
        user: access_buyer,
        requester_email: access_buyer.email,
        status: "verified",
        verified_at: Time.current,
        verified_by: admin
      )
      post "/api/v1/admin/privacy_requests/#{access_req.id}/execute", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.keys).to eq(["request"])
      expect(response.parsed_body.dig("request", "status")).to eq("completed")

      # Real dry-run returns preview + dry_run: true
      dry_buyer = create(:user, email: "finding5-dry@example.test")
      dry_req = PrivacyRequest.create!(
        kind: "deletion",
        user: dry_buyer,
        requester_email: dry_buyer.email,
        status: "verified",
        verified_at: Time.current,
        verified_by: admin
      )
      allow(DataRetention).to receive(:dry_run?).and_return(true)
      post "/api/v1/admin/privacy_requests/#{dry_req.id}/execute", headers: auth_headers(admin)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["dry_run"]).to be(true)
      expect(response.parsed_body["preview"]).to be_a(Hash)
      expect(dry_req.reload.executed_at).to be_nil
    end
  end

  describe "Finding 6: claimed Solid Queue cleanup schedules its delayed successor without self-suppression" do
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

    it "enqueues exactly one delayed successor from a real claimed Solid Queue execution (with provider stub and no DB lock during IO) while another confirmation is in-flight, without duplicating concurrent claimed/sweep/direct jobs" do
      buyer_email = "finding6-claimed@example.test"
      buyer = create(:user, email: buyer_email)
      privacy_request = PrivacyRequest.create!(
        kind: "deletion",
        user: buyer,
        requester_email: buyer_email,
        status: "partially_completed",
        verified_at: 10.minutes.ago,
        verified_by: admin,
        executed_at: 9.minutes.ago,
        executed_by: admin,
        result: {
          "order_count" => 0,
          "confirmation_handoff_pending" => true,
          "confirmation_handoff_lease_expires_at" => 1.minute.ago.iso8601,
          "execution_audit_pending" => true
        }
      )
      lease_expires_at = 90.seconds.from_now
      payload = { "from" => "tickets@example.test", "to" => buyer_email, "subject" => "Done", "html" => "<p>Done</p>" }
      wire = JSON.generate(payload)
      in_flight = create(:message_delivery,
        privacy_request: privacy_request,
        order: nil,
        event: nil,
        template: "privacy_request_confirmation",
        recipient: buyer_email,
        provider: "resend",
        idempotency_key: "privacy-confirmation-extra/#{privacy_request.id}",
        status: :queued,
        attempts: 1,
        provider_attempted_at: 30.seconds.ago,
        provider_outcome_unknown: true,
        send_lease_token: "claimed-lease-1",
        send_lease_expires_at: lease_expires_at,
        outbound_payload: payload,
        outbound_wire_body: wire,
        wire_body_digest: Digest::SHA256.hexdigest(wire))

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_finding6_claimed_key")
      allow(HTTParty::ConnectionAdapter).to receive(:call).and_return(http)
      baseline_tx = ActiveRecord::Base.connection.open_transactions
      tx_depth_during_provider_io = nil
      allow(http).to receive(:request) do |_req|
        tx_depth_during_provider_io = ActiveRecord::Base.connection.open_transactions
        provider_response(200, '{"id":"re_f6_handoff_sent"}')
      end

      # Enqueue and claim the cleanup job through real Solid Queue tables.
      aj = PrivacyRequestConfirmationCleanupJob.perform_later(privacy_request.id)
      sq_job = SolidQueue::Job.find_by!(active_job_id: aj.job_id)
      sq_process = SolidQueue::Process.create!(
        kind: "Worker",
        last_heartbeat_at: Time.current,
        pid: Process.pid,
        hostname: "test-worker",
        name: "worker-f6"
      )
      sq_job.ready_execution.destroy!
      claimed = SolidQueue::ClaimedExecution.create!(job: sq_job, process: sq_process)

      claimed.perform

      # Provider IO happened outside any DB transaction/lock.
      expect(tx_depth_during_provider_io).to eq(baseline_tx)
      expect(sq_job.reload.finished_at).to be_present

      # Primary confirmation was sent and redacted; second in-flight confirmation remains pending.
      primary_confirm = MessageDelivery.find_by!(idempotency_key: "privacy-confirmation/#{privacy_request.id}")
      expect(primary_confirm.recipient).to eq("deleted@privacy.invalid")
      expect(in_flight.reload.recipient).to eq(buyer_email)

      pending_successors = SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob", finished_at: nil)
        .where("arguments::jsonb -> 'arguments' = ?::jsonb", [privacy_request.id].to_json)
      expect(pending_successors.count).to eq(1)
      successor = pending_successors.sole
      expect(successor.id).not_to eq(sq_job.id)
      expect(successor.scheduled_execution).to be_present
      expect(successor.scheduled_execution.scheduled_at).to be >= lease_expires_at

      # Subsequent sweep, direct enqueue, or another claimed job with a different identity creates zero duplicates.
      RuntimeRecoveryJob.perform_now
      RuntimeRecoveryJob.enqueue_privacy_confirmation_cleanup!(privacy_request.id, wait_until: 2.minutes.from_now)
      RuntimeRecoveryJob.enqueue_privacy_confirmation_cleanup!(
        privacy_request.id,
        wait_until: 2.minutes.from_now,
        current_active_job_id: "other-claimed-job-id",
        current_provider_job_id: successor.id + 999
      )
      expect(pending_successors.reload.count).to eq(1)
    end
  end

  describe "Finding 7: minimal non-diagnostic semantic evidence on unprocessed redacted email.failed invalid-address receipts" do
    let(:event_record) { create(:event, :past) }

    def invalid_failed_event(email_id:, at:, secret_email:)
      {
        "type" => "email.failed",
        "created_at" => at.iso8601,
        "data" => {
          "email_id" => email_id,
          "failed" => { "reason" => "550 5.1.1 Invalid email address <#{secret_email}> user unknown" },
          "error" => { "code" => "invalid_recipient", "message" => "Mailbox does not exist for #{secret_email}" }
        }
      }
    end

    def transient_failed_event(email_id:, at:, secret_email:)
      {
        "type" => "email.failed",
        "created_at" => at.iso8601,
        "data" => {
          "email_id" => email_id,
          "failed" => { "reason" => "Temporary upstream throttling for #{secret_email}" },
          "error" => { "code" => "rate_limit", "message" => "Rate limited sending to #{secret_email}" }
        }
      }
    end

    it "produces the same suppressed delivery state on interrupted/reconciled and uninterrupted paths for redacted email.failed invalid-address (from sent and delivered) and wipes marker after settlement" do
      t1 = Time.utc(2026, 12, 4, 18, 0, 0)
      secret_email = "finding7-secret-invalid@example.test"

      # Path A: uninterrupted on already-redacted sent delivery
      uninterrupted_sent = create(:message_delivery, event: event_record, provider: "resend",
        provider_id: "re_f7_unint_sent", recipient: "deleted@privacy.invalid", status: :sent,
        content_replay_blocked_at: 1.hour.ago, content_replay_block_reason: "privacy_redacted")
      MessageProviderEventProcessor.call(
        provider_event_id: "evt_f7_unint_sent",
        event: invalid_failed_event(email_id: uninterrupted_sent.provider_id, at: t1, secret_email: secret_email)
      )

      # Path B: interrupted after insert on already-redacted sent delivery, then reconciled
      interrupted_sent = create(:message_delivery, event: event_record, provider: "resend",
        provider_id: "re_f7_int_sent", recipient: "deleted@privacy.invalid", status: :sent,
        content_replay_blocked_at: 1.hour.ago, content_replay_block_reason: "privacy_redacted")
      # Path C: interrupted after insert on already-redacted DELIVERED delivery, then reconciled
      interrupted_delivered = create(:message_delivery, event: event_record, provider: "resend",
        provider_id: "re_f7_int_deliv", recipient: "deleted@privacy.invalid", status: :delivered,
        delivered_at: t1 - 2.minutes, last_event_at: t1 - 2.minutes,
        content_replay_blocked_at: 1.hour.ago, content_replay_block_reason: "privacy_redacted")

      allow(Sentry).to receive(:capture_exception)
      allow_any_instance_of(MessageProviderEventProcessor).to receive(:process_receipt!)
        .and_raise(RuntimeError, "crash after insert for #{secret_email}")

      [interrupted_sent, interrupted_delivered].each_with_index do |delivery, idx|
        expect do
          MessageProviderEventProcessor.call(
            provider_event_id: "evt_f7_int_#{idx}",
            event: invalid_failed_event(email_id: delivery.provider_id, at: t1, secret_email: secret_email)
          )
        end.to raise_error(RuntimeError)

        receipt = MessageProviderEvent.find_by!(provider: "resend", provider_event_id: "evt_f7_int_#{idx}")
        expect(receipt.processed_at).to be_nil
        expect(receipt.processing_error).to be_nil
        expect(receipt.payload.to_json).not_to include(secret_email, "550", "5.1.1", "Mailbox does not exist")
        expect(receipt.payload).to eq("error" => { "code" => "invalid_recipient" })
      end

      allow_any_instance_of(MessageProviderEventProcessor).to receive(:process_receipt!).and_call_original
      MessageProviderEventProcessor.reconcile_for!(interrupted_sent.reload)
      MessageProviderEventProcessor.reconcile_for!(interrupted_delivered.reload)

      uninterrupted_sent.reload
      interrupted_sent.reload
      interrupted_delivered.reload

      expect(interrupted_sent.status).to eq(uninterrupted_sent.status)
      expect(interrupted_sent.status).to eq("suppressed")
      expect(interrupted_sent.suppressed_at).to eq(uninterrupted_sent.suppressed_at)
      expect(interrupted_sent.failed_at).to be_nil
      expect(interrupted_sent.last_error).to be_nil
      expect(interrupted_sent.metadata).to eq(uninterrupted_sent.metadata)
      expect(interrupted_sent.metadata["provider_address_invalid"]).to be(true)

      expect(interrupted_delivered.status).to eq("suppressed")
      expect(interrupted_delivered.suppressed_at).to be_within(1.second).of(t1)
      expect(interrupted_delivered.metadata["provider_address_invalid"]).to be(true)
      expect(interrupted_delivered.last_error).to be_nil

      # Temporary marker wiped after settlement!
      %w[evt_f7_int_0 evt_f7_int_1].each do |event_id|
        receipt = MessageProviderEvent.find_by!(provider: "resend", provider_event_id: event_id)
        expect(receipt.processed_at).to be_present
        expect(receipt.payload).to eq({})
        expect(receipt.processing_error).to be_nil
      end

      # Path D: unprocessed email.failed invalid-address receipt redacted AFTER insertion via DataRetention.anonymize_order!
      order = create(:order, completed_at: 8.years.ago, buyer_email: secret_email, event: event_record)
      pre_redact_delivery = create(:message_delivery, order: order, event: event_record, provider: "resend",
        provider_id: "re_f7_pre_redact", recipient: secret_email, status: :sent)
      pre_redact_receipt = MessageProviderEvent.create!(
        message_delivery: pre_redact_delivery,
        provider: "resend",
        provider_event_id: "evt_f7_pre_redact",
        provider_message_id: pre_redact_delivery.provider_id,
        event_type: "email.failed",
        occurred_at: t1,
        received_at: t1,
        processed_at: nil,
        processing_error: "diag for #{secret_email}",
        payload: { "failed" => { "reason" => "550 5.1.1 Invalid email address <#{secret_email}>" } }
      )
      DataRetention.anonymize_order!(order)
      pre_redact_receipt.reload
      expect(pre_redact_receipt.processing_error).to be_nil
      expect(pre_redact_receipt.payload.to_json).not_to include(secret_email, "550", "5.1.1")
      expect(pre_redact_receipt.payload).to eq("error" => { "code" => "invalid_recipient" })

      MessageProviderEventProcessor.reconcile_for!(pre_redact_delivery.reload)
      expect(pre_redact_delivery.reload).to be_suppressed
      expect(pre_redact_delivery.metadata["provider_address_invalid"]).to be(true)
      expect(pre_redact_receipt.reload.payload).to eq({})

      # Non-invalid email.failed keeps {} and settles as failed without provider_address_invalid.
      non_invalid = create(:message_delivery, event: event_record, provider: "resend",
        provider_id: "re_f7_non_invalid", recipient: "deleted@privacy.invalid", status: :sent,
        content_replay_blocked_at: 1.hour.ago, content_replay_block_reason: "privacy_redacted")
      allow_any_instance_of(MessageProviderEventProcessor).to receive(:process_receipt!)
        .and_raise(RuntimeError, "crash non-invalid")
      expect do
        MessageProviderEventProcessor.call(
          provider_event_id: "evt_f7_non_invalid",
          event: transient_failed_event(email_id: non_invalid.provider_id, at: t1, secret_email: secret_email)
        )
      end.to raise_error(RuntimeError)
      ni_receipt = MessageProviderEvent.find_by!(provider: "resend", provider_event_id: "evt_f7_non_invalid")
      expect(ni_receipt.payload).to eq({})
      allow_any_instance_of(MessageProviderEventProcessor).to receive(:process_receipt!).and_call_original
      MessageProviderEventProcessor.reconcile_for!(non_invalid.reload)
      expect(non_invalid.reload.status).to eq("failed")
      expect(non_invalid.metadata["provider_address_invalid"]).to be_nil
    end
  end
end

RSpec.describe "Phase 1 p1.03 Finding 3 concurrency proof (two-connection LegalHold vs finalization and related scrub)", :non_transactional do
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
        legal_holds,
        message_provider_events,
        message_deliveries,
        privacy_requests,
        orders,
        audit_logs,
        audit_write_failures,
        organizations,
        users,
        organizer_profiles,
        events,
        site_settings
      RESTART IDENTITY CASCADE
    SQL
  end

  it "serializes LegalHold.place! and settle_deletion_confirmation! (including related-request scrub) on the shared retention lock without deadlock" do
    admin = create(:user, :admin)
    held_email = "finding3-overlap@example.test"
    event = create(:event, :past)
    order_primary = create(:order, user: nil, buyer_email: "deleted+order-primary@privacy.invalid", event: event)
    order_related = create(:order, user: nil, buyer_email: held_email, event: event)

    primary_req = PrivacyRequest.create!(
      kind: "deletion",
      order: order_primary,
      requester_email: held_email,
      status: "partially_completed",
      verified_at: 5.minutes.ago,
      verified_by: admin,
      executed_at: 2.minutes.ago,
      executed_by: admin,
      guest_challenge_passed_at: 5.minutes.ago,
      result: {
        "order_count" => 1,
        "confirmation_cleanup_pending" => true,
        "execution_audit_pending" => true
      }
    )
    related_req = PrivacyRequest.create!(
      kind: "access",
      order: order_related,
      requester_email: held_email,
      status: "completed",
      verified_at: 10.minutes.ago,
      verified_by: admin,
      executed_at: 8.minutes.ago,
      executed_by: admin,
      guest_challenge_passed_at: 10.minutes.ago
    )

    at_settlement = Queue.new
    hold_entered = Queue.new
    peer_pid_q = Queue.new
    second_started = Queue.new
    outcomes = Queue.new
    observed_wait = false

    allow(LegalHold).to receive(:with_retention_lock).and_wrap_original do |original, **options, &operation|
      original.call(**options) do
        if Thread.current[:placing_privacy_test_hold]
          conn = LegalHold.connection
          hold_entered << true
          peer_pid = Integer(Timeout.timeout(5) { peer_pid_q.pop })
          Timeout.timeout(5) do
            loop do
              observed_wait = conn.select_value(<<~SQL)
                SELECT EXISTS (
                  SELECT 1 FROM pg_locks
                  WHERE pid = #{peer_pid} AND locktype = 'advisory'
                    AND classid = 728314 AND objid = 0 AND objsubid = 2 AND NOT granted
                )
              SQL
              break if observed_wait

              sleep 0.01
            end
          end
        end
        operation.call
      end
    end

    # Coordinate after recover_pending_confirmation_handoff! finishes so the
    # competing LegalHold.place! contends specifically with settlement's lock.
    allow(PrivacyRequestProcessor).to receive(:new).and_wrap_original do |orig_new, *args, **kwargs|
      processor = orig_new.call(*args, **kwargs)
      allow(processor).to receive(:settle_deletion_confirmation!).and_wrap_original do |orig_settle, **settle_kwargs|
        if Thread.current[:settling_privacy_test_cleanup]
          at_settlement << true
          Timeout.timeout(5) { hold_entered.pop }
          peer_pid_q << PrivacyRequest.connection.select_value("SELECT pg_backend_pid()")
          second_started << true
        end
        orig_settle.call(**settle_kwargs)
      end
      processor
    end

    t1 = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        conn.execute("SET lock_timeout = '5000ms'")
        Timeout.timeout(5) { at_settlement.pop }
        Thread.current[:placing_privacy_test_hold] = true
        LegalHold.place!(
          scope_type: "buyer_email",
          scope_value: held_email,
          reason: "Concurrent legal hold placed during finalization",
          actor: admin
        )
        outcomes << [:hold, :ok]
      rescue StandardError => err
        outcomes << [:hold, err]
      ensure
        Thread.current[:placing_privacy_test_hold] = false
        conn.execute("SET lock_timeout = DEFAULT")
      end
    end

    t2 = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        conn.execute("SET lock_timeout = '5000ms'")
        Thread.current[:settling_privacy_test_cleanup] = true
        PrivacyRequestProcessor.finish_confirmation_cleanup!(
          PrivacyRequest.find(primary_req.id),
          schedule_retry: false
        )
        outcomes << [:settle, :ok]
      rescue StandardError => err
        outcomes << [:settle, err]
      ensure
        Thread.current[:settling_privacy_test_cleanup] = false
        conn.execute("SET lock_timeout = DEFAULT")
      end
    end

    Timeout.timeout(10) do
      second_started.pop
      t1.join
      t2.join
    end

    results = 2.times.map { outcomes.pop }.to_h
    expect(results).to eq(hold: :ok, settle: :ok)
    expect(observed_wait).to be(true)

    # Both primary and related held rows were preserved untouched, and exactly one partial audit was durably recorded.
    expect(primary_req.reload.requester_email).to eq(held_email)
    expect(primary_req.status).to eq("partially_completed")
    expect(related_req.reload.requester_email).to eq(held_email)
    audits = AuditLog.where(action: "privacy_request.executed", auditable: primary_req).to_a
    expect(audits.size).to eq(1)
    expect(audits.sole.metadata).to include("status" => "partially_completed", "protected_by_legal_hold" => true)
  ensure
    [t1, t2].compact.each do |thr|
      thr.kill if thr.alive?
      thr.join
    end
  end
end
