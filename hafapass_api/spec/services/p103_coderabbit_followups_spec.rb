# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Phase 1 p1.03 CodeRabbit review 6208723564 follow-ups" do
  include ActiveSupport::Testing::TimeHelpers

  let(:admin) { create(:user, :admin) }

  before do
    ActiveJob::Base.queue_adapter.enqueued_jobs.clear if ActiveJob::Base.queue_adapter.respond_to?(:enqueued_jobs)
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return("true")
    SiteSetting.instance.update_columns(retention_purge_enabled: true)
    allow(ClerkIdentity).to receive(:delete_user).and_return(true)
    allow(S3Service).to receive(:delete_upload!)
  end

  describe "Major 4815302946: retryable failed confirmation defers cleanup until retry sends" do
    it "defers cleanup in RuntimeRecoveryJob and PrivacyRequestProcessor while a confirmation awaits retry, then sends on retry" do
      buyer_email = "retryable-confirm@example.test"
      event = create(:event, :past)
      order = create(:order, user: nil, buyer_email: buyer_email, buyer_name: "Retry Buyer", event: event)
      req = PrivacyRequest.create!(
        kind: "deletion",
        order: order,
        requester_email: buyer_email,
        status: "partially_completed",
        verified_at: 10.minutes.ago,
        verified_by: admin,
        executed_at: 5.minutes.ago,
        executed_by: admin,
        guest_challenge_passed_at: 10.minutes.ago,
        result: {
          "order_count" => 1,
          "confirmation_cleanup_pending" => true,
          "execution_audit_pending" => true
        }
      )

      confirmation = create(
        :message_delivery,
        privacy_request: req,
        order: nil,
        event: nil,
        template: "privacy_request_confirmation",
        recipient: buyer_email,
        provider: "resend",
        provider_id: nil,
        idempotency_key: "privacy-confirmation/#{req.id}",
        status: :queued,
        attempts: 0
      )
      req.update!(result: req.result.merge("pending_confirmation_redaction_delivery_ids" => [confirmation.id]))

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_retry_confirm_key")
      allow(Resend::Emails).to receive(:send).and_raise(Resend::Error::RateLimitExceededError.new("rate limited", 429))

      # First attempt fails transiently: MessageDeliveryJob marks the row failed, clears its lease,
      # and retry_on schedules a retry.
      MessageDeliveryJob.perform_now(confirmation.id)
      confirmation.reload
      expect(confirmation.status).to eq("failed")
      expect(confirmation.attempts).to eq(1)
      expect(confirmation.send_lease_token).to be_nil

      # RuntimeRecoveryJob must treat the retryable failed confirmation as in flight.
      recovery = RuntimeRecoveryJob.new
      expect(
        recovery.send(:pending_confirmation_deliveries_scope, now: Time.current)
          .where(privacy_request_id: req.id).exists?
      ).to be(true)
      expect(
        recovery.send(:privacy_cleanup_eligible?, req, now: Time.current, require_no_pending_deliveries: true)
      ).to be(false)

      # PrivacyRequestProcessor cleanup must defer without redacting or blocking replay.
      cleanup_result = PrivacyRequestProcessor.finish_confirmation_cleanup!(req, schedule_retry: false)
      expect(cleanup_result[:status]).to eq(:deferred)

      confirmation.reload
      expect(confirmation.content_replay_blocked?).to be(false)
      expect(confirmation.recipient).to eq(buyer_email)

      # The retry sends successfully through MessageDeliveryJob.
      allow(Resend::Emails).to receive(:send).and_return({ id: "re_confirm_retry_ok" })

      MessageDeliveryJob.perform_now(confirmation.id)

      confirmation.reload
      expect(confirmation.status).to eq("sent")
      expect(confirmation.provider_id).to eq("re_confirm_retry_ok")

      # Once sent, cleanup redacts and settles the deletion request.
      final_result = PrivacyRequestProcessor.finish_confirmation_cleanup!(req.reload, schedule_retry: false)
      expect(final_result[:status]).to eq(:completed)
      expect(confirmation.reload.content_replay_block_reason).to eq("privacy_redacted")
      expect(req.reload.status).to eq("completed")
    end

    it "still redacts a terminally exhausted failed confirmation (attempts >= 5)" do
      buyer_email = "exhausted-confirm@example.test"
      event = create(:event, :past)
      order = create(:order, user: nil, buyer_email: buyer_email, event: event)
      req = PrivacyRequest.create!(
        kind: "deletion",
        order: order,
        requester_email: buyer_email,
        status: "partially_completed",
        verified_at: 10.minutes.ago,
        verified_by: admin,
        executed_at: 5.minutes.ago,
        executed_by: admin,
        guest_challenge_passed_at: 10.minutes.ago,
        result: {
          "order_count" => 1,
          "confirmation_cleanup_pending" => true,
          "execution_audit_pending" => true
        }
      )
      confirmation = create(
        :message_delivery,
        privacy_request: req,
        order: nil,
        event: nil,
        template: "privacy_request_confirmation",
        recipient: buyer_email,
        provider: "resend",
        provider_id: nil,
        status: :failed,
        attempts: 5,
        failed_at: 30.seconds.ago,
        provider_attempted_at: 30.seconds.ago,
        provider_outcome_unknown: false,
        send_lease_token: nil,
        send_lease_expires_at: nil
      )
      req.update!(result: req.result.merge("pending_confirmation_redaction_delivery_ids" => [confirmation.id]))

      final_result = PrivacyRequestProcessor.finish_confirmation_cleanup!(req, schedule_retry: false)
      expect(final_result[:status]).to eq(:completed)
      expect(confirmation.reload.content_replay_block_reason).to eq("privacy_redacted")
    end

    it "redacts and settles after 5 pre-claim ProviderDisabled failures even though attempts stays 0" do
      buyer_email = "preclaim-provider-disabled@example.test"
      event = create(:event, :past)
      order = create(:order, user: nil, buyer_email: buyer_email, buyer_name: "Preclaim Buyer", event: event)
      req = PrivacyRequest.create!(
        kind: "deletion",
        order: order,
        requester_email: buyer_email,
        status: "partially_completed",
        verified_at: 10.minutes.ago,
        verified_by: admin,
        executed_at: 5.minutes.ago,
        executed_by: admin,
        guest_challenge_passed_at: 10.minutes.ago,
        result: {
          "order_count" => 1,
          "confirmation_cleanup_pending" => true,
          "execution_audit_pending" => true
        }
      )
      confirmation = create(
        :message_delivery,
        privacy_request: req,
        order: nil,
        event: nil,
        template: "privacy_request_confirmation",
        recipient: buyer_email,
        provider: "resend",
        provider_id: nil,
        idempotency_key: "privacy-confirmation/#{req.id}",
        status: :queued,
        attempts: 0
      )
      req.update!(result: req.result.merge("pending_confirmation_redaction_delivery_ids" => [confirmation.id]))

      allow(EmailService).to receive(:configured?).and_return(false)
      allow(Rails.env).to receive(:production?).and_return(true)

      # Run all 5 ActiveJob retry_on executions failing before lease claim (ProviderDisabled).
      job = MessageDeliveryJob.new(confirmation.id)
      4.times do
        ActiveJob::Base.execute(job.serialize)
        enqueued = ActiveJob::Base.queue_adapter.enqueued_jobs.pop
        expect(enqueued).to be_present
        job = MessageDeliveryJob.deserialize(enqueued.stringify_keys.merge(
          "job_class" => "MessageDeliveryJob",
          "arguments" => enqueued[:args],
          "executions" => enqueued[:executions] || (job.executions + 1),
          "exception_executions" => enqueued[:exception_executions] || job.exception_executions
        ))
      end

      expect { ActiveJob::Base.execute(job.serialize) }.to raise_error(EmailService::ProviderDisabled)

      confirmation.reload
      expect(confirmation.status).to eq("failed")
      expect(confirmation.attempts).to eq(0)
      expect(confirmation.provider_replay_expired?).to be(false)
      expect(ActiveJob::Base.queue_adapter.enqueued_jobs).to be_empty

      recovery = RuntimeRecoveryJob.new
      expect(
        recovery.send(:pending_confirmation_deliveries_scope, now: Time.current)
          .where(privacy_request_id: req.id).exists?
      ).to be(false)
      expect(
        recovery.send(:privacy_cleanup_eligible?, req, now: Time.current, require_no_pending_deliveries: true)
      ).to be(true)

      final_result = PrivacyRequestProcessor.finish_confirmation_cleanup!(req, schedule_retry: false)
      expect(final_result[:status]).to eq(:completed)
      expect(confirmation.reload.content_replay_block_reason).to eq("privacy_redacted")
      expect(confirmation.recipient).to eq("deleted@privacy.invalid")
      expect(req.reload.status).to eq("completed")
      expect(req.requester_email).to eq("deleted+request-#{req.id}@privacy.invalid")
    end

    it "redacts and settles after exhausted pre-claim TransportContextChanged failures with attempts == 1" do
      buyer_email = "preclaim-transport-changed@example.test"
      event = create(:event, :past)
      order = create(:order, user: nil, buyer_email: buyer_email, buyer_name: "Transport Buyer", event: event)
      req = PrivacyRequest.create!(
        kind: "deletion",
        order: order,
        requester_email: buyer_email,
        status: "partially_completed",
        verified_at: 10.minutes.ago,
        verified_by: admin,
        executed_at: 5.minutes.ago,
        executed_by: admin,
        guest_challenge_passed_at: 10.minutes.ago,
        result: {
          "order_count" => 1,
          "confirmation_cleanup_pending" => true,
          "execution_audit_pending" => true
        }
      )
      confirmation = create(
        :message_delivery,
        privacy_request: req,
        order: nil,
        event: nil,
        template: "privacy_request_confirmation",
        recipient: buyer_email,
        provider: "resend",
        provider_id: nil,
        status: :failed,
        attempts: 1,
        failed_at: 10.seconds.ago,
        provider_attempted_at: 10.seconds.ago,
        provider_outcome_unknown: false,
        transport_context_digest: "stale-digest",
        send_lease_token: nil,
        send_lease_expires_at: nil
      )
      req.update!(result: req.result.merge("pending_confirmation_redaction_delivery_ids" => [confirmation.id]))

      # No pending retry job remains in queue_adapter.enqueued_jobs.
      recovery = RuntimeRecoveryJob.new
      expect(
        recovery.send(:pending_confirmation_deliveries_scope, now: Time.current)
          .where(privacy_request_id: req.id).exists?
      ).to be(false)

      final_result = PrivacyRequestProcessor.finish_confirmation_cleanup!(req, schedule_retry: false)
      expect(final_result[:status]).to eq(:completed)
      expect(confirmation.reload.content_replay_block_reason).to eq("privacy_redacted")
      expect(req.reload.status).to eq("completed")
    end

    it "backs off cleanup retry scheduling using the pending MessageDeliveryJob scheduled_at instead of 1-second polling" do
      buyer_email = "backed-off-retry@example.test"
      event = create(:event, :past)
      order = create(:order, user: nil, buyer_email: buyer_email, buyer_name: "Backoff Buyer", event: event)
      req = PrivacyRequest.create!(
        kind: "deletion",
        order: order,
        requester_email: buyer_email,
        status: "partially_completed",
        verified_at: 10.minutes.ago,
        verified_by: admin,
        executed_at: 5.minutes.ago,
        executed_by: admin,
        guest_challenge_passed_at: 10.minutes.ago,
        result: {
          "order_count" => 1,
          "confirmation_cleanup_pending" => true,
          "execution_audit_pending" => true
        }
      )
      confirmation = create(
        :message_delivery,
        privacy_request: req,
        order: nil,
        event: nil,
        template: "privacy_request_confirmation",
        recipient: buyer_email,
        provider: "resend",
        provider_id: nil,
        status: :failed,
        attempts: 2,
        failed_at: 1.second.ago,
        provider_attempted_at: 1.second.ago,
        provider_outcome_unknown: false
      )
      req.update!(result: req.result.merge("pending_confirmation_redaction_delivery_ids" => [confirmation.id]))

      now = Time.current
      retry_at = now + 83.seconds
      MessageDeliveryJob.set(wait_until: retry_at).perform_later(confirmation.id)

      cleanup_result = PrivacyRequestProcessor.finish_confirmation_cleanup!(req, schedule_retry: true)
      expect(cleanup_result[:status]).to eq(:deferred)

      cleanup_job = ActiveJob::Base.queue_adapter.enqueued_jobs.find do |entry|
        entry[:job] == PrivacyRequestConfirmationCleanupJob && entry[:args] == [req.id]
      end
      expect(cleanup_job).to be_present
      expect(Time.zone.at(cleanup_job[:at])).to be >= retry_at
      expect(Time.zone.at(cleanup_job[:at])).to be > now + 10.seconds
    end

    it "handles Solid Queue live scheduled retry, exhausted FailedExecution, and hard retry-horizon expiration" do
      previous_adapter = ActiveJob::Base.queue_adapter
      ActiveJob::Base.queue_adapter = :solid_queue
      allow(RuntimeConfiguration).to receive(:solid_queue?).and_return(true)

      buyer_email = "solid-queue-retry@example.test"
      event = create(:event, :past)
      order = create(:order, user: nil, buyer_email: buyer_email, buyer_name: "SQ Buyer", event: event)
      req = PrivacyRequest.create!(
        kind: "deletion",
        order: order,
        requester_email: buyer_email,
        status: "partially_completed",
        verified_at: 10.minutes.ago,
        verified_by: admin,
        executed_at: 5.minutes.ago,
        executed_by: admin,
        guest_challenge_passed_at: 10.minutes.ago,
        result: {
          "order_count" => 1,
          "confirmation_cleanup_pending" => true,
          "execution_audit_pending" => true
        }
      )
      confirmation = create(
        :message_delivery,
        privacy_request: req,
        order: nil,
        event: nil,
        template: "privacy_request_confirmation",
        recipient: buyer_email,
        provider: "resend",
        provider_id: nil,
        status: :failed,
        attempts: 0,
        failed_at: 2.seconds.ago,
        provider_outcome_unknown: false
      )
      req.update!(result: req.result.merge("pending_confirmation_redaction_delivery_ids" => [confirmation.id]))

      # 1. Live scheduled retry in Solid Queue -> defers and schedules cleanup at/after retry scheduled_at.
      retry_at = 90.seconds.from_now
      aj = MessageDeliveryJob.set(wait_until: retry_at).perform_later(confirmation.id)
      sq_job = SolidQueue::Job.find_by!(active_job_id: aj.job_id)

      recovery = RuntimeRecoveryJob.new
      expect(
        recovery.send(:pending_confirmation_deliveries_scope, now: Time.current)
          .where(privacy_request_id: req.id).exists?
      ).to be(true)

      deferred = PrivacyRequestProcessor.finish_confirmation_cleanup!(req, schedule_retry: true)
      expect(deferred[:status]).to eq(:deferred)
      cleanup_sq_job = SolidQueue::Job.where(class_name: "PrivacyRequestConfirmationCleanupJob", finished_at: nil)
        .order(:id).last
      expect(cleanup_sq_job).to be_present
      expect(cleanup_sq_job.scheduled_execution.scheduled_at).to be >= retry_at - 1.second
      cleanup_sq_job.scheduled_execution.destroy!
      cleanup_sq_job.destroy!

      # 2. Hard horizon ceiling: even with a live Solid Queue job, past CONFIRMATION_FAILED_RETRY_HORIZON it settles.
      confirmation.update_columns(failed_at: 16.minutes.ago)
      expect(
        recovery.send(:pending_confirmation_deliveries_scope, now: Time.current)
          .where(privacy_request_id: req.id).exists?
      ).to be(false)

      # 3. Exhausted FailedExecution (within horizon, attempts == 0): settles immediately!
      confirmation.update_columns(failed_at: 2.seconds.ago)
      sq_job.scheduled_execution&.destroy!
      sq_job.failed_with(EmailService::ProviderDisabled.new("disabled"))

      expect(
        recovery.send(:pending_confirmation_deliveries_scope, now: Time.current)
          .where(privacy_request_id: req.id).exists?
      ).to be(false)

      settled = PrivacyRequestProcessor.finish_confirmation_cleanup!(req.reload, schedule_retry: false)
      expect(settled[:status]).to eq(:completed)
      expect(confirmation.reload.content_replay_block_reason).to eq("privacy_redacted")
      expect(req.reload.status).to eq("completed")
    ensure
      ActiveJob::Base.queue_adapter = previous_adapter
    end
  end

  describe "Minor 4815302941: expired challenge before activation returns 403 and blocks request", type: :request do
    it "returns :expired from issue_guest_challenge! without storing a digest when the deadline has passed" do
      guest = create(:order, user: nil, buyer_email: "expired-issue@example.test", event: create(:event, :past))
      token = GuestOrderAccess.issue!(guest, expires_at: 5.seconds.from_now)
      credential = GuestOrderAccess.challenge_credential(token)
      item = PrivacyRequest.create!(kind: "access", order: guest, requester_email: guest.buyer_email, verified_emails: [])

      travel 10.seconds do
        expect(item.issue_guest_challenge!(code: "123456", credential: credential)).to eq(:expired)
      end

      item.reload
      expect(item.guest_challenge_digest).to be_nil
      expect(item.guest_challenge_expires_at).to be_nil
    end

    it "maps an expired activation to the blocked 403 ineligible path instead of returning 201" do
      guest = create(:order, user: nil, buyer_email: "expired-before-activate@example.test", event: create(:event, :past))
      token = GuestOrderAccess.issue!(guest, expires_at: 5.seconds.from_now)
      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_exp_activate_key")
      allow(Resend::Emails).to receive(:send).and_return({ id: "re_exp_activate_ok" })

      # Simulate the signed link expiring right after the eligibility check and before issue_guest_challenge! runs.
      allow_any_instance_of(PrivacyRequest).to receive(:issue_guest_challenge!).and_wrap_original do |orig, **kwargs|
        orig.call(**kwargs, now: kwargs[:credential].expires_at + 1.second)
      end

      post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest.id, guest_token: token }

      expect(response).to have_http_status(:forbidden)
      item = PrivacyRequest.order(:id).last
      expect(item.status).to eq("blocked")
      expect(item.guest_challenge_digest).to be_nil
      expect(item.result).to include("challenge_activation_blocked" => true)
    end
  end

  describe "Minor 4815302943: callable objects without #arity in register_template_eligibility" do
    let(:template_name) { "callable_object_eligibility_test" }

    after do
      MessageDeliveryJob.unregister_template_eligibility(template_name)
    end

    it "supports a 1-arg callable object without #arity" do
      seen_deliveries = []
      callable = Class.new do
        define_method(:call) do |delivery|
          seen_deliveries << delivery.id
          { allowed: false, reason: "Blocked by 1-arg callable", status: :cancelled }
        end
      end.new

      expect(callable).not_to respond_to(:arity)
      MessageDeliveryJob.register_template_eligibility(template_name, callable)

      delivery = create(:message_delivery, template: template_name, recipient: "callable1@example.test")
      outcome = MessageDeliveryJob.evaluate_template_eligibility(delivery, phase: :prepare)

      expect(seen_deliveries).to eq([delivery.id])
      expect(outcome).to include(allowed: false, reason: "Blocked by 1-arg callable", status: :cancelled)
    end

    it "supports a 2-arg callable object accepting phase: without #arity" do
      seen_phases = []
      callable = Class.new do
        define_method(:call) do |_delivery, phase:|
          seen_phases << phase
          { allowed: true }
        end
      end.new

      expect(callable).not_to respond_to(:arity)
      MessageDeliveryJob.register_template_eligibility(template_name, callable)

      delivery = create(:message_delivery, template: template_name, recipient: "callable2@example.test")
      outcome = MessageDeliveryJob.evaluate_template_eligibility(delivery, phase: :dispatch)

      expect(seen_phases).to eq([:dispatch])
      expect(outcome).to eq(allowed: true)
    end
  end

  describe "Minor 4815302952: Resend non-object JSON body ([]) settles guest challenge delivery", type: :request do
    it "normalizes Resend SDK transform_keys! NoMethodError into UnknownProviderResult, settles delivery, and blocks the request" do
      guest = create(:order, user: nil, buyer_email: "array-json-resend@example.test", event: create(:event, :past))
      token = GuestOrderAccess.issue!(guest)

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_array_body_test_key")

      fake_http_response = instance_double(
        HTTParty::Response,
        body: "[]",
        parsed_response: [],
        headers: { "content-type" => "application/json" }
      )
      allow(HTTParty).to receive(:send).with(:post, anything, anything).and_return(fake_http_response)

      post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest.id, guest_token: token }

      expect(response).to have_http_status(:service_unavailable)
      item = PrivacyRequest.order(:id).last
      expect(item.status).to eq("blocked")
      expect(item.guest_challenge_digest).to be_nil
      expect(item.result).to include("challenge_delivery_failed" => true)

      delivery = MessageDelivery.find_by!(privacy_request_id: item.id, template: PrivacyRequest::GUEST_CHALLENGE_TEMPLATE)
      expect(delivery.status).to eq("failed")
      expect(delivery.last_error).to eq("MessageDeliveryJob::UnknownProviderResult")
      expect(delivery.send_lease_token).to be_nil
      expect(delivery.send_lease_expires_at).to be_nil
      expect(delivery.provider_outcome_unknown).to be(true)
    end
  end

  describe "Major 4815302949: bounded retention lock wait for guest challenge create, activation, and verify", type: :request do
    self.use_transactional_tests = false

    around do |example|
      clean_tables
      example.run
    ensure
      clean_tables
    end

    def clean_tables
      unless Rails.env.test? && ActiveRecord::Base.connection_db_config.database.end_with?("_test")
        raise "Isolated test database required"
      end

      ActiveRecord::Base.connection.execute(<<~SQL)
        TRUNCATE TABLE audit_logs, audit_write_failures, organizations, users, organizer_profiles, events, site_settings,
          orders, privacy_requests, message_deliveries, message_provider_events, legal_holds
        RESTART IDENTITY CASCADE
      SQL
    end

    def hold_retention_lock_in_background
      lock_acquired = Queue.new
      release_lock = Queue.new
      holder = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          LegalHold.with_retention_lock do
            lock_acquired << true
            Timeout.timeout(10) { release_lock.pop }
          end
        end
      end
      Timeout.timeout(5) { lock_acquired.pop }
      yield
    ensure
      release_lock << true
      holder&.join(5)
    end

    it "returns a retryable 503 and blocks the request if the global retention lock is held before send" do
      allow(ENV).to receive(:[]).with("HAFAPASS_GUEST_CHALLENGE_LOCK_TIMEOUT_MS").and_return("100")
      guest = create(:order, user: nil, buyer_email: "lock-timeout-create@example.test", event: create(:event, :past))
      token = GuestOrderAccess.issue!(guest)
      send_calls = 0
      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend::Emails).to receive(:send) do
        send_calls += 1
        { id: "should-not-send" }
      end

      hold_retention_lock_in_background do
        post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest.id, guest_token: token }
      end

      expect(response).to have_http_status(:service_unavailable)
      expect(response.headers["Retry-After"]).to eq("60")
      expect(response.parsed_body["retryable"]).to be(true)
      expect(send_calls).to eq(0)

      item = PrivacyRequest.order(:id).last
      expect(item.status).to eq("blocked")
      expect(item.guest_challenge_digest).to be_nil
      expect(item.result).to include("challenge_delivery_failed" => true, "retryable" => true)
    end

    it "keeps the code inactive and does not replay delivery if activation times out on the retention lock after provider acceptance" do
      allow(ENV).to receive(:[]).with("HAFAPASS_GUEST_CHALLENGE_LOCK_TIMEOUT_MS").and_return("100")
      guest = create(:order, user: nil, buyer_email: "lock-timeout-activate@example.test", event: create(:event, :past))
      token = GuestOrderAccess.issue!(guest)
      send_calls = 0
      lock_acquired = Queue.new
      release_lock = Queue.new
      holder = nil

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_lock_timeout_activate_key")
      allow(Resend::Emails).to receive(:send) do
        send_calls += 1
        holder = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            LegalHold.with_retention_lock do
              lock_acquired << true
              Timeout.timeout(10) { release_lock.pop }
            end
          end
        end
        Timeout.timeout(5) { lock_acquired.pop }
        { id: "re_accepted_then_lock_timeout" }
      end

      begin
        post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest.id, guest_token: token }
      ensure
        release_lock << true
        holder&.join(5)
      end

      expect(response).to have_http_status(:service_unavailable)
      expect(response.headers["Retry-After"]).to eq("60")
      expect(response.parsed_body["retryable"]).to be(true)
      expect(response.parsed_body["error"]).to eq(
        "We couldn't activate that verification code in time. Please request a new code."
      )
      expect(send_calls).to eq(1)

      item = PrivacyRequest.order(:id).last
      expect(item.status).to eq("blocked")
      expect(item.guest_challenge_digest).to be_nil
      expect(item.result).to include("challenge_activation_blocked" => true, "retryable" => true)

      delivery = MessageDelivery.find_by!(privacy_request_id: item.id, template: PrivacyRequest::GUEST_CHALLENGE_TEMPLATE)
      expect(delivery.status).to eq("sent")
      expect(delivery.provider_id).to eq("re_accepted_then_lock_timeout")
    end

    it "returns a retryable 503 on verify without incrementing attempts when the retention lock is held" do
      allow(ENV).to receive(:[]).with("HAFAPASS_GUEST_CHALLENGE_LOCK_TIMEOUT_MS").and_return("100")
      guest = create(:order, user: nil, buyer_email: "lock-timeout-verify@example.test", event: create(:event, :past))
      token = GuestOrderAccess.issue!(guest)
      emitted_code = nil
      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_lock_timeout_verify_key")
      allow(Resend::Emails).to receive(:send) do |payload, **_opts|
        emitted_code = payload["html"][%r{<strong>(\d{6})</strong>}, 1]
        { id: "re_verify_lock_ok" }
      end

      post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: guest.id, guest_token: token }
      expect(response).to have_http_status(:created)
      item = PrivacyRequest.find(response.parsed_body.fetch("id"))

      hold_retention_lock_in_background do
        post "/api/v1/guest_privacy_requests/#{item.id}/verify", params: { code: emitted_code }
      end

      expect(response).to have_http_status(:service_unavailable)
      expect(response.headers["Retry-After"]).to eq("5")
      expect(response.parsed_body["retryable"]).to be(true)
      expect(item.reload.guest_challenge_attempts).to eq(0)
      expect(item.status).to eq("submitted")

      # Once the lock is released, verification succeeds with the same code.
      post "/api/v1/guest_privacy_requests/#{item.id}/verify", params: { code: emitted_code }
      expect(response).to have_http_status(:ok)
      expect(item.reload.verified?).to be(true)
    end

    it "bounds lock waits plus provider timeout within a single 19-second request deadline" do
      guest = create(:order, user: nil, buyer_email: "budget-bound@example.test", event: create(:event, :past))
      token = GuestOrderAccess.issue!(guest)
      credential = GuestOrderAccess.challenge_credential(token)
      item = PrivacyRequest.create!(kind: "access", order: guest, requester_email: guest.buyer_email, verified_emails: [])

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_budget_bound_key")

      observed_timeout = nil
      allow(Timeout).to receive(:timeout).and_wrap_original do |orig, sec, *args, &blk|
        observed_timeout = sec
        orig.call(sec, *args, &blk)
      end
      allow(Resend::Emails).to receive(:send).and_return({ id: "re_budget_ok" })

      # Simulate 4 seconds already consumed by earlier lock waits on a 19s request deadline (15s remaining),
      # leaving 13s for provider I/O after reserving 2s for the activation lock.
      now_mono = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      tight_deadline = now_mono + 15.0

      EmailService.send_guest_privacy_challenge_now(item, "654321", credential: credential, request_deadline: tight_deadline)
      expect(observed_timeout).to be <= 13.0
      expect(observed_timeout).to be > 12.0

      # When remaining budget cannot even cover the activation lock reserve, fail before calling Resend.
      item2 = PrivacyRequest.create!(kind: "access", order: guest, requester_email: guest.buyer_email, verified_emails: [])
      send_calls = 0
      allow(Resend::Emails).to receive(:send) do
        send_calls += 1
        { id: "should-not-send" }
      end
      exhausted_deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1.5
      expect do
        EmailService.send_guest_privacy_challenge_now(item2, "123456", credential: credential, request_deadline: exhausted_deadline)
      end.to raise_error(Timeout::Error)
      expect(send_calls).to eq(0)
    end
  end
end
