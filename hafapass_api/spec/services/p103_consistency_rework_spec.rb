# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Phase 1 p1.03 consistency rework regressions", :webmock do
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

  describe "Finding 1: distinct protected partial audit phase across crash-before-handoff, repeated held recovery, release, and completion" do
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

    it "records one distinct protected execution audit while held after crash-before-handoff, does not duplicate on repeated recovery, completes with distinct confirmation_cleanup phase after release, and is idempotent on repeat" do
      held_email = "finding1-crash-held@example.test"
      order = create(:order, user: nil, buyer_email: held_email, buyer_name: "Crash Held Guest", event: create(:event, :past))
      req = create_verified_guest_deletion(order: order, email: held_email)

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_f1_phase_key")
      allow(HTTParty::ConnectionAdapter).to receive(:call).and_return(http)
      sent_count = 0
      allow(http).to receive(:request) do |_req|
        sent_count += 1
        provider_response(200, %({"id":"re_f1_sent_#{sent_count}"}))
      end

      # Simulate crash right after irrevocable DB commit, before confirmation handoff.
      processor = PrivacyRequestProcessor.new(req)
      allow(processor).to receive(:handoff_deletion_confirmation!).and_raise(RuntimeError, "simulated crash before handoff")

      expect { processor.execute!(actor: admin) }.to raise_error(RuntimeError, /simulated crash before handoff/)
      expect(order.reload.buyer_email).to end_with("@privacy.invalid")
      expect(req.reload.result["confirmation_handoff_pending"]).to be(true)
      expect(req.result["execution_audit_pending"]).to be(true)
      expect(AuditLog.where(action: "privacy_request.executed", auditable: req)).to be_empty

      # Place legal hold after DB commit and before recovery.
      hold = LegalHold.place!(
        scope_type: "buyer_email",
        scope_value: held_email,
        reason: "Hold placed after crash before handoff",
        actor: admin
      )

      # Recovery #1 while held (after handoff lease expires) writes ONE distinct protected execution audit.
      travel(PrivacyRequestProcessor::CONFIRMATION_HANDOFF_LEASE + 5.seconds) do
        RuntimeRecoveryJob.perform_now
        sq_jobs = SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob", finished_at: nil)
          .where("arguments::jsonb -> 'arguments' = ?::jsonb", [req.id].to_json)
        expect(sq_jobs.count).to eq(1)
        sq_job = sq_jobs.sole
        sq_job.ready_execution.destroy!
        PrivacyRequestConfirmationCleanupJob.perform_now(req.id)
        sq_job.update!(finished_at: Time.current)

        audits = AuditLog.where(action: "privacy_request.executed", auditable: req).order(:id).to_a
        expect(audits.size).to eq(1)
        expect(audits.first.metadata).to include(
          "kind" => "deletion",
          "status" => "partially_completed",
          "phase" => "protected_execution",
          "protected_by_legal_hold" => true,
          "hold_reason" => "legal_hold",
          "order_count" => 1
        )
        expect(audits.first.metadata["phase"]).not_to eq("confirmation_cleanup")

        # Recovery #2 and #3 while STILL held produce zero extra jobs and zero duplicate audits.
        2.times do
          RuntimeRecoveryJob.perform_now
          PrivacyRequestProcessor.finish_confirmation_cleanup!(req.reload, schedule_retry: false)
        end
        expect(
          SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob", finished_at: nil)
            .where("arguments::jsonb -> 'arguments' = ?::jsonb", [req.id].to_json).count
        ).to eq(0)
        expect(AuditLog.where(action: "privacy_request.executed", auditable: req).count).to eq(1)
        expect(req.reload.requester_email).to eq(held_email)
        expect(req.status).to eq("partially_completed")

        # Release the hold -> recovery runs, completes confirmation handoff/redaction, and records
        # ONE distinct confirmation_cleanup completion audit without dropping or mutating prior evidence.
        hold.release!(actor: admin)
        RuntimeRecoveryJob.perform_now
        post_release_jobs = SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob", finished_at: nil)
          .where("arguments::jsonb -> 'arguments' = ?::jsonb", [req.id].to_json)
        expect(post_release_jobs.count).to eq(1)
        release_job = post_release_jobs.sole
        release_job.ready_execution.destroy!
        PrivacyRequestConfirmationCleanupJob.perform_now(req.id)
        release_job.update!(finished_at: Time.current)

        expect(req.reload).to have_attributes(
          status: "completed",
          requester_email: "deleted+request-#{req.id}@privacy.invalid",
          result: {}
        )
        confirmation = MessageDelivery.find_by!(idempotency_key: "privacy-confirmation/#{req.id}")
        expect(confirmation.recipient).to eq("deleted@privacy.invalid")
        expect(sent_count).to eq(1)

        final_audits = AuditLog.where(action: "privacy_request.executed", auditable: req).order(:id).to_a
        expect(final_audits.size).to eq(2)
        expect(final_audits.first.metadata).to include(
          "phase" => "protected_execution",
          "status" => "partially_completed",
          "protected_by_legal_hold" => true,
          "hold_reason" => "legal_hold"
        )
        expect(final_audits.second.metadata).to include(
          "phase" => "confirmation_cleanup",
          "status" => "completed",
          "redacted_delivery_ids" => [confirmation.id],
          "order_count" => 1
        )
        expect(final_audits.second.metadata["protected_by_legal_hold"]).to be_nil

        # Repeat recovery after normal completion -> no-op, zero extra audits, zero extra sends.
        RuntimeRecoveryJob.perform_now
        repeat_outcome = PrivacyRequestProcessor.finish_confirmation_cleanup!(req.reload, schedule_retry: false)
        expect(repeat_outcome[:status]).to eq(:already_settled)
        expect(AuditLog.where(action: "privacy_request.executed", auditable: req).count).to eq(2)
        expect(sent_count).to eq(1)
      end
    end

    it "records protected_confirmation_cleanup when held after synchronous audit during cleanup, does not duplicate while held, then finishes with confirmation_cleanup on release" do
      held_email = "finding1-cleanup-held@example.test"
      order = create(:order, user: nil, buyer_email: held_email, buyer_name: "Cleanup Held Guest", event: create(:event, :past))
      req = PrivacyRequest.create!(
        kind: "deletion",
        order: order,
        requester_email: "deleted+request-cleanup-held@privacy.invalid",
        status: "partially_completed",
        verified_at: 20.minutes.ago,
        verified_by: admin,
        executed_at: 10.minutes.ago,
        executed_by: admin,
        guest_challenge_passed_at: 20.minutes.ago,
        result: {
          "manual_steps" => [PrivacyRequestProcessor::CONFIRMATION_CLEANUP_MANUAL_STEP],
          "confirmation_cleanup_pending" => true
        }
      )
      confirmation = create(:message_delivery,
        privacy_request: req,
        order: nil,
        event: nil,
        template: "privacy_request_confirmation",
        recipient: held_email,
        provider: "resend",
        provider_id: "re_f1_cleanup_held",
        status: :delivered,
        sent_at: 9.minutes.ago,
        delivered_at: 8.minutes.ago,
        outbound_payload: { "to" => held_email, "subject" => "Done", "html" => "<p>Done</p>" },
        outbound_wire_body: %({"to":"#{held_email}","subject":"Done","html":"<p>Done</p>"}),
        wire_body_digest: Digest::SHA256.hexdigest(%({"to":"#{held_email}","subject":"Done","html":"<p>Done</p>"})))
      req.update!(result: req.result.merge("pending_confirmation_redaction_delivery_ids" => [confirmation.id]))

      # Initial synchronous execution audit (unphased) already exists.
      AuditLogger.record!(
        action: "privacy_request.executed",
        auditable: req,
        actor: admin,
        metadata: {
          kind: "deletion",
          status: "partially_completed",
          order_count: 1,
          manual_steps: [PrivacyRequestProcessor::CONFIRMATION_CLEANUP_MANUAL_STEP],
          pending_confirmation_redaction_delivery_ids: [confirmation.id]
        }
      )

      hold = LegalHold.place!(
        scope_type: "order",
        scope_value: order.id.to_s,
        reason: "Hold placed during confirmation cleanup",
        actor: admin
      )

      # Held recovery writes ONE distinct protected_confirmation_cleanup audit and suppresses repeats.
      2.times { PrivacyRequestProcessor.finish_confirmation_cleanup!(req.reload, schedule_retry: false) }
      RuntimeRecoveryJob.perform_now
      expect(
        SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob", finished_at: nil)
          .where("arguments::jsonb -> 'arguments' = ?::jsonb", [req.id].to_json).count
      ).to eq(0)

      audits = AuditLog.where(action: "privacy_request.executed", auditable: req).order(:id).to_a
      expect(audits.size).to eq(2)
      expect(audits.second.metadata).to include(
        "phase" => "protected_confirmation_cleanup",
        "status" => "partially_completed",
        "protected_by_legal_hold" => true,
        "hold_reason" => "legal_hold"
      )

      # Release hold -> normal completion writes ONE confirmation_cleanup audit and redacts confirmation.
      hold.release!(actor: admin)
      PrivacyRequestProcessor.finish_confirmation_cleanup!(req.reload, schedule_retry: false)
      expect(req.reload).to have_attributes(status: "completed", result: {})
      expect(confirmation.reload.recipient).to eq("deleted@privacy.invalid")

      final_audits = AuditLog.where(action: "privacy_request.executed", auditable: req).order(:id).to_a
      expect(final_audits.size).to eq(3)
      expect(final_audits.map { |a| a.metadata["phase"] }).to eq([nil, "protected_confirmation_cleanup", "confirmation_cleanup"])
      expect(final_audits.last.metadata).to include("status" => "completed", "redacted_delivery_ids" => [confirmation.id])

      # Repeat after completion is a no-op.
      expect(PrivacyRequestProcessor.finish_confirmation_cleanup!(req.reload, schedule_retry: false)[:status]).to eq(:already_settled)
      expect(AuditLog.where(action: "privacy_request.executed", auditable: req).count).to eq(3)
    end
  end

  describe "Finding 2 & CR 4799773009 & CR 4799773060: recovery sweep starvation, malformed lease timestamp, and exhausted cleanup retry" do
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

    it "does not starve later eligible requests behind >50 earlier held-and-audited rows and recovers a held row once released" do
      held_org = create(:organization)
      held_event = create(:event, :past, organization: held_org)
      hold = LegalHold.place!(
        scope_type: "organization",
        scope_value: held_org.id.to_s,
        reason: "Hold covering 55 earlier deletion requests",
        actor: admin
      )

      held_order = create(:order, user: nil, buyer_email: "deleted+held@privacy.invalid", event: held_event)
      held_requests = 55.times.map do |i|
        req = PrivacyRequest.create!(
          kind: "deletion",
          order: held_order,
          requester_email: "held-prefix-#{i}@example.test",
          status: "partially_completed",
          verified_at: 20.minutes.ago,
          verified_by: admin,
          executed_at: 15.minutes.ago,
          executed_by: admin,
          guest_challenge_passed_at: 20.minutes.ago,
          result: {
            "order_count" => 1,
            "confirmation_handoff_pending" => true,
            "confirmation_handoff_lease_expires_at" => 5.minutes.ago.iso8601,
            "execution_audit_pending" => true
          }
        )
        AuditLogger.record!(
          action: "privacy_request.executed",
          auditable: req,
          actor: admin,
          metadata: {
            kind: "deletion",
            status: "partially_completed",
            phase: "protected_execution",
            protected_by_legal_hold: true,
            hold_reason: "legal_hold",
            order_count: 1
          }
        )
        req
      end

      unrelated_event = create(:event, :past)
      unrelated_order = create(:order, user: nil, buyer_email: "deleted+eligible@privacy.invalid", event: unrelated_event)
      eligible_req = PrivacyRequest.create!(
        kind: "deletion",
        order: unrelated_order,
        requester_email: "eligible-after-prefix@example.test",
        status: "partially_completed",
        verified_at: 20.minutes.ago,
        verified_by: admin,
        executed_at: 15.minutes.ago,
        executed_by: admin,
        guest_challenge_passed_at: 20.minutes.ago,
        result: {
          "order_count" => 1,
          "confirmation_cleanup_pending" => true,
          "execution_audit_pending" => true
        }
      )

      RuntimeRecoveryJob.perform_now

      enqueued_args = SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob", finished_at: nil)
        .pluck(:arguments).map { |args| args["arguments"] }
      expect(enqueued_args).to eq([[eligible_req.id]])

      # Release the hold -> earlier held requests are now recovered (bounded by BATCH_SIZE = 50).
      hold.release!(actor: admin)
      RuntimeRecoveryJob.perform_now

      enqueued_ids = SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob", finished_at: nil)
        .pluck(:arguments).map { |args| args["arguments"].first }
      expect(enqueued_ids).to include(eligible_req.id, held_requests.first.id)
      expect(enqueued_ids.size).to eq(1 + RuntimeRecoveryJob::BATCH_SIZE)
    end

    it "makes progress across >50 earlier Ruby-ineligible rows (active future handoff leases / unresolved money) across bounded keyset sweeps" do
      # Stub small scan budget to prove cross-sweep keyset progress too.
      stub_const("RuntimeRecoveryJob::PRIVACY_CLEANUP_MAX_SCAN_BATCHES", 1)

      future_event = create(:event, :past)
      future_order = create(:order, user: nil, buyer_email: "deleted+future@privacy.invalid", event: future_event)
      55.times do |i|
        PrivacyRequest.create!(
          kind: "deletion",
          order: future_order,
          requester_email: "future-lease-#{i}@example.test",
          status: "partially_completed",
          verified_at: 5.minutes.ago,
          verified_by: admin,
          executed_at: 1.minute.ago,
          executed_by: admin,
          guest_challenge_passed_at: 5.minutes.ago,
          result: {
            "order_count" => 1,
            "confirmation_handoff_pending" => true,
            "confirmation_handoff_lease_expires_at" => 10.minutes.from_now.iso8601,
            "execution_audit_pending" => true
          }
        )
      end

      eligible_order = create(:order, user: nil, buyer_email: "deleted+after-future@privacy.invalid", event: future_event)
      eligible_req = PrivacyRequest.create!(
        kind: "deletion",
        order: eligible_order,
        requester_email: "eligible-after-future@example.test",
        status: "partially_completed",
        verified_at: 20.minutes.ago,
        verified_by: admin,
        executed_at: 15.minutes.ago,
        executed_by: admin,
        guest_challenge_passed_at: 20.minutes.ago,
        result: {
          "order_count" => 1,
          "confirmation_cleanup_pending" => true,
          "execution_audit_pending" => true
        }
      )

      # Sweep 1 scans first 50 future-leased rows and advances keyset cursor; sweep 2 picks up #56!
      2.times { RuntimeRecoveryJob.perform_now }

      enqueued_args = SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob", finished_at: nil)
        .pluck(:arguments).map { |args| args["arguments"] }
      expect(enqueued_args).to eq([[eligible_req.id]])
    end

    it "handles malformed handoff lease timestamps without aborting recovery for other requests or later stages, while valid future leases still block takeover (CR 4799773009)" do
      event = create(:event, :past)
      malformed_req = PrivacyRequest.create!(
        kind: "deletion",
        order: create(:order, user: nil, buyer_email: "deleted+malformed@privacy.invalid", event: event),
        requester_email: "malformed-lease@example.test",
        status: "partially_completed",
        verified_at: 20.minutes.ago,
        verified_by: admin,
        executed_at: 15.minutes.ago,
        executed_by: admin,
        guest_challenge_passed_at: 20.minutes.ago,
        result: {
          "order_count" => 1,
          "confirmation_handoff_pending" => true,
          "confirmation_handoff_lease_expires_at" => "not-a-timestamp",
          "execution_audit_pending" => true
        }
      )
      invalid_calendar_req = PrivacyRequest.create!(
        kind: "deletion",
        order: create(:order, user: nil, buyer_email: "deleted+badcal@privacy.invalid", event: event),
        requester_email: "bad-cal-lease@example.test",
        status: "partially_completed",
        verified_at: 20.minutes.ago,
        verified_by: admin,
        executed_at: 15.minutes.ago,
        executed_by: admin,
        guest_challenge_passed_at: 20.minutes.ago,
        result: {
          "order_count" => 1,
          "confirmation_handoff_pending" => true,
          "confirmation_handoff_lease_expires_at" => "2026-99-99T00:00:00Z",
          "execution_audit_pending" => true
        }
      )
      future_lease_req = PrivacyRequest.create!(
        kind: "deletion",
        order: create(:order, user: nil, buyer_email: "deleted+validfuture@privacy.invalid", event: event),
        requester_email: "valid-future-lease@example.test",
        status: "partially_completed",
        verified_at: 5.minutes.ago,
        verified_by: admin,
        executed_at: 1.minute.ago,
        executed_by: admin,
        guest_challenge_passed_at: 5.minutes.ago,
        result: {
          "order_count" => 1,
          "confirmation_handoff_pending" => true,
          "confirmation_handoff_lease_expires_at" => 5.minutes.from_now.iso8601,
          "execution_audit_pending" => true
        }
      )
      unrelated_req = PrivacyRequest.create!(
        kind: "deletion",
        order: create(:order, user: nil, buyer_email: "deleted+unrelated@privacy.invalid", event: event),
        requester_email: "unrelated-eligible@example.test",
        status: "partially_completed",
        verified_at: 20.minutes.ago,
        verified_by: admin,
        executed_at: 15.minutes.ago,
        executed_by: admin,
        guest_challenge_passed_at: 20.minutes.ago,
        result: {
          "order_count" => 1,
          "confirmation_cleanup_pending" => true,
          "execution_audit_pending" => true
        }
      )
      overdue_reminder = create(:event_reminder, event: event, remind_at: 1.minute.ago)

      expect { RuntimeRecoveryJob.perform_now }.not_to raise_error

      enqueued_ids = SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob", finished_at: nil)
        .pluck(:arguments).map { |args| args["arguments"].first }
      expect(enqueued_ids).to contain_exactly(malformed_req.id, invalid_calendar_req.id, unrelated_req.id)
      expect(enqueued_ids).not_to include(future_lease_req.id)
      # Subsequent stages in RuntimeRecoveryJob#perform still executed!
      expect(SolidQueue::Job.where(class_name: "EventReminderJob").pluck(:arguments).map { |a| a["arguments"].first })
        .to include(overdue_reminder.id)
    end

    it "does not starve unrelated requests behind an exhausted cleanup FailedExecution and settles cleanly when failed_execution.retry runs after audit recovery (CR 4799773060)" do
      event = create(:event, :past)
      exhausted_req = PrivacyRequest.create!(
        kind: "deletion",
        order: create(:order, user: nil, buyer_email: "deleted+exhausted@privacy.invalid", event: event),
        requester_email: "exhausted-cleanup@example.test",
        status: "partially_completed",
        verified_at: 20.minutes.ago,
        verified_by: admin,
        executed_at: 15.minutes.ago,
        executed_by: admin,
        guest_challenge_passed_at: 20.minutes.ago,
        result: {
          "order_count" => 1,
          "confirmation_cleanup_pending" => true,
          "execution_audit_pending" => true
        }
      )
      confirmation = create(:message_delivery,
        privacy_request: exhausted_req,
        order: nil,
        event: nil,
        template: "privacy_request_confirmation",
        recipient: "exhausted-cleanup@example.test",
        provider: "resend",
        provider_id: "re_exhausted_3060",
        status: :delivered,
        sent_at: 14.minutes.ago,
        delivered_at: 13.minutes.ago,
        outbound_payload: { "to" => "exhausted-cleanup@example.test", "subject" => "Done", "html" => "<p>Done</p>" },
        outbound_wire_body: %({"to":"exhausted-cleanup@example.test","subject":"Done","html":"<p>Done</p>"}),
        wire_body_digest: Digest::SHA256.hexdigest(%({"to":"exhausted-cleanup@example.test","subject":"Done","html":"<p>Done</p>"})))
      exhausted_req.update!(result: exhausted_req.result.merge("pending_confirmation_redaction_delivery_ids" => [confirmation.id]))

      # Simulate exhausted audit failure during PrivacyRequestConfirmationCleanupJob -> checkpointed + FailedExecution.
      allow(AuditLogger).to receive(:record!).and_raise(AuditLogger::WriteError, "audit store unavailable")
      aj = PrivacyRequestConfirmationCleanupJob.perform_later(exhausted_req.id)
      sq_job = SolidQueue::Job.find_by!(active_job_id: aj.job_id)
      sq_job.ready_execution.destroy!
      expect { PrivacyRequestProcessor.finish_confirmation_cleanup!(exhausted_req, schedule_retry: false) }
        .to raise_error(AuditLogger::WriteError)
      sq_job.failed_with(AuditLogger::WriteError.new("audit store unavailable"))

      # Unrelated eligible request behind it is NOT starved, while failed execution stays failed (no broad auto-retry).
      unrelated_req = PrivacyRequest.create!(
        kind: "deletion",
        order: create(:order, user: nil, buyer_email: "deleted+after-exhausted@privacy.invalid", event: event),
        requester_email: "after-exhausted@example.test",
        status: "partially_completed",
        verified_at: 20.minutes.ago,
        verified_by: admin,
        executed_at: 15.minutes.ago,
        executed_by: admin,
        guest_challenge_passed_at: 20.minutes.ago,
        result: { "order_count" => 1, "confirmation_cleanup_pending" => true, "execution_audit_pending" => true }
      )
      RuntimeRecoveryJob.perform_now
      expect(sq_job.reload.failed_execution).to be_present
      expect(
        SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob", finished_at: nil)
          .where.not(id: SolidQueue::FailedExecution.select(:job_id))
          .pluck(:arguments).map { |a| a["arguments"].first }
      ).to eq([unrelated_req.id])

      # Once audit store recovers, standard SolidQueue failed_execution.retry cleanly finishes settlement.
      allow(AuditLogger).to receive(:record!).and_call_original
      sq_job.failed_execution.retry
      ready_execution = sq_job.reload.ready_execution
      expect(ready_execution).to be_present
      retried_payload = ready_execution.job.arguments.merge("provider_job_id" => ready_execution.job_id)
      ready_execution.destroy!
      ActiveJob::Base.execute(retried_payload)

      expect(exhausted_req.reload).to have_attributes(
        status: "completed",
        requester_email: "deleted+request-#{exhausted_req.id}@privacy.invalid",
        result: {}
      )
      audit = AuditLog.where(action: "privacy_request.executed", auditable: exhausted_req).sole
      expect(audit.metadata).to include("phase" => "confirmation_cleanup", "status" => "completed", "redacted_delivery_ids" => [confirmation.id])
    end
  end

  describe "Finding 3: receipt rollback followed by concurrent successful redaction preserves disjoint live sets without stale pending IDs or double-counting" do
    it "omits obsolete pending IDs, counts redacted once across audits, and retains error-only durability when another worker commits redaction before finalization" do
      buyer_email = "finding3-overlap-redact@example.test"
      order = create(:order, user: nil, buyer_email: buyer_email, buyer_name: "Overlap Redact", event: create(:event, :past))
      req = create_verified_guest_deletion(order: order, email: buyer_email)

      # Pre-existing earlier pending confirmation delivery + receipt
      earlier_delivery = create(:message_delivery,
        privacy_request: req,
        order: nil,
        event: nil,
        template: "privacy_request_confirmation",
        recipient: buyer_email,
        provider: "resend",
        provider_id: "re_f3_earlier",
        idempotency_key: "privacy-confirmation/#{req.id}",
        status: :delivered,
        sent_at: 2.minutes.ago,
        delivered_at: 1.minute.ago,
        outbound_payload: { "from" => "tickets@example.test", "to" => buyer_email, "subject" => "Done", "html" => "<p>Done</p>" },
        outbound_wire_body: %({"from":"tickets@example.test","to":"#{buyer_email}","subject":"Done","html":"<p>Done</p>"}),
        wire_body_digest: Digest::SHA256.hexdigest(%({"from":"tickets@example.test","to":"#{buyer_email}","subject":"Done","html":"<p>Done</p>"})))
      receipt = MessageProviderEvent.create!(
        message_delivery: earlier_delivery,
        provider: "resend",
        provider_event_id: "evt_f3_overlap",
        provider_message_id: earlier_delivery.provider_id,
        event_type: "email.delivered",
        occurred_at: 1.minute.ago,
        received_at: 1.minute.ago,
        processed_at: 1.minute.ago,
        payload: { "to" => buyer_email }
      )

      allow(EmailService).to receive(:send_privacy_request_confirmation_async).and_return(earlier_delivery)
      allow(MessageDeliveryJob).to receive(:perform_now)
      allow(Sentry).to receive(:capture_exception)

      # 1) Receipt anonymization fails inside Worker A -> rolls back delivery + receipt transaction -> cleanup_failed = true.
      # 2) Immediately before finalize_synchronous_deletion!, Worker B successfully redacts earlier_delivery + receipt and commits.
      fail_once = true
      allow(DataRetention).to receive(:anonymize_message_provider_event_locked!).and_wrap_original do |original, event, **kwargs|
        if fail_once && event.id == receipt.id
          fail_once = false
          raise ActiveRecord::StatementInvalid, "simulated transient receipt failure"
        end
        original.call(event, **kwargs)
      end

      processor = PrivacyRequestProcessor.new(req)
      allow(processor).to receive(:finalize_synchronous_deletion!).and_wrap_original do |original, **kwargs|
        # Concurrent worker commits redaction of earlier_delivery + receipt before request finalization locks req!
        DataRetention.anonymize_message_delivery!(earlier_delivery.reload, recipient: "deleted@privacy.invalid", stamp_retention: false)
        DataRetention.anonymize_message_provider_event!(receipt.reload, stamp_retention: false)
        original.call(**kwargs)
      end

      processor.execute!(actor: admin)

      req.reload
      expect(req.status).to eq("partially_completed")
      # Error-only durability retained WITHOUT obsolete pending ID!
      expect(req.result["confirmation_cleanup_pending"]).to be(true)
      expect(req.result["manual_steps"]).to include(PrivacyRequestProcessor::CONFIRMATION_CLEANUP_MANUAL_STEP)
      expect(req.result["pending_confirmation_redaction_delivery_ids"]).to be_nil

      sync_audit = AuditLog.where(action: "privacy_request.executed", auditable: req).sole
      expect(sync_audit.metadata["redacted_delivery_ids"]).to eq([earlier_delivery.id])
      expect(sync_audit.metadata["pending_confirmation_redaction_delivery_ids"]).to be_nil

      # Scheduled retry completes cleanly without double-counting earlier_delivery.id!
      PrivacyRequestProcessor.finish_confirmation_cleanup!(req, schedule_retry: false)
      expect(req.reload).to have_attributes(status: "completed", result: {})

      audits = AuditLog.where(action: "privacy_request.executed", auditable: req).order(:id).to_a
      expect(audits.size).to eq(2)
      expect(audits.first.metadata["redacted_delivery_ids"]).to eq([earlier_delivery.id])
      expect(audits.second.metadata["phase"]).to eq("confirmation_cleanup")
      expect(audits.second.metadata["redacted_delivery_ids"]).to eq([])
    end

    it "keeps redacted and pending sets strictly disjoint when an earlier pending delivery is anonymized concurrently while a second delivery remains in-flight" do
      buyer_email = "finding3-disjoint-pair@example.test"
      order = create(:order, user: nil, buyer_email: buyer_email, buyer_name: "Disjoint Pair", event: create(:event, :past))
      req = create_verified_guest_deletion(order: order, email: buyer_email)

      earlier_delivery = create(:message_delivery,
        privacy_request: req,
        order: nil,
        event: nil,
        template: "privacy_request_confirmation",
        recipient: buyer_email,
        provider: "resend",
        provider_id: "re_f3_d1",
        idempotency_key: "privacy-confirmation/#{req.id}",
        status: :delivered,
        sent_at: 3.minutes.ago,
        delivered_at: 2.minutes.ago,
        outbound_payload: { "to" => buyer_email, "subject" => "Done", "html" => "<p>Done</p>" },
        outbound_wire_body: %({"to":"#{buyer_email}","subject":"Done","html":"<p>Done</p>"}),
        wire_body_digest: Digest::SHA256.hexdigest(%({"to":"#{buyer_email}","subject":"Done","html":"<p>Done</p>"})))
      in_flight_delivery = create(:message_delivery,
        privacy_request: req,
        order: nil,
        event: nil,
        template: "privacy_request_confirmation",
        recipient: buyer_email,
        provider: "resend",
        idempotency_key: "privacy-confirmation-extra/#{req.id}",
        status: :queued,
        attempts: 1,
        send_lease_token: "live-lease-f3",
        send_lease_expires_at: 2.minutes.from_now,
        outbound_payload: { "to" => buyer_email, "subject" => "Done", "html" => "<p>Done</p>" },
        outbound_wire_body: %({"to":"#{buyer_email}","subject":"Done","html":"<p>Done</p>"}),
        wire_body_digest: Digest::SHA256.hexdigest(%({"to":"#{buyer_email}","subject":"Done","html":"<p>Done</p>"})))

      allow(EmailService).to receive(:send_privacy_request_confirmation_async).and_return(earlier_delivery)
      allow(MessageDeliveryJob).to receive(:perform_now)

      PrivacyRequestProcessor.new(req).execute!(actor: admin)

      req.reload
      expect(req.result["pending_confirmation_redaction_delivery_ids"]).to eq([in_flight_delivery.id])
      sync_audit = AuditLog.where(action: "privacy_request.executed", auditable: req).sole
      expect(sync_audit.metadata["redacted_delivery_ids"]).to eq([earlier_delivery.id])
      expect(sync_audit.metadata["pending_confirmation_redaction_delivery_ids"]).to eq([in_flight_delivery.id])
      expect(sync_audit.metadata["redacted_delivery_ids"] & sync_audit.metadata["pending_confirmation_redaction_delivery_ids"]).to be_empty

      # Settle second delivery and finish cleanup -> deferred audit claims ONLY in_flight_delivery.id!
      in_flight_delivery.update!(status: :sent, provider_id: "re_f3_d2", sent_at: Time.current,
        send_lease_token: nil, send_lease_expires_at: nil)
      PrivacyRequestProcessor.finish_confirmation_cleanup!(req, schedule_retry: false)

      audits = AuditLog.where(action: "privacy_request.executed", auditable: req).order(:id).to_a
      expect(audits.size).to eq(2)
      expect(audits.first.metadata["redacted_delivery_ids"]).to eq([earlier_delivery.id])
      expect(audits.second.metadata["redacted_delivery_ids"]).to eq([in_flight_delivery.id])
    end
  end

  describe "Finding 4: guest privacy POST validates current credential and buyer email under FK-equivalent lock", type: :request do
    it "rejects a guest privacy POST when credential is revoked or order buyer_email is erased between preflight and insert, leaving zero request or challenge email" do
      guest = create(:order, user: nil, buyer_email: "guest-race@example.test", event: create(:event, :past))
      token = GuestOrderAccess.issue!(guest)

      sent_emails = []
      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend::Emails).to receive(:send) do |payload, **_options|
        sent_emails << payload["html"][%r{<strong>(\d{6})</strong>}, 1]
        { id: "eligible-guest-challenge" }
      end

      # Interleave GuestOrderAccess.revoke! right between unlocked preflight GuestOrderAccess.find
      # and the locked transaction re-validation.
      revoked = false
      allow(GuestOrderAccess).to receive(:find).and_wrap_original do |original, arg_token, **kwargs|
        result = original.call(arg_token, **kwargs)
        if kwargs[:lock].nil? && !revoked && result&.id == guest.id
          revoked = true
          GuestOrderAccess.revoke!(guest)
        end
        result
      end

      expect do
        post "/api/v1/guest_privacy_requests", params: { kind: "deletion", order_id: guest.id, guest_token: token }
      end.not_to change { [PrivacyRequest.count, MessageDelivery.count, AuditLog.where(action: "privacy_request.submitted").count] }
      expect(response).to have_http_status(:forbidden)
      expect(sent_emails).to be_empty

      # Also test address erasure / anonymization overlapping between preflight and locked insert.
      guest2 = create(:order, user: nil, buyer_email: "guest-erased@example.test", event: create(:event, :past))
      token2 = GuestOrderAccess.issue!(guest2)
      erased = false
      allow(GuestOrderAccess).to receive(:find).and_wrap_original do |original, arg_token, **kwargs|
        result = original.call(arg_token, **kwargs)
        if kwargs[:lock].nil? && !erased && result&.id == guest2.id
          erased = true
          DataRetention.anonymize_order!(guest2)
        end
        result
      end

      expect do
        post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest2.id, guest_token: token2 }
      end.not_to change { [PrivacyRequest.count, MessageDelivery.count, AuditLog.where(action: "privacy_request.submitted").count] }
      expect(response).to have_http_status(:forbidden)
      expect(sent_emails).to be_empty

      # Normal guest POST + verification still works cleanly.
      guest3 = create(:order, user: nil, buyer_email: "guest-valid@example.test", event: create(:event, :past))
      token3 = GuestOrderAccess.issue!(guest3)
      allow(GuestOrderAccess).to receive(:find).and_call_original
      post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest3.id, guest_token: token3 }
      expect(response).to have_http_status(:created)
      item = PrivacyRequest.find(response.parsed_body["id"])
      expect(sent_emails.size).to eq(1)
      post "/api/v1/guest_privacy_requests/#{item.id}/verify", params: { code: sent_emails.sole }
      expect(response).to have_http_status(:ok)
      expect(item.reload.verified?).to be(true)
    end
  end

  describe "Finding 5: sibling deletion AuditLog redaction preserves safe execution evidence while erasing personal/diagnostic/IP fields" do
    it "preserves safe phase/hold/evidence fields on the first active deletion's protected execution audit across sibling deletion after hold release while wiping personal/IP fields and unrelated request audits" do
      shared_email = "finding5-sibling@example.test"
      order_1 = create(:order, user: nil, buyer_email: shared_email, buyer_name: "Sibling One", event: create(:event, :past))
      order_2 = create(:order, user: nil, buyer_email: shared_email, buyer_name: "Sibling Two", event: create(:event, :past))

      req_1 = create_verified_guest_deletion(order: order_1, email: shared_email)
      req_2 = create_verified_guest_deletion(order: order_2, email: shared_email)
      allow(EmailService).to receive(:configured?).and_return(false)

      # req_1 commits DB erasure, crashes before handoff, then hold is placed and held recovery writes protected_execution audit.
      proc_1 = PrivacyRequestProcessor.new(req_1)
      allow(proc_1).to receive(:handoff_deletion_confirmation!).and_raise(RuntimeError, "crash before handoff")
      expect { proc_1.execute!(actor: admin) }.to raise_error(RuntimeError)

      hold = LegalHold.place!(
        scope_type: "order",
        scope_value: order_1.id.to_s,
        reason: "Hold on first sibling order",
        actor: admin
      )
      fake_req = Struct.new(:request_id, :remote_ip).new("req-ip-test", "203.0.113.55")
      travel(PrivacyRequestProcessor::CONFIRMATION_HANDOFF_LEASE + 5.seconds) do
        AuditContext.with(ip_address: "203.0.113.55") do
          PrivacyRequestProcessor.finish_confirmation_cleanup!(req_1.reload, schedule_retry: false)
        end
      end

      protected_audit = AuditLog.where(action: "privacy_request.executed", auditable: req_1).sole
      # Inject an unexpected personal/diagnostic key on the execution audit and create an unrelated submitted audit to verify allowlist behavior.
      AuditLog.redact!(
        AuditLog.where(id: protected_audit.id),
        metadata: protected_audit.metadata.merge("diagnostic_detail" => "secret for #{shared_email}", "email" => shared_email),
        ip_address: "203.0.113.55"
      )
      submitted_audit = AuditLogger.record!(
        action: "privacy_request.submitted",
        auditable: req_1,
        metadata: { kind: "deletion", guest: true, contact: shared_email },
        request: fake_req
      )

      # Hold is released while req_1 is still awaiting completion; now sibling req_2 executes!
      hold.release!(actor: admin)
      PrivacyRequestProcessor.new(req_2).execute!(actor: admin)

      # Sibling deletion preserved safe phase/hold/evidence fields on req_1's protected_execution audit,
      # while erasing personal/diagnostic keys and actor IP!
      protected_audit.reload
      expect(protected_audit.metadata).to include(
        "kind" => "deletion",
        "status" => "partially_completed",
        "phase" => "protected_execution",
        "protected_by_legal_hold" => true,
        "hold_reason" => "legal_hold",
        "order_count" => 1
      )
      expect(protected_audit.metadata).not_to have_key("diagnostic_detail")
      expect(protected_audit.metadata).not_to have_key("email")
      expect(protected_audit.ip_address).to be_nil
      expect(protected_audit.before_data).to eq({})
      expect(protected_audit.after_data).to eq({})

      # Unrelated request audit (privacy_request.submitted) keeps existing full-redaction behavior.
      expect(submitted_audit.reload).to have_attributes(metadata: {}, before_data: {}, after_data: {}, ip_address: nil)

      # req_1 still finishes cleanly after sibling deletion, writing its distinct confirmation_cleanup audit.
      travel(PrivacyRequestProcessor::CONFIRMATION_HANDOFF_LEASE + 10.seconds) do
        PrivacyRequestProcessor.finish_confirmation_cleanup!(req_1.reload, schedule_retry: false)
      end
      expect(req_1.reload.status).to eq("completed")
      req1_audits = AuditLog.where(action: "privacy_request.executed", auditable: req_1).order(:id).to_a
      expect(req1_audits.map { |a| a.metadata["phase"] }).to eq(%w[protected_execution confirmation_cleanup])
    end
  end

  describe "CR 4799773090: unreadable independent recipient delivery leaves actionable partial state" do
    it "records partially_completed with actionable manual step and delivery ID when a standalone recipient delivery cannot be decrypted, while a readable delivery completes normally" do
      mailing = AudienceMailing.create!(
        created_by: admin,
        subject: "Monthly Event Digest",
        body: "Upcoming events",
        audience: "platform",
        status: "queued"
      )
      unreadable_email = "cr3090-unreadable@example.test"
      unreadable_buyer = create(:user, email: unreadable_email)
      unreadable_order = create(:order, user: unreadable_buyer, buyer_email: unreadable_email, event: create(:event, :past))
      unreadable_delivery = create(:message_delivery,
        audience_mailing: mailing,
        order: nil,
        event: nil,
        template: "audience_mailing",
        recipient: unreadable_email,
        provider: "resend",
        status: :delivered)
      MessageDelivery.where(id: unreadable_delivery.id).update_all(
        encrypted_outbound_payload: "not-valid-ciphertext-payload",
        outbound_payload: {}
      )
      unreadable_req = PrivacyRequest.create!(
        kind: "deletion",
        user: unreadable_buyer,
        requester_email: unreadable_email,
        status: "verified",
        verified_at: Time.current,
        verified_by: admin
      )

      allow(EmailService).to receive(:configured?).and_return(false)
      PrivacyRequestProcessor.new(unreadable_req).execute!(actor: admin)

      # Fail-closed: unreadable delivery was NOT mutated, and deletion truthfully recorded partially_completed!
      expect(unreadable_delivery.reload.recipient).to eq(unreadable_email)
      expect(unreadable_order.reload.buyer_email).to end_with("@privacy.invalid")
      expect(unreadable_req.reload.status).to eq("partially_completed")
      expect(unreadable_req.result["manual_steps"]).to include(PrivacyRequestProcessor::UNREADABLE_RECIPIENT_DELIVERY_MANUAL_STEP)
      expect(unreadable_req.result["unreadable_recipient_delivery_ids"]).to eq([unreadable_delivery.id])
      audit = AuditLog.where(action: "privacy_request.executed", auditable: unreadable_req).sole
      expect(audit.metadata).to include(
        "status" => "partially_completed",
        "manual_steps" => include(PrivacyRequestProcessor::UNREADABLE_RECIPIENT_DELIVERY_MANUAL_STEP),
        "unreadable_recipient_delivery_ids" => [unreadable_delivery.id]
      )

      # Control: readable standalone recipient delivery is anonymized and deletion completes normally.
      readable_email = "cr3090-readable@example.test"
      readable_buyer = create(:user, email: readable_email)
      create(:order, user: readable_buyer, buyer_email: readable_email, event: create(:event, :past))
      readable_delivery = create(:message_delivery,
        audience_mailing: mailing,
        order: nil,
        event: nil,
        template: "audience_mailing",
        recipient: readable_email,
        provider: "resend",
        status: :delivered,
        outbound_payload: { "to" => readable_email, "subject" => "News", "html" => "<p>Hi</p>" })
      readable_req = PrivacyRequest.create!(
        kind: "deletion",
        user: readable_buyer,
        requester_email: readable_email,
        status: "verified",
        verified_at: Time.current,
        verified_by: admin
      )

      PrivacyRequestProcessor.new(readable_req).execute!(actor: admin)
      expect(readable_delivery.reload.recipient).to eq("deleted@privacy.invalid")
      expect(readable_req.reload).to have_attributes(status: "completed", result: {})
    end
  end
end

RSpec.describe "Phase 1 p1.03 Finding 4 two-connection serialization proof (GuestPrivacyRequestsController vs erasure/revocation)", :non_transactional do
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

  it "serializes concurrent order anonymization and guest privacy POST without deadlock and rejects with 403 and zero rows/emails" do
    event = create(:event, :past)
    guest_order = create(:order, user: nil, buyer_email: "concurrent-guest@example.test", event: event)
    token = GuestOrderAccess.issue!(guest_order)
    sent_count = 0
    allow(EmailService).to receive(:configured?).and_return(true)
    allow(Resend::Emails).to receive(:send) do
      sent_count += 1
      { id: "unexpected-guest-challenge" }
    end

    lock_held = Queue.new
    peer_pid_q = Queue.new
    observed_wait = false
    outcomes = Queue.new

    # Connection 1 runs DataRetention.anonymize_order! and pauses while holding Organization/Order FOR UPDATE
    # until Connection 2 visibly blocks on the compatible KEY SHARE lock.
    t1 = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        conn.execute("SET lock_timeout = '5000ms'")
        LegalHold.with_retention_lock do
          Order.transaction(requires_new: true) do
            guest_order.event.organization.with_lock do
              guest_order.event.with_lock do
                locked = Order.lock("FOR UPDATE").find(guest_order.id)
                lock_held << true
                peer_pid = Timeout.timeout(5) { peer_pid_q.pop }
                Timeout.timeout(5) do
                  loop do
                    wait_type = conn.select_value(
                      "SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(peer_pid)}"
                    )
                    if wait_type == "Lock"
                      observed_wait = true
                      break
                    end
                    sleep 0.01
                  end
                end
                DataRetention.anonymize_order_locked!(
                  locked,
                  eligible_ticket_ids: [],
                  eligible_support_note_ids: [],
                  anonymize_responses: true,
                  buyer_owned: true,
                  privacy_user_id: nil,
                  privacy_emails: ["concurrent-guest@example.test"],
                  privacy_names: []
                )
              end
            end
          end
        end
        outcomes << [:anonymize, :ok]
      rescue StandardError => err
        outcomes << [:anonymize, err]
      ensure
        conn.execute("SET lock_timeout = DEFAULT")
      end
    end

    t2 = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        conn.execute("SET lock_timeout = '5000ms'")
        Timeout.timeout(5) { lock_held.pop }
        peer_pid_q << conn.select_value("SELECT pg_backend_pid()")

        session = ActionDispatch::Integration::Session.new(Rails.application)
        session.post "/api/v1/guest_privacy_requests", params: {
          kind: "deletion",
          order_id: guest_order.id,
          guest_token: token
        }
        outcomes << [:guest_post, session.response.status]
      rescue StandardError => err
        outcomes << [:guest_post, err]
      ensure
        conn.execute("SET lock_timeout = DEFAULT")
      end
    end

    Timeout.timeout(10) do
      t1.join
      t2.join
    end

    results = 2.times.map { outcomes.pop }.to_h
    expect(results).to eq(anonymize: :ok, guest_post: 403)
    expect(observed_wait).to be(true)
    expect(PrivacyRequest.count).to eq(0)
    expect(sent_count).to eq(0)
  ensure
    [t1, t2].compact.each do |thr|
      thr.kill if thr.alive?
      thr.join
    end
  end

  it "serializes concurrent GuestOrderAccess.revoke! and guest privacy POST on Order KEY SHARE vs FOR UPDATE without deadlock and rejects with 403" do
    event = create(:event, :past)
    guest_order = create(:order, user: nil, buyer_email: "concurrent-revoke@example.test", event: event)
    token = GuestOrderAccess.issue!(guest_order)
    sent_count = 0
    allow(EmailService).to receive(:configured?).and_return(true)
    allow(Resend::Emails).to receive(:send) do
      sent_count += 1
      { id: "unexpected-guest-challenge" }
    end

    lock_held = Queue.new
    peer_pid_q = Queue.new
    observed_wait = false
    outcomes = Queue.new

    t1 = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        conn.execute("SET lock_timeout = '5000ms'")
        revoking_order = Order.find(guest_order.id)
        allow(revoking_order).to receive(:update!).and_wrap_original do |orig, *args, **kwargs|
          lock_held << true
          peer_pid = Timeout.timeout(5) { peer_pid_q.pop }
          Timeout.timeout(5) do
            loop do
              wait_type = conn.select_value(
                "SELECT wait_event_type FROM pg_stat_activity WHERE pid = #{Integer(peer_pid)}"
              )
              if wait_type == "Lock"
                observed_wait = true
                break
              end
              sleep 0.01
            end
          end
          orig.call(*args, **kwargs)
        end
        GuestOrderAccess.revoke!(revoking_order)
        outcomes << [:revoke, :ok]
      rescue StandardError => err
        outcomes << [:revoke, err]
      ensure
        conn.execute("SET lock_timeout = DEFAULT")
      end
    end

    t2 = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        conn.execute("SET lock_timeout = '5000ms'")
        Timeout.timeout(5) { lock_held.pop }
        peer_pid_q << conn.select_value("SELECT pg_backend_pid()")

        session = ActionDispatch::Integration::Session.new(Rails.application)
        session.post "/api/v1/guest_privacy_requests", params: {
          kind: "access",
          order_id: guest_order.id,
          guest_token: token
        }
        outcomes << [:guest_post, session.response.status]
      rescue StandardError => err
        outcomes << [:guest_post, err]
      ensure
        conn.execute("SET lock_timeout = DEFAULT")
      end
    end

    Timeout.timeout(10) do
      t1.join
      t2.join
    end

    results = 2.times.map { outcomes.pop }.to_h
    expect(results).to eq(revoke: :ok, guest_post: 403)
    expect(observed_wait).to be(true)
    expect(PrivacyRequest.count).to eq(0)
    expect(sent_count).to eq(0)
  ensure
    [t1, t2].compact.each do |thr|
      thr.kill if thr.alive?
      thr.join
    end
  end
end
