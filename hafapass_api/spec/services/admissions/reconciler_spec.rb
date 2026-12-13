# frozen_string_literal: true

require "rails_helper"

RSpec.describe Admissions::Reconciler, :post_rollout_scan_access do
  include ActiveSupport::Testing::TimeHelpers
  let(:profile) { create(:organizer_profile) }
  let(:organization) { profile.organization }
  let(:actor) { profile.user }
  let(:event) { create(:event, :published, organizer_profile: profile) }
  let(:ticket_type) { create(:ticket_type, event: event) }
  let(:order) { create(:order, event: event) }
  let!(:ticket) { create(:ticket, event: event, order: order, ticket_type: ticket_type) }
  let!(:device) { create(:scanner_device, organization: organization, event: event, user: actor) }
  let(:manifest) { Admissions::ManifestBuilder.call(event: event, actor: actor) }

  def scan_input(sequence:, uuid:, scanner_manifest: manifest, source: "offline", **overrides)
    entry = scanner_manifest.payload.fetch("tickets").find { |item| item.fetch("ticket_id") == ticket.id }
    {
      action_uuid: uuid,
      kind: "admit",
      source: source,
      sequence: sequence,
      manifest_version: scanner_manifest.version,
      occurred_at: Time.current.iso8601(6),
      ticket_id: ticket.id,
      credential_hash: entry.fetch("credential_hash")
    }.merge(overrides)
  end

  it "accepts admission and saves the result if audit storage fails" do
    input = scan_input(sequence: 1, uuid: "audit-outage-door-scan")
    device
    allow(AuditLog).to receive(:create!).and_raise(ActiveRecord::RecordInvalid.new(AuditLog.new))
    allow(Sentry).to receive(:capture_exception)
    result = described_class.call(device: device, actor: actor, actions: [input]).first
    expect(result.action).to be_result_accepted
    expect(ticket.reload).to be_checked_in
    expect(AuditWriteFailure.where(action: "ticket.admission_reconciled", auditable_id: result.action.id)).to exist
    expect(Sentry).to have_received(:capture_exception).with(an_instance_of(AuditLogger::WriteError),
      extra: hash_including(action: "ticket.admission_reconciled"))
  end

  it "accepts one admission, surfaces a second-device conflict, and reverses append-only" do
    first = described_class.call(device: device, actor: actor,
      actions: [scan_input(sequence: 1, uuid: "first-door-scan")]).first
    expect(first.action).to be_result_accepted
    expect(ticket.reload).to be_checked_in

    second_device = create(:scanner_device, organization: organization, event: event, user: actor)
    expected_prior_at = (ticket.last_entry_at || ticket.checked_in_at).iso8601(6)
    preview = described_class.new(device: second_device, actor: actor, actions: []).preview(
      ticket_id: ticket.id,
      credential_hash: manifest.payload.fetch("tickets").find { |item| item.fetch("ticket_id") == ticket.id }.fetch("credential_hash"),
      manifest_version: manifest.version
    )
    expect(preview).to include(status: "rejected", reason_code: "already_admitted", details: { prior_entry_at: expected_prior_at })

    duplicate = described_class.call(device: second_device, actor: actor,
      actions: [scan_input(sequence: 1, uuid: "second-door-scan")]).first
    expect(duplicate.action).to be_result_conflict
    expect(duplicate.action.reason_code).to eq("already_admitted")
    expect(duplicate.action.metadata["prior_entry_at"]).to eq(expected_prior_at)

    reversal = described_class.call(device: device, actor: actor, actions: [{
      action_uuid: "reverse-door-scan",
      kind: "reverse",
      source: "online",
      sequence: 2,
      manifest_version: manifest.version,
      occurred_at: Time.current.iso8601(6),
      reverses_action_uuid: first.action.action_uuid
    }]).first
    expect(reversal.action).to be_result_accepted
    expect(reversal.action.reverses_action).to eq(first.action)
    expect(ticket.reload).to be_issued
    expect { first.action.update!(reason_code: "rewritten") }.to raise_error(ActiveRecord::ReadonlyAttributeError)
  end

  it "rejects invalid, revoked, stale, and unauthorized offline actions without false admission" do
    invalid = described_class.call(device: device, actor: actor, actions: [
      scan_input(sequence: 1, uuid: "invalid-hash", credential_hash: "0" * 64)
    ]).first
    expect(invalid.action).to have_attributes(result: "rejected", reason_code: "credential_not_in_manifest")
    expect(ticket.reload).to be_issued

    old_manifest = manifest
    ticket.rotate_scan_credential!
    revoked = described_class.call(device: device, actor: actor, actions: [
      scan_input(sequence: 2, uuid: "revoked-hash", scanner_manifest: old_manifest)
    ]).first
    expect(revoked.action).to have_attributes(result: "rejected", reason_code: "credential_revoked")

    device.revoke!
    expect do
      described_class.call(device: device, actor: actor, actions: [
        scan_input(sequence: 3, uuid: "revoked-device", scanner_manifest: old_manifest)
      ])
    end.to raise_error(described_class::SyncError, /expired or was revoked/)
  end

  %w[online offline].each do |source|
    it "rejects #{source} admission from an older manifest during a legacy cumulative full refund" do
      prepared = manifest
      create(:refund, order: order, amount_cents: 1000)
      pending = create(:refund, order: order, amount_cents: order.total_cents - 1000, status: :pending,
        provider_refund_id: nil, succeeded_at: nil, failure_code: "provider_result_unknown")
      input = scan_input(sequence: 1, uuid: "legacy-full-refund-#{source}", scanner_manifest: prepared, source: source)
      result = described_class.call(device: device, actor: actor, actions: [input]).first.action

      expect(result).to have_attributes(result: "rejected", reason_code: "refund_pending")
      expect(ticket.reload).to be_issued
      expect(pending.refund_tickets).to be_empty
      pending.update!(status: :failed, failed_at: Time.current)
      # The original refusal remains immutable; a new command can retry after a definitive failure.
      repeated = described_class.call(device: device, actor: actor, actions: [input]).first.action
      expect(repeated.id).to eq(result.id)
      accepted = described_class.call(device: device, actor: actor,
        actions: [input.merge(action_uuid: "legacy-full-refund-retry-#{source}", sequence: 2)]).first.action
      expect(accepted).to be_result_accepted
      expect(ticket.reload).to be_checked_in
    end

    it "rejects #{source} re-entry after retained inventory Undo even with an older valid manifest" do
      prepared = manifest
      ticket.check_in!
      retention = Commerce::FinancialReversalInventory.call(ticket: ticket, refund: create(:refund, order: order))
      ticket.reverse_check_in!
      retention.reconciliation_exception.resolve!
      result = described_class.call(device: device, actor: actor,
        actions: [scan_input(sequence: 1, uuid: "retained-entry-#{source}", scanner_manifest: prepared, source: source)]).first.action

      expect(result).to have_attributes(result: "rejected", reason_code: "inventory_retained")
      expect(ticket.reload).to be_issued
      expect(ticket.inventory_retention.id).to eq(retention.id)
    end

    it "rejects #{source} reconciliation from an older valid manifest after a selected refund is reserved" do
      prepared = manifest
      refund = create(:refund, order: order, status: :pending, provider_refund_id: nil,
        succeeded_at: nil, failure_code: "provider_result_unknown")
      refund.refund_tickets.create!(ticket: ticket, amount_cents: refund.amount_cents)
      input = scan_input(sequence: 1, uuid: "pending-refund-#{source}", scanner_manifest: prepared, source: source)
      result = described_class.call(device: device, actor: actor, actions: [input]).first.action
      expect(result).to have_attributes(result: "rejected", reason_code: "refund_pending")
      expect(ticket.reload).to be_issued
      expect(described_class.call(device: device.reload, actor: actor, actions: [input]).first.action).to eq(result)
      expect(refund.reload).to be_pending
    end
  end

  it "returns the original result for an exact action retry" do
    input = scan_input(sequence: 1, uuid: "idempotent-door-scan")
    original = described_class.call(device: device, actor: actor, actions: [input]).first.action
    replay = described_class.call(device: device.reload, actor: actor, actions: [input]).first.action

    expect(replay).to eq(original)
    expect(AdmissionAction.where(action_uuid: input.fetch(:action_uuid)).count).to eq(1)
  end

  it "refuses a device revoked after batch validation but before its row lock" do
    input = scan_input(sequence: 1, uuid: "revoked-during-lock")
    allow(device).to receive(:lock!).and_wrap_original do |original|
      ScannerDevice.find(device.id).revoke!
      original.call
    end
    expect { described_class.call(device: device, actor: actor, actions: [input]) }
      .to raise_error(described_class::SyncError, /expired or was revoked/)
    expect(ticket.reload).to be_issued
    expect(event.admission_actions).to be_empty
  end

  it "rechecks the staff assignment after waiting for the device lock" do
    staff = create(:user)
    create(:organization_membership, organization: organization, user: staff, role: :scanner)
    assignment = create(:event_staff_assignment, organization: organization, event: event, user: staff, role: :scanner)
    device.update!(user: staff)
    input = scan_input(sequence: 1, uuid: "assignment-revoked-during-lock")
    allow(device).to receive(:lock!).and_wrap_original do |original|
      assignment.update!(status: :revoked)
      original.call
    end
    expect { described_class.call(device: device, actor: staff, actions: [input]) }
      .to raise_error(described_class::SyncError, /assignment is no longer active/)
    expect(ticket.reload).to be_issued
    expect(event.admission_actions).to be_empty
  end

  it "does not admit after authorization expires while waiting for the order lock" do
    input = scan_input(sequence: 1, uuid: "expired-during-order-lock")
    expires_at = 2.minutes.from_now
    device.update!(authorization_expires_at: expires_at)
    allow_any_instance_of(Order).to receive(:lock!).and_wrap_original do |original|
      travel_to(expires_at + 1.second)
      original.call
    end
    expect { described_class.call(device: device, actor: actor, actions: [input]) }
      .to raise_error(described_class::SyncError, /expired or was revoked/)
    expect(ticket.reload).to be_issued
    expect(event.admission_actions).to be_empty
  ensure
    travel_back
  end

  it "acknowledges a repeated undo as an immutable conflict and replays its own identity" do
    admitted = described_class.call(device: device, actor: actor,
      actions: [scan_input(sequence: 1, uuid: "repeat-undo-admission")]).first.action
    reversal = {
      action_uuid: "first-undo", kind: "reverse", source: "online", sequence: 2,
      manifest_version: manifest.version, occurred_at: Time.current.iso8601(6), reverses_action_uuid: admitted.action_uuid
    }
    accepted = described_class.call(device: device, actor: actor, actions: [reversal]).first.action
    repeated = reversal.merge(action_uuid: "second-undo", sequence: 3)
    conflict = described_class.call(device: device, actor: actor, actions: [repeated]).first.action
    expect(conflict).to have_attributes(action_uuid: "second-undo", result: "conflict", reason_code: "already_reversed", kind: "reverse")
    expect(conflict.reverses_action).to eq(admitted)
    expect(admitted.reload.reversal_action).to eq(accepted)
    expect(ticket.reload).to be_issued
    expect(device.reload.last_sequence).to eq(3)
    replay = described_class.call(device: device, actor: actor, actions: [repeated]).first.action
    expect(replay.id).to eq(conflict.id)
    expect(event.admission_actions.count).to eq(3)
    require Rails.root.join("db/migrate/20261010113000_preserve_rejected_admission_reversals").to_s
    expect { PreserveRejectedAdmissionReversals.new.down }
      .to raise_error(ActiveRecord::IrreversibleMigration, /without deleting admission reversal history/)
  end

  it "records a rejected unknown reversal so its journal can be acknowledged without changing a ticket" do
    input = {
      action_uuid: "missing-admission-undo", kind: "reverse", source: "online", sequence: 1,
      manifest_version: manifest.version, occurred_at: Time.current.iso8601(6), reverses_action_uuid: "missing-admission"
    }
    result = described_class.call(device: device, actor: actor, actions: [input]).first.action
    expect(result).to have_attributes(kind: "reverse", result: "rejected", reason_code: "admission_not_found")
    expect(ticket.reload).to be_issued
    expect(described_class.call(device: device, actor: actor, actions: [input]).first.action).to eq(result)
    expect(event.admission_actions.count).to eq(1)
  end

  it "acknowledges a scanner's refused Undo without changing the original admission or preventing a manager's Undo" do
    admitted = described_class.call(device: device, actor: actor,
      actions: [scan_input(sequence: 1, uuid: "manager-admission")]).first.action
    staff = create(:user)
    create(:organization_membership, organization: organization, user: staff, role: :scanner)
    create(:event_staff_assignment, organization: organization, event: event, user: staff, role: :scanner)
    staff_device = create(:scanner_device, organization: organization, event: event, user: staff)
    input = { action_uuid: "staff-undo", kind: "reverse", source: "online", sequence: 1,
      manifest_version: manifest.version, occurred_at: Time.current.iso8601(6), reverses_action_uuid: admitted.action_uuid }
    refused = described_class.call(device: staff_device, actor: staff, actions: [input]).first.action
    expect(refused).to have_attributes(result: "rejected", reason_code: "reversal_not_authorized", ticket_id: ticket.id)
    expect(admitted.reload.reversal_action).to be_nil
    expect(ticket.reload).to be_checked_in
    authorized = described_class.call(device: device, actor: actor, actions: [input.merge(action_uuid: "authorized-undo", sequence: 2)]).first.action
    expect(authorized).to be_result_accepted
    expect(ticket.reload).to be_issued
  end

  it "rejects malformed or ambiguous client actions before writing admission history" do
    expect do
      described_class.call(device: device, actor: actor, actions: ["not-an-action"])
    end.to raise_error(described_class::SyncError, /must be an object/)

    expect do
      described_class.call(device: device, actor: actor, actions: [
        scan_input(sequence: 1, uuid: "unsupported-action", kind: "permit")
      ])
    end.to raise_error(described_class::SyncError, /valid kind/)
    expect(event.admission_actions).to be_empty
  end
  it "rechecks Undo authority after waiting even when scan authority remains" do
    admitted = described_class.call(device: device, actor: actor,
      actions: [scan_input(sequence: 1, uuid: "before-demotion")]).first.action
    actor_membership = organization.organization_memberships.find_by!(user: actor)
    create(:event_staff_assignment, event: event, user: actor, role: :scanner)
    # The original manage_attendees check passes. The order lock is the
    # deterministic interleaving point where effective privilege changes.
    allow_any_instance_of(Order).to receive(:lock!).and_wrap_original do |original, *args|
      actor_membership.update!(role: :scanner)
      original.call(*args)
    end
    input = { action_uuid: "after-demotion", kind: "reverse", source: "online", sequence: 2,
      manifest_version: manifest.version, occurred_at: Time.current.iso8601(6), reverses_action_uuid: admitted.action_uuid }
    result = described_class.call(device: device, actor: actor, actions: [input]).first.action
    expect(result).to have_attributes(result: "rejected", reason_code: "reversal_not_authorized")
    expect(ticket.reload).to be_checked_in
  end

  it "rejects offline scans immediately on reconnect after membership revocation" do
    input = scan_input(sequence: 1, uuid: "offline-before-revocation")
    organization.organization_memberships.find_by!(user: actor).update!(status: :revoked)
    expect do
      described_class.call(device: device, actor: actor, actions: [input])
    end.to raise_error(described_class::SyncError, /no longer active/)
    expect(ticket.reload).to be_issued
    expect(AdmissionAction.where(action_uuid: input[:action_uuid])).not_to exist
  end

  it "keeps syncing and previewing across an ownership transfer without consulting audit replay" do
    start_time = Time.current.change(usec: 0)
    travel_to(start_time) do
      local_profile = create(:organizer_profile)
      local_org = local_profile.organization
      local_owner = local_profile.user
      local_event = create(:event, :published, organizer_profile: local_profile, starts_at: start_time, ends_at: start_time + 8.hours)
      local_type = create(:ticket_type, event: local_event)
      local_order = create(:order, event: local_event)
      ticket_one = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)
      ticket_two = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)
      ticket_three = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)

      manager = create(:user, email: "continuing-manager@example.com")
      manager_membership = create(:organization_membership, organization: local_org, user: manager, role: :manager)

      manager_device = Admissions::DeviceRegistrar.call(event: local_event, user: manager, identifier: "mgr-transfer-phone", name: "Main Gate")
      owner_device = Admissions::DeviceRegistrar.call(event: local_event, user: local_owner, identifier: "owner-transfer-phone", name: "VIP Gate")
      prepared = Admissions::ManifestBuilder.call(event: local_event, actor: manager)
      manager_device.with_manifest_lock do
        manager_device.update!(last_manifest_version: prepared.version, last_manifest_digest: prepared.digest, manifest_downloaded_at: Time.current)
      end
      owner_device.with_manifest_lock do
        owner_device.update!(last_manifest_version: prepared.version, last_manifest_digest: prepared.digest, manifest_downloaded_at: Time.current)
      end

      pre_transfer_at = start_time + 5.minutes
      travel_to(start_time + 10.minutes)
      original_manager_started_at = manager_membership.scan_access_started_at
      original_owner_started_at = local_org.organization_memberships.find_by!(user: local_owner).scan_access_started_at
      OrganizationTeam.transfer_ownership!(organization: local_org, to_membership: manager_membership, actor: local_owner)
      expect(manager_membership.reload).to be_owner
      expect(manager_membership.scan_access_started_at).to eq(original_manager_started_at)
      expect(local_org.organization_memberships.find_by!(user: local_owner)).to be_manager
      expect(local_org.organization_memberships.find_by!(user: local_owner).scan_access_started_at).to eq(original_owner_started_at)

      travel_to(start_time + 15.minutes)
      expect(Admissions::HistoricalScanAuthority).not_to receive(:new)

      # Online preview continues working for both the promoted owner and the demoted previous owner
      manager_preview = described_class.new(device: manager_device.reload, actor: manager, actions: []).preview(
        ticket_id: ticket_one.id,
        credential_hash: Digest::SHA256.hexdigest(ticket_one.scan_credential),
        manifest_version: prepared.version
      )
      expect(manager_preview[:status]).to eq("ready")

      owner_preview = described_class.new(device: owner_device.reload, actor: local_owner, actions: []).preview(
        ticket_id: ticket_two.id,
        credential_hash: Digest::SHA256.hexdigest(ticket_two.scan_credential),
        manifest_version: prepared.version
      )
      expect(owner_preview[:status]).to eq("ready")

      # Queued offline scan from before the transfer and live scan after the transfer both sync cleanly
      pre_transfer_sync = described_class.call(
        device: manager_device.reload,
        actor: manager,
        actions: [
          {
            action_uuid: "pre-transfer-offline", kind: "admit", source: "offline", sequence: 1,
            manifest_version: prepared.version, occurred_at: pre_transfer_at.iso8601(6),
            ticket_id: ticket_one.id, credential_hash: Digest::SHA256.hexdigest(ticket_one.scan_credential)
          },
          {
            action_uuid: "post-transfer-online", kind: "admit", source: "online", sequence: 2,
            manifest_version: prepared.version, occurred_at: Time.current.iso8601(6),
            ticket_id: ticket_two.id, credential_hash: Digest::SHA256.hexdigest(ticket_two.scan_credential)
          }
        ]
      )
      expect(pre_transfer_sync.map { |r| r.action.result }).to eq(%w[accepted accepted])

      previous_owner_sync = described_class.call(
        device: owner_device.reload,
        actor: local_owner,
        actions: [
          {
            action_uuid: "prev-owner-post-transfer", kind: "admit", source: "offline", sequence: 1,
            manifest_version: prepared.version, occurred_at: (start_time + 12.minutes).iso8601(6),
            ticket_id: ticket_three.id, credential_hash: Digest::SHA256.hexdigest(ticket_three.scan_credential)
          }
        ]
      )
      expect(previous_owner_sync.first.action).to be_result_accepted
    end
  end

  it "bounds authorization queries to O(1) per sync batch with zero audit_logs SELECTs even with download evidence" do
    start_time = Time.current.change(usec: 0)
    travel_to(start_time) do
      local_profile = create(:organizer_profile)
      local_org = local_profile.organization
      local_actor = local_profile.user
      local_event = create(:event, :published, organizer_profile: local_profile, starts_at: start_time, ends_at: start_time + 8.hours)
      local_type = create(:ticket_type, event: local_event)
      local_order = create(:order, event: local_event)
      tickets = Array.new(11) { create(:ticket, event: local_event, order: local_order, ticket_type: local_type) }
      local_device = Admissions::DeviceRegistrar.call(event: local_event, user: local_actor, identifier: "batch-query-phone", name: "North Gate")
      prepared = Admissions::ManifestBuilder.call(event: local_event, actor: local_actor)
      local_device.with_manifest_lock do
        local_device.update!(last_manifest_version: prepared.version, last_manifest_digest: prepared.digest, manifest_downloaded_at: Time.current)
      end
      expect(AuditLog.where(auditable: local_device, action: "scanner_device.manifest_downloaded")).to exist

      travel_to(start_time + 2.minutes)
      expect(Admissions::HistoricalScanAuthority).not_to receive(:new)

      measure = lambda do |batch_actions|
        audit_selects = 0
        non_locking_auth_selects = 0
        site_settings_selects = 0
        callback = lambda do |*args|
          sql = args.last[:sql]
          next unless sql.match?(/\ASELECT\b/i)

          audit_selects += 1 if sql.include?('"audit_logs"')
          site_settings_selects += 1 if sql.include?('"site_settings"')
          if sql.match?(/"(?:organization_memberships|event_staff_assignments|event_scanner_invite_redemptions)"/) &&
              !sql.match?(/FOR (?:NO KEY )?UPDATE/i)
            non_locking_auth_selects += 1
          end
        end
        ActiveSupport::Notifications.subscribed(callback, "sql.active_record") do
          results = described_class.call(device: local_device.reload, actor: local_actor, actions: batch_actions)
          expect(results.map { |r| r.action.result }).to all(eq("accepted"))
        end
        {
          audit_selects: audit_selects,
          non_locking_auth_selects: non_locking_auth_selects,
          site_settings_selects: site_settings_selects
        }
      end

      single_input = [{
        action_uuid: "batch-q-1", kind: "admit", source: "offline", sequence: 1,
        manifest_version: prepared.version, occurred_at: Time.current.iso8601(6),
        ticket_id: tickets[0].id, credential_hash: Digest::SHA256.hexdigest(tickets[0].scan_credential)
      }]
      ten_inputs = tickets[1..10].each_with_index.map do |t, idx|
        {
          action_uuid: "batch-q-ten-#{idx}", kind: "admit", source: "offline", sequence: idx + 2,
          manifest_version: prepared.version, occurred_at: Time.current.iso8601(6),
          ticket_id: t.id, credential_hash: Digest::SHA256.hexdigest(t.scan_credential)
        }
      end

      one_stats = measure.call(single_input)
      ten_stats = measure.call(ten_inputs)

      expect(one_stats[:audit_selects]).to eq(0)
      expect(ten_stats[:audit_selects]).to eq(0)
      expect(one_stats[:site_settings_selects]).to eq(1)
      expect(ten_stats[:site_settings_selects]).to eq(1)
      expect(one_stats[:non_locking_auth_selects]).to be <= 3
      expect(ten_stats[:non_locking_auth_selects]).to eq(one_stats[:non_locking_auth_selects])
    end
  end

  it "rejects an offline scan from a manager -> finance -> manager role gap while accepting post-restore scans" do
    start_time = Time.current.change(usec: 0) - 2.hours
    travel_to(start_time) do
      local_profile = create(:organizer_profile)
      local_org = local_profile.organization
      local_owner = local_profile.user
      local_event = create(:event, :published, organizer_profile: local_profile, starts_at: start_time, ends_at: start_time + 8.hours)
      local_type = create(:ticket_type, event: local_event)
      local_order = create(:order, event: local_event)
      ticket_gap = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)
      ticket_restored = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)

      manager = create(:user, email: "role-gap-manager@example.com")
      membership = create(:organization_membership, organization: local_org, user: manager, role: :manager)
      local_device = Admissions::DeviceRegistrar.call(event: local_event, user: manager, identifier: "role-gap-phone", name: "Main Gate")
      expect(local_device.authorization_started_at).to eq(start_time)
      prepared = Admissions::ManifestBuilder.call(event: local_event, actor: manager)

      # Demoted manager -> finance at +20m; offline scan occurs in finance gap (+35m); restored finance -> manager at +50m
      travel_to(start_time + 20.minutes)
      OrganizationTeam.change_role!(membership: membership, role: "finance", actor: local_owner)

      travel_to(start_time + 50.minutes)
      OrganizationTeam.change_role!(membership: membership, role: "manager", actor: local_owner)
      expect(membership.reload.scan_access_started_at).to eq(start_time + 50.minutes)

      travel_to(start_time + 60.minutes)
      results = described_class.call(
        device: local_device.reload,
        actor: manager,
        actions: [
          {
            action_uuid: "finance-gap-scan", kind: "admit", source: "offline", sequence: 1,
            manifest_version: prepared.version, occurred_at: (start_time + 35.minutes).iso8601(6),
            ticket_id: ticket_gap.id, credential_hash: Digest::SHA256.hexdigest(ticket_gap.scan_credential)
          },
          {
            action_uuid: "post-restore-scan", kind: "admit", source: "offline", sequence: 2,
            manifest_version: prepared.version, occurred_at: (start_time + 55.minutes).iso8601(6),
            ticket_id: ticket_restored.id, credential_hash: Digest::SHA256.hexdigest(ticket_restored.scan_credential)
          }
        ]
      )
      expect(results[0].action).to have_attributes(result: "rejected", reason_code: "device_authorization_expired")
      expect(ticket_gap.reload).to be_issued
      expect(results[1].action).to be_result_accepted
      expect(ticket_restored.reload).to be_checked_in
    end
  end

  it "rejects an offline scan from a revoked interval after membership revocation cascades to a link redemption and the user is re-invited" do
    start_time = Time.current.change(usec: 0) - 2.hours
    travel_to(start_time) do
      local_profile = create(:organizer_profile, :verified)
      local_org = local_profile.organization
      local_owner = local_profile.user
      local_event = create(:event, :published, organizer_profile: local_profile, starts_at: start_time, ends_at: start_time + 8.hours)
      local_type = create(:ticket_type, event: local_event)
      local_order = create(:order, event: local_event)
      ticket_gap = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)
      ticket_after = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)

      staff = create(:user, email: "revoked-link-staff@example.com")
      membership = create(:organization_membership, organization: local_org, user: staff, role: :marketer, invited_email: staff.email)
      _link, raw_token = ScannerInvites::Manager.create!(event: local_event, actor: local_owner, label: "South Gate")
      redemption = ScannerInvites::Manager.join!(token: raw_token, user: staff).fetch(:redemption)
      local_device = Admissions::DeviceRegistrar.call(event: local_event, user: staff, identifier: "revoked-link-phone", name: "South Gate")
      prepared = Admissions::ManifestBuilder.call(event: local_event, actor: staff)

      # Revoke organization membership at +20m; cascades to volunteer link redemption
      travel_to(start_time + 20.minutes)
      OrganizationTeam.revoke!(membership: membership, actor: local_owner)
      expect(redemption.reload).to be_status_revoked
      expect(redemption.scan_access_started_at).to be_nil

      # Re-invite and accept as manager at +50m; old redemption stays revoked
      travel_to(start_time + 50.minutes)
      allow(ClerkIdentity).to receive(:verified_email_addresses).and_return([])
      allow(ClerkIdentity).to receive(:verified_email_addresses).with(staff.clerk_id).and_return([staff.email])
      _reinvited, invite_token = OrganizationTeam.invite!(
        organization: local_org, email: staff.email, role: "manager", actor: local_owner, deliver: false
      )
      OrganizationInvitation.accept!(token: invite_token, user: staff)
      expect(membership.reload).to be_status_active
      expect(membership.scan_access_started_at).to eq(start_time + 50.minutes)
      expect(redemption.reload).to be_status_revoked

      # Syncing an offline scan from the revoked interval (+35m) fails; post-reinvitation (+55m) succeeds
      travel_to(start_time + 60.minutes)
      results = described_class.call(
        device: local_device.reload,
        actor: staff,
        actions: [
          {
            action_uuid: "revoked-interval-scan", kind: "admit", source: "offline", sequence: 1,
            manifest_version: prepared.version, occurred_at: (start_time + 35.minutes).iso8601(6),
            ticket_id: ticket_gap.id, credential_hash: Digest::SHA256.hexdigest(ticket_gap.scan_credential)
          },
          {
            action_uuid: "reinvited-scan", kind: "admit", source: "offline", sequence: 2,
            manifest_version: prepared.version, occurred_at: (start_time + 55.minutes).iso8601(6),
            ticket_id: ticket_after.id, credential_hash: Digest::SHA256.hexdigest(ticket_after.scan_credential)
          }
        ]
      )
      expect(results[0].action).to have_attributes(result: "rejected", reason_code: "device_authorization_expired")
      expect(ticket_gap.reload).to be_issued
      expect(results[1].action).to be_result_accepted
      expect(ticket_after.reload).to be_checked_in
    end
  end

  it "rejects an offline scan from a reactivated event assignment gap despite old created_at and null device lease start" do
    start_time = Time.current.change(usec: 0) - 2.hours
    travel_to(start_time) do
      local_profile = create(:organizer_profile)
      local_org = local_profile.organization
      local_event = create(:event, :published, organizer_profile: local_profile, starts_at: start_time, ends_at: start_time + 8.hours)
      local_type = create(:ticket_type, event: local_event)
      local_order = create(:order, event: local_event)
      ticket_gap = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)
      ticket_after = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)

      staff = create(:user, email: "reactivated-door@example.com")
      create(:organization_membership, organization: local_org, user: staff, role: :scanner)
      assignment = create(:event_staff_assignment, organization: local_org, event: local_event, user: staff, role: :scanner)
      local_device = Admissions::DeviceRegistrar.call(event: local_event, user: staff, identifier: "reactivated-phone", name: "East Gate")
      expect(local_device.authorization_started_at).to eq(start_time)
      prepared = Admissions::ManifestBuilder.call(event: local_event, actor: staff)

      # Assignment is revoked at +20m and later reactivated on the same row at +50m
      travel_to(start_time + 20.minutes)
      assignment.update!(status: :revoked)
      expect(assignment.reload.scan_access_started_at).to be_nil

      travel_to(start_time + 50.minutes)
      assignment.update!(status: :active)
      expect(assignment.reload.created_at).to eq(start_time)
      expect(assignment.scan_access_started_at).to eq(start_time + 50.minutes)

      travel_to(start_time + 60.minutes)
      results = described_class.call(
        device: local_device.reload,
        actor: staff,
        actions: [
          {
            action_uuid: "reactivated-gap-scan", kind: "admit", source: "offline", sequence: 1,
            manifest_version: prepared.version, occurred_at: (start_time + 35.minutes).iso8601(6),
            ticket_id: ticket_gap.id, credential_hash: Digest::SHA256.hexdigest(ticket_gap.scan_credential)
          },
          {
            action_uuid: "post-reactivation-scan", kind: "admit", source: "offline", sequence: 2,
            manifest_version: prepared.version, occurred_at: (start_time + 55.minutes).iso8601(6),
            ticket_id: ticket_after.id, credential_hash: Digest::SHA256.hexdigest(ticket_after.scan_credential)
          }
        ]
      )
      expect(results[0].action).to have_attributes(result: "rejected", reason_code: "device_authorization_expired")
      expect(ticket_gap.reload).to be_issued
      expect(results[1].action).to be_result_accepted
      expect(ticket_after.reload).to be_checked_in
    end
  end

  it "accepts pre-promotion queued scans for a finance member with a continuous event assignment promoted to manager" do
    start_time = Time.current.change(usec: 0) - 2.hours
    travel_to(start_time) do
      local_profile = create(:organizer_profile)
      local_org = local_profile.organization
      local_owner = local_profile.user
      local_event = create(:event, :published, organizer_profile: local_profile, starts_at: start_time, ends_at: start_time + 8.hours)
      local_type = create(:ticket_type, event: local_event)
      local_order = create(:order, event: local_event)
      ticket_before_promo = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)
      ticket_after_promo = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)

      staff = create(:user, email: "finance-to-manager-assigned@example.com")
      membership = create(:organization_membership, organization: local_org, user: staff, role: :finance, status: :active, accepted_at: start_time)
      create(:event_staff_assignment, organization: local_org, event: local_event, user: staff, role: :scanner)
      local_device = Admissions::DeviceRegistrar.call(event: local_event, user: staff, identifier: "promo-phone", name: "West Gate")
      prepared = Admissions::ManifestBuilder.call(event: local_event, actor: staff)

      # Offline scan occurs at +20m while finance + scanner assignment; promoted to manager at +40m
      travel_to(start_time + 40.minutes)
      OrganizationTeam.change_role!(membership: membership, role: "manager", actor: local_owner)
      expect(membership.reload.active_since).to eq(start_time)
      expect(membership.scan_access_started_at).to eq(start_time + 40.minutes)

      travel_to(start_time + 50.minutes)
      results = described_class.call(
        device: local_device.reload,
        actor: staff,
        actions: [
          {
            action_uuid: "pre-promotion-assigned-scan", kind: "admit", source: "offline", sequence: 1,
            manifest_version: prepared.version, occurred_at: (start_time + 20.minutes).iso8601(6),
            ticket_id: ticket_before_promo.id, credential_hash: Digest::SHA256.hexdigest(ticket_before_promo.scan_credential)
          },
          {
            action_uuid: "post-promotion-assigned-scan", kind: "admit", source: "offline", sequence: 2,
            manifest_version: prepared.version, occurred_at: (start_time + 45.minutes).iso8601(6),
            ticket_id: ticket_after_promo.id, credential_hash: Digest::SHA256.hexdigest(ticket_after_promo.scan_credential)
          }
        ]
      )
      expect(results.map { |r| r.action.result }).to eq(%w[accepted accepted])
      expect(ticket_before_promo.reload).to be_checked_in
      expect(ticket_after_promo.reload).to be_checked_in
    end
  end

  it "rejects offline scans from a platform admin demotion gap while accepting scans after re-promotion" do
    start_time = Time.current.change(usec: 0) - 2.hours
    travel_to(start_time) do
      local_profile = create(:organizer_profile)
      local_event = create(:event, :published, organizer_profile: local_profile, starts_at: start_time, ends_at: start_time + 8.hours)
      local_type = create(:ticket_type, event: local_event)
      local_order = create(:order, event: local_event)
      ticket_gap = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)
      ticket_after = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)

      admin = create(:user, :admin, email: "demoted-repromoted-admin@example.com")
      local_device = Admissions::DeviceRegistrar.call(event: local_event, user: admin, identifier: "admin-gap-phone", name: "Admin Gate")
      prepared = Admissions::ManifestBuilder.call(event: local_event, actor: admin)

      travel_to(start_time + 20.minutes)
      admin.update!(role: :attendee)
      expect(admin.reload.admin_since).to be_nil

      travel_to(start_time + 50.minutes)
      admin.update!(role: :admin)
      expect(admin.reload.admin_since).to eq(start_time + 50.minutes)

      travel_to(start_time + 60.minutes)
      results = described_class.call(
        device: local_device.reload,
        actor: admin,
        actions: [
          {
            action_uuid: "admin-gap-scan", kind: "admit", source: "offline", sequence: 1,
            manifest_version: prepared.version, occurred_at: (start_time + 35.minutes).iso8601(6),
            ticket_id: ticket_gap.id, credential_hash: Digest::SHA256.hexdigest(ticket_gap.scan_credential)
          },
          {
            action_uuid: "admin-restored-scan", kind: "admit", source: "offline", sequence: 2,
            manifest_version: prepared.version, occurred_at: (start_time + 55.minutes).iso8601(6),
            ticket_id: ticket_after.id, credential_hash: Digest::SHA256.hexdigest(ticket_after.scan_credential)
          }
        ]
      )
      expect(results[0].action).to have_attributes(result: "rejected", reason_code: "device_authorization_expired")
      expect(ticket_gap.reload).to be_issued
      expect(results[1].action).to be_result_accepted
      expect(ticket_after.reload).to be_checked_in
    end
  end

  it "initializes the cutoff on Sidekiq sync, accepts offline scans after grace, and preserves journal recovery",
    post_rollout_scan_access: false do
    stub_const("ENV", ENV.to_h.merge("HAFAPASS_RUNTIME" => "sidekiq", "HAFAPASS_SCAN_ACCESS_ROLLOUT_GRACE_SECONDS" => "900"))
    expect(RuntimeConfiguration.profile).to eq("sidekiq")
    start_time = Time.current.change(usec: 0) - 2.hours
    boot_time = start_time + 20.minutes
    grace_cutoff = boot_time + Admissions::ScanAccessBackfill::DEFAULT_ROLLOUT_GRACE_SECONDS.seconds
    travel_to(start_time) do
      local_profile = create(:organizer_profile)
      local_org = local_profile.organization
      local_owner = local_profile.user
      local_event = create(:event, :published, organizer_profile: local_profile, starts_at: start_time, ends_at: start_time + 8.hours)
      local_type = create(:ticket_type, event: local_event)
      local_order = create(:order, event: local_event)
      ticket_nil_cutoff = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)
      ticket_before_null = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)
      ticket_after_null = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)
      ticket_overlap_before = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)
      ticket_overlap_after = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)
      ticket_new_code = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)

      # Pre-rollout row with NULL continuity columns
      null_staff = create(:user, email: "rolling-null-scanner@example.com")
      null_membership = create(:organization_membership, organization: local_org, user: null_staff, role: :scanner, status: :active, accepted_at: start_time)
      null_assignment = create(:event_staff_assignment, organization: local_org, event: local_event, user: null_staff, role: :scanner)
      null_device = Admissions::DeviceRegistrar.call(event: local_event, user: null_staff, identifier: "rolling-null-phone", name: "South Gate")
      prepared = Admissions::ManifestBuilder.call(event: local_event, actor: null_staff)
      null_device.with_manifest_lock do
        null_device.update!(last_manifest_version: prepared.version, last_manifest_digest: prepared.digest, manifest_downloaded_at: Time.current)
      end

      OrganizationMembership.where(id: null_membership.id).update_all(active_since: nil, scan_access_started_at: nil)
      EventStaffAssignment.where(id: null_assignment.id).update_all(scan_access_started_at: nil)
      ScannerDevice.where(id: null_device.id).update_all(authorization_started_at: nil)

      # The first valid sync initializes tracking even without a scheduler.
      expect(SiteSetting.pick(:scan_access_tracking_started_at)).to be_nil
      travel_to(boot_time)
      nil_cutoff_results = described_class.call(
        device: null_device.reload,
        actor: null_staff,
        actions: [{
          action_uuid: "nil-cutoff-offline-scan", kind: "admit", source: "offline", sequence: 1,
          manifest_version: prepared.version, occurred_at: (start_time + 15.minutes).iso8601(6),
          ticket_id: ticket_nil_cutoff.id, credential_hash: Digest::SHA256.hexdigest(ticket_nil_cutoff.scan_credential)
        }]
      )
      expect(nil_cutoff_results.sole.action).to have_attributes(result: "rejected", reason_code: "device_authorization_expired")
      expect(ticket_nil_cutoff.reload).to be_issued
      expect(SiteSetting.pick(:scan_access_tracking_started_at)).to eq(grace_cutoff)

      # Old-code-style write during the grace period (stale and NULL timestamps)
      travel_to(boot_time + 5.minutes)
      overlap_staff = create(:user, email: "rolling-overlap-manager@example.com")
      overlap_membership = create(:organization_membership, organization: local_org, user: overlap_staff, role: :manager, status: :active, accepted_at: boot_time + 5.minutes)
      overlap_device = Admissions::DeviceRegistrar.call(event: local_event, user: overlap_staff, identifier: "rolling-overlap-phone", name: "North Gate")
      OrganizationMembership.where(id: overlap_membership.id).update_all(active_since: nil, scan_access_started_at: nil)

      # Sync after grace_cutoff: scan at T0 + 10m (inside grace window) is refused; scan after grace_cutoff is accepted
      travel_to(grace_cutoff + 10.minutes)
      overlap_results = described_class.call(
        device: overlap_device.reload,
        actor: overlap_staff,
        actions: [
          {
            action_uuid: "rolling-overlap-before-grace", kind: "admit", source: "offline", sequence: 1,
            manifest_version: prepared.version, occurred_at: (boot_time + 10.minutes).iso8601(6),
            ticket_id: ticket_overlap_before.id, credential_hash: Digest::SHA256.hexdigest(ticket_overlap_before.scan_credential)
          },
          {
            action_uuid: "rolling-overlap-after-grace", kind: "admit", source: "offline", sequence: 2,
            manifest_version: prepared.version, occurred_at: (grace_cutoff + 5.minutes).iso8601(6),
            ticket_id: ticket_overlap_after.id, credential_hash: Digest::SHA256.hexdigest(ticket_overlap_after.scan_credential)
          }
        ]
      )
      expect(overlap_results[0].action).to have_attributes(result: "rejected", reason_code: "device_authorization_expired")
      expect(overlap_results[0].action.attendee_snapshot).to eq("code" => "HP-T#{ticket_overlap_before.id}")
      expect(overlap_results[0].action.ticket_id).to be_nil
      expect(ticket_overlap_before.reload).to be_issued
      expect(overlap_results[1].action).to be_result_accepted
      expect(ticket_overlap_after.reload).to be_checked_in

      # Pre-cutoff scan on NULL row is refused by live sync; post-cutoff scan is accepted
      null_results = described_class.call(
        device: null_device.reload,
        actor: null_staff,
        actions: [
          {
            action_uuid: "rolling-null-before-cutoff", kind: "admit", source: "offline", sequence: 2,
            manifest_version: prepared.version, occurred_at: (start_time + 15.minutes).iso8601(6),
            ticket_id: ticket_before_null.id, credential_hash: Digest::SHA256.hexdigest(ticket_before_null.scan_credential)
          },
          {
            action_uuid: "rolling-null-after-cutoff", kind: "admit", source: "offline", sequence: 3,
            manifest_version: prepared.version, occurred_at: (grace_cutoff + 5.minutes).iso8601(6),
            ticket_id: ticket_after_null.id, credential_hash: Digest::SHA256.hexdigest(ticket_after_null.scan_credential)
          }
        ]
      )
      expect(null_results[0].action).to have_attributes(result: "rejected", reason_code: "device_authorization_expired")
      expect(ticket_before_null.reload).to be_issued
      expect(null_results[1].action).to be_result_accepted
      expect(ticket_after_null.reload).to be_checked_in
      expect(SiteSetting.pick(:scan_access_tracking_started_at)).to eq(grace_cutoff)

      # Legitimate pre-cutoff scan remains recoverable via manager journal recovery (audit replay)
      recovered = Admissions::JournalRecovery.call(
        device: null_device.reload,
        actor: local_owner,
        reason: "Manager reviewed door log for pre-cutoff offline scan",
        window_start: start_time.iso8601(6),
        window_end: (Time.current - 1.second).iso8601(6),
        actions: [{
          action_uuid: "rolling-null-recovered", kind: "admit", source: "offline", sequence: 4,
          manifest_version: prepared.version, occurred_at: (start_time + 15.minutes).iso8601(6),
          ticket_id: ticket_before_null.id, credential_hash: Digest::SHA256.hexdigest(ticket_before_null.scan_credential)
        }]
      )
      expect(recovered.sole.action).to be_result_accepted
      expect(ticket_before_null.reload).to be_checked_in

      # Backfill records the original timestamps without moving the independent rollout cutoff.
      Admissions::ScanAccessBackfill.call
      expect(null_membership.reload.active_since).to eq(start_time)
      expect(null_assignment.reload.scan_access_started_at).to eq(start_time)
      expect(null_device.reload.authorization_started_at).to eq(start_time)
      expect(overlap_membership.reload.active_since).to eq(boot_time + 5.minutes)
      expect(overlap_membership.scan_access_started_at).to eq(boot_time + 5.minutes)
      expect(SiteSetting.pick(:scan_access_tracking_started_at)).to eq(grace_cutoff)

      # Normal post-cutoff new-code staff scan is accepted
      new_staff = create(:user, email: "post-cutoff-new-code@example.com")
      create(:organization_membership, organization: local_org, user: new_staff, role: :manager, status: :active, accepted_at: Time.current)
      new_device = Admissions::DeviceRegistrar.call(event: local_event, user: new_staff, identifier: "post-cutoff-new-phone", name: "VIP Gate")
      travel_to(grace_cutoff + 15.minutes)
      new_results = described_class.call(
        device: new_device.reload,
        actor: new_staff,
        actions: [{
          action_uuid: "post-cutoff-new-scan", kind: "admit", source: "offline", sequence: 1,
          manifest_version: prepared.version, occurred_at: (grace_cutoff + 12.minutes).iso8601(6),
          ticket_id: ticket_new_code.id, credential_hash: Digest::SHA256.hexdigest(ticket_new_code.scan_credential)
        }]
      )
      expect(new_results.sole.action).to be_result_accepted
      expect(ticket_new_code.reload).to be_checked_in
    end
  end

  it "stamps suspension_lifted_at without locking redemptions on organizer, organization, or event reinstatement so scans during suspension are refused and post-reinstatement scans are accepted" do
    start_time = Time.current.change(usec: 0) - 3.hours
    travel_to(start_time) do
      local_profile = create(:organizer_profile, :verified)
      local_org = local_profile.organization
      local_owner = local_profile.user
      local_event = create(:event, :published, organizer_profile: local_profile, starts_at: start_time, ends_at: start_time + 8.hours)
      local_type = create(:ticket_type, event: local_event)
      local_order = create(:order, event: local_event)
      ticket_during_profile_suspension = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)
      ticket_after_profile_reinstatement = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)
      ticket_during_org_suspension = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)
      ticket_after_org_reinstatement = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)
      ticket_before_sales_resume = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)
      ticket_after_sales_resume = create(:ticket, event: local_event, order: local_order, ticket_type: local_type)

      volunteer = create(:user, email: "suspension-bridge-volunteer@example.com")
      _link, raw_token = ScannerInvites::Manager.create!(event: local_event, actor: local_owner, label: "Main Gate")
      redemption = ScannerInvites::Manager.join!(token: raw_token, user: volunteer).fetch(:redemption)
      local_device = Admissions::DeviceRegistrar.call(event: local_event, user: volunteer, identifier: "suspension-vol-phone", name: "Main Gate")
      prepared = Admissions::ManifestBuilder.call(event: local_event, actor: volunteer)
      original_started_at = redemption.scan_access_started_at
      original_updated_at = redemption.updated_at

      capture_redemption_sql = lambda do |&block|
        queries = []
        callback = lambda do |*args|
          sql = args.last[:sql]
          queries << sql if sql.include?('"event_scanner_invite_redemptions"')
        end
        ActiveSupport::Notifications.subscribed(callback, "sql.active_record", &block)
        queries
      end

      # 1) Organizer profile suspension -> reinstatement stamps profile.suspension_lifted_at with ZERO redemption locks/writes
      travel_to(start_time + 20.minutes)
      local_profile.update!(verification_status: :suspended)

      travel_to(start_time + 50.minutes)
      profile_queries = capture_redemption_sql.call { local_profile.update!(verification_status: :verified) }
      expect(profile_queries).to be_empty
      expect(local_profile.reload.suspension_lifted_at).to eq(start_time + 50.minutes)
      expect(redemption.reload.scan_access_started_at).to eq(original_started_at)
      expect(redemption.updated_at).to eq(original_updated_at)

      travel_to(start_time + 60.minutes)
      results = described_class.call(
        device: local_device.reload,
        actor: volunteer,
        actions: [
          {
            action_uuid: "during-suspension-scan", kind: "admit", source: "offline", sequence: 1,
            manifest_version: prepared.version, occurred_at: (start_time + 35.minutes).iso8601(6),
            ticket_id: ticket_during_profile_suspension.id, credential_hash: Digest::SHA256.hexdigest(ticket_during_profile_suspension.scan_credential)
          },
          {
            action_uuid: "post-reinstatement-scan", kind: "admit", source: "offline", sequence: 2,
            manifest_version: prepared.version, occurred_at: (start_time + 55.minutes).iso8601(6),
            ticket_id: ticket_after_profile_reinstatement.id, credential_hash: Digest::SHA256.hexdigest(ticket_after_profile_reinstatement.scan_credential)
          }
        ]
      )
      expect(results[0].action).to have_attributes(result: "rejected", reason_code: "device_authorization_expired")
      expect(ticket_during_profile_suspension.reload).to be_issued
      expect(results[1].action).to be_result_accepted
      expect(ticket_after_profile_reinstatement.reload).to be_checked_in

      # 2) Organization suspension -> reinstatement stamps organization.suspension_lifted_at with ZERO redemption locks/writes
      travel_to(start_time + 70.minutes)
      local_org.update!(status: :suspended)
      travel_to(start_time + 90.minutes)
      org_queries = capture_redemption_sql.call { local_org.update!(status: :active) }
      expect(org_queries).to be_empty
      expect(local_org.reload.suspension_lifted_at).to eq(start_time + 90.minutes)

      travel_to(start_time + 100.minutes)
      org_results = described_class.call(
        device: local_device.reload,
        actor: volunteer,
        actions: [
          {
            action_uuid: "during-org-suspension-scan", kind: "admit", source: "offline", sequence: 3,
            manifest_version: prepared.version, occurred_at: (start_time + 80.minutes).iso8601(6),
            ticket_id: ticket_during_org_suspension.id, credential_hash: Digest::SHA256.hexdigest(ticket_during_org_suspension.scan_credential)
          },
          {
            action_uuid: "after-org-reinstatement-scan", kind: "admit", source: "offline", sequence: 4,
            manifest_version: prepared.version, occurred_at: (start_time + 95.minutes).iso8601(6),
            ticket_id: ticket_after_org_reinstatement.id, credential_hash: Digest::SHA256.hexdigest(ticket_after_org_reinstatement.scan_credential)
          }
        ]
      )
      expect(org_results[0].action).to have_attributes(result: "rejected", reason_code: "device_authorization_expired")
      expect(ticket_during_org_suspension.reload).to be_issued
      expect(org_results[1].action).to be_result_accepted
      expect(ticket_after_org_reinstatement.reload).to be_checked_in

      # 3) Event sales suspension preserves volunteer admission.
      admin = create(:user, :admin)
      travel_to(start_time + 110.minutes)
      local_event.update!(sales_suspended_at: Time.current, sales_suspension_reason: "Safety review")
      travel_to(start_time + 125.minutes)
      sales_lift_queries = capture_redemption_sql.call do
        EventSalesSuspension.lift!(event: local_event, actor: admin, note: "Cleared")
      end
      expect(sales_lift_queries).to be_empty
      expect(local_event.reload.suspension_lifted_at).to be_nil
      expect(AuditLog.where(action: "event.sales_resumed", auditable: local_event)).to exist

      travel_to(start_time + 135.minutes)
      sales_results = described_class.call(
        device: local_device.reload,
        actor: volunteer,
        actions: [
          {
            action_uuid: "before-sales-resume-scan", kind: "admit", source: "offline", sequence: 5,
            manifest_version: prepared.version, occurred_at: (start_time + 120.minutes).iso8601(6),
            ticket_id: ticket_before_sales_resume.id, credential_hash: Digest::SHA256.hexdigest(ticket_before_sales_resume.scan_credential)
          },
          {
            action_uuid: "after-sales-resume-scan", kind: "admit", source: "offline", sequence: 6,
            manifest_version: prepared.version, occurred_at: (start_time + 130.minutes).iso8601(6),
            ticket_id: ticket_after_sales_resume.id, credential_hash: Digest::SHA256.hexdigest(ticket_after_sales_resume.scan_credential)
          }
        ]
      )
      expect(sales_results[0].action).to be_result_accepted
      expect(ticket_before_sales_resume.reload).to be_checked_in
      expect(sales_results[1].action).to be_result_accepted
      expect(ticket_after_sales_resume.reload).to be_checked_in

      # 4) Event archival -> unarchive reinstatement stamps event.suspension_lifted_at with ZERO redemption locks/writes
      travel_to(start_time + 140.minutes)
      draft_event = create(:event, status: :draft, organizer_profile: local_profile, starts_at: start_time, ends_at: start_time + 8.hours)
      _draft_link, draft_token = ScannerInvites::Manager.create!(event: draft_event, actor: local_owner, label: "Draft Gate")
      draft_redemption = ScannerInvites::Manager.join!(token: draft_token, user: volunteer).fetch(:redemption)
      draft_original_started_at = draft_redemption.scan_access_started_at
      EventLifecycle.call(event: draft_event, action: :archive, actor: local_owner)

      travel_to(start_time + 155.minutes)
      unarchive_queries = capture_redemption_sql.call do
        EventLifecycle.call(event: draft_event.reload, action: :unarchive, actor: admin, reason: "Reopening event review")
      end
      expect(unarchive_queries).to be_empty
      expect(draft_event.reload.suspension_lifted_at).to eq(start_time + 155.minutes)
      expect(draft_redemption.reload.scan_access_started_at).to eq(draft_original_started_at)
      expect(AuditLog.where(action: "event.unarchived", auditable: draft_event)).to exist
    end
  end

  %w[sales hidden].each do |scope|
    it "syncs a volunteer scan recorded during a #{scope} policy hold after it is lifted" do
      profile.update!(verification_status: :verified)
      volunteer = create(:user)
      admin = create(:user, :admin)
      _link, token = ScannerInvites::Manager.create!(event: event, actor: actor)
      ScannerInvites::Manager.join!(token: token, user: volunteer)
      volunteer_device = Admissions::DeviceRegistrar.call(event: event, user: volunteer, identifier: "policy-hold", name: "Gate")
      prepared = Admissions::ManifestBuilder.call(event: event, actor: volunteer)

      EventPolicyHold.place!(event: event, actor: admin, scope: scope, reason: "Safety review")
      expect(ScannerInvites::Manager.event_eligible_for_link?(event)).to be(true)
      recorded_at = 1.minute.from_now
      travel_to(recorded_at + 2.minutes) do
        EventPolicyHold.lift!(event: event, actor: admin, reason: "Review complete")
        expect(event.reload.suspension_lifted_at).to be_nil

        input = scan_input(sequence: 1, uuid: "queued-during-policy-hold", scanner_manifest: prepared,
          occurred_at: recorded_at.iso8601(6))
        results = described_class.call(device: volunteer_device, actor: volunteer, actions: [input])
        expect(results.sole.action).to be_result_accepted
        expect(ticket.reload).to be_checked_in
      end
    end
  end
end
