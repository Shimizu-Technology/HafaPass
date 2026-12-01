# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Admission manifest pruning concurrency", :non_transactional do
  self.use_transactional_tests = false

  before do
    clean_test_data
  end

  after do
    clean_test_data
  end

  it "prunes an ended event without blocking a concurrent live ManifestBuilder on another event" do
    profile = create(:organizer_profile)
    now = Time.current
    live_event = create(
      :event,
      :published,
      organization: profile.organization,
      organizer_profile: profile,
      starts_at: now - 1.hour,
      ends_at: now + 4.hours
    )
    ticket_type = create(:ticket_type, event: live_event)
    order = create(:order, event: live_event)
    create(:ticket, event: live_event, order: order, ticket_type: ticket_type)

    ended_at = now - 10.days
    ended_event = create(
      :event,
      :published,
      organization: profile.organization,
      organizer_profile: profile,
      starts_at: ended_at - 4.hours,
      ends_at: ended_at
    )
    v1 = create(
      :admission_manifest,
      organization: profile.organization,
      event: ended_event,
      version: 1,
      generated_at: ended_at - 2.hours,
      expires_at: ended_at + 12.hours
    )
    v2 = create(
      :admission_manifest,
      organization: profile.organization,
      event: ended_event,
      version: 2,
      generated_at: ended_at - 1.hour,
      expires_at: ended_at + 12.hours
    )

    locked = Queue.new
    resume = Queue.new
    builder_result = Queue.new
    builder_thread = nil

    allow_any_instance_of(Event).to receive(:lock!).and_wrap_original do |original, *args|
      result = original.call(*args)
      if Thread.current[:manifest_builder_worker]
        locked << true
        Timeout.timeout(10) { resume.pop }
      end
      result
    end

    builder_thread = Thread.new do
      Thread.current[:manifest_builder_worker] = true
      ActiveRecord::Base.connection_pool.with_connection do
        builder_result << Admissions::ManifestBuilder.call(event: Event.find(live_event.id), actor: profile.user)
      end
    rescue StandardError => e
      builder_result << e
    end

    Timeout.timeout(10) { locked.pop }

    # While ManifestBuilder holds FOR UPDATE on live_event, prune ended_event with a tight lock_timeout.
    prune_result = with_lock_timeout("500ms") do
      Admissions::ManifestPruner.call(at: now)
    end

    expect(prune_result.deleted).to eq(1)
    expect(AdmissionManifest.exists?(v1.id)).to be(false)
    expect(AdmissionManifest.exists?(v2.id)).to be(true)

    resume << true
    Timeout.timeout(10) { builder_thread.join }
    built = builder_result.pop
    raise built if built.is_a?(Exception)

    expect(built).to be_a(AdmissionManifest)
    expect(built.event_id).to eq(live_event.id)
    expect(built.version).to eq(1)
  ensure
    resume << true if defined?(resume) && resume.empty?
    builder_thread&.join(5)
  end

  it "prunes superseded manifests on the same event without blocking a concurrent ManifestBuilder rebuild" do
    profile = create(:organizer_profile)
    now = Time.current
    event = create(
      :event,
      :published,
      organization: profile.organization,
      organizer_profile: profile,
      starts_at: now - 2.hours,
      ends_at: now + 2.hours
    )
    ticket_type = create(:ticket_type, event: event)
    order = create(:order, event: event)
    ticket = create(:ticket, event: event, order: order, ticket_type: ticket_type)

    v1 = create(
      :admission_manifest,
      organization: profile.organization,
      event: event,
      version: 1,
      generated_at: now - 3.hours,
      expires_at: now - 1.hour
    )
    v2 = create(
      :admission_manifest,
      organization: profile.organization,
      event: event,
      version: 2,
      generated_at: now - 2.hours,
      expires_at: now - 30.minutes
    )
    v3 = Admissions::ManifestBuilder.call(event: event, actor: profile.user)
    expect(v3.version).to eq(3)

    # Rotate credential so the concurrent ManifestBuilder inserts version 4.
    ticket.rotate_scan_credential!

    locked = Queue.new
    resume = Queue.new
    builder_result = Queue.new
    builder_thread = nil

    allow_any_instance_of(Event).to receive(:lock!).and_wrap_original do |original, *args|
      result = original.call(*args)
      if Thread.current[:manifest_builder_worker]
        locked << true
        Timeout.timeout(10) { resume.pop }
      end
      result
    end

    builder_thread = Thread.new do
      Thread.current[:manifest_builder_worker] = true
      ActiveRecord::Base.connection_pool.with_connection do
        builder_result << Admissions::ManifestBuilder.call(event: Event.find(event.id), actor: profile.user)
      end
    rescue StandardError => e
      builder_result << e
    end

    Timeout.timeout(10) { locked.pop }

    # Prune with a future evaluation clock while ManifestBuilder holds event.lock! (FOR UPDATE).
    # Pruner takes no row lock on events, deletes v1 & v2 immediately, and preserves v3.
    prune_result = with_lock_timeout("500ms") do
      Admissions::ManifestPruner.call(at: event.ends_at + 8.days)
    end

    expect(prune_result.deleted).to eq(2)
    expect(AdmissionManifest.where(id: [v1.id, v2.id])).to be_empty
    expect(AdmissionManifest.exists?(v3.id)).to be(true)

    resume << true
    Timeout.timeout(10) { builder_thread.join }
    v4 = builder_result.pop
    raise v4 if v4.is_a?(Exception)

    expect(v4.version).to eq(4)
    expect(event.admission_manifests.order(:version).pluck(:version)).to eq([3, 4])
  ensure
    resume << true if defined?(resume) && resume.empty?
    builder_thread&.join(5)
  end

  it "skips a manifest row locked by another transaction with SKIP LOCKED and cleans it on the next run" do
    profile = create(:organizer_profile)
    now = Time.current
    ended_at = now - 10.days
    event = create(
      :event,
      :published,
      organization: profile.organization,
      organizer_profile: profile,
      starts_at: ended_at - 4.hours,
      ends_at: ended_at
    )
    v1 = create(
      :admission_manifest,
      organization: profile.organization,
      event: event,
      version: 1,
      generated_at: ended_at - 2.hours,
      expires_at: ended_at + 12.hours
    )
    v2 = create(
      :admission_manifest,
      organization: profile.organization,
      event: event,
      version: 2,
      generated_at: ended_at - 1.hour,
      expires_at: ended_at + 12.hours
    )
    v3 = create(
      :admission_manifest,
      organization: profile.organization,
      event: event,
      version: 3,
      generated_at: ended_at,
      expires_at: ended_at + 12.hours
    )

    locked = Queue.new
    release = Queue.new
    holder_error = Queue.new

    holder_thread = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        AdmissionManifest.transaction do
          AdmissionManifest.find(v1.id).lock!
          locked << true
          Timeout.timeout(10) { release.pop }
        end
      end
    rescue StandardError => e
      holder_error << e
    end

    Timeout.timeout(10) { locked.pop }

    first_run = with_lock_timeout("500ms") do
      Admissions::ManifestPruner.call(at: now)
    end

    expect(first_run.deleted).to eq(1)
    expect(AdmissionManifest.exists?(v1.id)).to be(true)
    expect(AdmissionManifest.exists?(v2.id)).to be(false)
    expect(AdmissionManifest.exists?(v3.id)).to be(true)

    release << true
    Timeout.timeout(10) { holder_thread.join }
    raise holder_error.pop unless holder_error.empty?

    second_run = Admissions::ManifestPruner.call(at: now)
    expect(second_run.deleted).to eq(1)
    expect(event.admission_manifests.pluck(:id)).to eq([v3.id])
  ensure
    release << true if defined?(release) && release.empty?
    holder_thread&.join(5)
  end

  it "stops deletion when a LegalHold is placed concurrently before the batch retention lock" do
    admin = create(:user, :admin)
    profile = create(:organizer_profile)
    now = Time.current
    ended_at = now - 10.days
    event = create(
      :event,
      :published,
      organization: profile.organization,
      organizer_profile: profile,
      starts_at: ended_at - 4.hours,
      ends_at: ended_at
    )
    v1 = create(
      :admission_manifest,
      organization: profile.organization,
      event: event,
      version: 1,
      generated_at: ended_at - 2.hours,
      expires_at: ended_at + 12.hours
    )
    v2 = create(
      :admission_manifest,
      organization: profile.organization,
      event: event,
      version: 2,
      generated_at: ended_at - 1.hour,
      expires_at: ended_at + 12.hours
    )

    hold_placed = false
    allow(LegalHold).to receive(:with_retention_lock).and_wrap_original do |original, **kwargs, &block|
      if !hold_placed && kwargs[:organization_id] == profile.organization_id
        hold_placed = true
        # Place hold from a second connection before the pruner enters the retention lock.
        holder = Thread.new do
          ActiveRecord::Base.connection_pool.with_connection do
            LegalHold.place!(
              scope_type: "event",
              scope_value: event.id.to_s,
              reason: "Concurrent legal hold placed before batch delete",
              actor: admin
            )
          end
        end
        Timeout.timeout(10) { holder.join }
      end
      original.call(**kwargs, &block)
    end

    result = Admissions::ManifestPruner.call(at: now)

    expect(result.deleted).to eq(0)
    expect(AdmissionManifest.where(id: [v1.id, v2.id]).count).to eq(2)
  end

  def with_lock_timeout(duration)
    previous = ActiveRecord::Base.connection.select_value("SHOW lock_timeout")
    ActiveRecord::Base.connection.execute("SET lock_timeout = #{ActiveRecord::Base.connection.quote(duration)}")
    yield
  ensure
    ActiveRecord::Base.connection.execute("SET lock_timeout = #{ActiveRecord::Base.connection.quote(previous)}") if previous
  end

  def clean_test_data
    unless Rails.env.test? && ActiveRecord::Base.connection_db_config.database.end_with?("_test")
      raise "Isolated test database required"
    end

    ActiveRecord::Base.connection.execute(<<~SQL)
      TRUNCATE TABLE audit_logs, audit_write_failures, legal_holds, organizations, users, organizer_profiles, events, site_settings
      RESTART IDENTITY CASCADE
    SQL
  end
end
