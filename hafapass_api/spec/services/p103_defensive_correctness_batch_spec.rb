# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Phase 1 p1.03 defensive correctness batch", :webmock do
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

  describe "Item 1: guest privacy challenge releases ranked locks before provider I/O and prevents replays", type: :request do
    it "marks the request blocked without replay on non-timeout provider failure and refuses duplicate sends for the same request" do
      guest = create(:order, user: nil, buyer_email: "guest-provider-err@example.test", event: create(:event, :past))
      token = GuestOrderAccess.issue!(guest)

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_item1_key")
      send_calls = 0
      allow(Resend::Emails).to receive(:send) do
        send_calls += 1
        raise Resend::Error.new("synthetic provider diagnostic", 500)
      end

      post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest.id, guest_token: token }
      expect(response).to have_http_status(:service_unavailable)
      expect(response.headers["Retry-After"]).to be_nil
      expect(response.body).not_to include("synthetic provider diagnostic")

      expect(send_calls).to eq(1)
      failed_request = PrivacyRequest.order(:id).last
      expect(failed_request).to have_attributes(
        status: "blocked",
        guest_challenge_digest: nil,
        guest_challenge_expires_at: nil
      )
      expect(failed_request.result).to include("challenge_delivery_failed" => true, "retryable" => false)
      expect(AuditLog.where(action: "privacy_request.submitted", auditable: failed_request)).to exist

      delivery = MessageDelivery.find_by!(privacy_request: failed_request)
      expect(delivery).to have_attributes(
        status: "failed",
        provider_outcome_unknown: true,
        last_error: "Resend::Error",
        send_lease_token: nil,
        send_lease_expires_at: nil
      )
      expect(delivery.retryable?).to be(false)
      expect(MessageDelivery.retryable).not_to include(delivery)
      expect(RuntimeRecoveryJob.recoverable_deliveries).not_to include(delivery)

      # Calling send_guest_privacy_challenge_now again for the same request never replays Resend::Emails.send
      # and preserves the original recorded failure error.
      expect do
        EmailService.send_guest_privacy_challenge_now(failed_request, "123456",
          credential: GuestOrderAccess.challenge_credential(token))
      end.to raise_error(EmailService::GuestChallengeIneligible)
      expect(send_calls).to eq(1)
      expect(delivery.reload).to have_attributes(status: "failed", last_error: "Resend::Error")
    end

    it "fails closed if the guest token is revoked during provider I/O so the emitted code cannot verify" do
      guest = create(:order, user: nil, buyer_email: "guest-revoke-during-io@example.test", event: create(:event, :past))
      token = GuestOrderAccess.issue!(guest)
      emitted_code = nil

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_item1_revoke_key")
      allow(Resend::Emails).to receive(:send) do |payload, **_opts|
        emitted_code = payload["html"][%r{<strong>(\d{6})</strong>}, 1]
        GuestOrderAccess.revoke!(guest)
        { id: "re_revoked_mid_io" }
      end

      post "/api/v1/guest_privacy_requests", params: { kind: "deletion", order_id: guest.id, guest_token: token }
      expect(response).to have_http_status(:forbidden)
      created = PrivacyRequest.order(:id).last
      expect(created.guest_challenge_digest).to be_nil
      expect(emitted_code).to match(/\A\d{6}\z/)

      post "/api/v1/guest_privacy_requests/#{created.id}/verify", params: { code: emitted_code }
      expect(response).to have_http_status(:forbidden)
      expect(created.reload.verified?).to be(false)
    end
  end

  describe "Item 2: order and standalone-recipient redaction sanitize unlinked receipts by exact provider identity" do
    it "sanitizes both FK-linked and unlinked exact-identity receipts during order redaction while preserving minimized semantic evidence, different-provider isolation, holds, uncertainty, and idempotency" do
      buyer_email = "item2-order-buyer@example.test"
      order = create(:order, user: nil, buyer_email: buyer_email, buyer_name: "Order Buyer", event: create(:event, :past))
      delivery = create(:message_delivery,
        order: order,
        event: order.event,
        template: "order_confirmation",
        recipient: buyer_email,
        provider: "resend",
        provider_id: "re_item2_ord_1",
        status: :sent,
        sent_at: 10.minutes.ago,
        outbound_payload: { "to" => buyer_email, "subject" => "Tickets", "html" => "<p>Hi</p>" })

      linked_processed = MessageProviderEvent.create!(
        message_delivery: delivery,
        provider: "resend",
        provider_event_id: "evt_item2_ord_linked",
        provider_message_id: "re_item2_ord_1",
        event_type: "email.delivered",
        occurred_at: 9.minutes.ago,
        received_at: 9.minutes.ago,
        processed_at: 8.minutes.ago,
        payload: { "tags" => { "category" => "order_confirmation" }, "detail" => buyer_email },
        processing_error: "diagnostic for #{buyer_email}"
      )
      unlinked_transient_bounce = MessageProviderEvent.create!(
        message_delivery: nil,
        provider: "resend",
        provider_event_id: "evt_item2_ord_unlinked_transient",
        provider_message_id: "re_item2_ord_1",
        event_type: "email.bounced",
        occurred_at: 7.minutes.ago,
        received_at: 7.minutes.ago,
        processed_at: nil,
        payload: {
          "bounce" => {
            "type" => "Transient",
            "subType" => "MailboxFull",
            "message" => "Mailbox full for #{buyer_email}",
            "diagnosticCode" => "452 4.2.2 #{buyer_email}"
          }
        },
        processing_error: "temp failure for #{buyer_email}"
      )
      unlinked_invalid_fail = MessageProviderEvent.create!(
        message_delivery: nil,
        provider: "resend",
        provider_event_id: "evt_item2_ord_unlinked_invalid",
        provider_message_id: "re_item2_ord_1",
        event_type: "email.failed",
        occurred_at: 6.minutes.ago,
        received_at: 6.minutes.ago,
        processed_at: nil,
        payload: {
          "error" => { "code" => "invalid_recipient", "message" => "Unknown address #{buyer_email}" },
          "failed" => { "reason" => "Recipient #{buyer_email} rejected" }
        },
        processing_error: "invalid address #{buyer_email}"
      )
      other_provider_receipt = MessageProviderEvent.create!(
        message_delivery: nil,
        provider: "other_provider",
        provider_event_id: "evt_item2_other_provider",
        provider_message_id: "re_item2_ord_1",
        event_type: "email.delivered",
        occurred_at: 6.minutes.ago,
        received_at: 6.minutes.ago,
        processed_at: nil,
        payload: { "detail" => "keep me intact" }
      )
      unrelated_unlinked = MessageProviderEvent.create!(
        message_delivery: nil,
        provider: "resend",
        provider_event_id: "evt_item2_unrelated",
        provider_message_id: "re_other_msg",
        event_type: "email.delivered",
        occurred_at: 6.minutes.ago,
        received_at: 6.minutes.ago,
        processed_at: nil,
        payload: { "detail" => "unrelated intact" }
      )

      expect(DataRetention.anonymize_order!(order)).to be(true)

      expect(delivery.reload.recipient).to eq("deleted+order-#{order.id}@privacy.invalid")
      expect(linked_processed.reload).to have_attributes(payload: {}, processing_error: nil)
      expect(linked_processed.retention_anonymized_at).to be_present

      expect(unlinked_transient_bounce.reload).to have_attributes(
        payload: { "bounce" => { "type" => "Transient" } },
        processing_error: nil
      )
      expect(unlinked_transient_bounce.retention_anonymized_at).to be_present

      expect(unlinked_invalid_fail.reload).to have_attributes(
        payload: { "error" => { "code" => "invalid_recipient" } },
        processing_error: nil
      )
      expect(unlinked_invalid_fail.retention_anonymized_at).to be_present

      # Different provider and unrelated receipts must never be mutated.
      expect(other_provider_receipt.reload.payload).to eq("detail" => "keep me intact")
      expect(other_provider_receipt.retention_anonymized_at).to be_nil
      expect(unrelated_unlinked.reload.payload).to eq("detail" => "unrelated intact")

      # Idempotency: repeat order anonymization leaves sanitized receipts untouched.
      first_ts = unlinked_transient_bounce.updated_at
      first_ret = unlinked_transient_bounce.retention_anonymized_at
      travel(2.minutes) do
        expect(DataRetention.anonymize_order!(order.reload)).to be(true)
      end
      expect(unlinked_transient_bounce.reload.updated_at).to eq(first_ts)
      expect(unlinked_transient_bounce.retention_anonymized_at).to eq(first_ret)

      # Later reconciliation of the minimized unlinked receipts still classifies invalid_recipient
      # and clears the remaining semantic token once processed.
      MessageProviderEventProcessor.reconcile_for!(delivery.reload)
      expect(delivery.reload.status).to eq("suppressed")
      expect(delivery.metadata["provider_address_invalid"]).to be(true)
      expect(unlinked_transient_bounce.reload).to have_attributes(message_delivery_id: delivery.id, payload: {})
      expect(unlinked_invalid_fail.reload).to have_attributes(message_delivery_id: delivery.id, payload: {})
    end

    it "sanitizes unlinked exact-identity receipts during standalone-recipient privacy deletion and preserves hold and uncertainty guards" do
      mailing = AudienceMailing.create!(
        created_by: admin,
        subject: "Digest",
        body: "Hello",
        audience: "platform",
        status: "queued"
      )
      buyer_email = "item2-standalone@example.test"
      buyer = create(:user, email: buyer_email)
      create(:order, user: buyer, buyer_email: buyer_email, event: create(:event, :past))

      settled_delivery = create(:message_delivery,
        audience_mailing: mailing,
        order: nil,
        event: nil,
        template: "audience_mailing",
        recipient: buyer_email,
        provider: "resend",
        provider_id: "re_item2_standalone_1",
        status: :delivered,
        sent_at: 10.minutes.ago,
        delivered_at: 9.minutes.ago,
        outbound_payload: { "to" => buyer_email, "subject" => "Digest", "html" => "<p>Hi</p>" })
      unlinked_permanent_bounce = MessageProviderEvent.create!(
        message_delivery: nil,
        provider: "resend",
        provider_event_id: "evt_item2_standalone_bounce",
        provider_message_id: "re_item2_standalone_1",
        event_type: "email.bounced",
        occurred_at: 8.minutes.ago,
        received_at: 8.minutes.ago,
        processed_at: nil,
        payload: {
          "bounce" => {
            "type" => "Permanent",
            "subType" => "NoEmail",
            "message" => "No such user #{buyer_email}"
          }
        },
        processing_error: "bounce error #{buyer_email}"
      )
      held_order = create(:order, user: nil, buyer_email: "other-held@example.test", event: create(:event, :past))
      LegalHold.place!(scope_type: "order", scope_value: held_order.id.to_s, reason: "Hold receipt", actor: admin)
      held_unlinked_receipt = MessageProviderEvent.create!(
        message_delivery: nil,
        provider: "resend",
        provider_event_id: "evt_item2_standalone_held",
        provider_message_id: "re_item2_standalone_1",
        event_type: "email.delivered",
        occurred_at: 8.minutes.ago,
        received_at: 8.minutes.ago,
        processed_at: nil,
        payload: { "order_id" => held_order.id, "detail" => "protected evidence" }
      )
      # Uncertain delivery (no provider_id, provider_outcome_unknown: true) must preserve uncertainty
      # and never match unrelated unlinked receipts.
      uncertain_delivery = create(:message_delivery,
        audience_mailing: mailing,
        order: nil,
        event: nil,
        template: "audience_mailing",
        recipient: buyer_email,
        provider: "resend",
        provider_id: nil,
        provider_outcome_unknown: true,
        attempts: 1,
        provider_attempted_at: 5.minutes.ago,
        status: :failed,
        outbound_payload: { "to" => buyer_email, "subject" => "Digest", "html" => "<p>Hi</p>" })
      unrelated_blank_receipt = MessageProviderEvent.create!(
        message_delivery: nil,
        provider: "resend",
        provider_event_id: "evt_item2_blank_msg_id",
        provider_message_id: "",
        event_type: "email.delivered",
        occurred_at: 5.minutes.ago,
        received_at: 5.minutes.ago,
        processed_at: nil,
        payload: { "detail" => "blank id untouched" }
      )

      req = PrivacyRequest.create!(
        kind: "deletion",
        user: buyer,
        requester_email: buyer_email,
        status: "verified",
        verified_at: Time.current,
        verified_by: admin
      )
      allow(EmailService).to receive(:configured?).and_return(false)

      PrivacyRequestProcessor.new(req).execute!(actor: admin)

      expect(req.reload.status).to eq("completed")
      expect(settled_delivery.reload.recipient).to eq("deleted@privacy.invalid")
      expect(unlinked_permanent_bounce.reload).to have_attributes(
        payload: { "bounce" => { "type" => "Permanent", "subType" => "NoEmail" } },
        processing_error: nil,
        retention_anonymized_at: nil
      )
      expect(held_unlinked_receipt.reload.payload).to eq("order_id" => held_order.id, "detail" => "protected evidence")
      expect(uncertain_delivery.reload).to have_attributes(
        recipient: "deleted@privacy.invalid",
        status: "cancelled",
        provider_outcome_unknown: true
      )
      expect(unrelated_blank_receipt.reload.payload).to eq("detail" => "blank id untouched")
    end

    it "blocks standalone-recipient deletion without mutating delivery or unlinked receipt while delivery has an active send lease" do
      mailing = AudienceMailing.create!(
        created_by: admin,
        subject: "In-flight Digest",
        body: "Hello",
        audience: "platform",
        status: "queued"
      )
      buyer_email = "item2-inflight@example.test"
      buyer = create(:user, email: buyer_email)
      create(:order, user: buyer, buyer_email: buyer_email, event: create(:event, :past))

      in_flight_delivery = create(:message_delivery,
        audience_mailing: mailing,
        order: nil,
        event: nil,
        template: "audience_mailing",
        recipient: buyer_email,
        provider: "resend",
        provider_id: "re_item2_inflight_1",
        status: :queued,
        send_lease_token: SecureRandom.uuid,
        send_lease_expires_at: 2.minutes.from_now)
      unlinked_receipt = MessageProviderEvent.create!(
        message_delivery: nil,
        provider: "resend",
        provider_event_id: "evt_item2_inflight_receipt",
        provider_message_id: "re_item2_inflight_1",
        event_type: "email.delivered",
        occurred_at: 1.minute.ago,
        received_at: 1.minute.ago,
        processed_at: nil,
        payload: { "detail" => "must stay intact while in flight" }
      )

      req = PrivacyRequest.create!(
        kind: "deletion",
        user: buyer,
        requester_email: buyer_email,
        status: "verified",
        verified_at: Time.current,
        verified_by: admin
      )

      expect do
        PrivacyRequestProcessor.new(req).execute!(actor: admin)
      end.to raise_error(PrivacyRequestProcessor::Blocked, /in flight/)

      expect(in_flight_delivery.reload.recipient).to eq(buyer_email)
      expect(unlinked_receipt.reload.payload).to eq("detail" => "must stay intact while in flight")
    end
  end

  describe "Item 3: backward-compatible recognition of 65d5bf40 held execution audits" do
    around do |example|
      previous_profile = ENV["HAFAPASS_RUNTIME"]
      previous_adapter = ActiveJob::Base.queue_adapter
      ENV["HAFAPASS_RUNTIME"] = "embedded"
      ActiveJob::Base.queue_adapter = :solid_queue
      RuntimeRecoveryJob.privacy_cleanup_cursor_id = 0
      example.run
    ensure
      ENV["HAFAPASS_RUNTIME"] = previous_profile
      ActiveJob::Base.queue_adapter = previous_adapter
      RuntimeRecoveryJob.privacy_cleanup_cursor_id = 0
    end

    it "suppresses duplicate audits and avoids recovery starvation for 65d5bf40 confirmation_cleanup held execution audits, and completes once the hold is released" do
      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_item3_key")
      allow(HTTParty::ConnectionAdapter).to receive(:call).and_return(http)
      sent_count = 0
      allow(http).to receive(:request) do |_req|
        sent_count += 1
        provider_response(200, %({"id":"re_item3_sent_#{sent_count}"}))
      end

      held_org = create(:organization)
      held_event = create(:event, :past, organization: held_org)
      hold = LegalHold.place!(
        scope_type: "organization",
        scope_value: held_org.id.to_s,
        reason: "Retained 65d5bf40 rehearsal hold",
        actor: admin
      )
      held_order = create(:order, user: nil, buyer_email: "deleted+legacy-held@privacy.invalid", event: held_event)

      # Seed 55 retained 65d5bf40-shaped held execution rows (execution_audit_pending: true,
      # audit metadata phase: "confirmation_cleanup" + protected_by_legal_hold: true).
      legacy_held_requests = 55.times.map do |idx|
        req = PrivacyRequest.create!(
          kind: "deletion",
          order: held_order,
          requester_email: "legacy-65d5bf40-#{idx}@example.test",
          status: "partially_completed",
          verified_at: 30.minutes.ago,
          verified_by: admin,
          executed_at: 20.minutes.ago,
          executed_by: admin,
          guest_challenge_passed_at: 30.minutes.ago,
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
            phase: "confirmation_cleanup",
            protected_by_legal_hold: true,
            order_count: 1,
            redacted_delivery_ids: [],
            protected_delivery_ids: []
          }
        )
        req
      end

      # One later eligible request must not starve behind the 55 legacy held rows.
      eligible_event = create(:event, :past)
      eligible_order = create(:order, user: nil, buyer_email: "deleted+eligible-item3@privacy.invalid", event: eligible_event)
      eligible_req = PrivacyRequest.create!(
        kind: "deletion",
        order: eligible_order,
        requester_email: "eligible-item3@example.test",
        status: "partially_completed",
        verified_at: 30.minutes.ago,
        verified_by: admin,
        executed_at: 20.minutes.ago,
        executed_by: admin,
        guest_challenge_passed_at: 30.minutes.ago,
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

      # Direct finish_confirmation_cleanup! on a legacy held row must NOT write a duplicate audit while held.
      target_legacy = legacy_held_requests.first
      2.times do
        outcome = PrivacyRequestProcessor.finish_confirmation_cleanup!(target_legacy.reload, schedule_retry: false)
        expect(outcome[:status]).to eq(:protected)
      end
      expect(AuditLog.where(action: "privacy_request.executed", auditable: target_legacy).count).to eq(1)

      # Release the hold -> recovery enqueues legacy rows and target_legacy completes cleanly!
      hold.release!(actor: admin)
      RuntimeRecoveryJob.perform_now
      queued_ids = SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob", finished_at: nil)
        .pluck(:arguments).map { |args| args["arguments"].first }
      expect(queued_ids).to include(target_legacy.id)

      target_job = SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob", finished_at: nil)
        .where("arguments::jsonb -> 'arguments' = ?::jsonb", [target_legacy.id].to_json).sole
      target_job.ready_execution.destroy!
      PrivacyRequestConfirmationCleanupJob.perform_now(target_legacy.id)
      target_job.update!(finished_at: Time.current)

      expect(target_legacy.reload).to have_attributes(
        status: "completed",
        requester_email: "deleted+request-#{target_legacy.id}@privacy.invalid",
        result: {}
      )
      confirmation = MessageDelivery.find_by!(idempotency_key: "privacy-confirmation/#{target_legacy.id}")
      expect(confirmation.recipient).to eq("deleted@privacy.invalid")
      expect(sent_count).to eq(1)

      audits = AuditLog.where(action: "privacy_request.executed", auditable: target_legacy).order(:id).to_a
      expect(audits.size).to eq(2)
      expect(audits.first.metadata).to include(
        "phase" => "confirmation_cleanup",
        "protected_by_legal_hold" => true,
        "status" => "partially_completed"
      )
      expect(audits.second.metadata).to include(
        "phase" => "confirmation_cleanup",
        "status" => "completed",
        "redacted_delivery_ids" => [confirmation.id],
        "order_count" => 1
      )
      expect(audits.second.metadata["protected_by_legal_hold"]).to be_nil

      # Repeat after completion is an idempotent no-op.
      expect(PrivacyRequestProcessor.finish_confirmation_cleanup!(target_legacy.reload, schedule_retry: false)[:status])
        .to eq(:already_settled)
      expect(AuditLog.where(action: "privacy_request.executed", auditable: target_legacy).count).to eq(2)
    end

    it "does not treat a non-held confirmation_cleanup audit as satisfying a pending held execution audit" do
      held_email = "non-held-cleanup-control@example.test"
      order = create(:order, user: nil, buyer_email: "deleted+ctrl@privacy.invalid", event: create(:event, :past))
      req = PrivacyRequest.create!(
        kind: "deletion",
        order: order,
        requester_email: held_email,
        status: "partially_completed",
        verified_at: 30.minutes.ago,
        verified_by: admin,
        executed_at: 20.minutes.ago,
        executed_by: admin,
        guest_challenge_passed_at: 30.minutes.ago,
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
        metadata: { kind: "deletion", status: "partially_completed", phase: "confirmation_cleanup" }
      )
      LegalHold.place!(scope_type: "buyer_email", scope_value: held_email, reason: "Hold control", actor: admin)

      PrivacyRequestProcessor.finish_confirmation_cleanup!(req.reload, schedule_retry: false)
      audits = AuditLog.where(action: "privacy_request.executed", auditable: req).order(:id).to_a
      expect(audits.size).to eq(2)
      expect(audits.last.metadata).to include("phase" => "protected_execution", "protected_by_legal_hold" => true)
    end
  end
end

RSpec.describe "Phase 1 p1.03 defensive correctness two-connection proofs", :non_transactional do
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

  it "releases Organization and Order locks before synchronous Resend delivery so concurrent FOR UPDATE writers proceed without blocking" do
    event = create(:event, :past)
    guest_order = create(:order, user: nil, buyer_email: "lockfree-io@example.test", event: event)
    token = GuestOrderAccess.issue!(guest_order)

    in_provider_io = Queue.new
    resume_provider_io = Queue.new
    emitted_code = nil
    outcomes = Queue.new

    allow(EmailService).to receive(:configured?).and_return(true)
    allow(Resend).to receive(:api_key).and_return("re_two_conn_key")
    allow(Resend::Emails).to receive(:send) do |payload, **_opts|
      emitted_code = payload["html"][%r{<strong>(\d{6})</strong>}, 1]
      in_provider_io << true
      Timeout.timeout(5) { resume_provider_io.pop }
      { id: "re_two_conn_sent" }
    end

    t1 = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        session = ActionDispatch::Integration::Session.new(Rails.application)
        session.post "/api/v1/guest_privacy_requests", params: {
          kind: "access",
          order_id: guest_order.id,
          guest_token: token
        }
        outcomes << [:guest_post, session.response.status, session.response.parsed_body]
      rescue StandardError => err
        outcomes << [:guest_post, err]
      end
    end

    t2 = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        Timeout.timeout(5) { in_provider_io.pop }
        conn.execute("SET lock_timeout = '1000ms'")
        # If Organization or Order KEY SHARE were still held across provider I/O,
        # FOR UPDATE here would block and fail with LockWaitTimeout.
        Organization.transaction do
          Organization.lock("FOR UPDATE").find(event.organization_id)
          Order.lock("FOR UPDATE").find(guest_order.id)
        end
        outcomes << [:concurrent_for_update, :acquired_immediately]
      rescue StandardError => err
        outcomes << [:concurrent_for_update, err]
      ensure
        resume_provider_io << true
        conn.execute("SET lock_timeout = DEFAULT")
      end
    end

    Timeout.timeout(10) do
      t1.join
      t2.join
    end

    results = 2.times.map { outcomes.pop }.each_with_object({}) { |entry, memo| memo[entry.first] = entry[1..] }
    expect(results[:concurrent_for_update]).to eq([:acquired_immediately])
    expect(results[:guest_post].first).to eq(201)
    created_id = results[:guest_post].second.fetch("id")
    expect(emitted_code).to match(/\A\d{6}\z/)

    # Verify the challenge still succeeds normally.
    verify_session = ActionDispatch::Integration::Session.new(Rails.application)
    verify_session.post "/api/v1/guest_privacy_requests/#{created_id}/verify", params: { code: emitted_code }
    expect(verify_session.response.status).to eq(200)
    expect(PrivacyRequest.find(created_id).verified?).to be(true)
  ensure
    resume_provider_io << true if resume_provider_io.empty?
    [t1, t2].compact.each do |thr|
      thr.kill if thr.alive?
      thr.join
    end
  end

  it "serializes order anonymization and concurrent unlinked receipt reconciliation in delivery -> receipt lock order without deadlock" do
    event = create(:event, :past)
    order = create(:order, user: nil, buyer_email: "lock-order-receipt@example.test", event: event)
    delivery = create(:message_delivery,
      order: order,
      event: event,
      template: "order_confirmation",
      recipient: order.buyer_email,
      provider: "resend",
      provider_id: "re_lock_order_1",
      status: :sent,
      sent_at: 5.minutes.ago)
    receipt = MessageProviderEvent.create!(
      message_delivery: nil,
      provider: "resend",
      provider_event_id: "evt_lock_order_1",
      provider_message_id: "re_lock_order_1",
      event_type: "email.delivered",
      occurred_at: 4.minutes.ago,
      received_at: 4.minutes.ago,
      processed_at: nil,
      payload: { "detail" => "sensitive #{order.buyer_email}" },
      processing_error: "err #{order.buyer_email}"
    )

    delivery_locked = Queue.new
    peer_pid_q = Queue.new
    observed_wait = false
    outcomes = Queue.new

    # Connection 1 runs MessageProviderEventProcessor#process_receipt! holding delivery -> receipt;
    # Connection 2 runs DataRetention.anonymize_order! and waits cleanly on delivery -> receipt without deadlock.
    t1 = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        conn.execute("SET lock_timeout = '5000ms'")
        EmailPreferences.with_platform_locks(delivery.recipient, create_preference: false) do
          WaitlistLocks.for_delivery(MessageDelivery.find(delivery.id)) do
            locked_receipt = MessageProviderEvent.lock.find(receipt.id)
            delivery_locked << true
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
            locked_receipt.update!(message_delivery_id: delivery.id, processed_at: Time.current, processing_error: nil)
          end
        end
        outcomes << [:receipt_processor, :ok]
      rescue StandardError => err
        outcomes << [:receipt_processor, err]
      ensure
        conn.execute("SET lock_timeout = DEFAULT")
      end
    end

    t2 = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        conn.execute("SET lock_timeout = '5000ms'")
        Timeout.timeout(5) { delivery_locked.pop }
        peer_pid_q << conn.select_value("SELECT pg_backend_pid()")
        result = DataRetention.anonymize_order!(Order.find(order.id))
        outcomes << [:anonymize_order, result]
      rescue StandardError => err
        outcomes << [:anonymize_order, err]
      ensure
        conn.execute("SET lock_timeout = DEFAULT")
      end
    end

    Timeout.timeout(10) do
      t1.join
      t2.join
    end

    results = 2.times.map { outcomes.pop }.to_h
    expect(results).to eq(receipt_processor: :ok, anonymize_order: true)
    expect(observed_wait).to be(true)
    expect(receipt.reload).to have_attributes(payload: {}, processing_error: nil)
    expect(receipt.retention_anonymized_at).to be_present
  ensure
    [t1, t2].compact.each do |thr|
      thr.kill if thr.alive?
      thr.join
    end
  end
end
