# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Guest privacy challenge locking", :non_transactional, type: :request do
  self.use_transactional_tests = false

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return("true")
    SiteSetting.instance.update_columns(retention_purge_enabled: true)
    allow(EmailService).to receive(:configured?).and_return(true)
    allow(Resend::Emails).to receive(:send) { { id: SecureRandom.uuid } }
  end

  it "waits for the execution retention lock before duplicate verification can lock an order" do
    order = create(:order, user: nil, event: create(:event, :past))
    admin = create(:user, :admin)
    item = PrivacyRequest.create!(kind: "deletion", order: order, requester_email: order.buyer_email,
      verified_at: Time.current, guest_challenge_passed_at: Time.current, status: "verified",
      verified_emails: [order.buyer_email])
    processor = PrivacyRequestProcessor.new(item)
    request_locked = Queue.new
    verifier_pid = Queue.new
    blocked_locks = Queue.new

    allow(processor).to receive(:validate_locked_execution_eligibility!).and_wrap_original do |original|
      original.call
      request_locked << true
      blocked_locks << wait_for_blocked_locks(pop(verifier_pid))
    end

    execution = connected_thread { processor.execute!(actor: admin) }
    verification = connected_thread do
      pop(request_locked)
      verifier_pid << backend_pid
      PrivacyRequest.find(item.id).verify_guest_challenge!("654321")
    end

    expect(pop(blocked_locks)).to include(["advisory", 728314, 0])
    expect(thread_result(verification)).to be_falsey
    expect(thread_result(execution).executed_at).to be_present
    expect(order.reload.retention_anonymized_at).to be_present
    expect(item.reload.guest_challenge_attempts).to eq(0)
  ensure
    stop_threads(execution, verification)
  end

  it "waits for a receipt holding the delivery row and rejects its terminal state during activation" do
    exercise_activation_race do |delivery, while_locked|
      allow(WaitlistLocks).to receive(:for_delivery).and_wrap_original do |original, row, &process|
        original.call(row) do |*args|
          while_locked.call if row.id == delivery.id
          process.call(*args)
        end
      end

      receipt = MessageProviderEventProcessor.call(provider_event_id: "guest-challenge-bounce",
        event: { "type" => "email.bounced", "created_at" => Time.current.iso8601,
          "data" => { "email_id" => delivery.provider_id, "bounce" => { "type" => "Permanent" } } })
      expect(receipt.processed_at).to be_present
      expect(delivery.reload).to be_bounced
    end
  end

  it "waits for delivery redaction and cannot activate using the earlier acceptance" do
    exercise_activation_race do |delivery, while_locked|
      allow(delivery).to receive(:with_content_redaction_bypass).and_wrap_original do |original, **kwargs, &redact|
        while_locked.call
        original.call(**kwargs, &redact)
      end

      expect(DataRetention.anonymize_message_delivery!(delivery)).to be(true)
      expect(delivery.reload).to be_privacy_redacted
    end
  end

  it "rechecks the delivery after a receipt races a versioned code verification" do
    order = create(:order, user: nil)
    credential = GuestOrderAccess.challenge_credential(GuestOrderAccess.issue!(order))
    item = PrivacyRequest.create!(kind: "access", order: order, requester_email: order.buyer_email)
    code = "835794"
    item.issue_guest_challenge!(code: code, credential: credential)
    delivery = MessageDelivery.create!(channel: "email", template: "guest_privacy_challenge", provider: "resend",
      privacy_request: item, recipient: order.buyer_email, status: :sent, provider_id: "guest-code-accepted",
      sent_at: Time.current, idempotency_key: item.guest_challenge_delivery_key)
    delivery_locked = Queue.new
    verifier_pid = Queue.new

    allow(WaitlistLocks).to receive(:for_delivery).and_wrap_original do |original, row, &process|
      original.call(row) do |*args|
        delivery_locked << true
        expect(wait_for_blocked_locks(pop(verifier_pid))).not_to be_empty
        process.call(*args)
      end
    end

    writer = connected_thread do
      MessageProviderEventProcessor.call(provider_event_id: "guest-challenge-complaint",
        event: { "type" => "email.complained", "created_at" => Time.current.iso8601,
          "data" => { "email_id" => delivery.provider_id } })
    end
    verification = connected_thread do
      pop(delivery_locked)
      verifier_pid << backend_pid
      PrivacyRequest.find(item.id).verify_guest_challenge!(code)
    end

    expect(thread_result(writer).processed_at).to be_present
    expect(thread_result(verification)).to be(false)
    expect(item.reload).to have_attributes(status: "submitted", guest_challenge_attempts: 0)
  ensure
    stop_threads(writer, verification)
  end

  def exercise_activation_race
    order = create(:order, user: nil, event: create(:event, :past))
    token = GuestOrderAccess.issue!(order)
    accepted = Queue.new
    activate = Queue.new
    blocked_locks = Queue.new

    allow(EmailService).to receive(:send_guest_privacy_challenge_now).and_wrap_original do |original, *args, **kwargs|
      delivery = original.call(*args, **kwargs)
      accepted << [delivery.id, backend_pid]
      pop(activate)
      delivery
    end

    activation = connected_thread do
      session = ActionDispatch::Integration::Session.new(Rails.application)
      session.post "/api/v1/guest_privacy_requests", params: { kind: "access", order_id: order.id, guest_token: token }
      session.response
    end
    writer = connected_thread do
      delivery_id, activation_pid = pop(accepted)
      delivery = MessageDelivery.find(delivery_id)
      yield delivery, -> {
        activate << true
        blocked_locks << wait_for_blocked_locks(activation_pid)
      }
    end

    expect(pop(blocked_locks)).not_to be_empty
    thread_result(writer)
    expect(thread_result(activation)).to have_http_status(:service_unavailable)
    expect(PrivacyRequest.find_by!(order: order)).to have_attributes(status: "blocked", guest_challenge_digest: nil)
  ensure
    stop_threads(activation, writer)
  end

  def wait_for_blocked_locks(waiter_pid)
    connection = ActiveRecord::Base.connection
    writer_pid = backend_pid
    Timeout.timeout(10) do
      loop do
        rows = ActiveRecord::Base.uncached do
          connection.select_rows(<<~SQL)
            SELECT locktype, classid::bigint, objid::bigint FROM pg_locks
            WHERE pid = #{Integer(waiter_pid)} AND NOT granted
              AND #{Integer(writer_pid)} = ANY(pg_blocking_pids(#{Integer(waiter_pid)}))
          SQL
        end
        return rows if rows.any?

        sleep 0.01
      end
    end
  end

  def backend_pid
    ActiveRecord::Base.connection.select_value("SELECT pg_backend_pid()")
  end

  def connected_thread(&block)
    Thread.new { ActiveRecord::Base.connection_pool.with_connection(&block) }
  end

  def pop(latch)
    Timeout.timeout(15) { latch.pop }
  end

  def thread_result(thread)
    Timeout.timeout(15) { thread.value }
  end

  def stop_threads(*threads)
    threads.compact.each do |thread|
      if thread.alive?
        thread.kill
        thread.join
      end
    end
  end
end
