# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Delivery content purge concurrency (two-connection PostgreSQL)", :non_transactional, type: :request do
  self.use_transactional_tests = false

  before do
    clean_test_data
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return("true")
    SiteSetting.instance.update_columns(retention_purge_enabled: true)
    allow(EmailService).to receive(:configured?).and_return(true)
  end

  after { clean_test_data }

  def build_prepared_delivery(order:, status:, content_finalized_at: 40.days.ago, provider_id: nil,
    template: "order_confirmation", encrypted: true, extra: {})
    payload = {
      "from" => "tickets@example.test",
      "to" => order.buyer_email,
      "subject" => "Race check",
      "html" => "<p>Race content #{SecureRandom.hex(4)}</p>"
    }
    wire = JSON.generate(payload)
    digest = Digest::SHA256.hexdigest(wire)
    content_attrs = if encrypted
      {
        outbound_payload: {},
        outbound_wire_body: nil,
        encrypted_outbound_payload: wire,
        encrypted_outbound_wire_body: wire,
        wire_body_digest: digest
      }
    else
      {
        outbound_payload: payload,
        outbound_wire_body: wire,
        encrypted_outbound_payload: nil,
        encrypted_outbound_wire_body: nil,
        wire_body_digest: digest
      }
    end

    delivery = create(:message_delivery,
      order: order,
      event: order.event,
      template: template,
      recipient: order.buyer_email,
      provider: "resend",
      provider_id: provider_id,
      status: status,
      attempts: status == :failed ? 1 : 0,
      failed_at: status == :failed ? 40.days.ago : nil,
      sent_at: status == :sent ? 40.days.ago : nil,
      provider_attempted_at: status == :failed ? 40.days.ago : nil,
      provider_outcome_unknown: false,
      payload_digest: MessageWirePayload.payload_digest_for(payload),
      transport_context_digest: EmailService.transport_context_digest,
      **content_attrs,
      **extra)
    delivery.update_columns(content_finalized_at: content_finalized_at) if content_finalized_at
    [delivery.reload, payload, wire, digest]
  end

  it "Order 1 (retry lock first): blocks purge on the same delivery lock while support resend commits replay_requested_at and preserves content" do
    order = create(:order, event: create(:event, :past))
    support = create(:user, role: :support)
    delivery, payload, wire, digest = build_prepared_delivery(
      order: order,
      status: :failed,
      content_finalized_at: nil,
      encrypted: true
    )

    resend_locked = Queue.new
    purge_pid = Queue.new
    blocked_locks = Queue.new
    purge_finished = Queue.new

    # Hold the delivery lock inside support resend while purge tries to acquire the same row lock
    allow_any_instance_of(MessageDelivery).to receive(:with_lock).and_wrap_original do |original, *args, &block|
      original.call(*args) do
        if original.receiver.id == delivery.id && Thread.current[:role] == :resend
          resend_locked << true
          blocked_locks << wait_for_blocked_locks(pop(purge_pid))
        end
        block.call
      end
    end

    resend_thread = connected_thread do
      Thread.current[:role] = :resend
      session = ActionDispatch::Integration::Session.new(Rails.application)
      session.post "/api/v1/support/message_deliveries/#{delivery.id}/resend", headers: auth_headers(support)
      session.response
    ensure
      Thread.current[:role] = nil
    end

    purge_thread = connected_thread do
      pop(resend_locked)
      purge_pid << backend_pid
      result = DataRetention.purge_delivery_content!(MessageDelivery.find(delivery.id))
      purge_finished << result
      result
    end

    expect(pop(blocked_locks)).not_to be_empty
    expect(thread_result(resend_thread)).to have_http_status(:accepted)
    expect(thread_result(purge_thread)).to be(false)

    reloaded = MessageDelivery.find(delivery.id)
    expect(reloaded.content_purged_at).to be_nil
    expect(reloaded.content_replay_blocked?).to be(false)
    expect(reloaded.replay_requested_at).to be_present
    expect(reloaded.effective_outbound_payload).to eq(payload)
    expect(reloaded.effective_outbound_wire_body).to eq(wire)
    expect(reloaded.wire_body_digest).to eq(digest)
  ensure
    stop_threads(resend_thread, purge_thread)
  end

  it "Order 1 (job claim lock first): blocks purge while MessageDeliveryJob claims active send lease, preserving content without deadlock" do
    order = create(:order, event: create(:event, :past))
    delivery, _payload, wire, digest = build_prepared_delivery(
      order: order,
      status: :failed,
      content_finalized_at: nil,
      encrypted: false
    )

    allow(Resend::Emails).to receive(:send).and_return({ id: "re_race_order1_job" })

    claim_locked = Queue.new
    purge_pid = Queue.new
    blocked_locks = Queue.new
    captured = false

    allow(WaitlistLocks).to receive(:for_delivery).and_wrap_original do |original, row, &block|
      original.call(row) do |*args|
        if row.id == delivery.id && Thread.current[:role] == :job && !captured
          captured = true
          claim_locked << true
          blocked_locks << wait_for_blocked_locks(pop(purge_pid))
        end
        block.call(*args)
      end
    end

    job_thread = connected_thread do
      Thread.current[:role] = :job
      MessageDeliveryJob.perform_now(delivery.id)
    ensure
      Thread.current[:role] = nil
    end

    purge_thread = connected_thread do
      pop(claim_locked)
      purge_pid << backend_pid
      DataRetention.purge_delivery_content!(MessageDelivery.find(delivery.id))
    end

    expect(pop(blocked_locks)).not_to be_empty
    expect(thread_result(purge_thread)).to be(false)
    thread_result(job_thread)

    reloaded = MessageDelivery.find(delivery.id)
    expect(reloaded.status).to eq("sent")
    expect(reloaded.provider_id).to eq("re_race_order1_job")
    expect(reloaded.content_finalized_at).to be_present
    expect(reloaded.content_purged_at).to be_nil
    expect(reloaded.effective_outbound_wire_body).to eq(wire)
    expect(reloaded.wire_body_digest).to eq(digest)
  ensure
    stop_threads(job_thread, purge_thread)
  end

  it "Order 2 (purge lock first): blocks MessageDeliveryJob until purge commits, then job sees content_purged and never sends" do
    order = create(:order, event: create(:event, :past))
    privacy_request = PrivacyRequest.create!(kind: "access", order: order, requester_email: order.buyer_email,
      status: "completed", executed_at: 40.days.ago)
    delivery, _payload, _wire, _digest = build_prepared_delivery(
      order: order,
      status: :failed,
      template: PrivacyRequest::GUEST_CHALLENGE_TEMPLATE,
      content_finalized_at: 40.days.ago,
      encrypted: true,
      extra: { privacy_request: privacy_request }
    )

    provider_calls = 0
    allow(Resend::Emails).to receive(:send) do
      provider_calls += 1
      { id: "should-never-send" }
    end

    purge_locked = Queue.new
    job_pid = Queue.new
    blocked_locks = Queue.new

    allow_any_instance_of(MessageDelivery).to receive(:with_content_redaction_bypass).and_wrap_original do |original, **kwargs, &block|
      if original.receiver.id == delivery.id && kwargs[:reason] == "content_purged"
        purge_locked << true
        blocked_locks << wait_for_blocked_locks(pop(job_pid))
      end
      original.call(**kwargs, &block)
    end

    purge_thread = connected_thread do
      DataRetention.purge_delivery_content!(MessageDelivery.find(delivery.id))
    end

    job_thread = connected_thread do
      pop(purge_locked)
      job_pid << backend_pid
      MessageDeliveryJob.perform_now(delivery.id)
    end

    expect(pop(blocked_locks)).not_to be_empty
    expect(thread_result(purge_thread)).to be(true)
    thread_result(job_thread)

    expect(provider_calls).to eq(0)
    reloaded = MessageDelivery.find(delivery.id)
    expect(reloaded.status).to eq("cancelled")
    expect(reloaded.content_purged_at).to be_present
    expect(reloaded.content_replay_blocked?).to be(true)
    expect(reloaded.content_replay_block_reason).to eq("content_purged")
    expect(reloaded.prepared_request?).to be(false)
  ensure
    stop_threads(purge_thread, job_thread)
  end

  it "Order 2 (purge lock first): blocks support resend until purge commits, then resend rejects with 422 and never enqueues" do
    order = create(:order, event: create(:event, :past))
    support = create(:user, role: :support)
    delivery, _payload, _wire, _digest = build_prepared_delivery(
      order: order,
      status: :delivered,
      provider_id: "re_purge_before_resend",
      content_finalized_at: 40.days.ago,
      encrypted: true
    )

    purge_locked = Queue.new
    resend_pid = Queue.new
    blocked_locks = Queue.new

    allow_any_instance_of(MessageDelivery).to receive(:with_content_redaction_bypass).and_wrap_original do |original, **kwargs, &block|
      if original.receiver.id == delivery.id && kwargs[:reason] == "content_purged"
        purge_locked << true
        blocked_locks << wait_for_blocked_locks(pop(resend_pid))
      end
      original.call(**kwargs, &block)
    end

    purge_thread = connected_thread do
      DataRetention.purge_delivery_content!(MessageDelivery.find(delivery.id))
    end

    resend_thread = connected_thread do
      pop(purge_locked)
      resend_pid << backend_pid
      session = ActionDispatch::Integration::Session.new(Rails.application)
      session.post "/api/v1/support/message_deliveries/#{delivery.id}/resend", headers: auth_headers(support)
      session.response
    end

    expect(pop(blocked_locks)).not_to be_empty
    expect(thread_result(purge_thread)).to be(true)
    response = thread_result(resend_thread)
    expect(response).to have_http_status(:unprocessable_entity)

    reloaded = MessageDelivery.find(delivery.id)
    expect(reloaded.content_purged_at).to be_present
    expect(reloaded.content_replay_block_reason).to eq("content_purged")
    expect(reloaded.prepared_request?).to be(false)
  ensure
    stop_threads(purge_thread, resend_thread)
  end

  it "serializes LegalHold.place! ahead of purge on the retention advisory lock so a newly placed hold stops purge" do
    order = create(:order, event: create(:event, :past))
    admin = create(:user, :admin)
    delivery, payload, wire, digest = build_prepared_delivery(
      order: order,
      status: :delivered,
      provider_id: "re_hold_race",
      content_finalized_at: 40.days.ago,
      encrypted: true
    )

    hold_locked = Queue.new
    purge_pid = Queue.new
    blocked_locks = Queue.new

    allow(LegalHold).to receive(:create!).and_wrap_original do |original, *args, **kwargs|
      hold = original.call(*args, **kwargs)
      hold_locked << true
      blocked_locks << wait_for_blocked_locks(pop(purge_pid))
      hold
    end

    hold_thread = connected_thread do
      LegalHold.place!(scope_type: "order", scope_value: order.id.to_s,
        reason: "Preserve delivery evidence during race", actor: admin)
    end

    purge_thread = connected_thread do
      pop(hold_locked)
      purge_pid << backend_pid
      DataRetention.purge_delivery_content!(MessageDelivery.find(delivery.id))
    end

    expect(pop(blocked_locks)).to include(["advisory", 728314, 0])
    expect(thread_result(hold_thread)).to be_persisted
    expect(thread_result(purge_thread)).to be(false)

    reloaded = MessageDelivery.find(delivery.id)
    expect(reloaded.content_purged_at).to be_nil
    expect(reloaded.content_replay_blocked?).to be(false)
    expect(reloaded.effective_outbound_payload).to eq(payload)
    expect(reloaded.effective_outbound_wire_body).to eq(wire)
    expect(reloaded.wire_body_digest).to eq(digest)
  ensure
    stop_threads(hold_thread, purge_thread)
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
