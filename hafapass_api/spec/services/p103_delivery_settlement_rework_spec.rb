# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Phase 1 p1.03 delivery settlement rework", :webmock do
  include ActiveSupport::Testing::TimeHelpers

  let(:http) { instance_double(Net::HTTP) }

  before do
    allow(EmailService).to receive(:configured?).and_return(true)
    allow(Resend).to receive(:api_key).and_return("re_synthetic_p103_rework_key")
    allow(HTTParty::ConnectionAdapter).to receive(:call).and_return(http)
  end

  around do |example|
    original = ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"]
    ENV.delete("HAFAPASS_ENCRYPTED_DELIVERY_WRITES")
    example.run
  ensure
    original.nil? ? ENV.delete("HAFAPASS_ENCRYPTED_DELIVERY_WRITES") : ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = original
  end

  def provider_response(status, body)
    response = Net::HTTPResponse::CODE_TO_OBJ.fetch(status.to_s).new("1.1", status.to_s, "Fixture")
    response["content-type"] = "application/json"
    response.body = body
    response.instance_variable_set(:@read, true)
    response
  end

  def prepare_active_delivery(delivery, encrypted: false, lease_token: "lease-1", lease_expires_at: 3.minutes.from_now,
    attempts: 1, provider_attempted_at: 1.minute.ago, provider_outcome_unknown: true)
    payload = EmailService.prepare_delivery_payload(delivery)
    attrs = MessageWirePayload.prepare(delivery, payload, encrypted: encrypted)
    delivery.update!(
      **attrs,
      payload_digest: MessageWirePayload.payload_digest_for(payload),
      transport_context_digest: EmailService.transport_context_digest,
      provider: "resend",
      status: :queued,
      attempts: attempts,
      provider_attempted_at: provider_attempted_at,
      provider_outcome_unknown: provider_outcome_unknown,
      send_lease_token: lease_token,
      send_lease_expires_at: lease_expires_at
    )
    delivery.reload
  end

  describe "Finding 1: durable pending confirmation cleanup and redacted receipt non-reintroduction" do
    let(:admin) { create(:user, :admin) }
    let(:buyer) { create(:user, first_name: "Elena", last_name: "Reyes") }
    let(:privacy_request) do
      PrivacyRequest.create!(kind: "deletion", user: buyer, requester_email: buyer.email,
        status: "verified", verified_at: Time.current, verified_by: admin)
    end

    before do
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return("true")
      SiteSetting.instance.update_columns(retention_purge_enabled: true)
      allow(ClerkIdentity).to receive(:delete_user).and_return(true)
    end

    it "keeps durable pending recovery if confirmation cleanup fails after deletion commits" do
      confirmation_delivery = create(:message_delivery,
        privacy_request: privacy_request,
        order: nil,
        event: nil,
        template: "privacy_request_confirmation",
        recipient: buyer.email,
        provider: "resend",
        status: :sent,
        provider_id: "re_cleanup_fail_1",
        outbound_payload: { "from" => "tickets@example.test", "to" => buyer.email, "subject" => "Done", "html" => "<p>Done</p>" },
        outbound_wire_body: %({"from":"tickets@example.test","to":"#{buyer.email}","subject":"Done","html":"<p>Done</p>"}),
        wire_body_digest: Digest::SHA256.hexdigest(%({"from":"tickets@example.test","to":"#{buyer.email}","subject":"Done","html":"<p>Done</p>"})))
      allow(EmailService).to receive(:send_privacy_request_confirmation_async).and_return(confirmation_delivery)
      allow(MessageDeliveryJob).to receive(:perform_now)

      processor = PrivacyRequestProcessor.new(privacy_request)
      allow(DataRetention).to receive(:anonymize_message_delivery!).and_raise(ActiveRecord::LockWaitTimeout, "simulated cleanup timeout")

      processor.execute!(actor: admin)

      privacy_request.reload
      expect(privacy_request.status).to eq("partially_completed")
      expect(privacy_request.requester_email).to eq("deleted+request-#{privacy_request.id}@privacy.invalid")
      expect(privacy_request.result["manual_steps"]).to include(PrivacyRequestProcessor::CONFIRMATION_CLEANUP_MANUAL_STEP)
      expect(privacy_request.result["pending_confirmation_redaction_delivery_ids"]).to eq([confirmation_delivery.id])
      expect(privacy_request.result["confirmation_cleanup_pending"]).to be(true)

      # Once the transient error clears, finish_confirmation_cleanup! completes and clears pending state.
      allow(DataRetention).to receive(:anonymize_message_delivery!).and_call_original
      PrivacyRequestProcessor.finish_confirmation_cleanup!(privacy_request)

      expect(confirmation_delivery.reload).to have_attributes(
        recipient: "deleted@privacy.invalid",
        content_replay_block_reason: "privacy_redacted"
      )
      expect(privacy_request.reload).to have_attributes(status: "completed", result: {})
    end

    it "does not reintroduce redacted receipt diagnostics on late webhook or duplicate settlement while preserving identity and outcome" do
      deleted_email = "redacted-buyer@example.test"
      confirmation_delivery = create(:message_delivery,
        privacy_request: privacy_request,
        order: nil,
        event: nil,
        template: "privacy_request_confirmation",
        recipient: deleted_email,
        provider: "resend",
        status: :sent,
        provider_id: "re_redacted_receipt_1",
        outbound_payload: { "from" => "tickets@example.test", "to" => deleted_email, "subject" => "Done", "html" => "<p>Done</p>" },
        outbound_wire_body: %({"from":"tickets@example.test","to":"#{deleted_email}","subject":"Done","html":"<p>Done</p>"}),
        wire_body_digest: Digest::SHA256.hexdigest(%({"from":"tickets@example.test","to":"#{deleted_email}","subject":"Done","html":"<p>Done</p>"})))
      initial_receipt = MessageProviderEvent.create!(
        message_delivery: confirmation_delivery,
        provider: "resend",
        provider_event_id: "evt_initial_sent",
        provider_message_id: "re_redacted_receipt_1",
        event_type: "email.sent",
        occurred_at: 2.minutes.ago,
        received_at: 2.minutes.ago,
        processed_at: 2.minutes.ago,
        payload: { "error" => { "message" => "diagnostic for #{deleted_email}" } }
      )
      allow(EmailService).to receive(:send_privacy_request_confirmation_async).and_return(confirmation_delivery)
      allow(MessageDeliveryJob).to receive(:perform_now)

      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)
      expect(confirmation_delivery.reload.recipient).to eq("deleted@privacy.invalid")
      expect(initial_receipt.reload).to have_attributes(payload: {}, processing_error: nil)

      # 1. Duplicate webhook for already-redacted receipt must not reintroduce diagnostics.
      MessageProviderEventProcessor.call(
        provider_event_id: "evt_initial_sent",
        event: {
          "type" => "email.sent",
          "created_at" => 2.minutes.ago.iso8601,
          "data" => {
            "email_id" => "re_redacted_receipt_1",
            "error" => { "message" => "reintroduced #{deleted_email}" }
          }
        }
      )
      expect(initial_receipt.reload).to have_attributes(
        provider_event_id: "evt_initial_sent",
        provider_message_id: "re_redacted_receipt_1",
        payload: {},
        processing_error: nil
      )

      # 2. Late permanent bounce webhook preserves receipt identity and provider outcome without storing diagnostics.
      late_receipt = MessageProviderEventProcessor.call(
        provider_event_id: "evt_late_bounce",
        event: {
          "type" => "email.bounced",
          "created_at" => 1.minute.ago.iso8601,
          "data" => {
            "email_id" => "re_redacted_receipt_1",
            "bounce" => {
              "type" => "Permanent",
              "subType" => "NoEmail",
              "message" => "550 5.1.1 <#{deleted_email}> User unknown",
              "diagnosticCode" => ["smtp; 550 5.1.1 <#{deleted_email}>"]
            }
          }
        }
      )

      confirmation_delivery.reload
      late_receipt.reload
      expect(confirmation_delivery.status).to eq("bounced")
      expect(confirmation_delivery.bounced_at).to be_present
      expect(confirmation_delivery.metadata["provider_address_invalid"]).to be(true)
      expect(confirmation_delivery.last_error).to be_nil
      expect(late_receipt).to have_attributes(
        provider: "resend",
        provider_event_id: "evt_late_bounce",
        provider_message_id: "re_redacted_receipt_1",
        event_type: "email.bounced",
        message_delivery_id: confirmation_delivery.id,
        payload: {},
        processing_error: nil
      )
      expect(late_receipt.processed_at).to be_present
    end
  end

  describe "Finding 2: old Solid Queue worker deserialization failure recovery for PrivacyRequestConfirmationCleanupJob" do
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
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return("true")
      SiteSetting.instance.update_columns(retention_purge_enabled: true)
    end

    it "recovers the exact old-worker UnknownJobClassError for PrivacyRequestConfirmationCleanupJob idempotently without retrying unrelated NameError or other failures" do
      admin = create(:user, :admin)
      buyer = create(:user)
      privacy_request = PrivacyRequest.create!(
        kind: "deletion",
        user: buyer,
        requester_email: "deleted+request-pending@privacy.invalid",
        status: "partially_completed",
        verified_at: 5.minutes.ago,
        verified_by: admin,
        executed_at: 4.minutes.ago,
        executed_by: admin,
        result: {
          "manual_steps" => [PrivacyRequestProcessor::CONFIRMATION_CLEANUP_MANUAL_STEP],
          "pending_confirmation_redaction_delivery_ids" => [],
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
        provider_id: "re_sq_old_worker",
        send_lease_token: nil,
        send_lease_expires_at: nil,
        outbound_payload: { "from" => "tickets@example.test", "to" => buyer.email, "subject" => "Done", "html" => "<p>Done</p>" },
        outbound_wire_body: %({"from":"tickets@example.test","to":"#{buyer.email}","subject":"Done","html":"<p>Done</p>"}),
        wire_body_digest: Digest::SHA256.hexdigest(%({"from":"tickets@example.test","to":"#{buyer.email}","subject":"Done","html":"<p>Done</p>"})))
      privacy_request.update!(result: privacy_request.result.merge("pending_confirmation_redaction_delivery_ids" => [confirmation.id]))

      # Enqueue the real job, then produce a genuine SolidQueue::FailedExecution via pinned ActiveJob + SolidQueue
      # simulating an old worker that cannot deserialize PrivacyRequestConfirmationCleanupJob.
      active_job = PrivacyRequestConfirmationCleanupJob.perform_later(privacy_request.id)
      sq_job = SolidQueue::Job.find_by!(active_job_id: active_job.job_id)
      sq_job.ready_execution.destroy!

      # Capture genuine ActiveJob::UnknownJobClassError from pinned ActiveJob 8.1.4.1
      # and serialize it through pinned SolidQueue::Job#failed_with.
      old_worker_error = nil
      begin
        allow(ActiveSupport::Inflector).to receive(:constantize).and_call_original
        allow(ActiveSupport::Inflector).to receive(:constantize)
          .with("PrivacyRequestConfirmationCleanupJob")
          .and_raise(NameError, "uninitialized constant PrivacyRequestConfirmationCleanupJob")
        ActiveJob::Base.execute(sq_job.arguments.merge("provider_job_id" => sq_job.id))
      rescue Exception => error # rubocop:disable Lint/RescueException
        old_worker_error = error
      ensure
        allow(ActiveSupport::Inflector).to receive(:constantize).and_call_original
      end
      expect(old_worker_error).to be_a(ActiveJob::UnknownJobClassError)
      sq_job.failed_with(old_worker_error)
      expect(sq_job.reload.finished_at).to be_nil
      expect(sq_job.failed_execution).to be_present
      expect(sq_job.failed_execution.exception_class).to eq("ActiveJob::UnknownJobClassError")

      # Negative controls: another job with NameError, and a cleanup job with an ordinary RuntimeError,
      # must NOT be retried globally.
      unrelated_job_enqueued = MessageDeliveryJob.perform_later(999_999)
      unrelated_sq_job = SolidQueue::Job.find_by!(active_job_id: unrelated_job_enqueued.job_id)
      unrelated_sq_job.ready_execution.destroy!
      unrelated_sq_job.failed_with(NameError.new("uninitialized constant UnrelatedBug"))

      other_request = PrivacyRequest.create!(
        kind: "deletion",
        user: create(:user),
        requester_email: "deleted+request-other@privacy.invalid",
        status: "partially_completed",
        verified_at: 5.minutes.ago,
        verified_by: admin,
        executed_at: 4.minutes.ago,
        executed_by: admin,
        result: {
          "manual_steps" => [PrivacyRequestProcessor::CONFIRMATION_CLEANUP_MANUAL_STEP],
          "pending_confirmation_redaction_delivery_ids" => [999_998],
          "confirmation_cleanup_pending" => true
        }
      )
      ordinary_fail_enqueued = PrivacyRequestConfirmationCleanupJob.perform_later(other_request.id)
      ordinary_fail_sq_job = SolidQueue::Job.find_by!(active_job_id: ordinary_fail_enqueued.job_id)
      ordinary_fail_sq_job.ready_execution.destroy!
      ordinary_fail_sq_job.failed_with(RuntimeError.new("unexpected bug"))

      # New worker runs RuntimeRecoveryJob twice (must be idempotent: 1 ready job, 0 duplicates).
      2.times { RuntimeRecoveryJob.perform_now }

      expect(sq_job.reload.failed_execution).to be_nil
      expect(sq_job.ready_execution).to be_present
      expect(
        SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob")
          .where("arguments::jsonb -> 'arguments' = ?::jsonb", [privacy_request.id].to_json).count
      ).to eq(1)

      # Negative controls stay failed (never globally retried).
      expect(unrelated_sq_job.reload.failed_execution).to be_present
      expect(ordinary_fail_sq_job.reload.failed_execution).to be_present
      expect(
        SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob")
          .where("arguments::jsonb -> 'arguments' = ?::jsonb", [other_request.id].to_json).count
      ).to eq(1)

      # Executing the recovered job finishes confirmation cleanup and clears the pending marker.
      PrivacyRequestConfirmationCleanupJob.perform_now(privacy_request.id)
      expect(confirmation.reload).to have_attributes(
        recipient: "deleted@privacy.invalid",
        content_replay_block_reason: "privacy_redacted"
      )
      expect(privacy_request.reload).to have_attributes(status: "completed", result: {})
    end
  end

  describe "Finding 3: post-validation lease/owner/terminal fence and remaining-lease provider deadline cap" do
    it "refuses provider call when lease expires during wire validation and leaves another worker takeover untouched" do
      base_time = Time.zone.parse("2026-12-04 10:00:00 UTC")
      travel_to(base_time) do
        order = create(:order, user: create(:user))
        delivery = create(:message_delivery, order: order, event: order.event, template: "order_confirmation",
          recipient: order.buyer_email, provider: "resend")
        prepare_active_delivery(delivery, lease_token: "worker-1", lease_expires_at: base_time + 2.minutes)

        allow(MessageWirePayload).to receive(:for_delivery).and_wrap_original do |original, row|
          result = original.call(row)
          travel 3.minutes # lease expires during wire validation
          result
        end
        allow(http).to receive(:request)

        expect { EmailService.send_delivery_payload(delivery) }
          .to raise_error(MessageDeliveryJob::UnknownProviderResult, /lease/i)
        expect(http).not_to have_received(:request)
      end

      # Lease takeover during wire validation causes zero provider calls and zero side effects on worker-2.
      travel_to(base_time) do
        order = create(:order, user: create(:user))
        delivery = create(:message_delivery, order: order, event: order.event, template: "order_confirmation",
          recipient: order.buyer_email, provider: "resend")
        prepare_active_delivery(delivery, lease_token: "worker-1", lease_expires_at: base_time + 2.minutes)

        allow(MessageWirePayload).to receive(:for_delivery).and_wrap_original do |original, row|
          result = original.call(row)
          MessageDelivery.where(id: row.id).update_all(
            send_lease_token: "worker-2",
            send_lease_expires_at: base_time + 5.minutes
          )
          result
        end
        allow(http).to receive(:request)

        expect { EmailService.send_delivery_payload(delivery) }
          .to raise_error(MessageDeliveryJob::UnknownProviderResult, /lease/i)
        expect(http).not_to have_received(:request)
        expect(delivery.reload.send_lease_token).to eq("worker-2")
      end
    end

    it "caps the provider HTTP deadline by the remaining lease and holds no DB transaction across HTTP" do
      base_time = Time.zone.parse("2026-12-04 10:00:00 UTC")
      travel_to(base_time) do
        order = create(:order, user: create(:user))
        delivery = create(:message_delivery, order: order, event: order.event, template: "order_confirmation",
          recipient: order.buyer_email, provider: "resend")
        prepare_active_delivery(delivery, lease_token: "short-lease", lease_expires_at: base_time + 10.seconds)

        allow(MessageWirePayload).to receive(:for_delivery).and_wrap_original do |original, row|
          result = original.call(row)
          travel 6.seconds # only 4 seconds remain on lease (< PROVIDER_TIMEOUT 30s)
          result
        end

        observed_timeouts = []
        allow(Timeout).to receive(:timeout).and_wrap_original do |original, sec, *args, &block|
          observed_timeouts << sec.to_f
          original.call(sec, *args, &block)
        end

        outer_transactions = ActiveRecord::Base.connection.open_transactions
        tx_depth_during_http = nil
        allow(http).to receive(:request) do
          tx_depth_during_http = ActiveRecord::Base.connection.open_transactions
          provider_response(200, '{"id":"capped_deadline_ok"}')
        end

        response = EmailService.send_delivery_payload(delivery)
        expect(response["id"] || response[:id]).to eq("capped_deadline_ok")
        expect(tx_depth_during_http).to eq(outer_transactions)
        expect(observed_timeouts).not_to be_empty
        expect(observed_timeouts.min).to be <= 4.1
        expect(observed_timeouts.min).to be > 0.0
      end
    end

    it "refuses provider call when lease expires during staging recipient validation" do
      base_time = Time.zone.parse("2026-12-04 10:00:00 UTC")
      travel_to(base_time) do
        allow(Rails).to receive(:env).and_return(ActiveSupport::StringInquirer.new("staging"))
        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:[]).with("FRONTEND_URL").and_return("https://staging.hafapass.example")
        allow(ENV).to receive(:[]).with("MAILER_FROM_EMAIL").and_return("tickets@staging.hafapass.example")
        order = create(:order, user: create(:user), buyer_email: "rehearsal-lease@example.test")
        delivery = create(:message_delivery, order: order, event: order.event, template: "order_confirmation",
          recipient: order.buyer_email, provider: "resend")
        prepare_active_delivery(delivery, lease_token: "staging-lease", lease_expires_at: base_time + 1.minute)

        allow(ProviderRehearsal).to receive(:email_payload_allowed?) do
          travel 2.minutes # lease expires during staging recipient validation
          true
        end
        allow(http).to receive(:request)

        expect { EmailService.send_delivery_payload(delivery) }
          .to raise_error(MessageDeliveryJob::UnknownProviderResult, /lease expired/i)
        expect(http).not_to have_received(:request)
      end
    end
  end

  describe "Finding 4: first attempt blocked at final authorization gate restores precise pre-attempt disposition" do
    after do
      MessageDeliveryJob.unregister_template_eligibility("final_gate_fixture")
    end

    it "clears provisional unknown on a first attempt blocked at the final EmailService gate, while preserving prior and legacy unknown" do
      order = create(:order, user: create(:user))

      # 1. First attempt: passes prepare and job pre-transport gate, then blocks at final EmailService gate.
      dispatch_checks = 0
      MessageDeliveryJob.register_template_eligibility("final_gate_fixture") do |_delivery, phase:|
        if phase == :dispatch
          dispatch_checks += 1
          next { allowed: false, status: :cancelled, reason: "Final gate closed" } if dispatch_checks >= 2
        end
        { allowed: true }
      end

      first_attempt = create(:message_delivery, order: order, event: order.event,
        template: "final_gate_fixture", recipient: order.buyer_email, provider: "resend")
      allow(EmailService).to receive(:prepare_delivery_payload).and_return(
        "from" => "tickets@example.test", "to" => order.buyer_email, "subject" => "First", "html" => "<p>First</p>"
      )
      allow(http).to receive(:request)

      MessageDeliveryJob.new.perform(first_attempt.id)

      expect(http).not_to have_received(:request)
      expect(dispatch_checks).to eq(2)
      expect(first_attempt.reload).to have_attributes(
        status: "cancelled",
        last_error: "Final gate closed",
        provider_outcome_unknown: false,
        send_lease_token: nil,
        send_lease_expires_at: nil
      )
      expect(first_attempt.unconfirmed_provider_result?).to be(false)

      # 2. Genuine prior ambiguous attempt blocked at the same final gate MUST preserve unknown=true.
      dispatch_checks = 0
      prior_unknown = create(:message_delivery, order: order, event: order.event,
        template: "final_gate_fixture", recipient: order.buyer_email, provider: "resend")
      payload = { "from" => "tickets@example.test", "to" => order.buyer_email, "subject" => "Prior", "html" => "<p>Prior</p>" }
      wire = JSON.generate(payload)
      prior_unknown.update!(
        outbound_payload: payload,
        outbound_wire_body: wire,
        wire_body_digest: Digest::SHA256.hexdigest(wire),
        payload_digest: MessageWirePayload.payload_digest_for(payload),
        transport_context_digest: EmailService.transport_context_digest,
        status: :failed,
        attempts: 1,
        provider_attempted_at: 2.minutes.ago,
        provider_outcome_unknown: true
      )

      MessageDeliveryJob.new.perform(prior_unknown.id)

      expect(http).not_to have_received(:request)
      expect(prior_unknown.reload).to have_attributes(
        status: "cancelled",
        provider_outcome_unknown: true,
        send_lease_token: nil
      )
      expect(prior_unknown.unconfirmed_provider_result?).to be(true)

      # 3. Legacy-unknown attempt (attempts > 0, provider_attempted_at: nil, provider_outcome_unknown: false)
      #    blocked at final gate MUST preserve unknown=true.
      dispatch_checks = 0
      legacy_unknown = create(:message_delivery, order: order, event: order.event,
        template: "final_gate_fixture", recipient: order.buyer_email, provider: "resend")
      legacy_unknown.update_columns(
        outbound_payload: payload,
        outbound_wire_body: wire,
        wire_body_digest: Digest::SHA256.hexdigest(wire),
        payload_digest: MessageWirePayload.payload_digest_for(payload),
        transport_context_digest: EmailService.transport_context_digest,
        status: MessageDelivery.statuses.fetch("failed"),
        attempts: 1,
        provider_id: nil,
        provider_attempted_at: nil,
        provider_outcome_unknown: false
      )

      MessageDeliveryJob.new.perform(legacy_unknown.id)

      expect(http).not_to have_received(:request)
      expect(legacy_unknown.reload).to have_attributes(
        status: "cancelled",
        provider_outcome_unknown: true,
        send_lease_token: nil
      )
      expect(legacy_unknown.unconfirmed_provider_result?).to be(true)
    end

    it "does not clear another worker's uncertainty during a lease or data race after attempt 1 claimed its lease" do
      order = create(:order, user: create(:user))
      delivery = create(:message_delivery, order: order, event: order.event,
        template: "order_confirmation", recipient: order.buyer_email, provider: "resend")

      # Worker A starts attempt 1 (previously_unknown: false). Before dispatch_prepared_delivery
      # finishes, Worker B takes over (attempts: 2), calls provider, times out ambiguously, and
      # releases its lease (send_lease_token: nil, provider_outcome_unknown: true).
      allow(EmailService).to receive(:send_delivery_payload).and_wrap_original do |original, row|
        MessageDelivery.where(id: row.id).update_all(
          attempts: 2,
          status: MessageDelivery.statuses.fetch("failed"),
          provider_outcome_unknown: true,
          last_error: "IOError: worker B lost provider response",
          send_lease_token: nil,
          send_lease_expires_at: nil
        )
        original.call(row)
      end
      allow(http).to receive(:request)

      expect { MessageDeliveryJob.new.perform(delivery.id) }
        .to raise_error(MessageWirePayload::Unavailable)
      expect(http).not_to have_received(:request)
      expect(delivery.reload).to have_attributes(
        status: "failed",
        attempts: 2,
        provider_outcome_unknown: true,
        last_error: "IOError: worker B lost provider response",
        send_lease_token: nil
      )
    end
  end

  describe "Finding 5: direct campaign dispatch enforces shared manage_marketing reauthorization boundary" do
    it "blocks direct EmailService dispatch when sender manage_marketing permission is revoked under a valid lease" do
      event = create(:event, :published)
      organization = event.organization
      organization.update!(
        marketing_mailing_address: "123 Marine Drive, Hagåtña, GU 96910",
        marketing_address_certified_at: Time.current
      )
      order = create(:order, event: event, marketing_opt_in: true)
      sender = create(:user)
      membership = create(:organization_membership, organization: organization, user: sender, role: :marketer)
      campaign = create(:communication_campaign, event: event, status: :sending, sent_by_user: sender)
      message = create(:message_delivery, event: event, order: order, communication_campaign: campaign,
        requested_by: sender, template: "communication_campaign", recipient: order.buyer_email, provider: "resend",
        metadata: {
          subject: campaign.subject,
          body: campaign.body,
          mailing_address: organization.marketing_mailing_address,
          organizer_name: organization.name
        })
      prepare_active_delivery(message, lease_token: "direct-campaign-lease", lease_expires_at: 3.minutes.from_now)

      # Revoke sender's manage_marketing permission while lease is still valid.
      OrganizationTeam.revoke!(membership: membership, actor: event.organizer_profile.user)
      allow(http).to receive(:request)

      expect { EmailService.send_delivery_payload(message.reload) }
        .to raise_error(EmailService::DispatchBlocked, /permission/i)
      expect(http).not_to have_received(:request)
      expect(message.reload).to have_attributes(
        status: "cancelled",
        send_lease_token: nil,
        provider_outcome_unknown: true
      )
      expect(campaign.reload).to have_attributes(
        status: "failed",
        last_error: CommunicationCampaign::AUTHORIZATION_ERROR
      )

      # Also verify direct EmailService.send_communication_campaign enforces the same boundary.
      campaign.update!(status: :sending, last_error: nil)
      message2 = create(:message_delivery, event: event, order: order, communication_campaign: campaign,
        requested_by: sender, template: "communication_campaign", recipient: order.buyer_email, provider: "resend",
        metadata: {
          subject: campaign.subject,
          body: campaign.body,
          mailing_address: organization.marketing_mailing_address,
          organizer_name: organization.name
        })
      prepare_active_delivery(message2, lease_token: "direct-campaign-lease-2", lease_expires_at: 3.minutes.from_now)

      expect { EmailService.send_communication_campaign(message2.reload) }
        .to raise_error(EmailService::DispatchBlocked, /permission/i)
      expect(http).not_to have_received(:request)
      expect(message2.reload).to have_attributes(status: "cancelled", send_lease_token: nil)
    end
  end

  describe "Finding 6: frozen guest order confirmation URLs stop replay when embedded guest credential is invalid" do
    it "stops replay after guest order is claimed or credential rotated while preserving valid guest and account-only confirmations" do
      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "true"
      event = create(:event, :published)

      # 1. Frozen guest confirmation whose order is claimed after ambiguous first send -> blocked, preserves unknown, no token leaked.
      claimed_order = create(:order, user: nil, event: event, status: :completed, buyer_email: "guest-claim@example.test")
      claimed_delivery = create(:message_delivery, order: claimed_order, event: event, template: "order_confirmation",
        recipient: claimed_order.buyer_email, provider: "resend")

      requests = []
      allow(http).to receive(:request) do |request|
        requests << [request.body.dup, request["Idempotency-Key"]]
        raise IOError, "lost confirmation response"
      end

      expect { MessageDeliveryJob.new.perform(claimed_delivery.id) }.to raise_error(IOError)
      expect(requests.size).to eq(1)
      embedded_token = claimed_delivery.reload.effective_outbound_payload.fetch("html")[/#guest_token=([^"&'\s<>]+)/, 1]
      expect(embedded_token).to be_present

      # Claim the guest order into an account (invalidates GuestOrderAccess).
      buyer_user = create(:user, email: claimed_order.buyer_email)
      claimed_order.update!(user: buyer_user)
      expect(GuestOrderAccess.find(CGI.unescape(embedded_token))).to be_nil

      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "false"
      MessageDeliveryJob.new.perform(claimed_delivery.id)

      expect(requests.size).to eq(1)
      expect(claimed_delivery.reload).to have_attributes(
        status: "cancelled",
        provider_outcome_unknown: true,
        send_lease_token: nil
      )
      expect(claimed_delivery.last_error).not_to include(embedded_token)
      expect(claimed_delivery.last_error).not_to include(CGI.unescape(embedded_token))

      # 2. Frozen guest confirmation with rotated credential -> blocked too.
      rotated_order = create(:order, user: nil, event: event, status: :completed, buyer_email: "guest-rot@example.test")
      rotated_delivery = create(:message_delivery, order: rotated_order, event: event, template: "order_confirmation",
        recipient: rotated_order.buyer_email, provider: "resend")
      prepare_active_delivery(rotated_delivery, encrypted: false, lease_token: "rot-lease", lease_expires_at: 3.minutes.from_now)
      GuestOrderAccess.issue!(rotated_order, rotate: true)

      expect { EmailService.send_delivery_payload(rotated_delivery.reload) }
        .to raise_error(EmailService::DispatchBlocked)
      expect(rotated_delivery.reload).to have_attributes(status: "cancelled", provider_outcome_unknown: true, send_lease_token: nil)

      # 3. Valid unclaimed guest confirmation replays byte-identically.
      valid_guest_order = create(:order, user: nil, event: event, status: :completed, buyer_email: "guest-valid@example.test")
      valid_guest_delivery = create(:message_delivery, order: valid_guest_order, event: event, template: "order_confirmation",
        recipient: valid_guest_order.buyer_email, provider: "resend")
      guest_requests = []
      allow(http).to receive(:request) do |request|
        guest_requests << [request.body.dup, request["Idempotency-Key"]]
        raise IOError, "lost valid guest response" if guest_requests.one?

        provider_response(200, '{"id":"valid_guest_ok"}')
      end
      expect { MessageDeliveryJob.new.perform(valid_guest_delivery.id) }.to raise_error(IOError)
      MessageDeliveryJob.new.perform(valid_guest_delivery.id)
      expect(guest_requests.size).to eq(2)
      expect(guest_requests.last).to eq(guest_requests.first)
      expect(valid_guest_delivery.reload).to have_attributes(status: "sent", provider_id: "valid_guest_ok")

      # 4. Account-only confirmation (no guest token) replays byte-identically.
      account_order = create(:order, user: buyer_user, event: event, status: :completed, buyer_email: buyer_user.email)
      account_delivery = create(:message_delivery, order: account_order, event: event, template: "order_confirmation",
        recipient: account_order.buyer_email, provider: "resend")
      account_requests = []
      allow(http).to receive(:request) do |request|
        account_requests << [request.body.dup, request["Idempotency-Key"]]
        raise IOError, "lost account response" if account_requests.one?

        provider_response(200, '{"id":"account_only_ok"}')
      end
      expect { MessageDeliveryJob.new.perform(account_delivery.id) }.to raise_error(IOError)
      MessageDeliveryJob.new.perform(account_delivery.id)
      expect(account_requests.size).to eq(2)
      expect(account_requests.last).to eq(account_requests.first)
      expect(account_delivery.reload).to have_attributes(status: "sent", provider_id: "account_only_ok")
    end
  end
end

RSpec.describe "Finding 1 (two-connection): privacy cleanup vs MessageProviderEventProcessor lock order", :non_transactional do
  self.use_transactional_tests = false

  before do
    clean_test_data
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return("true")
    SiteSetting.instance.update_columns(retention_purge_enabled: true)
  end

  after { clean_test_data }

  it "uses compatible delivery -> receipt lock order across concurrent receipt settlement and privacy confirmation cleanup without deadlock" do
    admin = create(:user, :admin)
    buyer = create(:user)
    privacy_request = PrivacyRequest.create!(
      kind: "deletion",
      user: buyer,
      requester_email: "deleted+request-lock@privacy.invalid",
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
      provider_id: "re_lock_compat_1",
      outbound_payload: { "from" => "tickets@example.test", "to" => buyer.email, "subject" => "Done", "html" => "<p>Done</p>" },
      outbound_wire_body: %({"from":"tickets@example.test","to":"#{buyer.email}","subject":"Done","html":"<p>Done</p>"}),
      wire_body_digest: Digest::SHA256.hexdigest(%({"from":"tickets@example.test","to":"#{buyer.email}","subject":"Done","html":"<p>Done</p>"})))
    receipt = MessageProviderEvent.create!(
      message_delivery: confirmation,
      provider: "resend",
      provider_event_id: "evt_lock_compat_1",
      provider_message_id: "re_lock_compat_1",
      event_type: "email.delivered",
      occurred_at: 1.minute.ago,
      received_at: 1.minute.ago,
      processed_at: nil,
      payload: { "error" => { "message" => "transient for #{buyer.email}" } }
    )

    # Interleave the two real paths concurrently on two PostgreSQL connections.
    # On unfixed code: cleanup holds delivery and waits for receipt, while
    # MessageProviderEventProcessor holds receipt and waits for delivery -> PG deadlock!
    delivery_locked = Queue.new
    processor_pid_q = Queue.new
    observed_contention = false
    outcomes = Queue.new

    t1 = Thread.new do
      cleanup_thread = Thread.current
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        conn.execute("SET lock_timeout = '3000ms'")
        cleanup_pid = Integer(conn.select_value("SELECT pg_backend_pid()"))
        # Pause cleanup right after acquiring delivery lock so t2 enters process_receipt! concurrently,
        # and only release once PostgreSQL reports t2 is blocked by this cleanup connection.
        allow(MessageProviderEvent).to receive(:where).and_wrap_original do |orig, *args|
          if args.first.is_a?(Hash) && args.first.key?(:message_delivery_id) && Thread.current == cleanup_thread
            delivery_locked << true
            peer_pid = Integer(Timeout.timeout(5) { processor_pid_q.pop })
            Timeout.timeout(3) do
              loop do
                blocked = conn.select_value(
                  "SELECT #{cleanup_pid} = ANY(pg_blocking_pids(#{peer_pid}))"
                )
                if blocked
                  observed_contention = true
                  break
                end
                sleep 0.01
              end
            end
          end
          orig.call(*args)
        end
        PrivacyRequestProcessor.finish_confirmation_cleanup!(PrivacyRequest.find(privacy_request.id), schedule_retry: false)
        outcomes << [:cleanup, :ok]
      rescue StandardError => error
        outcomes << [:cleanup, error]
      ensure
        conn.execute("SET lock_timeout = DEFAULT")
      end
    end

    t2 = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do |conn|
        conn.execute("SET lock_timeout = '3000ms'")
        Timeout.timeout(5) { delivery_locked.pop }
        processor_pid_q << conn.select_value("SELECT pg_backend_pid()")
        MessageProviderEventProcessor.new(provider_event_id: receipt.provider_event_id, event: nil)
          .process_receipt!(MessageProviderEvent.find(receipt.id), MessageDelivery.find(confirmation.id))
        outcomes << [:processor, :ok]
      rescue StandardError => error
        outcomes << [:processor, error]
      ensure
        conn.execute("SET lock_timeout = DEFAULT")
      end
    end

    Timeout.timeout(10) { t1.join }
    Timeout.timeout(10) { t2.join }

    results = [outcomes.pop, outcomes.pop].to_h
    expect(results[:cleanup]).to eq(:ok)
    expect(results[:processor]).to eq(:ok)
    expect(observed_contention).to be(true)

    confirmation.reload
    receipt.reload
    expect(confirmation.recipient).to eq("deleted@privacy.invalid")
    expect(confirmation.status).to eq("delivered")
    expect(confirmation.content_replay_block_reason).to eq("privacy_redacted")
    expect(receipt).to have_attributes(
      provider_event_id: "evt_lock_compat_1",
      provider_message_id: "re_lock_compat_1",
      payload: {},
      processing_error: nil
    )
    expect(receipt.processed_at).to be_present
  ensure
    t1&.kill if t1&.alive?
    t2&.kill if t2&.alive?
    t1&.join
    t2&.join
  end

  def clean_test_data
    unless Rails.env.test? && ActiveRecord::Base.connection_db_config.database.end_with?("_test")
      raise "Isolated test database required"
    end

    ActiveRecord::Base.connection.execute(<<~SQL)
      TRUNCATE TABLE audit_logs, audit_write_failures, organizations, users, organizer_profiles, events, site_settings, webhook_events, checkout_attempts, privacy_requests, message_deliveries, message_provider_events
      RESTART IDENTITY CASCADE
    SQL
  end
end
