# frozen_string_literal: true

require "rails_helper"
require "tempfile"

RSpec.describe "RosterImports retention purge, organizer discard, and verified individual staged erasure" do
  let(:organization) { create(:organization) }
  let(:other_org) { create(:organization) }
  let(:owner) { create(:user) }
  let(:manager) { create(:user) }
  let(:admin) { create(:user, role: :admin) }
  let!(:membership) { create(:organization_membership, organization: organization, user: owner, role: :owner, status: :active) }
  let!(:manager_membership) { create(:organization_membership, organization: organization, user: manager, role: :manager, status: :active) }
  let!(:other_membership) { create(:organization_membership, organization: other_org, user: owner, role: :owner, status: :active) }

  let(:base_time) { Time.zone.parse("2027-01-20 10:00:00 UTC") }
  let(:event) { create(:event, organization: organization, starts_at: base_time + 10.days, ends_at: base_time + 10.days + 8.hours) }
  let(:soon_event) { create(:event, organization: organization, starts_at: base_time + 1.day, ends_at: base_time + 1.day + 4.hours) }
  let(:other_event) { create(:event, organization: other_org, starts_at: base_time + 20.days, ends_at: base_time + 20.days + 8.hours) }

  def build_preview(target_event:, csv:, source_scope: "gi", at: base_time, mapping: nil)
    tf = Tempfile.new(["roster-ret", ".csv"])
    tf.write(csv)
    tf.rewind
    upload = ActionDispatch::Http::UploadedFile.new(tempfile: tf, filename: "roster.csv", type: "text/csv")

    RosterImports::PreviewBuilder.call(
      organization: target_event.organization,
      event: target_event,
      actor: owner,
      uploaded_file: upload,
      source_scope: source_scope,
      mapping: mapping || { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2" },
      eligible_only_confirmed: true,
      at: at
    )
  end

  before do
    # Prove roster purge is completely independent of global DataRetention.destructive_enabled?
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return(nil)
    SiteSetting.instance.update_columns(retention_purge_enabled: false)
    expect(DataRetention.destructive_enabled?).to be(false)
  end

  describe "PurgeRosterImportsJob and RosterImports::Purger" do
    it "defaults to dry-run and can be activated independently while global destructive retention stays off" do
      preview = build_preview(target_event: event, csv: "Name,Email,ID\nAlex Cruz,alex@example.test,001\n")
      expect(preview.expires_at).to be_within(1.second).of(base_time + 72.hours)

      # Default OFF -> dry-run reports eligible rows but deletes nothing
      allow(ENV).to receive(:[]).with("ROSTER_IMPORT_PURGE_ENABLED").and_return(nil)
      dry_result = PurgeRosterImportsJob.perform_now(at: base_time + 73.hours)
      expect(dry_result.dry_run).to be(true)
      expect(dry_result.eligible_expired_previews).to eq(1)
      expect(dry_result.eligible_rows).to eq(1)
      expect(dry_result.purged_rows).to eq(0)
      expect(preview.rows.count).to eq(1)

      # Activate roster purge independently -> clears expired staging while global retention stays OFF
      allow(ENV).to receive(:[]).with("ROSTER_IMPORT_PURGE_ENABLED").and_return("true")
      expect(PrivacyRequestProcessor).not_to receive(:new)
      live_result = PurgeRosterImportsJob.perform_now(at: base_time + 73.hours)
      expect(live_result.dry_run).to be(false)
      expect(live_result.purged_expired_previews).to eq(1)
      expect(live_result.purged_rows).to eq(1)
      expect(preview.reload.status).to eq("expired")
      expect(preview.staging_purged_at).to be_present
      expect(preview.rows.count).to eq(0)
    end

    it "caps draft expiry at event end when sooner, purges at deadline, respects event and buyer_email legal holds, and isolates other events" do
      soon_preview = build_preview(target_event: soon_event, csv: "Name,Email,ID\nSoon Athlete,soon@example.test,101\n")
      other_preview = build_preview(target_event: other_event, csv: "Name,Email,ID\nOther Athlete,other@example.test,202\n")

      expect(soon_preview.expires_at).to be_within(1.second).of(soon_event.ends_at)
      expect(soon_preview.roster_deadline_at).to be_within(1.second).of(soon_event.ends_at + 14.days)

      hold = LegalHold.place!(scope_type: "event", scope_value: soon_event.id.to_s, reason: "Synthetic legal hold for roster retention test", actor: admin)

      allow(ENV).to receive(:[]).with("ROSTER_IMPORT_PURGE_ENABLED").and_return("true")
      held_result = RosterImports::Purger.call(at: soon_event.ends_at + 15.days, dry_run: false)
      expect(held_result.deferred_scopes).to include(hash_including(
        organization_id: organization.id,
        event_id: soon_event.id,
        reason_code: "legal_hold"
      ))
      expect(RosterImportPreview.exists?(soon_preview.id)).to be(true)
      expect(soon_preview.rows.count).to eq(1)

      hold.release!(actor: admin)
      other_fresh = build_preview(target_event: other_event, csv: "Name,Email,ID\nFresh Other,fresh@example.test,203\n", at: soon_event.ends_at + 14.days)

      final_result = RosterImports::Purger.call(at: soon_event.ends_at + 15.days, dry_run: false)
      expect(final_result.purged_deadline_previews).to eq(1)
      expect(RosterImportPreview.exists?(soon_preview.id)).to be(false)
      expect(RosterImportRow.where(event_id: soon_event.id).count).to eq(0)

      expect(RosterImportPreview.exists?(other_fresh.id)).to be(true)
      expect(other_fresh.rows.count).to eq(1)
      expect(other_preview.reload.status).to eq("expired")
    end
  end

  describe "RosterImports::PreviewDiscarder" do
    it "rechecks manage_attendees under lock, honors LegalHold prefix, rejects expired previews, and preserves sibling previews" do
      gi_preview = build_preview(target_event: event, source_scope: "gi", csv: "Name,Email,ID\nGi Athlete,gi@example.test,001\n")
      no_gi_preview = build_preview(target_event: event, source_scope: "no_gi", csv: "Name,Email,ID\nNoGi Athlete,nogi@example.test,002\n")

      # Revoked manager membership is refused after lock
      manager_membership.update!(status: :revoked)
      expect {
        RosterImports::PreviewDiscarder.call(organization: organization, event: event, preview: gi_preview, actor: manager, at: base_time + 1.hour)
      }.to raise_error(RosterImports::PreviewDiscarder::Error) { |e|
        expect(e.code).to eq("forbidden")
        expect(e.status).to eq(:forbidden)
      }
      expect(gi_preview.rows.count).to eq(1)

      # LegalHold blocks discard under LegalHold.with_retention_lock
      hold = LegalHold.place!(scope_type: "buyer_email", scope_value: "gi@example.test", reason: "Synthetic legal hold on preview row email", actor: admin)
      expect {
        RosterImports::PreviewDiscarder.call(organization: organization, event: event, preview: gi_preview, actor: owner, at: base_time + 1.hour)
      }.to raise_error(RosterImports::PreviewDiscarder::Error) { |e|
        expect(e.code).to eq("legal_hold")
        expect(e.status).to eq(:conflict)
      }
      expect(gi_preview.rows.count).to eq(1)

      # Sibling preview (no_gi_preview) is NOT blocked by gi@example.test hold and can be discarded cleanly without touching gi_preview
      discarded = RosterImports::PreviewDiscarder.call(organization: organization, event: event, preview: no_gi_preview, actor: owner, at: base_time + 1.hour)
      expect(discarded.status).to eq("invalidated")
      expect(discarded.invalidation_reason).to eq("organizer_discarded")
      expect(no_gi_preview.rows.count).to eq(0)
      expect(gi_preview.reload.status).to eq("previewed")
      expect(gi_preview.rows.count).to eq(1)

      # Release hold, then verify already-expired preview is refused consistently
      hold.release!(actor: admin)
      expect {
        RosterImports::PreviewDiscarder.call(organization: organization, event: event, preview: gi_preview, actor: owner, at: base_time + 73.hours)
      }.to raise_error(RosterImports::PreviewDiscarder::Error) { |e|
        expect(e.code).to eq("preview_not_active")
        expect(e.status).to eq(:conflict)
      }
      expect(gi_preview.reload.rows.count).to eq(1)
    end
  end

  describe "RosterImports::IndividualEraser" do
    let(:guardian) { create(:user, email: "guardian@example.test") }
    let(:verified_account_case) do
      PrivacyRequest.create!(
        kind: "deletion",
        status: "verified",
        user: guardian,
        requester_email: guardian.email,
        verified_emails: [guardian.email],
        verified_at: base_time,
        verified_by: admin
      )
    end

    it "erases exact verified rows across Gi and No-Gi previews for a child at a shared guardian email and for a no-email subject without touching siblings or commerce" do
      gi_csv = <<~CSV
        Name,Email,MemberID,RegNo
        Child A,guardian@example.test,0001,G101
        Child B,guardian@example.test,0002,G102
        NoEmail Subject,,0003,G103
        Other NoEmail,,0004,G104
      CSV
      no_gi_csv = <<~CSV
        Name,Email,MemberID,RegNo
        Child A,guardian@example.test,0001,N201
        Child B,guardian@example.test,0002,N202
      CSV
      full_mapping = { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2", registration_number_column: "3" }

      gi_preview = build_preview(target_event: event, source_scope: "gi", csv: gi_csv, mapping: full_mapping)
      no_gi_preview = build_preview(target_event: event, source_scope: "no_gi", csv: no_gi_csv, mapping: full_mapping)

      child_a_gi = gi_preview.rows.find_by!(row_number: 1)
      child_b_gi = gi_preview.rows.find_by!(row_number: 2)
      no_email_row = gi_preview.rows.find_by!(row_number: 3)
      other_no_email_row = gi_preview.rows.find_by!(row_number: 4)
      child_a_nogi = no_gi_preview.rows.find_by!(row_number: 1)
      child_b_nogi = no_gi_preview.rows.find_by!(row_number: 2)

      # 1. Erase ONLY Child A across BOTH Gi and No-Gi previews via verified deletion PrivacyRequest + exact Member ID
      expect {
        result = RosterImports::IndividualEraser.call(
          event: event,
          privacy_request_id: verified_account_case.id,
          reference_type: "member_id",
          reference_value: "0001",
          actor: admin,
          at: base_time + 1.hour
        )
        expect(result.erased_row_count).to eq(2)
        expect(result.invalidated_preview_ids).to eq([gi_preview.id, no_gi_preview.id].sort)
        expect(result.verification_basis).to eq("verified_case_email")
      }.to change(Order, :count).by(0)
        .and change(Ticket, :count).by(0)
        .and change(MessageDelivery, :count).by(0)
        .and change(PrivacyEmailSuppression, :count).by(0)

      expect(RosterImportRow.exists?(child_a_gi.id)).to be(false)
      expect(RosterImportRow.exists?(child_a_nogi.id)).to be(false)
      # Sibling Child B sharing guardian@example.test is untouched in both previews
      expect(RosterImportRow.exists?(child_b_gi.id)).to be(true)
      expect(RosterImportRow.exists?(child_b_nogi.id)).to be(true)
      expect(gi_preview.reload.status).to eq("invalidated")
      expect(no_gi_preview.reload.status).to eq("invalidated")

      # Audit metadata stores only opaque internal IDs/counts/codes (no raw external ID, no email, no name)
      audit = AuditLog.where(action: "roster_import.staged_rows_erased").last
      expect(audit.metadata["privacy_request_id"]).to eq(verified_account_case.id)
      expect(audit.metadata["reference_type"]).to eq("member_id")
      expect(audit.metadata["erased_row_count"]).to eq(2)
      expect(audit.metadata["invalidated_preview_ids"]).to eq([gi_preview.id, no_gi_preview.id].sort)
      expect(audit.metadata["erased_row_ids"]).to eq([child_a_gi.id, child_a_nogi.id].sort)
      expect(audit.metadata.to_s).not_to include("0001", "guardian@example.test", "Child A")

      # 2. No-email subject requires documented manual verification
      expect {
        RosterImports::IndividualEraser.call(
          event: event,
          privacy_request_id: verified_account_case.id,
          reference_type: "member_id",
          reference_value: "0003",
          actor: admin
        )
      }.to raise_error(RosterImports::IndividualEraser::Error) { |e| expect(e.code).to eq("manual_verification_required") }

      result2 = RosterImports::IndividualEraser.call(
        event: event,
        privacy_request_id: verified_account_case.id,
        reference_type: "member_id",
        reference_value: "0003",
        manual_verification: true,
        verification_basis: "guardian_authority_verified",
        actor: admin
      )
      expect(result2.erased_row_count).to eq(1)
      expect(result2.verification_basis).to eq("guardian_authority_verified")
      expect(RosterImportRow.exists?(no_email_row.id)).to be(false)
      expect(RosterImportRow.exists?(other_no_email_row.id)).to be(true)

      # 3. Guest-verified deletion PrivacyRequest on an event order erases a guest sibling by source-scoped registration_number
      guest_order = create(:order, event: event, buyer_email: "guardian@example.test")
      guest_case = PrivacyRequest.create!(
        kind: "deletion",
        status: "verified",
        order: guest_order,
        requester_email: "guardian@example.test",
        verified_emails: ["guardian@example.test"],
        guest_challenge_passed_at: base_time,
        verified_at: base_time
      )

      guest_result = RosterImports::IndividualEraser.call(
        event: event,
        privacy_request_id: guest_case.id,
        reference_type: "registration_number",
        reference_value: "G102",
        source_scope: "gi",
        manual_verification: true,
        verification_basis: "guardian_authority_verified",
        actor: admin
      )
      expect(guest_result.erased_row_count).to eq(1)
      expect(RosterImportRow.exists?(child_b_gi.id)).to be(false)
      expect(RosterImportRow.exists?(child_b_nogi.id)).to be(true) # No-Gi sibling row had reg N202
    end

    it "blocks unverified privacy requests, wrong case kinds, cross-event guest cases, and email mismatches" do
      preview = build_preview(target_event: event, csv: "Name,Email,ID\nOther Person,other@example.test,0099\n")

      unverified_case = PrivacyRequest.create!(
        kind: "deletion",
        status: "submitted",
        user: guardian,
        requester_email: guardian.email,
        verified_emails: [guardian.email]
      )
      expect {
        RosterImports::IndividualEraser.call(
          event: event, privacy_request_id: unverified_case.id,
          reference_type: "member_id", reference_value: "0099", actor: admin
        )
      }.to raise_error(RosterImports::IndividualEraser::Error) { |e| expect(e.code).to eq("unverified_privacy_request") }

      access_case = PrivacyRequest.create!(
        kind: "access", status: "verified", user: guardian,
        requester_email: guardian.email, verified_emails: [guardian.email],
        verified_at: base_time, verified_by: admin
      )
      expect {
        RosterImports::IndividualEraser.call(
          event: event, privacy_request_id: access_case.id,
          reference_type: "member_id", reference_value: "0099", actor: admin
        )
      }.to raise_error(RosterImports::IndividualEraser::Error) { |e| expect(e.code).to eq("invalid_privacy_request_kind") }

      # Email mismatch between verified case (guardian@example.test) and matched row (other@example.test)
      expect {
        RosterImports::IndividualEraser.call(
          event: event, privacy_request_id: verified_account_case.id,
          reference_type: "member_id", reference_value: "0099", actor: admin
        )
      }.to raise_error(RosterImports::IndividualEraser::Error) { |e| expect(e.code).to eq("subject_mismatch") }

      # Cross-event order-scoped guest case is refused
      other_order = create(:order, event: other_event, buyer_email: "other@example.test")
      cross_event_case = PrivacyRequest.create!(
        kind: "deletion", status: "verified", order: other_order,
        requester_email: "other@example.test", verified_emails: ["other@example.test"],
        guest_challenge_passed_at: base_time, verified_at: base_time
      )
      expect {
        RosterImports::IndividualEraser.call(
          event: event, privacy_request_id: cross_event_case.id,
          reference_type: "member_id", reference_value: "0099", actor: admin
        )
      }.to raise_error(RosterImports::IndividualEraser::Error) { |e| expect(e.code).to eq("privacy_request_event_mismatch") }

      expect(preview.rows.count).to eq(1)
    end
  end
end
