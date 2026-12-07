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

  it "Order 1 (replay lock first): blocks purge on a pre-finalized eligible row while replay_requested_at commits and preserves content" do
    order = create(:order, event: create(:event, :past))
    delivery, payload, wire, digest = build_prepared_delivery(
      order: order,
      status: :failed,
      content_finalized_at: 40.days.ago,
      encrypted: true
    )
    expect(DataRetention.delivery_content_purge_eligible?(delivery)).to be(true)

    resend_locked = Queue.new
    purge_pid = Queue.new
    blocked_locks = Queue.new

    # Simulate a concurrent replay/p1.03 rollback-floor resend holding the
    # delivery lock and stamping replay_requested_at before purge acquires it.
    resend_thread = connected_thread do
      row = MessageDelivery.find(delivery.id)
      row.with_lock do
        resend_locked << true
        blocked_locks << wait_for_blocked_locks(pop(purge_pid))
        row.update_columns(replay_requested_at: Time.current)
      end
      :stamped
    end

    purge_thread = connected_thread do
      pop(resend_locked)
      purge_pid << backend_pid
      DataRetention.purge_delivery_content!(MessageDelivery.find(delivery.id))
    end

    expect(pop(blocked_locks)).not_to be_empty
    expect(thread_result(resend_thread)).to eq(:stamped)
    expect(thread_result(purge_thread)).to be(false)

    reloaded = MessageDelivery.find(delivery.id)
    expect(reloaded.content_purged_at).to be_nil
    expect(reloaded.content_replay_blocked?).to be(false)
    expect(reloaded.replay_requested_at).to be_present
    expect(reloaded.effective_outbound_payload).to eq(payload)
    expect(reloaded.effective_outbound_wire_body).to eq(wire)
    expect(reloaded.wire_body_digest).to eq(digest)

    # Confirm only replay_requested_at stopped the purge on this finalized row.
    reloaded.update_columns(replay_requested_at: nil)
    expect(DataRetention.delivery_content_purge_eligible?(reloaded.reload)).to be(true)
  ensure
    stop_threads(resend_thread, purge_thread)
  end

  it "Order 1 (lease claim lock first): blocks purge on a pre-finalized eligible row while an active send lease commits, preserving content without deadlock" do
    order = create(:order, event: create(:event, :past))
    delivery, _payload, wire, digest = build_prepared_delivery(
      order: order,
      status: :failed,
      content_finalized_at: 40.days.ago,
      encrypted: false
    )
    expect(DataRetention.delivery_content_purge_eligible?(delivery)).to be(true)

    claim_locked = Queue.new
    purge_pid = Queue.new
    blocked_locks = Queue.new

    # Simulate a concurrent worker / p1.03 rollback-floor job acquiring the
    # delivery lock and claiming an active send lease before purge acquires it.
    job_thread = connected_thread do
      row = MessageDelivery.find(delivery.id)
      WaitlistLocks.for_delivery(row) do
        claim_locked << true
        blocked_locks << wait_for_blocked_locks(pop(purge_pid))
        row.update_columns(
          send_lease_token: SecureRandom.uuid,
          send_lease_expires_at: 5.minutes.from_now
        )
      end
      :leased
    end

    purge_thread = connected_thread do
      pop(claim_locked)
      purge_pid << backend_pid
      DataRetention.purge_delivery_content!(MessageDelivery.find(delivery.id))
    end

    expect(pop(blocked_locks)).not_to be_empty
    expect(thread_result(job_thread)).to eq(:leased)
    expect(thread_result(purge_thread)).to be(false)

    reloaded = MessageDelivery.find(delivery.id)
    expect(reloaded.active_send_lease?).to be(true)
    expect(reloaded.content_finalized_at).to be_present
    expect(reloaded.content_purged_at).to be_nil
    expect(reloaded.effective_outbound_wire_body).to eq(wire)
    expect(reloaded.wire_body_digest).to eq(digest)

    # Confirm only the active lease stopped the purge on this finalized row.
    reloaded.update_columns(send_lease_token: nil, send_lease_expires_at: nil)
    expect(DataRetention.delivery_content_purge_eligible?(reloaded.reload)).to be(true)
  ensure
    stop_threads(job_thread, purge_thread)
  end

  # The two cases above write the replay marker or lease directly to test the
  # purge guards. This one drives the production Support resend entry point.
  it "Order 1 (production Support resend first): holds the row lock from its retryable check through the replay intent, so a concurrent finalizer and purge wait and then refuse" do
    order = create(:order, event: create(:event, :past))
    support = create(:user, role: :support)
    delivery, payload, wire, digest = build_prepared_delivery(
      order: order,
      status: :failed,
      content_finalized_at: nil,
      encrypted: true
    )
    expect(delivery.retryable?).to be(true)

    checked = Queue.new
    finalizer_pid = Queue.new
    blocked_locks = Queue.new
    finalizer_backend = nil
    finalizer_waiting_at_intent = nil
    gate_calls = 0

    allow_any_instance_of(MessageDelivery).to receive(:retryable?).and_wrap_original do |original, *args|
      result = original.call(*args)
      if original.receiver.id == delivery.id && (gate_calls += 1) == 1
        checked << result
        finalizer_backend = pop(finalizer_pid)
        blocked_locks << wait_for_blocked_locks(finalizer_backend)
      end
      result
    end
    # At the replay intent, PostgreSQL must still show the finalizer blocked by
    # this request's connection: the lock spans the check and the intent write.
    allow(MessageDeliveryJob).to receive(:perform_later).and_wrap_original do |original, *args|
      if args.first == delivery.id
        finalizer_waiting_at_intent = ActiveRecord::Base.uncached do
          ActiveRecord::Base.connection.select_value(
            "SELECT #{Integer(backend_pid)} = ANY(pg_blocking_pids(#{Integer(finalizer_backend)}))"
          )
        end
      end
      original.call(*args)
    end

    enqueued_before = enqueued_delivery_job_count(delivery)
    resend_thread = connected_thread do
      session = ActionDispatch::Integration::Session.new(Rails.application)
      session.post "/api/v1/support/message_deliveries/#{delivery.id}/resend", headers: auth_headers(support)
      session.response
    end

    # A settling writer races the resend: it stamps finalization under the row
    # lock, then retention tries to purge the row.
    finalizer_thread = connected_thread do
      pop(checked)
      finalizer_pid << backend_pid
      replay_seen = MessageDelivery.transaction do
        row = MessageDelivery.lock("FOR UPDATE").find(delivery.id)
        row.update_columns(content_finalized_at: 40.days.ago)
        row.replay_requested_at
      end
      [replay_seen, DataRetention.purge_delivery_content!(MessageDelivery.find(delivery.id))]
    end

    expect(pop(blocked_locks)).not_to be_empty
    expect(thread_result(resend_thread)).to have_http_status(:accepted)
    replay_seen, purged = thread_result(finalizer_thread)

    expect(finalizer_waiting_at_intent).to be(true)
    expect(replay_seen).to be_present
    expect(purged).to be(false)
    expect(enqueued_delivery_job_count(delivery)).to eq(enqueued_before + 1)

    reloaded = MessageDelivery.find(delivery.id)
    expect(reloaded.content_purged_at).to be_nil
    expect(reloaded.content_replay_blocked?).to be(false)
    expect(reloaded.effective_outbound_payload).to eq(payload)
    expect(reloaded.effective_outbound_wire_body).to eq(wire)
    expect(reloaded.wire_body_digest).to eq(digest)
  ensure
    stop_threads(resend_thread, finalizer_thread)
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

  it "Order 2 (purge lock first): blocks support resend of a retryable row until it settles and purges, then rejects with 422 and never enqueues" do
    order = create(:order, event: create(:event, :past))
    support = create(:user, role: :support)
    delivery, _payload, _wire, _digest = build_prepared_delivery(
      order: order,
      status: :failed,
      provider_id: nil,
      content_finalized_at: nil,
      encrypted: true
    )
    # Support's unlocked initial read sees a genuinely retryable row.
    expect(delivery.retryable?).to be(true)

    purge_locked = Queue.new
    resend_pid = Queue.new
    blocked_locks = Queue.new

    purge_thread = connected_thread do
      LegalHold.with_retention_lock do
        row = MessageDelivery.lock.find(delivery.id)
        purge_locked << true
        blocked_locks << wait_for_blocked_locks(pop(resend_pid))
        # Under this one lock: the provider result settles the row, its
        # finalization is stamped past the window, and its content is purged.
        row.update_columns(status: "delivered", provider_id: "re_settled_before_resend",
          delivered_at: 40.days.ago, content_finalized_at: 40.days.ago)
        DataRetention.purge_delivery_content!(row)
      end
    end

    enqueued_before = enqueued_delivery_job_count(delivery)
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
    # Nothing was enqueued from the request's initial, pre-purge read.
    expect(enqueued_delivery_job_count(delivery)).to eq(enqueued_before)

    reloaded = MessageDelivery.find(delivery.id)
    expect(reloaded.status).to eq("delivered")
    expect(reloaded.replay_requested_at).to be_nil
    expect(reloaded.content_purged_at).to be_present
    expect(reloaded.content_replay_block_reason).to eq("content_purged")
    expect(reloaded.prepared_request?).to be(false)
  ensure
    stop_threads(purge_thread, resend_thread)
  end

  it "rechecks the destructive switch past the query cache so a disable committed on another connection stops the first backfill stamp" do
    order = create(:order, event: create(:event, :past))
    legacy, _payload, _wire, _digest = build_prepared_delivery(
      order: order,
      status: :sent,
      provider_id: "re_bf_uncached_switch",
      content_finalized_at: nil,
      encrypted: true
    )

    ActiveRecord::Base.cache do
      # The job's first read caches the enabled setting on this connection.
      expect(DataRetention.dry_run?).to be(false)
      disable_thread = connected_thread do
        SiteSetting.instance.update_columns(retention_purge_enabled: false)
        :disabled
      end
      expect(thread_result(disable_thread)).to eq(:disabled)

      expect { MessageDeliveries::FinalizationBackfill.call(now: Time.current) }
        .to raise_error(DataRetention::DestructiveDisabled)
    end

    expect(legacy.reload.content_finalized_at).to be_nil
    expect(legacy.prepared_request?).to be(true)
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

  it "skips a locked delivery row cleanly in DataRetentionPurgeJob via SKIP LOCKED without blocking while purging unlocked rows" do
    order = create(:order, event: create(:event, :past))
    locked_delivery, locked_payload, locked_wire, locked_digest = build_prepared_delivery(
      order: order,
      status: :delivered,
      provider_id: "re_skip_locked_busy",
      content_finalized_at: 40.days.ago,
      encrypted: true
    )
    unlocked_delivery, _payload, _wire, _digest = build_prepared_delivery(
      order: order,
      status: :delivered,
      provider_id: "re_skip_locked_free",
      content_finalized_at: 39.days.ago,
      encrypted: true
    )

    row_locked = Queue.new
    release_lock = Queue.new

    holder_thread = connected_thread do
      MessageDelivery.transaction do
        MessageDelivery.lock("FOR UPDATE").find(locked_delivery.id)
        row_locked << true
        pop(release_lock)
      end
    end

    pop(row_locked)
    counts = Timeout.timeout(5) do
      DataRetentionPurgeJob.perform_now(at: Time.current)
    end
    release_lock << true
    thread_result(holder_thread)

    expect(counts["message_delivery_content_purges"]).to eq(1)

    locked_reloaded = MessageDelivery.find(locked_delivery.id)
    expect(locked_reloaded.content_purged_at).to be_nil
    expect(locked_reloaded.content_replay_blocked?).to be(false)
    expect(locked_reloaded.effective_outbound_payload).to eq(locked_payload)
    expect(locked_reloaded.effective_outbound_wire_body).to eq(locked_wire)
    expect(locked_reloaded.wire_body_digest).to eq(locked_digest)

    unlocked_reloaded = MessageDelivery.find(unlocked_delivery.id)
    expect(unlocked_reloaded.content_purged_at).to be_present
    expect(unlocked_reloaded.content_replay_block_reason).to eq("content_purged")
    expect(unlocked_reloaded.prepared_request?).to be(false)
  ensure
    release_lock << true if defined?(release_lock) && release_lock
    stop_threads(holder_thread)
  end

  def enqueued_delivery_job_count(delivery)
    MessageDeliveryJob.queue_adapter.enqueued_jobs.count do |entry|
      entry["job_class"] == "MessageDeliveryJob" && entry["arguments"].first == delivery.id
    end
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
