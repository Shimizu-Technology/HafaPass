# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Phase 1 p1.03 finalization consistency regressions", :webmock do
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

  describe "Issue 1: overlapping same-email guest-order deletions preserve independently executing requests" do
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

    it "preserves an active first request during second request finalization (owner completion) while still scrubbing ordinary related requests" do
      shared_email = "overlap-owner@example.test"
      order_a = create(:order, user: nil, buyer_email: shared_email, buyer_name: "Guest A", event: create(:event, :past))
      order_b = create(:order, user: nil, buyer_email: shared_email, buyer_name: "Guest A", event: create(:event, :past))
      req_a = create_verified_guest_deletion(order: order_a, email: shared_email)
      req_b = create_verified_guest_deletion(order: order_b, email: shared_email)
      ordinary_access = PrivacyRequest.create!(
        kind: "access",
        order: order_b,
        requester_email: shared_email,
        status: "completed",
        verified_at: 2.hours.ago,
        verified_by: admin,
        executed_at: 1.hour.ago,
        executed_by: admin,
        guest_challenge_passed_at: 2.hours.ago,
        result: { "export_available_until" => 6.days.from_now.iso8601 }
      )

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_overlap_owner_key")
      allow(HTTParty::ConnectionAdapter).to receive(:call).and_return(http)
      sent_requests = []
      provider_seq = 0
      baseline_open_transactions = ActiveRecord::Base.connection.open_transactions
      allow(http).to receive(:request) do |req|
        expect(ActiveRecord::Base.connection.open_transactions).to eq(baseline_open_transactions)
        provider_seq += 1
        sent_requests << [req["Idempotency-Key"], JSON.parse(req.body)]
        provider_response(200, %({"id":"re_overlap_owner_#{provider_seq}"}))
      end

      req_a_state_after_req_b = nil
      processor_a = PrivacyRequestProcessor.new(req_a)
      allow(processor_a).to receive(:handoff_deletion_confirmation!).and_wrap_original do |original, **kwargs|
        # Right after req_a's DB deletion commits (with live handoff lease), req_b runs to completion.
        PrivacyRequestProcessor.new(req_b).execute!(actor: admin)
        req_a_state_after_req_b = PrivacyRequest.find(req_a.id)
        original.call(**kwargs)
      end

      processor_a.execute!(actor: admin)

      # req_b's related-request scrub must NOT have cleared req_a's live handoff markers or email.
      expect(req_a_state_after_req_b.requester_email).to eq(shared_email)
      expect(req_a_state_after_req_b.result["confirmation_handoff_pending"]).to be(true)
      expect(req_a_state_after_req_b.result["confirmation_handoff_lease_expires_at"]).to be_present
      expect(req_a_state_after_req_b.result["execution_audit_pending"]).to be(true)

      # Ordinary related request was still scrubbed under retention rules.
      expect(ordinary_access.reload).to have_attributes(
        requester_email: "deleted+request-#{ordinary_access.id}@privacy.invalid",
        result: {},
        verified_emails: []
      )

      # Both requests sent truthful confirmations to the real email, redacted them, audited once, and scrubbed themselves.
      expect(sent_requests.map(&:first)).to contain_exactly("privacy-confirmation/#{req_a.id}", "privacy-confirmation/#{req_b.id}")
      sent_by_key = sent_requests.to_h
      expect(sent_by_key["privacy-confirmation/#{req_a.id}"]["to"]).to eq(shared_email)
      expect(sent_by_key["privacy-confirmation/#{req_b.id}"]["to"]).to eq(shared_email)
      expect(sent_by_key["privacy-confirmation/#{req_a.id}"]["subject"]).to eq("Your HåfaPass privacy request is complete")
      expect(sent_by_key["privacy-confirmation/#{req_b.id}"]["subject"]).to eq("Your HåfaPass privacy request is complete")

      [req_a, req_b].each do |req|
        expect(req.reload).to have_attributes(
          status: "completed",
          requester_email: "deleted+request-#{req.id}@privacy.invalid",
          result: {},
          verified_emails: []
        )
        expect(AuditLog.where(action: "privacy_request.executed", auditable: req).count).to eq(1)
        confirmation = MessageDelivery.find_by!(idempotency_key: "privacy-confirmation/#{req.id}")
        expect(confirmation).to have_attributes(
          recipient: "deleted@privacy.invalid",
          status: "sent",
          content_replay_block_reason: "privacy_redacted"
        )
      end
    end

    it "preserves an interrupted first request during second request finalization so recovery takeover finishes and scrubs it" do
      shared_email = "overlap-takeover@example.test"
      order_a = create(:order, user: nil, buyer_email: shared_email, buyer_name: "Guest T", event: create(:event, :past))
      order_b = create(:order, user: nil, buyer_email: shared_email, buyer_name: "Guest T", event: create(:event, :past))
      req_a = create_verified_guest_deletion(order: order_a, email: shared_email)
      req_b = create_verified_guest_deletion(order: order_b, email: shared_email)

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_overlap_takeover_key")
      allow(HTTParty::ConnectionAdapter).to receive(:call).and_return(http)
      sent_requests = []
      provider_seq = 0
      allow(http).to receive(:request) do |req|
        provider_seq += 1
        sent_requests << [req["Idempotency-Key"], JSON.parse(req.body)]
        provider_response(200, %({"id":"re_overlap_takeover_#{provider_seq}"}))
      end

      # req_a commits DB deletion, then crashes before handoff while its lease is still live (simulating SIGKILL).
      processor_a = PrivacyRequestProcessor.new(req_a)
      allow(processor_a).to receive(:handoff_deletion_confirmation!).and_raise(SystemExit, "simulated hard process stop")
      expect { processor_a.execute!(actor: admin) }.to raise_error(SystemExit)

      expect(req_a.reload.result["confirmation_handoff_pending"]).to be(true)
      expect(req_a.result["confirmation_handoff_lease_expires_at"]).to be_present

      # While req_a's lease is live, req_b executes and finalizes.
      PrivacyRequestProcessor.new(req_b).execute!(actor: admin)

      expect(req_b.reload).to have_attributes(
        status: "completed",
        requester_email: "deleted+request-#{req_b.id}@privacy.invalid",
        result: {}
      )

      # req_a must still retain its email and handoff/audit markers intact.
      expect(req_a.reload.requester_email).to eq(shared_email)
      expect(req_a.result["confirmation_handoff_pending"]).to be(true)
      expect(req_a.result["execution_audit_pending"]).to be(true)

      # After req_a's handoff lease expires, normal recovery takes over, delivers confirmation, audits once, and scrubs req_a.
      travel(PrivacyRequestProcessor::CONFIRMATION_HANDOFF_LEASE + 5.seconds) do
        RuntimeRecoveryJob.perform_now
        sq_job = SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob")
          .where("arguments::jsonb -> 'arguments' = ?::jsonb", [req_a.id].to_json).sole
        PrivacyRequestConfirmationCleanupJob.perform_now(*sq_job.arguments.fetch("arguments"))
        sq_job.update!(finished_at: Time.current)
      end

      expect(sent_requests.map(&:first)).to contain_exactly("privacy-confirmation/#{req_a.id}", "privacy-confirmation/#{req_b.id}")
      sent_by_key = sent_requests.to_h
      expect(sent_by_key["privacy-confirmation/#{req_a.id}"]["to"]).to eq(shared_email)
      expect(sent_by_key["privacy-confirmation/#{req_a.id}"]["subject"]).to eq("Your HåfaPass privacy request is complete")
      expect(req_a.reload).to have_attributes(
        status: "completed",
        requester_email: "deleted+request-#{req_a.id}@privacy.invalid",
        result: {}
      )
      expect(AuditLog.where(action: "privacy_request.executed", auditable: req_a).count).to eq(1)
    end
  end

  describe "Issue 2: locked live settlement decision prevents stale scan reopening and duplicate audits at intermediate boundary" do
    let(:buyer) { create(:user, email: "race-settlement@example.test", first_name: "Lina", last_name: "Perez") }
    let!(:order) { create(:order, user: buyer, buyer_email: buyer.email, buyer_name: "Lina Perez", event: create(:event, :past)) }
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

    def build_confirmation_delivery(status:, lease_active: false)
      payload = { "from" => "tickets@example.test", "to" => buyer.email, "subject" => "Done", "html" => "<p>Done</p>" }
      wire = JSON.generate(payload)
      create(:message_delivery,
        privacy_request: privacy_request,
        order: nil,
        event: nil,
        template: "privacy_request_confirmation",
        recipient: buyer.email,
        provider: "resend",
        provider_id: status == :sent ? "re_settle_race_1" : nil,
        status: status,
        attempts: 1,
        sent_at: status == :sent ? Time.current : nil,
        provider_attempted_at: 1.minute.ago,
        provider_outcome_unknown: lease_active,
        send_lease_token: lease_active ? "active-lease-token" : nil,
        send_lease_expires_at: lease_active ? 3.minutes.from_now : nil,
        outbound_payload: payload,
        outbound_wire_body: wire,
        wire_body_digest: Digest::SHA256.hexdigest(wire))
    end

    it "does not reopen a settled request when synchronous scan observes in-flight delivery and deferred finalizer settles before lock" do
      confirmation = build_confirmation_delivery(status: :queued, lease_active: true)
      allow(EmailService).to receive(:send_privacy_request_confirmation_async).and_return(confirmation)
      allow(MessageDeliveryJob).to receive(:perform_now)

      # Intercept at the exact intermediate boundary: after synchronous cleanup scans the in-flight confirmation
      # (seeing active_send_lease? == true) and BEFORE locking privacy_request to persist deferral/settlement.
      interleaved = false
      allow_any_instance_of(MessageDelivery).to receive(:active_send_lease?).and_wrap_original do |original, *args|
        result = original.call(*args)
        if !interleaved && original.receiver.id == confirmation.id && result == true
          interleaved = true
          # Delivery settles right after the synchronous scan observes it in-flight,
          # and a concurrent deferred finalizer runs and completes the request before sync locks privacy_request.
          confirmation.update!(
            status: :sent,
            provider_id: "re_settle_sync_gap_1",
            sent_at: Time.current,
            provider_outcome_unknown: false,
            send_lease_token: nil,
            send_lease_expires_at: nil
          )
          PrivacyRequestProcessor.finish_confirmation_cleanup!(PrivacyRequest.find(privacy_request.id), schedule_retry: false)
        end
        result
      end

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      expect(interleaved).to be(true)
      expect(privacy_request.reload).to have_attributes(
        status: "completed",
        requester_email: "deleted+request-#{privacy_request.id}@privacy.invalid",
        result: {}
      )
      expect(AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).count).to eq(1)
      expect(confirmation.reload).to have_attributes(
        recipient: "deleted@privacy.invalid",
        content_replay_block_reason: "privacy_redacted"
      )
    end

    it "does not reopen a settled request or duplicate audit when deferred scan sees in-flight delivery and synchronous finalizer settles before lock" do
      confirmation = build_confirmation_delivery(status: :queued, lease_active: true)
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

      interleaved = false
      allow_any_instance_of(MessageDelivery).to receive(:active_send_lease?).and_wrap_original do |original, *args|
        result = original.call(*args)
        if !interleaved && original.receiver.id == confirmation.id && result == true
          interleaved = true
          confirmation.update!(
            status: :sent,
            provider_id: "re_settle_def_gap_1",
            sent_at: Time.current,
            provider_outcome_unknown: false,
            send_lease_token: nil,
            send_lease_expires_at: nil
          )
          # Competing finalizer redacts and settles while deferred scan is still before @request.with_lock.
          DataRetention.anonymize_message_delivery!(confirmation, recipient: "deleted@privacy.invalid", stamp_retention: false)
          PrivacyRequestProcessor.finish_confirmation_cleanup!(PrivacyRequest.find(privacy_request.id), schedule_retry: false)
        end
        result
      end

      PrivacyRequestProcessor.finish_confirmation_cleanup!(privacy_request, schedule_retry: false)

      expect(interleaved).to be(true)
      expect(privacy_request.reload).to have_attributes(
        status: "completed",
        requester_email: "deleted+request-#{privacy_request.id}@privacy.invalid",
        result: {}
      )
      expect(AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).count).to eq(1)
    end

    it "does not authorize a duplicate audit from stale redacted_ids after another finalizer consumes markers (both scan orders)" do
      confirmation = build_confirmation_delivery(status: :sent, lease_active: false)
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

      # Order 1: deferred scan redacts confirmation (collecting redacted_ids = [confirmation.id]),
      # then BEFORE locking privacy_request, a competing finalizer consumes the markers and writes the audit.
      interleaved = false
      allow(DataRetention).to receive(:anonymize_message_delivery!).and_wrap_original do |original, delivery, **kwargs|
        written = original.call(delivery, **kwargs)
        if !interleaved && delivery.id == confirmation.id && written
          interleaved = true
          PrivacyRequestProcessor.finish_confirmation_cleanup!(PrivacyRequest.find(privacy_request.id), schedule_retry: false)
        end
        written
      end

      PrivacyRequestProcessor.finish_confirmation_cleanup!(privacy_request, schedule_retry: false)

      expect(interleaved).to be(true)
      expect(privacy_request.reload).to have_attributes(status: "completed", result: {})
      audits = AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).order(:id).to_a
      expect(audits.size).to eq(1)
      expect(audits.sole.metadata["redacted_delivery_ids"]).to eq([confirmation.id])

      # Order 2: synchronous execute! redacts confirmation, then BEFORE locking privacy_request,
      # deferred finalizer consumes markers and writes the audit -> synchronous path must not duplicate audit.
      order2 = create(:order, user: nil, buyer_email: "sync-vs-def-redacted@example.test", event: create(:event, :past))
      req2 = create_verified_guest_deletion(order: order2, email: "sync-vs-def-redacted@example.test")
      allow(EmailService).to receive(:configured?).and_return(false)

      interleaved2 = false
      allow(DataRetention).to receive(:anonymize_message_delivery!).and_wrap_original do |original, delivery, **kwargs|
        written = original.call(delivery, **kwargs)
        if !interleaved2 && delivery.privacy_request_id == req2.id && written
          interleaved2 = true
          PrivacyRequestProcessor.finish_confirmation_cleanup!(PrivacyRequest.find(req2.id), schedule_retry: false)
        end
        written
      end

      PrivacyRequestProcessor.new(req2).execute!(actor: admin)

      expect(interleaved2).to be(true)
      expect(req2.reload).to have_attributes(status: "completed", result: {})
      audits2 = AuditLog.where(action: "privacy_request.executed", auditable: req2).order(:id).to_a
      expect(audits2.size).to eq(1)
      expect(audits2.sole.metadata["redacted_delivery_ids"]).to eq([MessageDelivery.find_by!(privacy_request_id: req2.id).id])
    end
  end

  describe "Issue 3: persisted executed state stays partially_completed until final audit commits, with truthful confirmation copy and consistent Admin API reads", type: :request do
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

    it "never publishes completed before final audit commits on synchronous path (including Admin API reads and ordinary audit failure) while still sending completed email copy" do
      buyer = create(:user, email: "truthful-sync@example.test", first_name: "Koa", last_name: "Diaz")
      create(:order, user: buyer, buyer_email: buyer.email, buyer_name: "Koa Diaz", event: create(:event, :past))
      privacy_request = PrivacyRequest.create!(
        kind: "deletion",
        user: buyer,
        requester_email: buyer.email,
        status: "verified",
        verified_at: Time.current,
        verified_by: admin
      )

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_truthful_sync_key")
      allow(HTTParty::ConnectionAdapter).to receive(:call).and_return(http)
      sent_payloads = []
      allow(http).to receive(:request) do |req|
        sent_payloads << JSON.parse(req.body)
        provider_response(200, '{"id":"re_truthful_sync_1"}')
      end

      observed_before_handoff = nil
      observed_during_send = nil

      processor = PrivacyRequestProcessor.new(privacy_request)
      allow(processor).to receive(:handoff_deletion_confirmation!).and_wrap_original do |original, **kwargs|
        # Right after external cleanup finishes, BEFORE confirmation handoff and final audit:
        get "/api/v1/admin/privacy_requests/#{privacy_request.id}", headers: auth_headers(admin)
        observed_before_handoff = {
          db_status: PrivacyRequest.find(privacy_request.id).status,
          api_status: response.parsed_body.dig("request", "status"),
          audit_count: AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).count
        }
        original.call(**kwargs)
      end

      allow(MessageDeliveryJob).to receive(:perform_now).and_wrap_original do |original, delivery_id|
        # Right after handoff commits, BEFORE final cleanup/audit:
        get "/api/v1/admin/privacy_requests", headers: auth_headers(admin)
        listed = response.parsed_body.fetch("requests").find { |r| r["id"] == privacy_request.id }
        observed_during_send = {
          db_status: PrivacyRequest.find(privacy_request.id).status,
          api_index_status: listed["status"],
          audit_count: AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).count
        }
        original.call(delivery_id)
      end

      # Also force ordinary audit failure on the first attempt to verify status + audit roll back together.
      audit_attempts = 0
      allow(AuditLogger).to receive(:record!).and_wrap_original do |original, **attributes|
        if attributes[:action] == "privacy_request.executed"
          audit_attempts += 1
          raise AuditLogger::WriteError, "transient audit failure" if audit_attempts == 1
        end
        original.call(**attributes)
      end

      expect { processor.execute!(actor: admin) }.to raise_error(AuditLogger::WriteError)

      expect(observed_before_handoff).to eq(db_status: "partially_completed", api_status: "partially_completed", audit_count: 0)
      expect(observed_during_send).to eq(db_status: "partially_completed", api_index_status: "partially_completed", audit_count: 0)

      # Confirmation email STILL used the completed wording because all actual obligations were resolved.
      expect(sent_payloads.size).to eq(1)
      expect(sent_payloads.sole["subject"]).to eq("Your HåfaPass privacy request is complete")
      expect(sent_payloads.sole["html"]).not_to include("Some information still needs to be removed")

      # After ordinary audit failure, Admin API still sees partially_completed and 0 audits.
      get "/api/v1/admin/privacy_requests/#{privacy_request.id}", headers: auth_headers(admin)
      expect(response.parsed_body.dig("request", "status")).to eq("partially_completed")
      expect(AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).count).to eq(0)

      # Recovery commits completed status + final audit atomically together.
      PrivacyRequestConfirmationCleanupJob.perform_now(privacy_request.id)

      get "/api/v1/admin/privacy_requests/#{privacy_request.id}", headers: auth_headers(admin)
      expect(response.parsed_body.dig("request", "status")).to eq("completed")
      expect(response.parsed_body.dig("request", "result")).to eq({})
      expect(AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).count).to eq(1)
    end

    it "never publishes completed during recovery confirmation handoff before final audit commits, while still rendering completed copy when all obligations are resolved" do
      guest_email = "truthful-recovery@example.test"
      guest_order = create(:order, user: nil, buyer_email: guest_email, buyer_name: "Guest Rec", event: create(:event, :past))
      privacy_request = create_verified_guest_deletion(order: guest_order, email: guest_email)

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_truthful_recovery_key")
      allow(HTTParty::ConnectionAdapter).to receive(:call).and_return(http)
      sent_payloads = []
      allow(http).to receive(:request) do |req|
        sent_payloads << JSON.parse(req.body)
        provider_response(200, '{"id":"re_truthful_recovery_1"}')
      end

      # Simulate process interruption right before confirmation handoff.
      processor = PrivacyRequestProcessor.new(privacy_request)
      allow(processor).to receive(:handoff_deletion_confirmation!).and_raise(RuntimeError, "process interrupted")
      expect { processor.execute!(actor: admin) }.to raise_error(RuntimeError)

      observed_during_recovery_send = nil
      allow(MessageDeliveryJob).to receive(:perform_now).and_wrap_original do |original, delivery_id|
        get "/api/v1/admin/privacy_requests/#{privacy_request.id}", headers: auth_headers(admin)
        observed_during_recovery_send = {
          db_status: PrivacyRequest.find(privacy_request.id).status,
          api_status: response.parsed_body.dig("request", "status"),
          audit_count: AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).count
        }
        original.call(delivery_id)
      end

      RuntimeRecoveryJob.perform_now
      sq_job = SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob")
        .where("arguments::jsonb -> 'arguments' = ?::jsonb", [privacy_request.id].to_json).sole
      PrivacyRequestConfirmationCleanupJob.perform_now(*sq_job.arguments.fetch("arguments"))
      sq_job.update!(finished_at: Time.current)

      expect(observed_during_recovery_send).to eq(db_status: "partially_completed", api_status: "partially_completed", audit_count: 0)
      expect(sent_payloads.size).to eq(1)
      expect(sent_payloads.sole["subject"]).to eq("Your HåfaPass privacy request is complete")

      get "/api/v1/admin/privacy_requests/#{privacy_request.id}", headers: auth_headers(admin)
      expect(response.parsed_body.dig("request", "status")).to eq("completed")
      expect(AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).count).to eq(1)
    end

    it "retains explicit manual follow-up and consistent partially_completed Admin API reads when confirmation is missing or interrupted" do
      guest_email = "truthful-missing-confirm@example.test"
      guest_order = create(:order, user: nil, buyer_email: guest_email, buyer_name: "Guest Missing", event: create(:event, :past))
      privacy_request = create_verified_guest_deletion(order: guest_order, email: guest_email)

      allow(EmailService).to receive(:send_privacy_request_confirmation_async)
        .and_raise(ActiveRecord::StatementInvalid, "simulated delivery creation outage")

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      get "/api/v1/admin/privacy_requests/#{privacy_request.id}", headers: auth_headers(admin)
      expect(response.parsed_body.dig("request", "status")).to eq("partially_completed")
      expect(response.parsed_body.dig("request", "result")).to eq("manual_steps" => ["Confirmation email"])
      expect(AuditLog.where(action: "privacy_request.executed", auditable: privacy_request).count).to eq(1)
    end
  end

  describe "Issue 4: durable safe bounce classification across redaction and interruption before receipt settlement" do
    let(:event_record) { create(:event, :past) }

    def bounce_event(email_id:, bounce_type:, at:, message:, subtype: nil)
      bounce = { "type" => bounce_type, "message" => message }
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

    it "preserves transient classification (without diagnostics) across interruption after insert on an already-redacted delivery so reconcile_for! + delivered settles" do
      t1 = Time.utc(2026, 12, 4, 14, 0, 0)
      t2 = Time.utc(2026, 12, 4, 14, 5, 0)
      secret_diag = "452 4.2.2 Mailbox full for secret-transient@example.test"

      delivery = create(:message_delivery, event: event_record, provider: "resend",
        provider_id: "re_redacted_interrupted_transient", recipient: "deleted@privacy.invalid", status: :sent,
        content_replay_blocked_at: 1.hour.ago, content_replay_block_reason: "privacy_redacted")

      allow(Sentry).to receive(:capture_exception)
      allow_any_instance_of(MessageProviderEventProcessor).to receive(:process_receipt!)
        .and_raise(RuntimeError, "worker crashed right after insert for #{secret_diag}")

      expect do
        MessageProviderEventProcessor.call(
          provider_event_id: "evt_redacted_interrupted_transient",
          event: bounce_event(email_id: delivery.provider_id, bounce_type: "Transient", at: t1, message: secret_diag)
        )
      end.to raise_error(RuntimeError)

      receipt = MessageProviderEvent.find_by!(provider: "resend", provider_event_id: "evt_redacted_interrupted_transient")
      expect(receipt.processed_at).to be_nil
      expect(receipt.processing_error).to be_nil
      expect(receipt.provider_message_id).to eq(delivery.provider_id)
      expect(receipt.payload.to_json).not_to include("Mailbox full", "secret-transient@example.test", "452")
      expect(receipt.payload).to eq("bounce" => { "type" => "Transient" })

      # Normal reconciliation processes the receipt, applies transient bounce, and wipes receipt payload to {}.
      allow_any_instance_of(MessageProviderEventProcessor).to receive(:process_receipt!).and_call_original
      MessageProviderEventProcessor.reconcile_for!(delivery.reload)

      expect(receipt.reload.processed_at).to be_present
      expect(receipt.payload).to eq({})
      expect(receipt.processing_error).to be_nil
      expect(delivery.reload).to be_bounced
      expect(delivery.last_error).to be_nil
      expect(delivery.metadata["bounce_classification"]).to eq("transient")

      # Subsequent delivered event settles cleanly!
      MessageProviderEventProcessor.call(
        provider_event_id: "evt_redacted_interrupted_transient_delivered",
        event: delivered_event(email_id: delivery.provider_id, at: t2)
      )
      expect(delivery.reload).to be_delivered
      expect(delivery.delivered_at).to be_within(1.second).of(t2)
    end

    it "keeps a definitive bounce terminal after a redacted receipt retains only the invalid-address marker" do
      t1 = Time.utc(2026, 12, 4, 14, 10, 0)
      t2 = Time.utc(2026, 12, 4, 14, 15, 0)
      secret_diag = "550 5.1.1 User unknown secret-hard@example.test"

      delivery = create(:message_delivery, event: event_record, provider: "resend",
        provider_id: "re_redacted_interrupted_hard", recipient: "deleted@privacy.invalid", status: :sent,
        content_replay_blocked_at: 1.hour.ago, content_replay_block_reason: "privacy_redacted")

      allow(Sentry).to receive(:capture_exception)
      allow_any_instance_of(MessageProviderEventProcessor).to receive(:process_receipt!)
        .and_raise(RuntimeError, "worker crashed after insert")

      expect do
        MessageProviderEventProcessor.call(
          provider_event_id: "evt_redacted_interrupted_hard",
          event: bounce_event(email_id: delivery.provider_id, bounce_type: "Permanent", subtype: "NoEmail", at: t1, message: secret_diag)
        )
      end.to raise_error(RuntimeError)

      receipt = MessageProviderEvent.find_by!(provider: "resend", provider_event_id: "evt_redacted_interrupted_hard")
      expect(receipt.processed_at).to be_nil
      expect(receipt.processing_error).to be_nil
      expect(receipt.payload).to eq("bounce" => { "type" => "Permanent", "subType" => "NoEmail" })

      allow_any_instance_of(MessageProviderEventProcessor).to receive(:process_receipt!).and_call_original
      MessageProviderEventProcessor.reconcile_for!(delivery.reload)

      expect(receipt.reload.processed_at).to be_present
      expect(receipt.payload).to eq({})
      expect(delivery.reload).to be_bounced
      expect(delivery.metadata).to include("bounce_classification" => "definitive", "provider_address_invalid" => true)

      # Subsequent delivered event must NOT override definitive bounce.
      MessageProviderEventProcessor.call(
        provider_event_id: "evt_redacted_interrupted_hard_delivered",
        event: delivered_event(email_id: delivery.provider_id, at: t2)
      )
      expect(delivery.reload).to be_bounced
      expect(delivery.delivered_at).to be_nil
    end

    it "preserves transient vs definitive classification when redaction runs AFTER unprocessed receipt insertion" do
      t1 = Time.utc(2026, 12, 4, 15, 0, 0)
      t2 = Time.utc(2026, 12, 4, 15, 5, 0)
      order = create(:order, completed_at: 8.years.ago, buyer_email: "after-insert-transient@example.test", event: event_record)
      delivery = create(:message_delivery, order: order, event: event_record, provider: "resend",
        provider_id: "re_after_insert_transient", recipient: order.buyer_email, status: :sent)

      receipt = MessageProviderEvent.create!(
        message_delivery: delivery,
        provider: "resend",
        provider_event_id: "evt_after_insert_transient",
        provider_message_id: delivery.provider_id,
        event_type: "email.bounced",
        occurred_at: t1,
        received_at: t1,
        processed_at: nil,
        processing_error: "temporary failure for after-insert-transient@example.test",
        payload: { "bounce" => { "type" => "Transient", "message" => "Temp full for after-insert-transient@example.test" } }
      )

      DataRetention.anonymize_order!(order)

      receipt.reload
      expect(receipt.processing_error).to be_nil
      expect(receipt.payload.to_json).not_to include("Temp full", "after-insert-transient@example.test")
      expect(receipt.payload).to eq("bounce" => { "type" => "Transient" })

      MessageProviderEventProcessor.reconcile_for!(delivery.reload)
      expect(receipt.reload.processed_at).to be_present
      expect(receipt.payload).to eq({})
      expect(delivery.reload).to be_bounced
      expect(delivery.metadata["bounce_classification"]).to eq("transient")

      MessageProviderEventProcessor.call(
        provider_event_id: "evt_after_insert_transient_delivered",
        event: delivered_event(email_id: delivery.provider_id, at: t2)
      )
      expect(delivery.reload).to be_delivered

      # Definitive bounce redacted after insertion stays terminal.
      hard_order = create(:order, completed_at: 8.years.ago, buyer_email: "after-insert-hard@example.test", event: event_record)
      hard_delivery = create(:message_delivery, order: hard_order, event: event_record, provider: "resend",
        provider_id: "re_after_insert_hard", recipient: hard_order.buyer_email, status: :sent)
      hard_receipt = MessageProviderEvent.create!(
        message_delivery: hard_delivery,
        provider: "resend",
        provider_event_id: "evt_after_insert_hard",
        provider_message_id: hard_delivery.provider_id,
        event_type: "email.bounced",
        occurred_at: t1,
        received_at: t1,
        processed_at: nil,
        payload: { "bounce" => { "type" => "Permanent", "message" => "Hard bounce for after-insert-hard@example.test" } }
      )

      DataRetention.anonymize_order!(hard_order)
      expect(hard_receipt.reload.payload).to eq({})

      MessageProviderEventProcessor.reconcile_for!(hard_delivery.reload)
      expect(hard_delivery.reload).to be_bounced
      expect(hard_delivery.metadata["bounce_classification"]).to eq("definitive")

      MessageProviderEventProcessor.call(
        provider_event_id: "evt_after_insert_hard_delivered",
        event: delivered_event(email_id: hard_delivery.provider_id, at: t2)
      )
      expect(hard_delivery.reload).to be_bounced
    end

    it "preserves existing waitlist offer behavior for transient bounce -> delivered versus definitive bounce" do
      t1 = Time.utc(2026, 12, 4, 16, 0, 0)
      t2 = Time.utc(2026, 12, 4, 16, 5, 0)
      live_event = create(:event)
      ticket_type = create(:ticket_type, event: live_event)

      # Transient bounce leaves waitlist offer active with UNCONFIRMED, then delivered clears it.
      transient_entry = WaitlistEntry.create!(event: live_event, ticket_type: ticket_type,
        email: "waitlist-transient@example.test", status: :offered, expires_at: 2.hours.from_now)
      transient_offer = WaitlistOffer.create!(waitlist_entry: transient_entry, event: live_event,
        ticket_type: ticket_type, quantity: 1, unit_price_cents: 1500, status: :offered,
        expires_at: 2.hours.from_now)
      transient_delivery = create(:message_delivery, event: live_event, provider: "resend",
        provider_id: "re_waitlist_transient_1", template: "waitlist_offer",
        recipient: transient_entry.email, status: :sent,
        metadata: { "waitlist_offer_id" => transient_offer.id, "waitlist_entry_id" => transient_entry.id })

      MessageProviderEventProcessor.call(
        provider_event_id: "evt_waitlist_transient_1",
        event: bounce_event(email_id: transient_delivery.provider_id, bounce_type: "Transient", at: t1,
          message: "Temporary deferral")
      )
      expect(transient_offer.reload).to be_offered
      expect(transient_entry.reload.delivery_failure).to eq(WaitlistDelivery::UNCONFIRMED)

      MessageProviderEventProcessor.call(
        provider_event_id: "evt_waitlist_transient_delivered",
        event: delivered_event(email_id: transient_delivery.provider_id, at: t2)
      )
      expect(transient_delivery.reload).to be_delivered
      expect(transient_offer.reload).to be_offered
      expect(transient_entry.reload.delivery_failure).to be_nil

      # Definitive bounce cancels waitlist offer and returns entry to waiting.
      hard_entry = WaitlistEntry.create!(event: live_event, ticket_type: ticket_type,
        email: "waitlist-hard@example.test", status: :offered, expires_at: 2.hours.from_now)
      hard_offer = WaitlistOffer.create!(waitlist_entry: hard_entry, event: live_event,
        ticket_type: ticket_type, quantity: 1, unit_price_cents: 1500, status: :offered,
        expires_at: 2.hours.from_now)
      hard_delivery = create(:message_delivery, event: live_event, provider: "resend",
        provider_id: "re_waitlist_hard_1", template: "waitlist_offer",
        recipient: hard_entry.email, status: :sent,
        metadata: { "waitlist_offer_id" => hard_offer.id, "waitlist_entry_id" => hard_entry.id })

      MessageProviderEventProcessor.call(
        provider_event_id: "evt_waitlist_hard_1",
        event: bounce_event(email_id: hard_delivery.provider_id, bounce_type: "Permanent", subtype: "NoEmail",
          at: t1, message: "550 User unknown")
      )
      expect(hard_offer.reload).to be_cancelled
      expect(hard_entry.reload).to be_waiting
    end
  end
end

RSpec.describe "Phase 1 p1.03 Issue 5 concurrency proof (two-connection)", :non_transactional do
  self.use_transactional_tests = false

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
        site_settings
      RESTART IDENTITY CASCADE
    SQL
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

  it "creates at most one eligible cleanup job when direct delayed enqueue races RuntimeRecoveryJob sweep (both orders) and retains old-worker retry scope" do
    admin = create(:user, :admin)

    # Interleaving A: Sweep holds per-request recovery lock while direct delayed enqueue waits -> total jobs = 1.
    # Interleaving B: Direct delayed enqueue holds per-request recovery lock while sweep waits -> total jobs = 1.
    [:sweep_first, :direct_first].each do |order_mode|
      req = create_pending_privacy_request(admin: admin, label: order_mode.to_s)
      first_entered = Queue.new
      peer_pid_q = Queue.new
      second_started = Queue.new
      outcomes = Queue.new
      observed_wait = false
      first_holder = nil
      holder_mutex = Mutex.new

      allow_any_instance_of(RuntimeRecoveryJob).to receive(:acquire_privacy_cleanup_recovery_lock!).and_wrap_original do |original, req_id|
        res = original.call(req_id)
        if req_id == req.id
          am_first = holder_mutex.synchronize do
            if first_holder.nil?
              first_holder = Thread.current
              true
            else
              false
            end
          end
          if am_first
            first_entered << true
            peer_pid = Timeout.timeout(5) { peer_pid_q.pop }
            Timeout.timeout(5) do
              loop do
                wait_type = ActiveRecord::Base.connection.select_value(
                  "SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(peer_pid)}"
                )
                if wait_type == "Lock"
                  observed_wait = true
                  break
                end
                sleep 0.01
              end
            end
          end
        end
        res
      end

      run_direct = lambda do
        PrivacyRequestProcessor.new(req).send(
          :mark_confirmation_cleanup_pending!,
          schedule_retry: true
        )
      end
      run_sweep = lambda do
        RuntimeRecoveryJob.new.send(:recover_privacy_confirmation_cleanups)
      end

      first_work, second_work = order_mode == :sweep_first ? [run_sweep, run_direct] : [run_direct, run_sweep]

      t1 = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |conn|
          conn.execute("SET lock_timeout = '5000ms'")
          first_work.call
          outcomes << [:first, :ok]
        rescue StandardError => err
          outcomes << [:first, err]
        ensure
          conn.execute("SET lock_timeout = DEFAULT")
        end
      end

      t2 = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |conn|
          conn.execute("SET lock_timeout = '5000ms'")
          Timeout.timeout(5) { first_entered.pop }
          peer_pid_q << conn.select_value("SELECT pg_backend_pid()")
          second_started << true
          second_work.call
          outcomes << [:second, :ok]
        rescue StandardError => err
          outcomes << [:second, err]
        ensure
          conn.execute("SET lock_timeout = DEFAULT")
        end
      end

      Timeout.timeout(10) do
        second_started.pop
        t1.join
        t2.join
      end

      results = 2.times.map { outcomes.pop }
      expect(results.map(&:last)).to eq([:ok, :ok])
      expect(observed_wait).to be(true), "Expected second worker to contend on per-request lock in #{order_mode}"

      jobs = SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob")
        .where("arguments::jsonb -> 'arguments' = ?::jsonb", [req.id].to_json)
      expect(jobs.count).to eq(1), "Expected exactly 1 job in #{order_mode}, got #{jobs.count}"
    ensure
      [t1, t2].compact.each do |thr|
        thr.kill if thr.alive?
        thr.join
      end
    end

    # Old-worker failure is retried once (no duplicate created) and unrelated failures stay untouched.
    allow_any_instance_of(RuntimeRecoveryJob).to receive(:acquire_privacy_cleanup_recovery_lock!).and_call_original

    req_old_worker = create_pending_privacy_request(admin: admin, label: "old-worker-direct")
    old_aj = PrivacyRequestConfirmationCleanupJob.perform_later(req_old_worker.id)
    old_sq_job = SolidQueue::Job.find_by!(active_job_id: old_aj.job_id)
    old_sq_job.ready_execution.destroy!
    old_sq_job.failed_with(ActiveJob::UnknownJobClassError.new("uninitialized constant PrivacyRequestConfirmationCleanupJob"))

    req_unrelated = create_pending_privacy_request(admin: admin, label: "unrelated-direct")
    unrelated_aj = PrivacyRequestConfirmationCleanupJob.perform_later(req_unrelated.id)
    unrelated_sq_job = SolidQueue::Job.find_by!(active_job_id: unrelated_aj.job_id)
    unrelated_sq_job.ready_execution.destroy!
    unrelated_sq_job.failed_with(RuntimeError.new("unrelated bug"))

    RuntimeRecoveryJob.enqueue_privacy_confirmation_cleanup!(req_old_worker.id, wait_until: 5.seconds.from_now)
    RuntimeRecoveryJob.enqueue_privacy_confirmation_cleanup!(req_unrelated.id, wait_until: 5.seconds.from_now)

    expect(old_sq_job.reload.failed_execution).to be_nil
    expect(old_sq_job.ready_execution).to be_present
    expect(
      SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob")
        .where("arguments::jsonb -> 'arguments' = ?::jsonb", [req_old_worker.id].to_json).count
    ).to eq(1)

    expect(unrelated_sq_job.reload.failed_execution).to be_present
    expect(
      SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob")
        .where("arguments::jsonb -> 'arguments' = ?::jsonb", [req_unrelated.id].to_json).count
    ).to eq(1)
  end
end
