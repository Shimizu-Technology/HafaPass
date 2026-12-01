# frozen_string_literal: true

require "rails_helper"

RSpec.describe Admissions::ManifestPruner do
  include ActiveSupport::Testing::TimeHelpers

  let(:profile) { create(:organizer_profile) }
  let(:organization) { profile.organization }
  let(:now) { Time.zone.parse("2026-10-25 03:30:00 UTC") }
  let(:ended_at) { now - 10.days }
  let(:event) do
    create(
      :event,
      :published,
      organization: organization,
      organizer_profile: profile,
      starts_at: ended_at - 4.hours,
      ends_at: ended_at
    )
  end

  def create_manifest(version:, target_event: event, generated_at: ended_at - 2.hours, expires_at: ended_at + 12.hours, **attrs)
    create(
      :admission_manifest,
      organization: target_event.organization,
      event: target_event,
      version: version,
      generated_at: generated_at,
      expires_at: expires_at,
      **attrs
    )
  end

  it "prunes superseded unreferenced manifests older than 7 days after event end and keeps the final manifest" do
    v1 = create_manifest(version: 1)
    v2 = create_manifest(version: 2)
    v3 = create_manifest(version: 3)

    result = described_class.call(at: now)

    expect(result).to have_attributes(deleted: 2, events_checked: 1, batches: 1, reached_limit: false)
    expect(AdmissionManifest.where(id: [v1.id, v2.id])).to be_empty
    expect(AdmissionManifest.exists?(v3.id)).to be(true)

    # Idempotent on repeated runs
    second = described_class.call(at: now)
    expect(second).to have_attributes(deleted: 0, batches: 0, reached_limit: false)
    expect(AdmissionManifest.exists?(v3.id)).to be(true)
  end

  it "runs independently of DATA_RETENTION_DESTRUCTIVE_ENABLED while keeping model immutability intact" do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return(nil)
    SiteSetting.instance.update_columns(retention_purge_enabled: false)

    v1 = create_manifest(version: 1)
    v2 = create_manifest(version: 2)

    expect { v2.destroy! }.to raise_error(ActiveRecord::RecordNotDestroyed)
    expect(described_class.call(at: now).deleted).to eq(1)
    expect(AdmissionManifest.exists?(v1.id)).to be(false)
    expect(AdmissionManifest.exists?(v2.id)).to be(true)
  end

  it "keeps all manifests for upcoming events, recently ended events, and active multi-night pass events" do
    recent_event = create(
      :event,
      :published,
      organization: organization,
      organizer_profile: profile,
      starts_at: now - 6.days - 4.hours,
      ends_at: now - 6.days
    )
    r1 = create_manifest(version: 1, target_event: recent_event, generated_at: now - 6.days - 2.hours, expires_at: now - 5.days)
    r2 = create_manifest(version: 2, target_event: recent_event, generated_at: now - 6.days - 1.hour, expires_at: now - 5.days)

    pass_event = create(
      :event,
      :published,
      organization: organization,
      organizer_profile: profile,
      starts_at: ended_at - 4.hours,
      ends_at: ended_at
    )
    future_night = create(
      :event,
      :published,
      organization: organization,
      organizer_profile: profile,
      starts_at: now - 2.days,
      ends_at: now - 1.day
    )
    pass_type = create(:ticket_type, event: pass_event, is_pass: true)
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: future_night, position: 1)
    p1 = create_manifest(version: 1, target_event: pass_event)
    p2 = create_manifest(version: 2, target_event: pass_event)

    result = described_class.call(at: now)

    expect(result.deleted).to eq(0)
    expect(AdmissionManifest.where(id: [r1.id, r2.id, p1.id, p2.id]).count).to eq(4)
  end

  it "keeps superseded manifests whose expiry is still inside JournalRecovery::MAX_AGE" do
    old_expired = create_manifest(version: 1, generated_at: ended_at - 2.hours, expires_at: now - 72.hours)
    still_recoverable = create_manifest(version: 2, generated_at: now - 50.hours, expires_at: now - 24.hours)
    latest = create_manifest(version: 3, generated_at: now - 10.hours, expires_at: now + 2.hours)

    result = described_class.call(at: now)

    expect(result.deleted).to eq(1)
    expect(AdmissionManifest.exists?(old_expired.id)).to be(false)
    expect(AdmissionManifest.where(id: [still_recoverable.id, latest.id]).count).to eq(2)
  end

  it "keeps manifests referenced by scanner devices by version, digest, or active lease window" do
    staff = create(:user)
    unreferenced = create_manifest(version: 1, generated_at: ended_at - 4.hours, expires_at: ended_at - 3.hours)
    by_version = create_manifest(version: 2, generated_at: ended_at - 3.hours, expires_at: ended_at - 2.hours)
    by_digest = create_manifest(version: 3, generated_at: ended_at - 2.hours, expires_at: ended_at - 1.hour)
    in_active_lease = create_manifest(version: 4, generated_at: ended_at - 1.hour, expires_at: ended_at + 12.hours)
    latest = create_manifest(version: 5, generated_at: ended_at, expires_at: ended_at + 12.hours)

    # Revoked device referencing v2 by last_manifest_version
    create(
      :scanner_device,
      organization: organization,
      event: event,
      user: staff,
      status: :revoked,
      revoked_at: ended_at + 1.hour,
      authorization_expires_at: ended_at + 12.hours,
      last_manifest_version: by_version.version,
      last_manifest_digest: nil
    )
    # Expired device referencing v3 by digest only
    create(
      :scanner_device,
      organization: organization,
      event: event,
      user: staff,
      status: :active,
      authorization_expires_at: ended_at + 12.hours,
      last_manifest_version: 0,
      last_manifest_digest: by_digest.digest
    )
    # Still-effective active device whose lease covers v4 (even though last_manifest_version moved to v5)
    create(
      :scanner_device,
      organization: organization,
      event: event,
      user: staff,
      status: :active,
      authorization_started_at: ended_at - 30.minutes,
      authorization_expires_at: now + 2.hours,
      last_manifest_version: latest.version,
      last_manifest_digest: latest.digest
    )

    result = described_class.call(at: now)

    expect(result.deleted).to eq(1)
    expect(AdmissionManifest.exists?(unreferenced.id)).to be(false)
    expect(AdmissionManifest.where(id: [by_version.id, by_digest.id, in_active_lease.id, latest.id]).count).to eq(4)
  end

  it "keeps manifests referenced by admission actions" do
    staff = create(:user)
    device = create(
      :scanner_device,
      organization: organization,
      event: event,
      user: staff,
      authorization_expires_at: ended_at + 12.hours,
      last_manifest_version: 3
    )
    unreferenced = create_manifest(version: 1)
    referenced_by_action = create_manifest(version: 2)
    latest = create_manifest(version: 3)

    create(
      :admission_action,
      organization: organization,
      event: event,
      scanner_device: device,
      actor_user: staff,
      manifest_version: referenced_by_action.version,
      occurred_at: ended_at - 1.hour,
      received_at: ended_at - 1.hour
    )

    result = described_class.call(at: now)

    expect(result.deleted).to eq(1)
    expect(AdmissionManifest.exists?(unreferenced.id)).to be(false)
    expect(AdmissionManifest.where(id: [referenced_by_action.id, latest.id]).count).to eq(2)
  end

  it "prunes manifests with expired download audits while keeping active recovery leases and recovered windows" do
    staff = create(:user)
    device = create(
      :scanner_device,
      organization: organization,
      event: event,
      user: staff,
      status: :revoked,
      revoked_at: ended_at + 2.hours,
      authorization_expires_at: ended_at + 12.hours,
      last_manifest_version: 5
    )

    expired_download = create_manifest(version: 1, generated_at: ended_at - 4.hours, expires_at: ended_at - 3.hours)
    active_lease_download = create_manifest(version: 2, generated_at: ended_at - 3.hours, expires_at: ended_at - 2.hours)
    legacy_active_download = create_manifest(version: 3, generated_at: ended_at - 2.hours, expires_at: ended_at - 1.hour)
    recovered_window = create_manifest(version: 4, generated_at: ended_at - 1.hour, expires_at: ended_at + 1.hour)
    latest = create_manifest(version: 5, generated_at: ended_at + 2.hours, expires_at: ended_at + 12.hours)

    # Normal old download audit (lease expired 9+ days ago -> safe to prune v1)
    travel_to(ended_at - 4.hours) do
      AuditLogger.record!(
        action: "scanner_device.manifest_downloaded",
        auditable: device,
        organization: organization,
        event: event,
        after_data: {
          manifest_version: expired_download.version,
          downloaded_at: (ended_at - 4.hours).iso8601(6),
          lease_expires_at: (ended_at + 12.hours).iso8601(6)
        }
      )
    end

    # Download audit whose lease still falls inside JournalRecovery::MAX_AGE (48h) -> keep v2
    travel_to(ended_at - 3.hours) do
      AuditLogger.record!(
        action: "scanner_device.manifest_downloaded",
        auditable: device,
        organization: organization,
        event: event,
        after_data: {
          manifest_version: active_lease_download.version,
          downloaded_at: (ended_at - 3.hours).iso8601(6),
          lease_expires_at: (now - 12.hours).iso8601(6)
        }
      )

      # Legacy download audit (no lease_expires_at) backed by a scanner_device.authorized lease inside 48h -> keep v3
      AuditLogger.record!(
        action: "scanner_device.authorized",
        auditable: device,
        organization: organization,
        event: event,
        after_data: {
          event_id: event.id,
          authorization_expires_at: (now - 24.hours).iso8601(6)
        }
      )
    end

    travel_to(ended_at - 2.hours) do
      AuditLogger.record!(
        action: "scanner_device.manifest_downloaded",
        auditable: device,
        organization: organization,
        event: event,
        after_data: {
          manifest_version: legacy_active_download.version,
          downloaded_at: (ended_at - 2.hours).iso8601(6)
        }
      )
    end

    # Completed JournalRecovery audit covering v4's window -> keep v4
    travel_to(ended_at + 3.hours) do
      AuditLogger.record!(
        action: "scanner_device.journal_recovered",
        auditable: device,
        organization: organization,
        event: event,
        metadata: {
          reason: "Gate tally verified by event manager",
          window_start: (ended_at - 30.minutes).iso8601(6),
          window_end: (ended_at + 30.minutes).iso8601(6),
          entry_count: 1
        }
      )
    end

    result = described_class.call(at: now)

    expect(result.deleted).to eq(1)
    expect(AdmissionManifest.exists?(expired_download.id)).to be(false)
    expect(
      AdmissionManifest.where(id: [active_lease_download.id, legacy_active_download.id, recovered_window.id, latest.id]).count
    ).to eq(4)
  end

  it "skips events covered by an active legal hold and resumes after release" do
    admin = create(:user, :admin)
    v1 = create_manifest(version: 1)
    v2 = create_manifest(version: 2)

    hold = LegalHold.place!(
      scope_type: "event",
      scope_value: event.id.to_s,
      reason: "Preserve door manifests during dispute review",
      actor: admin
    )

    expect(described_class.call(at: now).deleted).to eq(0)
    expect(AdmissionManifest.where(id: [v1.id, v2.id]).count).to eq(2)

    hold.release!(actor: admin)

    expect(described_class.call(at: now).deleted).to eq(1)
    expect(AdmissionManifest.exists?(v1.id)).to be(false)
    expect(AdmissionManifest.exists?(v2.id)).to be(true)
  end

  it "also respects order and buyer_email legal holds on the event" do
    admin = create(:user, :admin)
    order = create(:order, event: event, buyer_email: "held-buyer@example.test")
    v1 = create_manifest(version: 1)
    create_manifest(version: 2)

    hold = LegalHold.place!(
      scope_type: "buyer_email",
      scope_value: order.buyer_email,
      reason: "Preserve buyer event evidence",
      actor: admin
    )

    expect(described_class.call(at: now).deleted).to eq(0)
    expect(AdmissionManifest.exists?(v1.id)).to be(true)

    hold.release!(actor: admin)
    expect(described_class.call(at: now).deleted).to eq(1)
  end

  it "deletes in bounded batches and drains remaining manifests across runs" do
    manifests = (1..6).map { |version| create_manifest(version: version) }

    first_run = described_class.call(at: now, batch_size: 2, max_deletions: 3)
    expect(first_run).to have_attributes(deleted: 3, events_checked: 1, batches: 2, reached_limit: true)
    expect(event.admission_manifests.count).to eq(3)

    second_run = described_class.call(at: now, batch_size: 2, max_deletions: 3)
    expect(second_run).to have_attributes(deleted: 2, events_checked: 1, batches: 1, reached_limit: false)
    expect(event.admission_manifests.pluck(:id)).to eq([manifests.last.id])
  end

  it "skips audit-log queries for historical events that have no prunable manifests" do
    # Event 1: only its final manifest remains
    create_manifest(version: 1)

    # Event 2: superseded manifest is already referenced by an admission action
    other_event = create(
      :event,
      :published,
      organization: organization,
      organizer_profile: profile,
      starts_at: ended_at - 4.hours,
      ends_at: ended_at
    )
    staff = create(:user)
    device = create(
      :scanner_device,
      organization: organization,
      event: other_event,
      user: staff,
      authorization_expires_at: ended_at + 12.hours,
      last_manifest_version: 2
    )
    referenced = create_manifest(version: 1, target_event: other_event)
    create_manifest(version: 2, target_event: other_event)
    create(
      :admission_action,
      organization: organization,
      event: other_event,
      scanner_device: device,
      actor_user: staff,
      manifest_version: referenced.version,
      occurred_at: ended_at - 1.hour,
      received_at: ended_at - 1.hour
    )

    expect(AuditLog).not_to receive(:where)

    result = described_class.call(at: now)
    expect(result).to have_attributes(deleted: 0, events_checked: 0, batches: 0, reached_limit: false)
  end

  it "keeps manifests referenced by event-day rehearsal reviews" do
    rehearsal_profile = create(:organizer_profile, :payout_ready)
    rehearsal_event = create(
      :event,
      :published,
      organization: rehearsal_profile.organization,
      organizer_profile: rehearsal_profile,
      starts_at: ended_at - 4.hours,
      ends_at: ended_at
    )
    create(:ticket_type, event: rehearsal_event, price_cents: 0)

    unreferenced = create_manifest(version: 1, target_event: rehearsal_event)
    rehearsed = create_manifest(version: 2, target_event: rehearsal_event)
    latest = create_manifest(version: 3, target_event: rehearsal_event)

    travel_to(ended_at - 1.day) do
      submitter = create(:user, :admin)
      create_pilot_validation_approval(event: rehearsal_event, submitter: submitter)
      attrs = valid_event_day_rehearsal_attributes(event: rehearsal_event)
      attrs[:manifest_results][:version] = rehearsed.version
      attrs[:manifest_results][:digest] = rehearsed.digest
      EventDayRehearsalReviews::Manager.submit!(event: rehearsal_event, attributes: attrs, actor: submitter)
    end

    result = described_class.call(at: now)

    expect(result.deleted).to eq(1)
    expect(AdmissionManifest.exists?(unreferenced.id)).to be(false)
    expect(AdmissionManifest.where(id: [rehearsed.id, latest.id]).count).to eq(2)
  end

  it "respects organization and user legal holds and resumes after release" do
    admin = create(:user, :admin)
    generator = create(:user)
    v1 = create_manifest(version: 1, generated_by_user: generator)
    v2 = create_manifest(version: 2)

    org_hold = LegalHold.place!(
      scope_type: "organization",
      scope_value: organization.id.to_s,
      reason: "Preserve organization manifests during audit",
      actor: admin
    )
    expect(described_class.call(at: now).deleted).to eq(0)
    expect(AdmissionManifest.exists?(v1.id)).to be(true)
    org_hold.release!(actor: admin)

    user_hold = LegalHold.place!(
      scope_type: "user",
      scope_value: generator.id.to_s,
      reason: "Preserve manifests generated by held user",
      actor: admin
    )
    expect(described_class.call(at: now).deleted).to eq(0)
    expect(AdmissionManifest.exists?(v1.id)).to be(true)
    user_hold.release!(actor: admin)

    expect(described_class.call(at: now).deleted).to eq(1)
    expect(AdmissionManifest.exists?(v1.id)).to be(false)
    expect(AdmissionManifest.exists?(v2.id)).to be(true)
  end

  it "fails closed for an event when a journal_recovered audit has an unparseable window" do
    staff = create(:user)
    device = create(
      :scanner_device,
      organization: organization,
      event: event,
      user: staff,
      authorization_expires_at: ended_at + 12.hours,
      last_manifest_version: 2
    )
    v1 = create_manifest(version: 1)
    v2 = create_manifest(version: 2)

    AuditLogger.record!(
      action: "scanner_device.journal_recovered",
      auditable: device,
      organization: organization,
      event: event,
      metadata: {
        reason: "Corrupted historical window metadata",
        window_start: "not-a-timestamp",
        window_end: "still-not-a-timestamp"
      }
    )

    result = described_class.call(at: now)

    expect(result.deleted).to eq(0)
    expect(AdmissionManifest.where(id: [v1.id, v2.id]).count).to eq(2)
  end

  it "skips deleting a manifest that gains an admission_action after batch IDs are picked" do
    staff = create(:user)
    device = create(
      :scanner_device,
      organization: organization,
      event: event,
      user: staff,
      authorization_expires_at: ended_at + 12.hours,
      last_manifest_version: 3
    )
    v1 = create_manifest(version: 1)
    v2 = create_manifest(version: 2)
    v3 = create_manifest(version: 3)

    injected = false
    allow(LegalHold).to receive(:with_retention_lock).and_wrap_original do |original, **kwargs, &block|
      if !injected && kwargs[:organization_id] == organization.id
        injected = true
        create(
          :admission_action,
          organization: organization,
          event: event,
          scanner_device: device,
          actor_user: staff,
          manifest_version: v2.version,
          occurred_at: ended_at - 1.hour,
          received_at: ended_at - 1.hour
        )
      end
      original.call(**kwargs, &block)
    end

    result = described_class.call(at: now)

    expect(result.deleted).to eq(1)
    expect(AdmissionManifest.exists?(v1.id)).to be(false)
    expect(AdmissionManifest.where(id: [v2.id, v3.id]).count).to eq(2)
  end
end
