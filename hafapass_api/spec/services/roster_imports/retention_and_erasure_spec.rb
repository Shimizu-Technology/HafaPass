# frozen_string_literal: true

require "rails_helper"
require "tempfile"

RSpec.describe "RosterImports retention purge and exact individual staged erasure" do
  let(:organization) { create(:organization) }
  let(:other_org) { create(:organization) }
  let(:owner) { create(:user) }
  let(:admin) { create(:user, role: :admin) }
  let!(:membership) { create(:organization_membership, organization: organization, user: owner, role: :owner, status: :active) }
  let!(:other_membership) { create(:organization_membership, organization: other_org, user: owner, role: :owner, status: :active) }

  let(:base_time) { Time.zone.parse("2027-01-20 10:00:00 UTC") }
  let(:event) { create(:event, organization: organization, starts_at: base_time + 10.days, ends_at: base_time + 10.days + 8.hours) }
  let(:soon_event) { create(:event, organization: organization, starts_at: base_time + 1.day, ends_at: base_time + 1.day + 4.hours) }
  let(:other_event) { create(:event, organization: other_org, starts_at: base_time + 20.days, ends_at: base_time + 20.days + 8.hours) }

  def build_preview(target_event:, csv:, at: base_time)
    tf = Tempfile.new(["roster-ret", ".csv"])
    tf.write(csv)
    tf.rewind
    upload = ActionDispatch::Http::UploadedFile.new(tempfile: tf, filename: "roster.csv", type: "text/csv")

    RosterImports::PreviewBuilder.call(
      organization: target_event.organization,
      event: target_event,
      actor: owner,
      uploaded_file: upload,
      source_scope: "gi",
      mapping: { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2" },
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

    it "caps draft expiry at event end when sooner, purges at 14-day event deadline, respects legal holds, and isolates other events" do
      soon_preview = build_preview(target_event: soon_event, csv: "Name,Email,ID\nSoon Athlete,soon@example.test,101\n")
      other_preview = build_preview(target_event: other_event, csv: "Name,Email,ID\nOther Athlete,other@example.test,202\n")

      # 72h cap at event end (soon_event ends at base_time + 28 hours)
      expect(soon_preview.expires_at).to be_within(1.second).of(soon_event.ends_at)
      expect(soon_preview.roster_deadline_at).to be_within(1.second).of(soon_event.ends_at + 14.days)

      # Place legal hold on soon_event -> purge defers soon_event with opaque IDs and reason code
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

      # Release legal hold -> soon_event purges completely at event deadline while other_event stays untouched
      hold.release!(actor: admin)
      # Advance just past soon_event's 14-day deadline (before other_event's 14-day deadline)
      # Keep other_event's preview un-expired by creating a fresh one at that clock
      other_fresh = build_preview(target_event: other_event, csv: "Name,Email,ID\nFresh Other,fresh@example.test,203\n", at: soon_event.ends_at + 14.days)

      final_result = RosterImports::Purger.call(at: soon_event.ends_at + 15.days, dry_run: false)
      expect(final_result.purged_deadline_previews).to eq(1)
      expect(RosterImportPreview.exists?(soon_preview.id)).to be(false)
      expect(RosterImportRow.where(event_id: soon_event.id).count).to eq(0)

      # Other event's active preview is completely untouched
      expect(RosterImportPreview.exists?(other_fresh.id)).to be(true)
      expect(other_fresh.rows.count).to eq(1)
      expect(other_preview.reload.status).to eq("expired") # its 72h draft window elapsed
    end
  end

  describe "RosterImports::IndividualEraser" do
    it "erases exact verified staged rows for a child at a shared guardian address and for a no-email subject without touching siblings or commerce" do
      csv = <<~CSV
        Name,Email,ID
        Child A,guardian@example.test,001
        Child B,guardian@example.test,002
        NoEmail Subject,,003
        Other NoEmail,,004
      CSV
      preview = build_preview(target_event: event, csv: csv)
      rows = preview.rows.order(:row_number).to_a
      child_a, child_b, no_email_subject, other_no_email = rows

      # Erase ONLY Child A (shared guardian email) by exact row_id
      expect {
        result = RosterImports::IndividualEraser.call(event: event, row_ids: [child_a.id], actor: admin)
        expect(result.erased_row_count).to eq(1)
        expect(result.invalidated_preview_ids).to eq([preview.id])
      }.to change(Order, :count).by(0)
        .and change(Ticket, :count).by(0)
        .and change(MessageDelivery, :count).by(0)

      expect(RosterImportRow.exists?(child_a.id)).to be(false)
      expect(RosterImportRow.exists?(child_b.id)).to be(true)
      expect(preview.reload.status).to eq("invalidated")
      expect(preview.invalidation_reason).to eq("individual_erasure")
      expect(preview.revision).to eq(2)
      expect(preview.total_rows).to eq(3)

      # Erase ONLY NoEmail Subject by exact row_id
      result2 = RosterImports::IndividualEraser.call(event: event, row_ids: [no_email_subject.id], actor: admin)
      expect(result2.erased_row_count).to eq(1)
      expect(RosterImportRow.exists?(no_email_subject.id)).to be(false)
      expect(RosterImportRow.exists?(other_no_email.id)).to be(true)
      expect(preview.reload.total_rows).to eq(2)

      # Refuses empty row_ids (never selects by shared email or name)
      expect {
        RosterImports::IndividualEraser.call(event: event, row_ids: [], actor: admin)
      }.to raise_error(RosterImports::IndividualEraser::Error) { |e| expect(e.code).to eq("row_ids_required") }

      # Refuses cross-event row_ids
      expect {
        RosterImports::IndividualEraser.call(event: other_event, row_ids: [child_b.id], actor: admin)
      }.to raise_error(RosterImports::IndividualEraser::Error) { |e| expect(e.code).to eq("invalid_row_ids") }
    end
  end
end
