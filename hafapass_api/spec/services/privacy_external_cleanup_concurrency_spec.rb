# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Privacy external cleanup two-connection concurrency", :non_transactional do
  self.use_transactional_tests = false

  before do
    clean_test_data
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return("true")
    # Upload fixtures bind cleanup targets to the bucket named in their public URL.
    allow(ENV).to receive(:[]).with("AWS_BUCKET").and_return("bucket")
    SiteSetting.instance.update_columns(retention_purge_enabled: true)
    allow(EmailService).to receive(:configured?).and_return(false)
  end

  after { clean_test_data }

  def build_unresolved_case(with_upload: false, clerk_fails_initially: true, s3_fails_initially: false)
    admin = create(:user, :admin)
    buyer_email = "concurrency-buyer-#{SecureRandom.hex(4)}@example.test"
    clerk_id = "user_conc_#{SecureRandom.hex(6)}"
    buyer = create(:user, email: buyer_email, clerk_id: clerk_id)
    event = create(:event, :past)
    create(:order, user: buyer, buyer_email: buyer_email, event: event)
    upload = nil
    if with_upload
      final_key = "uploads/events/#{event.id}/#{SecureRandom.uuid}.jpg"
      source_key = "pending/events/#{event.id}/#{SecureRandom.uuid}.jpg"
      public_url = "https://bucket.s3.us-west-2.amazonaws.com/#{final_key}"
      event.update_columns(cover_image_url: public_url)
      upload = ImageUploadReceipt.create!(
        user: buyer,
        organization: event.organization,
        event: event,
        final_key: final_key,
        source_key: source_key,
        public_url: public_url
      )
    end
    req = PrivacyRequest.create!(
      kind: "deletion",
      user: buyer,
      requester_email: buyer_email,
      status: "verified",
      verified_at: Time.current,
      verified_by: admin
    )
    allow(ClerkIdentity).to receive(:delete_user).and_return(!clerk_fails_initially)
    if s3_fails_initially
      allow(S3Service).to receive(:delete_upload!).and_raise(S3Service::UploadError, "initial s3 failure")
    else
      allow(S3Service).to receive(:delete_upload!)
    end
    PrivacyRequestProcessor.new(req).execute!(actor: admin)
    { admin: admin, buyer: buyer, buyer_email: buyer_email, clerk_id: clerk_id, event: event, upload: upload, request: req.reload }
  end

  it "(a) fences two concurrent operators clicking retry without holding DB locks across network I/O" do
    ctx = build_unresolved_case(clerk_fails_initially: true)
    req = ctx[:request]
    admin1 = ctx[:admin]
    admin2 = create(:user, :admin)

    transport_entered = Queue.new
    transport_release = Queue.new
    provider_calls = Queue.new

    allow(ClerkIdentity).to receive(:delete_user) do |_id|
      provider_calls << Thread.current.object_id
      transport_entered << true
      Timeout.timeout(10) { transport_release.pop }
      true
    end

    worker1_outcome = Queue.new
    worker1 = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        worker1_outcome << PrivacyRequestProcessor.new(PrivacyRequest.find(req.id)).retry_external_cleanup!(actor: admin1)
      rescue StandardError => error
        worker1_outcome << error
      end
    end

    Timeout.timeout(10) { transport_entered.pop }

    # While worker1 is paused in Clerk network I/O, DB locks MUST be released so
    # connection 2 immediately reads the live lease and refuses with Blocked (no duplicate provider call).
    worker2_outcome = Queue.new
    worker2 = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        worker2_outcome << PrivacyRequestProcessor.new(PrivacyRequest.find(req.id)).retry_external_cleanup!(actor: admin2)
      rescue StandardError => error
        worker2_outcome << error
      end
    end

    second_result = Timeout.timeout(5) { worker2_outcome.pop }
    expect(second_result).to be_a(PrivacyRequestProcessor::Blocked)
    expect(second_result.message).to match(/already in progress/i)

    transport_release << true
    first_result = Timeout.timeout(10) { worker1_outcome.pop }
    Timeout.timeout(10) { worker1.join }
    Timeout.timeout(10) { worker2.join }

    expect(first_result).to be_a(PrivacyRequest)
    expect(provider_calls.size).to eq(1)
    expect(req.reload.status).to eq("completed")
    expect(req.external_cleanup_lease_token).to be_nil
    expect(req.external_cleanup_targets.sole.reload.status).to eq("settled")
  ensure
    transport_release << true if transport_release&.empty?
    worker1&.join(5)
    worker2&.join(5)
  end

  it "(b) prevents a late worker returning after lease expiry and takeover from clobbering the new claim or outcome" do
    ctx = build_unresolved_case(clerk_fails_initially: true)
    req = ctx[:request]
    admin1 = ctx[:admin]
    admin2 = create(:user, :admin)

    w1_entered = Queue.new
    w1_release = Queue.new
    w2_entered = Queue.new
    w2_release = Queue.new
    call_index = 0
    call_mutex = Mutex.new

    allow(ClerkIdentity).to receive(:delete_user) do |_id|
      index = call_mutex.synchronize { call_index += 1 }
      if index == 1
        w1_entered << true
        Timeout.timeout(10) { w1_release.pop }
        true # Late worker returns success AFTER losing its lease!
      else
        w2_entered << true
        Timeout.timeout(10) { w2_release.pop }
        false # Operator 2 observes provider failure and keeps target unresolved!
      end
    end

    worker1_outcome = Queue.new
    worker1 = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        worker1_outcome << PrivacyRequestProcessor.new(PrivacyRequest.find(req.id)).retry_external_cleanup!(actor: admin1)
      rescue StandardError => error
        worker1_outcome << error
      end
    end

    Timeout.timeout(10) { w1_entered.pop }

    # Expire worker 1's lease directly in PostgreSQL to simulate a stalled worker past lease timeout.
    ActiveRecord::Base.connection_pool.with_connection do
      PrivacyRequest.where(id: req.id).update_all(external_cleanup_lease_expires_at: 2.seconds.ago)
    end

    # Operator 2 takes over the expired lease on connection 2 and pauses inside transport.
    worker2_outcome = Queue.new
    worker2 = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        worker2_outcome << PrivacyRequestProcessor.new(PrivacyRequest.find(req.id)).retry_external_cleanup!(actor: admin2)
      rescue StandardError => error
        worker2_outcome << error
      end
    end

    Timeout.timeout(10) { w2_entered.pop }
    w2_lease_token = PrivacyRequest.find(req.id).external_cleanup_lease_token
    expect(w2_lease_token).to be_present

    # Wake late worker 1 BEFORE worker 2 finishes: worker 1 MUST NOT settle target or clear worker 2's lease!
    w1_release << true
    w1_result = Timeout.timeout(10) { worker1_outcome.pop }
    Timeout.timeout(10) { worker1.join }
    expect(w1_result).to be_a(PrivacyRequestProcessor::Blocked)
    expect(w1_result.message).to match(/superseded|expired/i)

    # Worker 2's lease token and unresolved encrypted reference remain intact!
    reloaded = PrivacyRequest.find(req.id)
    expect(reloaded.external_cleanup_lease_token).to eq(w2_lease_token)
    expect(reloaded.external_cleanup_targets.sole.status).to eq("uncertain")
    expect(reloaded.external_cleanup_targets.sole.raw_encrypted_column_present?(:encrypted_reference)).to be(true)

    # Now let worker 2 complete its failed check cleanly.
    w2_release << true
    w2_result = Timeout.timeout(10) { worker2_outcome.pop }
    Timeout.timeout(10) { worker2.join }
    expect(w2_result).to be_a(PrivacyRequest)

    final_req = PrivacyRequest.find(req.id)
    expect(final_req.status).to eq("partially_completed")
    expect(final_req.external_cleanup_lease_token).to be_nil
    expect(final_req.external_cleanup_targets.sole.status).to eq("failed")
    expect(final_req.external_cleanup_targets.sole.raw_encrypted_column_present?(:encrypted_reference)).to be(true)
  ensure
    w1_release << true if w1_release&.empty?
    w2_release << true if w2_release&.empty?
    worker1&.join(5)
    worker2&.join(5)
  end

  it "(c1) preserves unresolved state without settling when a legal hold is placed while S3 transport is paused" do
    ctx = build_unresolved_case(with_upload: true, clerk_fails_initially: false, s3_fails_initially: true)
    req = ctx[:request]
    admin = ctx[:admin]
    upload = ctx[:upload]
    event = ctx[:event]

    transport_entered = Queue.new
    transport_release = Queue.new
    entered_once = false
    mutex = Mutex.new
    dispatched_keys = []
    allow(S3Service).to receive(:delete_upload!) do |key|
      should_pause = mutex.synchronize do
        dispatched_keys << key
        first = !entered_once
        entered_once = true
        first
      end
      if should_pause
        transport_entered << true
        Timeout.timeout(10) { transport_release.pop }
      end
      nil
    end

    worker_outcome = Queue.new
    worker = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        worker_outcome << PrivacyRequestProcessor.new(PrivacyRequest.find(req.id)).retry_external_cleanup!(actor: admin)
      rescue StandardError => error
        worker_outcome << error
      end
    end

    Timeout.timeout(10) { transport_entered.pop }

    # Place a buyer_email legal hold on the ALREADY-SCRUBBED buyer's original email from connection 2!
    hold = ActiveRecord::Base.connection_pool.with_connection do
      LegalHold.place!(
        scope_type: "buyer_email",
        scope_value: ctx[:buyer_email],
        reason: "Hold placed mid-flight during S3 cleanup",
        actor: admin
      )
    end

    transport_release << true
    result = Timeout.timeout(10) { worker_outcome.pop }
    Timeout.timeout(10) { worker.join }

    expect(result).to be_a(PrivacyRequestProcessor::Blocked)
    expect(result.message).to match(/legal hold/i)
    # The hold committed while the first key was in flight, so the second DELETE never starts.
    expect(mutex.synchronize { dispatched_keys.dup }).to eq([upload.final_key])

    s3_target = PrivacyRequest.find(req.id).external_cleanup_targets.find_by!(target_kind: "s3_upload")
    expect(s3_target.status).to eq("uncertain")
    expect(s3_target.raw_encrypted_column_present?(:encrypted_reference)).to be(true)
    expect(ImageUploadReceipt.exists?(upload.id)).to be(true)
    expect(event.reload.cover_image_url).to eq(upload.public_url)
    expect(PrivacyRequest.find(req.id).external_cleanup_lease_token).to be_nil

    # After the legal hold is released, an authorized operator can retry and settle cleanly!
    hold.release!(actor: admin)
    retry_keys = []
    allow(S3Service).to receive(:delete_upload!) { |key| retry_keys << key }
    PrivacyRequestProcessor.new(PrivacyRequest.find(req.id)).retry_external_cleanup!(actor: admin)

    expect(retry_keys).to eq([upload.final_key, upload.source_key])

    expect(PrivacyRequest.find(req.id).status).to eq("completed")
    expect(s3_target.reload.status).to eq("settled")
    expect(s3_target.raw_encrypted_column_present?(:encrypted_reference)).to be(false)
    expect(ImageUploadReceipt.exists?(upload.id)).to be(false)
    expect(event.reload.cover_image_url).to be_nil
  ensure
    transport_release << true if transport_release&.empty?
    worker&.join(5)
  end

  it "(c2) preserves unresolved state without settling when the deletion switch turns off while Clerk transport is paused" do
    ctx = build_unresolved_case(clerk_fails_initially: true)
    req = ctx[:request]
    admin = ctx[:admin]

    transport_entered = Queue.new
    transport_release = Queue.new
    allow(ClerkIdentity).to receive(:delete_user) do |_id|
      transport_entered << true
      Timeout.timeout(10) { transport_release.pop }
      true
    end

    worker_outcome = Queue.new
    worker = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        worker_outcome << PrivacyRequestProcessor.new(PrivacyRequest.find(req.id)).retry_external_cleanup!(actor: admin)
      rescue StandardError => error
        worker_outcome << error
      end
    end

    Timeout.timeout(10) { transport_entered.pop }

    # Flip the retention switch off on connection 2 while Clerk I/O is in flight!
    ActiveRecord::Base.connection_pool.with_connection do
      SiteSetting.instance.update_columns(retention_purge_enabled: false)
    end

    transport_release << true
    result = Timeout.timeout(10) { worker_outcome.pop }
    Timeout.timeout(10) { worker.join }

    expect(result).to be_a(PrivacyRequestProcessor::Blocked)
    expect(result.message).to match(/disabled/i)

    target = PrivacyRequest.find(req.id).external_cleanup_targets.sole
    expect(target.status).to eq("uncertain")
    expect(target.raw_encrypted_column_present?(:encrypted_reference)).to be(true)
    expect(PrivacyRequest.find(req.id).status).to eq("partially_completed")
    expect(PrivacyRequest.find(req.id).external_cleanup_lease_token).to be_nil
  ensure
    transport_release << true if transport_release&.empty?
    worker&.join(5)
  end

  it "(d) prevents a late initial execute! attempt from clobbering state after recovery and operator retry take over" do
    admin1 = create(:user, :admin)
    admin2 = create(:user, :admin)
    buyer_email = "late-initial-#{SecureRandom.hex(4)}@example.test"
    clerk_id = "user_late_initial_#{SecureRandom.hex(6)}"
    buyer = create(:user, email: buyer_email, clerk_id: clerk_id)
    event = create(:event, :past)
    create(:order, user: buyer, buyer_email: buyer_email, event: event)
    req = PrivacyRequest.create!(
      kind: "deletion",
      user: buyer,
      requester_email: buyer_email,
      status: "verified",
      verified_at: Time.current,
      verified_by: admin1
    )
    allow(S3Service).to receive(:delete_upload!)

    initial_entered = Queue.new
    initial_release = Queue.new
    retry_entered = Queue.new
    retry_release = Queue.new
    call_count = 0
    call_mutex = Mutex.new

    allow(ClerkIdentity).to receive(:delete_user) do |_id|
      index = call_mutex.synchronize { call_count += 1 }
      if index == 1
        initial_entered << true
        Timeout.timeout(10) { initial_release.pop }
        true # Late initial worker returns success AFTER recovery + retry took over!
      else
        retry_entered << true
        Timeout.timeout(10) { retry_release.pop }
        false # Operator retry sees provider failure and must keep target unresolved!
      end
    end

    initial_outcome = Queue.new
    initial_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        initial_outcome << PrivacyRequestProcessor.new(PrivacyRequest.find(req.id)).execute!(actor: admin1)
      rescue StandardError => error
        initial_outcome << error
      end
    end

    Timeout.timeout(10) { initial_entered.pop }

    # Expire BOTH the confirmation handoff lease and external cleanup lease in PostgreSQL,
    # simulating a stalled initial attempt whose leases expired before recovery runs.
    ActiveRecord::Base.connection_pool.with_connection do
      reloaded = PrivacyRequest.find(req.id)
      expired_result = reloaded.result.merge("confirmation_handoff_lease_expires_at" => 2.seconds.ago.iso8601)
      PrivacyRequest.where(id: req.id).update_all(
        result: expired_result,
        external_cleanup_lease_expires_at: 2.seconds.ago
      )
      PrivacyRequestProcessor.new(PrivacyRequest.find(req.id)).finish_confirmation_cleanup!
    end

    after_recovery = PrivacyRequest.find(req.id)
    expect(after_recovery.status).to eq("partially_completed")
    expect(after_recovery.result["confirmation_handoff_pending"]).to be_nil
    expect(after_recovery.result["manual_steps"]).to eq(["Clerk user deletion"])
    expect(after_recovery.external_cleanup_lease_token).to be_nil

    # Operator 2 starts manual retry on connection 2 and pauses in Clerk transport.
    retry_outcome = Queue.new
    retry_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        retry_outcome << PrivacyRequestProcessor.new(PrivacyRequest.find(req.id)).retry_external_cleanup!(actor: admin2)
      rescue StandardError => error
        retry_outcome << error
      end
    end

    Timeout.timeout(10) { retry_entered.pop }
    retry_lease_token = PrivacyRequest.find(req.id).external_cleanup_lease_token
    expect(retry_lease_token).to be_present

    # Wake the late initial execute! attempt BEFORE operator 2 finishes.
    initial_release << true
    initial_result = Timeout.timeout(10) { initial_outcome.pop }
    Timeout.timeout(10) { initial_thread.join }
    expect(initial_result).to be_a(PrivacyRequest)

    # Operator 2's lease and unresolved target MUST remain completely untouched!
    mid_state = PrivacyRequest.find(req.id)
    expect(mid_state.external_cleanup_lease_token).to eq(retry_lease_token)
    expect(mid_state.status).to eq("partially_completed")
    expect(mid_state.external_cleanup_targets.sole.status).to eq("uncertain")
    expect(mid_state.external_cleanup_targets.sole.raw_encrypted_column_present?(:encrypted_reference)).to be(true)

    # Now let operator 2 finish its failed retry check cleanly.
    retry_release << true
    retry_result = Timeout.timeout(10) { retry_outcome.pop }
    Timeout.timeout(10) { retry_thread.join }
    expect(retry_result).to be_a(PrivacyRequest)

    final_state = PrivacyRequest.find(req.id)
    expect(final_state.status).to eq("partially_completed")
    expect(final_state.result["manual_steps"]).to eq(["Clerk user deletion"])
    expect(final_state.external_cleanup_lease_token).to be_nil
    expect(final_state.external_cleanup_targets.sole.status).to eq("failed")
    expect(final_state.external_cleanup_targets.sole.raw_encrypted_column_present?(:encrypted_reference)).to be(true)
  ensure
    initial_release << true if initial_release&.empty?
    retry_release << true if retry_release&.empty?
    initial_thread&.join(5)
    retry_thread&.join(5)
  end

  def clean_test_data
    unless Rails.env.test? && ActiveRecord::Base.connection_db_config.database.end_with?("_test")
      raise "Isolated test database required"
    end

    ActiveRecord::Base.connection.execute(<<~SQL)
      TRUNCATE TABLE privacy_external_cleanup_targets, privacy_requests, legal_holds, image_upload_receipts,
        audit_logs, audit_write_failures, organizations, users, organizer_profiles, events, site_settings,
        webhook_events, checkout_attempts
      RESTART IDENTITY CASCADE
    SQL
  end
end
