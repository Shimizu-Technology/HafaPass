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

  def build_preview(target_event:, csv:, source_scope: "gi", at: base_time, mapping: nil, accepted_statuses: [])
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
      accepted_statuses: accepted_statuses,
      eligible_only_confirmed: true,
      at: at
    )
  end

  def bind_privacy_case(privacy_request:, target_event:, reference_type:, reference_value:,
    verification_basis:, source_scope: nil, verified_by: admin, verified_at: base_time)
    binding_hash = RosterImports::IndividualEraser.build_subject_binding(
      event: target_event,
      reference_type: reference_type,
      reference_value: reference_value,
      source_scope: source_scope,
      verification_basis: verification_basis,
      verified_by: verified_by,
      verified_at: verified_at
    )
    privacy_request.update!(
      result: (privacy_request.result || {}).merge(
        RosterImports::IndividualEraser::SUBJECT_BINDING_KEY => binding_hash
      )
    )
    privacy_request
  end

  before do
    # Prove roster purge is completely independent of global DataRetention.destructive_enabled?
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return(nil)
    SiteSetting.instance.update_columns(retention_purge_enabled: false)
    expect(DataRetention.destructive_enabled?).to be(false)
  end

  describe "PurgeRosterImportsJob and RosterImports::Purger" do
    it "defers discard and expiry when a filtered contact could be covered by an email hold" do
      preview = build_preview(target_event: event,
        csv: "Name,Email,ID,Status\nIncluded,included@example.test,1,Confirmed\nExcluded,held@example.test,2,Cancelled\n",
        mapping: { full_name_column: 0, email_column: 1, member_id_column: 2, status_column: 3 },
        accepted_statuses: ["Confirmed"])
      expect(preview.rows.find_by!(outcome: "excluded").email).to be_nil
      hold = LegalHold.place!(scope_type: "buyer_email", scope_value: "held@example.test",
        reason: "Synthetic hold on a filtered contact", actor: admin)

      expect do
        RosterImports::PreviewDiscarder.call(organization: organization, event: event, preview: preview,
          actor: owner, at: base_time + 1.hour)
      end.to raise_error(RosterImports::PreviewDiscarder::Error) { |error| expect(error.code).to eq("legal_hold") }
      result = RosterImports::Purger.call(at: base_time + 73.hours, dry_run: false)
      expect(result.deferred_scopes).to include(include(preview_id: preview.id))
      expect(preview.rows.count).to eq(2)
      hold.release!(actor: admin)
      expect(RosterImports::Purger.call(at: base_time + 73.hours, dry_run: false).purged_rows).to eq(2)
    end

    context "when a scheduled sweep reaches the inspection cap" do
      include ActiveSupport::Testing::TimeHelpers

      let(:queue) { ActiveJob::QueueAdapters::TestAdapter.new }
      let(:at) { base_time + 73.hours }
      let(:purge_audits) { AuditLog.where(action: "roster_import.retention_purged") }
      let!(:held_previews) do
        3.times.map do |index|
          build_preview(target_event: event, csv: "Name,Email,ID\nHeld Athlete,held@example.test,#{index}\n")
        end
      end
      let!(:hold) do
        LegalHold.place!(scope_type: "buyer_email", scope_value: "held@example.test",
          reason: "Synthetic hold exceeding inspection cap", actor: admin)
      end
      let!(:draft) do
        build_preview(target_event: event, csv: "Name,Email,ID\nDraft Athlete,draft@example.test,100\n")
      end
      let!(:deadline) do
        build_preview(target_event: other_event, csv: "Name,Email,ID\nDeadline Athlete,deadline@example.test,200\n").tap do |preview|
          preview.update_columns(roster_deadline_at: at)
        end
      end

      around do |example|
        travel_to(at) { example.run }
      end

      before do
        allow(PurgeRosterImportsJob).to receive(:queue_adapter).and_return(queue)
        allow(ENV).to receive(:[]).with("ROSTER_IMPORT_PURGE_ENABLED").and_return("true")
        allow(RosterImports::Purger).to receive(:call).and_wrap_original do |call, **options|
          call.call(**options, max_previews: 1, max_inspected: 2)
        end
      end

      def take_continuation
        expect(queue.enqueued_jobs.size).to eq(1)
        queue.enqueued_jobs.shift
      end

      it "resumes serialized jobs within an event and across events, then revisits released holds on the next sweep" do
        first = PurgeRosterImportsJob.perform_now
        expect(first.deferred_scopes.pluck(:preview_id)).to eq(held_previews.first(2).map(&:id))
        expect(first.purged_rows).to eq(0)
        expect(draft.rows.count).to eq(1)

        draft_payload = take_continuation
        expect(ActiveJob::Arguments.deserialize(draft_payload.fetch("arguments"))).to eq([
          { cursor: [event.id, held_previews[1].id, deadline.id] }
        ])
        second = ActiveJob::Base.execute(draft_payload)
        expect(second.deferred_scopes.pluck(:preview_id)).to eq([held_previews.last.id])
        expect(second.purged_expired_previews).to eq(1)
        expect(draft.reload).to be_expired
        expect(draft.rows).to be_empty

        deadline_payload = take_continuation
        third = ActiveJob::Base.execute(deadline_payload)
        expect(third.purged_deadline_previews).to eq(1)
        expect(RosterImportPreview.exists?(deadline.id)).to be(false)
        expect(RosterImportRow.where(roster_import_preview_id: deadline.id)).to be_empty
        expect(purge_audits.count).to eq(2)
        expect(queue.enqueued_jobs).to be_empty

        expect do
          ActiveJob::Base.execute(draft_payload)
          ActiveJob::Base.execute(deadline_payload)
        end.not_to change { [RosterImportPreview.count, RosterImportRow.count, purge_audits.count] }
        expect(queue.enqueued_jobs).to be_empty
        expect(held_previews.map { |preview| preview.rows.count }).to eq([1, 1, 1])

        hold.release!(actor: admin)
        expect(PurgeRosterImportsJob.perform_now.purged_expired_previews).to eq(1)
        2.times do
          expect(ActiveJob::Base.execute(take_continuation).purged_expired_previews).to eq(1)
        end
        expect(held_previews.map { |preview| preview.reload.rows.count }).to eq([0, 0, 0])
        expect(purge_audits.count).to eq(5)
        expect(queue.enqueued_jobs).to be_empty
      end

      it "carries the event scope and rechecks the switch before a continuation can write" do
        scoped_job = PurgeRosterImportsJob.new(event_id: event.id.to_s)
        scoped_job.audit_context = { "actor_id" => admin.id, "ip_address" => "192.0.2.123" }
        scoped_job.perform_now
        payload = take_continuation
        expect(ActiveJob::Arguments.deserialize(payload.fetch("arguments"))).to eq([
          { cursor: [event.id, held_previews[1].id, draft.id], event_id: event.id }
        ])
        expect(payload.fetch("audit_context")).to be_empty
        allow(ENV).to receive(:[]).with("ROSTER_IMPORT_PURGE_ENABLED").and_return(nil)

        expect do
          result = ActiveJob::Base.execute(payload)
          expect(result.dry_run).to be(true)
          expect(result.eligible_expired_previews).to eq(1)
          expect(result.eligible_deadline_previews).to eq(0)
        end.not_to change { [draft.reload.attributes, RosterImportRow.count, purge_audits.count] }
        expect(queue.enqueued_jobs).to be_empty

        allow(ENV).to receive(:[]).with("ROSTER_IMPORT_PURGE_ENABLED").and_return("true")
        expect(ActiveJob::Base.execute(payload).purged_expired_previews).to eq(1)
        expect(deadline.reload.rows.count).to eq(1)
        expect(queue.enqueued_jobs).to be_empty
      end

      it "keeps an over-cap dry run read-only even when another page exists" do
        allow(ENV).to receive(:[]).with("ROSTER_IMPORT_PURGE_ENABLED").and_return(nil)

        expect do
          result = PurgeRosterImportsJob.perform_now
          expect(result.dry_run).to be(true)
          expect(result.reached_limit).to be(true)
        end.not_to change { [RosterImportPreview.count, RosterImportRow.count, purge_audits.count] }
        expect(queue.enqueued_jobs).to be_empty
      end

      it "retries a rejected continuation enqueue without purging or auditing a committed page twice" do
        PurgeRosterImportsJob.perform_now
        payload = take_continuation
        allow(queue).to receive(:enqueue).and_raise(ActiveJob::EnqueueError, "Synthetic queue rejection")
        ActiveJob::Base.execute(payload)
        expect(draft.reload.rows).to be_empty
        expect(purge_audits.count).to eq(1)

        retry_payload = take_continuation
        expect(retry_payload.fetch("job_id")).to eq(payload.fetch("job_id"))
        allow(queue).to receive(:enqueue).and_call_original
        result = ActiveJob::Base.execute(retry_payload)
        expect([result.purged_expired_previews, result.purged_deadline_previews, result.purged_rows]).to eq([0, 1, 1])
        expect(purge_audits.where(event_id: event.id).count).to eq(1)
        expect(purge_audits.count).to eq(2)
        expect(queue.enqueued_jobs).to be_empty
      end

      it "stops a queued continuation when the remaining candidates disappear" do
        PurgeRosterImportsJob.perform_now
        payload = take_continuation
        held_previews.last.destroy!
        draft.destroy!
        deadline.destroy!
        new_preview = build_preview(target_event: other_event, csv: "Name,Email,ID\nNew Athlete,new@example.test,201\n")

        expect(ActiveJob::Base.execute(payload).events_checked).to eq(0)
        expect(new_preview.rows.count).to eq(1)
        expect(purge_audits).to be_empty
        expect(queue.enqueued_jobs).to be_empty
      end
    end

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

    it "yields progress past more held previews than one batch and resumes cleanly once unheld" do
      held1 = build_preview(target_event: event, csv: "Name,Email,ID\nHeld One,held-batch@example.test,301\n")
      held2 = build_preview(target_event: event, csv: "Name,Email,ID\nHeld Two,held-batch@example.test,302\n")
      held3 = build_preview(target_event: event, csv: "Name,Email,ID\nHeld Three,held-batch@example.test,303\n")
      elig1 = build_preview(target_event: event, csv: "Name,Email,ID\nElig One,elig1@example.test,304\n")
      elig2 = build_preview(target_event: event, csv: "Name,Email,ID\nElig Two,elig2@example.test,305\n")
      isolated = build_preview(target_event: other_event, csv: "Name,Email,ID\nOther Active,other-active@example.test,306\n", at: base_time + 72.hours)

      hold = LegalHold.place!(
        scope_type: "buyer_email",
        scope_value: "held-batch@example.test",
        reason: "Synthetic hold spanning 3 previews (> batch size 2)",
        actor: admin
      )

      # Batch size is 2, while 3 lower-ID previews are held: eligible previews 4 and 5 MUST still progress!
      run1 = RosterImports::Purger.call(at: base_time + 73.hours, dry_run: false, max_previews: 2)
      expect(run1.purged_expired_previews).to eq(2)
      expect(run1.purged_rows).to eq(2)
      expect(run1.reached_limit).to be(true)
      expect(run1.deferred_scopes.map { |d| d[:preview_id] }).to eq([held1.id, held2.id, held3.id])
      expect(run1.deferred_scopes).to all(include(organization_id: organization.id, event_id: event.id, reason_code: "legal_hold"))

      expect(elig1.reload.status).to eq("expired")
      expect(elig1.rows.count).to eq(0)
      expect(elig2.reload.status).to eq("expired")
      expect(elig2.rows.count).to eq(0)
      expect([held1, held2, held3].map { |p| p.reload.rows.count }).to eq([1, 1, 1])
      expect(isolated.reload.status).to eq("previewed")
      expect(isolated.rows.count).to eq(1)

      # Release the hold and verify held previews resume and purge in bounded batches
      hold.release!(actor: admin)

      run2 = RosterImports::Purger.call(at: base_time + 73.hours, dry_run: false, max_previews: 2)
      expect(run2.purged_expired_previews).to eq(2)
      expect(run2.deferred_scopes).to be_empty
      expect(run2.reached_limit).to be(true)
      expect(held1.reload.status).to eq("expired")
      expect(held2.reload.status).to eq("expired")
      expect(held3.reload.status).to eq("previewed")

      run3 = RosterImports::Purger.call(at: base_time + 73.hours, dry_run: false, max_previews: 2)
      expect(run3.purged_expired_previews).to eq(1)
      expect(run3.reached_limit).to be(false)
      expect(held3.reload.status).to eq("expired")
      expect(held3.rows.count).to eq(0)
      expect(isolated.reload.rows.count).to eq(1)
    end

    it "acquires preview FOR UPDATE locks in strictly ascending ID order across both expired and deadline modes" do
      # Smaller ID is expired-only; larger ID is past roster_deadline_at.
      expired_first = build_preview(target_event: event, csv: "Name,Email,ID\nExpired Only,exp@example.test,401\n")
      deadline_second = build_preview(target_event: event, csv: "Name,Email,ID\nPast Deadline,dead@example.test,402\n")
      other_isolated = build_preview(target_event: other_event, csv: "Name,Email,ID\nIsolated,iso@example.test,403\n", at: base_time + 72.hours)

      # Make deadline_second past its deadline at base_time + 73h while expired_first is only past draft expires_at
      RosterImportPreview.where(id: deadline_second.id).update_all(roster_deadline_at: base_time + 72.hours)
      expect(expired_first.id).to be < deadline_second.id

      locked_preview_queries = []
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        sql = payload[:sql].to_s
        if sql.include?('"roster_import_previews"') && sql.include?("FOR UPDATE")
          locked_preview_queries << sql
        end
      end

      begin
        # Verify the lock query itself covers both modes in one ORDER BY id ASC FOR UPDATE pass
        result = RosterImports::Purger.call(at: base_time + 73.hours, dry_run: false, event_id: event.id)
        expect(result.purged_expired_previews).to eq(1)
        expect(result.purged_deadline_previews).to eq(1)
        expect(result.purged_rows).to eq(2)
      ensure
        ActiveSupport::Notifications.unsubscribe(subscriber)
      end

      expect(locked_preview_queries.size).to eq(1)
      expect(locked_preview_queries.first).to include("roster_deadline_at <=")
      expect(locked_preview_queries.first).to include("expires_at <=")
      expect(locked_preview_queries.first).to match(/ORDER BY "roster_import_previews"\."id" ASC.*FOR UPDATE/i)

      # Pure scratch expiry kept preview metadata with 0 rows; deadline deleted preview record completely; other event untouched
      expect(expired_first.reload.status).to eq("expired")
      expect(expired_first.staging_purged_at).to be_present
      expect(expired_first.rows.count).to eq(0)
      expect(RosterImportPreview.exists?(deadline_second.id)).to be(false)
      expect(other_isolated.reload.rows.count).to eq(1)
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
    let(:solo_athlete) { create(:user, email: "solo@example.test") }
    let(:guardian) { create(:user, email: "guardian@example.test") }

    let(:solo_verified_case) do
      PrivacyRequest.create!(
        kind: "deletion",
        status: "verified",
        user: solo_athlete,
        requester_email: solo_athlete.email,
        verified_emails: [solo_athlete.email],
        verified_at: base_time,
        verified_by: admin
      )
    end

    let(:guardian_verified_case) do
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

    let(:full_mapping) do
      { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2", registration_number_column: "3" }
    end

    def bind_official_case(value, privacy_case: solo_verified_case, type: "member_id", scope: nil)
      bind_privacy_case(privacy_request: privacy_case, target_event: event, reference_type: type,
        reference_value: value, source_scope: scope, verification_basis: "official_registry_verified")
    end

    it "refuses an unbound case when only the child's email remains visible after filtering" do
      preview = build_preview(target_event: event,
        csv: "Name,Email,ID,Status\nChild,guardian@example.test,1,Confirmed\nSibling,guardian@example.test,2,Cancelled\n",
        mapping: { full_name_column: 0, email_column: 1, member_id_column: 2, status_column: 3 },
        accepted_statuses: ["Confirmed"])
      expect(preview.rows.find_by!(outcome: "excluded").email).to be_nil
      expect do
        RosterImports::IndividualEraser.call(event: event, privacy_request_id: guardian_verified_case.id,
          reference_type: "member_id", reference_value: "1", actor: admin)
      end.to raise_error(RosterImports::IndividualEraser::Error) { |error| expect(error.code).to eq("subject_binding_required") }
      expect(preview.reload).to have_attributes(total_rows: 2, revision: 1)
    end

    it "replays external erasure evidence before draining all restore purge pages" do
      preview = build_preview(target_event: event,
        csv: "Name,Email,ID\nSubject,solo@example.test,0010\nSibling,other@example.test,0011\n")
      target = preview.rows.find_by!(row_number: 1)
      bind_official_case("0010")
      expired = 3.times.map do
        build_preview(target_event: event, csv: "Name,Email,ID\nExpired,expired@example.test,0050\n")
      end
      # The backup has the target row and predates the erasure audit.
      evidence = nil
      ActiveRecord::Base.transaction(requires_new: true) do
        RosterImports::IndividualEraser.call(event: event, privacy_request_id: solo_verified_case.id,
          reference_type: "member_id", reference_value: "0010", actor: admin)
        evidence = RosterImports::RestoreReconciliation.export_evidence
        raise ActiveRecord::Rollback
      end
      expect(evidence.first.fetch(:erased_row_ids)).to eq([target.id])
      expect(evidence.to_s).not_to include("solo@example.test", "Subject")
      expect(RosterImportRow.exists?(target.id)).to be(true)
      expect(RosterImports::RestoreReconciliation.export_evidence).to be_empty

      allow(ENV).to receive(:[]).with("ROSTER_IMPORT_INTAKE_ENABLED").and_return("false")
      allow(ENV).to receive(:[]).with("ROSTER_IMPORT_PURGE_ENABLED").and_return("true")
      database = ActiveRecord::Base.connection_db_config.database
      expect do
        RosterImports::RestoreReconciliation.drain_and_verify!(evidence, expected_database: database, max_previews: 1)
      end.to raise_error(RosterImports::RestoreReconciliation::Error, /erased roster row/)
      expect(expired.map { |draft| draft.rows.count }).to eq([1, 1, 1])

      allow(ENV).to receive(:[]).with("ROSTER_IMPORT_PURGE_ENABLED").and_return("false")
      expect(RosterImports::RestoreReconciliation.replay!(evidence, expected_database: database)).to eq(1)
      expect(RosterImports::RestoreReconciliation.replay!(evidence, expected_database: database)).to eq(1)
      expect(preview.reload).to have_attributes(status: "invalidated", revision: 2, total_rows: 1)
      expect(preview.rows.pluck(:row_number)).to eq([2])

      allow(ENV).to receive(:[]).with("ROSTER_IMPORT_PURGE_ENABLED").and_return("true")
      result = RosterImports::RestoreReconciliation.drain_and_verify!(
        evidence, expected_database: database, at: base_time + 73.hours, max_previews: 1
      )
      expect(result).to include(erasure_operations: 1, purge_batches: 4, deferred_scopes: 0)
      expect(expired.map { |draft| draft.rows.count }).to eq([0, 0, 0])
    end

    context "with linked official aliases across previews" do
      let(:erasure) do
        { event: event, privacy_request_id: solo_verified_case.id, reference_type: "member_id", reference_value: "0010", actor: admin }
      end
      let(:gi) { alias_preview("Linked Athlete,solo@example.test,0010,G010") }
      let(:no_gi) { alias_preview("Linked Athlete,solo@example.test,0010,N010", source_scope: "no_gi") }

      def alias_preview(*rows, source_scope: "gi", target_event: event)
        build_preview(target_event: target_event, source_scope: source_scope, mapping: full_mapping,
          csv: (["Name,Email,MemberID,RegNo"] + rows).join("\n") + "\n")
      end

      def expect_erasure_refusal(code, *previews)
        row_ids = previews.map { |preview| preview.rows.ids }
        expect { RosterImports::IndividualEraser.call(**erasure) }
          .to raise_error(RosterImports::IndividualEraser::Error) { |error| expect(error.code).to eq(code) }
        expect(previews.map { |preview| preview.reload.rows.ids }).to eq(row_ids)
        expect(previews.map(&:status)).to all(eq("previewed"))
        expect(AuditLog.where(action: "roster_import.staged_rows_erased")).to be_empty
      end

      it "follows a member to a sparse registration row and leaves the same reference in other events untouched" do
        bind_official_case("0010")
        sparse = alias_preview("Linked Athlete,solo@example.test,,N010", source_scope: "no_gi")
        same_org = alias_preview("Linked Athlete,solo@example.test,0010,N010", source_scope: "no_gi", target_event: soon_event)
        other_org_preview = alias_preview("Linked Athlete,solo@example.test,0010,N010", source_scope: "no_gi", target_event: other_event)
        affected_previews = [sparse, gi, no_gi]
        row_ids = affected_previews.flat_map { |preview| preview.rows.ids }.sort
        preview_ids = affected_previews.map(&:id).sort

        result = nil
        staging_locks = []
        capture_staging_lock = ->(*, payload) do
          sql = payload[:sql].to_s
          staging_locks << sql if sql.include?("roster_import_") && sql.include?("FOR UPDATE")
        end
        ActiveSupport::Notifications.subscribed(capture_staging_lock, "sql.active_record") do
          result = RosterImports::IndividualEraser.call(**erasure)
        end

        expect(result.binding_mode).to eq("case_subject_binding")
        expect(result.erased_row_ids).to eq(row_ids)
        expect(result.invalidated_preview_ids).to eq(preview_ids)
        expect(staging_locks).to match([
          /ORDER BY "roster_import_previews"\."id" ASC.*FOR UPDATE/,
          /ORDER BY "roster_import_rows"\."id" ASC.*FOR UPDATE/
        ])
        affected_previews.each do |preview|
          expect(preview.reload).to have_attributes(status: "invalidated", total_rows: 0, revision: 2)
        end
        [same_org, other_org_preview].each do |preview|
          expect(preview.reload).to have_attributes(status: "previewed", total_rows: 1, revision: 1)
        end
        expect(RosterImports::IndividualEraser.reconstruct_evidence(event_id: event.id, erasure_operation_id: result.erasure_operation_id))
          .to include(complete: true, erased_row_ids: row_ids, invalidated_preview_ids: preview_ids)
      end

      context "starting from a scoped registration" do
        let(:erasure) { super().merge(reference_type: "registration_number", reference_value: "G010", source_scope: "gi") }

        it "follows reverse and cross-source links with an exact case binding and preserves shared-address siblings" do
          # The same name and email still cannot select a sibling, even with a registration of the same text in another source.
          sibling = alias_preview("Linked Athlete,solo@example.test,0011,G010", source_scope: "no_gi")
          sparse = alias_preview("Linked Athlete,solo@example.test,,N010", source_scope: "no_gi")
          affected_previews = [gi, no_gi, sparse]
          target_ids = affected_previews.flat_map { |preview| preview.rows.ids }.sort
          expect_erasure_refusal("subject_binding_required", *affected_previews, sibling)

          bind_privacy_case(privacy_request: solo_verified_case, target_event: event,
            reference_type: "member_id", reference_value: "0010", verification_basis: "guardian_authority_verified")
          expect_erasure_refusal("subject_binding_mismatch", *affected_previews, sibling)

          bind_privacy_case(privacy_request: solo_verified_case, target_event: event,
            reference_type: "registration_number", reference_value: "G010", source_scope: "gi",
            verification_basis: "guardian_authority_verified")
          result = RosterImports::IndividualEraser.call(**erasure)

          expect(result.erased_row_ids).to eq(target_ids)
          expect(result.invalidated_preview_ids).to eq(affected_previews.map(&:id).sort)
          expect(sibling.reload).to have_attributes(status: "previewed", total_rows: 1, revision: 1)
        end

        it "refuses a conflicting official alias reached through the other source" do
          bind_official_case("G010", type: "registration_number", scope: "gi")
          conflict = alias_preview("Linked Athlete,solo@example.test,0011,N010", source_scope: "no_gi")
          expect_erasure_refusal("conflicting_alias_group", gi, no_gi, conflict)
        end
      end

      it "refuses a conflicting name on a linked row" do
        bind_official_case("0010")
        conflict = alias_preview("Other Athlete,solo@example.test,,G010")
        expect_erasure_refusal("ambiguous_subject_match", gi, conflict)
      end

      it "refuses a foreign email on a linked row" do
        bind_official_case("0010")
        foreign = alias_preview("Linked Athlete,foreign@example.test,,G010")
        expect_erasure_refusal("subject_mismatch", gi, foreign)
      end

      it "refuses an excluded-only link to a second registration without ready corroboration" do
        bind_official_case("0010")
        status_mapping = full_mapping.merge(status_column: "4")
        excluded_link = build_preview(
          target_event: event,
          source_scope: "no_gi",
          mapping: status_mapping,
          accepted_statuses: ["Confirmed"],
          csv: "Name,Email,MemberID,RegNo,Status\nLinked Athlete,foreign@example.test,0010,N999,Waitlisted\n"
        )
        uncorroborated_target = alias_preview("Linked Athlete,,,N999", source_scope: "no_gi")
        expect(excluded_link.rows.first.outcome).to eq("excluded")

        expect_erasure_refusal("conflicting_alias_group", gi, excluded_link, uncorroborated_target)
        expect(RosterImportRow.exists?(uncorroborated_target.rows.first.id)).to be(true)
      end

      it "erases the second registration when a ready row corroborates the excluded link" do
        bind_official_case("0010")
        status_mapping = full_mapping.merge(status_column: "4")
        excluded_link = build_preview(
          target_event: event,
          source_scope: "no_gi",
          mapping: status_mapping,
          accepted_statuses: ["Confirmed"],
          csv: "Name,Email,MemberID,RegNo,Status\nLinked Athlete,solo@example.test,0010,N999,Waitlisted\n"
        )
        corroborating_ready = alias_preview("Linked Athlete,solo@example.test,0010,N999", source_scope: "no_gi")
        uncorroborated_target = alias_preview("Linked Athlete,,,N999", source_scope: "no_gi")
        expected_ids = [gi, excluded_link, corroborating_ready, uncorroborated_target].flat_map { |preview| preview.rows.ids }

        result = RosterImports::IndividualEraser.call(**erasure)
        expect(result.erased_row_ids).to match_array(expected_ids)
      end

      it "honors an email hold reached only through a linked row" do
        bind_official_case("0010")
        held = alias_preview("Linked Athlete,held@example.test,,G010")
        LegalHold.place!(scope_type: "buyer_email", scope_value: "held@example.test",
          reason: "Synthetic hold on linked alias", actor: admin)
        expect_erasure_refusal("legal_hold", gi, held)
      end

      it "requires manual case authority for a linked row without email" do
        sparse = alias_preview("Linked Athlete,,,G010")
        expect_erasure_refusal("subject_binding_required", gi, sparse)

        expect do
          bind_privacy_case(privacy_request: solo_verified_case, target_event: event,
            reference_type: "member_id", reference_value: "0010", verification_basis: "verified_case_email")
        end.to raise_error(RosterImports::IndividualEraser::Error) { |error| expect(error.code).to eq("invalid_subject_binding") }

        bind_privacy_case(privacy_request: solo_verified_case, target_event: event,
          reference_type: "member_id", reference_value: "0010", verification_basis: "official_registry_verified")
        expect(RosterImports::IndividualEraser.call(**erasure).erased_row_count).to eq(2)
      end

      it "refuses an invalid row as the only link to another registration" do
        bind_official_case("0010")
        member = alias_preview("Linked Athlete,solo@example.test,0010,")
        invalid = alias_preview(",,0010,G010")
        registration = alias_preview("Linked Athlete,solo@example.test,,G010")
        expect_erasure_refusal("conflicting_alias_group", member, invalid, registration)

        expect(gi.rows.count).to eq(1)
        expect(RosterImports::IndividualEraser.call(**erasure).erased_row_count).to eq(4)
      end

      it "erases a known absent no-contact row despite unrelated cross-tenant buyer email holds while deferring historical unknown rows" do
        bind_official_case("0010")
        unknown_preview = alias_preview("Linked Athlete,,0010,")
        unknown_row = unknown_preview.rows.first
        unknown_row.update_columns(email: nil, contact_hold_state: "unknown", contact_hold_digest: nil)

        hold = LegalHold.place!(scope_type: "buyer_email", scope_value: "unrelated-other-tenant@example.test",
          reason: "Synthetic unrelated cross-tenant buyer email hold", actor: admin)

        # Historical unknown row (unknown contact history) conservatively defers while any buyer_email hold exists
        expect_erasure_refusal("legal_hold", unknown_preview)
        unknown_preview.destroy!

        # Known absent source contact is NOT blocked by the unrelated cross-tenant buyer_email hold
        missing = alias_preview("Linked Athlete,,0010,")
        missing_row = missing.rows.first
        expect(missing_row.contact_hold_state).to eq("absent")
        expect(missing_row.contact_hold_digest).to be_nil

        result = RosterImports::IndividualEraser.call(**erasure)
        expect(result.erased_row_count).to eq(1)
        expect(RosterImportRow.exists?(missing_row.id)).to be(false)

        # Releasing the hold allows erasing a historical unknown row as well
        unknown_after_release = alias_preview("Linked Athlete,,0010,")
        unknown_after_release.rows.update_all(email: nil, contact_hold_state: "unknown", contact_hold_digest: nil)
        hold.release!(actor: admin)
        expect(RosterImports::IndividualEraser.call(**erasure).erased_row_count).to eq(1)
      end
    end

    it "requires independent subject evidence even when every staged contact matches the verified email" do
      gi_csv = <<~CSV
        Name,Email,MemberID,RegNo
        Solo Athlete,solo@example.test,0010,G010
        Other Athlete,other@example.test,0011,G011
      CSV
      no_gi_csv = <<~CSV
        Name,Email,MemberID,RegNo
        Solo Athlete,solo@example.test,0010,N010
        Other Athlete,other@example.test,0011,N011
      CSV

      gi_preview = build_preview(target_event: event, source_scope: "gi", csv: gi_csv, mapping: full_mapping)
      no_gi_preview = build_preview(target_event: event, source_scope: "no_gi", csv: no_gi_csv, mapping: full_mapping)

      solo_gi = gi_preview.rows.find_by!(row_number: 1)
      other_gi = gi_preview.rows.find_by!(row_number: 2)
      solo_nogi = no_gi_preview.rows.find_by!(row_number: 1)
      other_nogi = no_gi_preview.rows.find_by!(row_number: 2)

      expect do
        RosterImports::IndividualEraser.call(event: event, privacy_request_id: solo_verified_case.id,
          reference_type: "member_id", reference_value: "0010", actor: admin)
      end.to raise_error(RosterImports::IndividualEraser::Error) { |error| expect(error.code).to eq("subject_binding_required") }
      expect(gi_preview.rows.count + no_gi_preview.rows.count).to eq(4)
      bind_official_case("0010")

      result = nil
      expect {
        result = RosterImports::IndividualEraser.call(
          event: event,
          privacy_request_id: solo_verified_case.id,
          reference_type: "member_id",
          reference_value: "0010",
          actor: admin,
          at: base_time + 1.hour
        )
      }.to change(Order, :count).by(0)
        .and change(Ticket, :count).by(0)
        .and change(MessageDelivery, :count).by(0)
        .and change(PrivacyEmailSuppression, :count).by(0)

      expect(result.erased_row_count).to eq(2)
      expect(result.binding_mode).to eq("case_subject_binding")
      expect(result.verification_basis).to eq("official_registry_verified")
      expect(result.invalidated_preview_ids).to eq([gi_preview.id, no_gi_preview.id].sort)
      expect(result.evidence_chunk_count).to eq(1)

      expect(RosterImportRow.exists?(solo_gi.id)).to be(false)
      expect(RosterImportRow.exists?(solo_nogi.id)).to be(false)
      expect(RosterImportRow.exists?(other_gi.id)).to be(true)
      expect(RosterImportRow.exists?(other_nogi.id)).to be(true)

      audit = AuditLog.where(action: "roster_import.staged_rows_erased").last
      expect(audit.metadata["erasure_operation_id"]).to eq(result.erasure_operation_id)
      expect(audit.metadata["privacy_request_id"]).to eq(solo_verified_case.id)
      expect(audit.metadata["binding_mode"]).to eq("case_subject_binding")
      expect(audit.metadata["erased_row_ids"]).to eq([solo_gi.id, solo_nogi.id].sort)
      expect(audit.metadata.to_s).not_to include("0010", "solo@example.test", "Solo Athlete")
    end

    it "fails closed on a shared guardian address or admin self-verification flag without explicit case binding, blocks wrong sibling, and erases only the bound child" do
      gi_csv = <<~CSV
        Name,Email,MemberID,RegNo
        Child A,guardian@example.test,0001,G101
        Child B,guardian@example.test,0002,G102
        NoEmail Child,,0003,G103
        Other NoEmail,,0004,G104
      CSV
      no_gi_csv = <<~CSV
        Name,Email,MemberID,RegNo
        Child A,guardian@example.test,0001,N201
        Child B,guardian@example.test,0002,N202
      CSV

      gi_preview = build_preview(target_event: event, source_scope: "gi", csv: gi_csv, mapping: full_mapping)
      no_gi_preview = build_preview(target_event: event, source_scope: "no_gi", csv: no_gi_csv, mapping: full_mapping)

      child_a_gi = gi_preview.rows.find_by!(row_number: 1)
      child_b_gi = gi_preview.rows.find_by!(row_number: 2)
      no_email_row = gi_preview.rows.find_by!(row_number: 3)
      other_no_email_row = gi_preview.rows.find_by!(row_number: 4)
      child_a_nogi = no_gi_preview.rows.find_by!(row_number: 1)
      child_b_nogi = no_gi_preview.rows.find_by!(row_number: 2)

      # 1. Shared guardian address WITHOUT explicit persisted subject binding on the case MUST fail closed
      expect {
        RosterImports::IndividualEraser.call(
          event: event,
          privacy_request_id: guardian_verified_case.id,
          reference_type: "member_id",
          reference_value: "0001",
          actor: admin
        )
      }.to raise_error(RosterImports::IndividualEraser::Error) { |e|
        expect(e.code).to eq("subject_binding_required")
        expect(e.status).to eq(:conflict)
      }

      # 2. Request-supplied manual_verification / verification_basis flags alone MUST fail closed
      expect {
        RosterImports::IndividualEraser.call(
          event: event,
          privacy_request_id: guardian_verified_case.id,
          reference_type: "member_id",
          reference_value: "0001",
          manual_verification: true,
          verification_basis: "guardian_authority_verified",
          actor: admin
        )
      }.to raise_error(RosterImports::IndividualEraser::Error) { |e|
        expect(e.code).to eq("request_self_verification_disallowed")
        expect(e.status).to eq(:unprocessable_entity)
      }

      # 3. Record explicit, reviewable digest binding on the verified guardian PrivacyRequest for Child A (0001)
      bind_privacy_case(
        privacy_request: guardian_verified_case,
        target_event: event,
        reference_type: "member_id",
        reference_value: "0001",
        verification_basis: "guardian_authority_verified"
      )
      expect(guardian_verified_case.reload.result.to_s).not_to include("0001", "Child A")

      # 4. Attempting to erase WRONG SIBLING Child B (0002) with Child A's bound case MUST fail closed
      expect {
        RosterImports::IndividualEraser.call(
          event: event,
          privacy_request_id: guardian_verified_case.id,
          reference_type: "member_id",
          reference_value: "0002",
          actor: admin
        )
      }.to raise_error(RosterImports::IndividualEraser::Error) { |e|
        expect(e.code).to eq("subject_binding_mismatch")
      }
      expect(RosterImportRow.exists?(child_b_gi.id)).to be(true)
      expect(RosterImportRow.exists?(child_b_nogi.id)).to be(true)

      # 5. Erasing bound Child A (0001) succeeds across Gi & No-Gi without touching sibling Child B
      result = RosterImports::IndividualEraser.call(
        event: event,
        privacy_request_id: guardian_verified_case.id,
        reference_type: "member_id",
        reference_value: "0001",
        actor: admin,
        at: base_time + 1.hour
      )
      expect(result.erased_row_count).to eq(2)
      expect(result.binding_mode).to eq("case_subject_binding")
      expect(result.verification_basis).to eq("guardian_authority_verified")
      expect(result.invalidated_preview_ids).to eq([gi_preview.id, no_gi_preview.id].sort)
      expect(RosterImportRow.exists?(child_a_gi.id)).to be(false)
      expect(RosterImportRow.exists?(child_a_nogi.id)).to be(false)
      expect(RosterImportRow.exists?(child_b_gi.id)).to be(true)
      expect(RosterImportRow.exists?(child_b_nogi.id)).to be(true)
      expect(gi_preview.reload.status).to eq("invalidated")
      expect(no_gi_preview.reload.status).to eq("invalidated")

      # 6. No-email child requires explicit persisted binding on a verified guardian case (unbound & standalone remain blocked)
      no_email_case = PrivacyRequest.create!(
        kind: "deletion", status: "verified", user: guardian,
        requester_email: guardian.email, verified_emails: [guardian.email],
        verified_at: base_time, verified_by: admin
      )
      expect {
        RosterImports::IndividualEraser.call(
          event: event,
          privacy_request_id: no_email_case.id,
          reference_type: "member_id",
          reference_value: "0003",
          actor: admin
        )
      }.to raise_error(RosterImports::IndividualEraser::Error) { |e| expect(e.code).to eq("subject_binding_required") }

      bind_privacy_case(
        privacy_request: no_email_case,
        target_event: event,
        reference_type: "member_id",
        reference_value: "0003",
        verification_basis: "guardian_authority_verified"
      )
      no_email_result = RosterImports::IndividualEraser.call(
        event: event,
        privacy_request_id: no_email_case.id,
        reference_type: "member_id",
        reference_value: "0003",
        actor: admin
      )
      expect(no_email_result.erased_row_count).to eq(1)
      expect(RosterImportRow.exists?(no_email_row.id)).to be(false)
      expect(RosterImportRow.exists?(other_no_email_row.id)).to be(true)

      # Standalone no-email / no account / no order subject cannot open a current PrivacyRequest (live-intake gate)
      standalone = PrivacyRequest.new(kind: "deletion", requester_email: "")
      expect(standalone).not_to be_valid
      expect(standalone.errors[:base]).to include("An account or verified guest order is required")
    end

    it "fails closed on intra-preview and cross-preview conflicting alias groups and ambiguous multi-name digest matches" do
      # 1. Intra-preview conflicting alias group (same Reg # paired with two different Member IDs)
      conflict_csv = <<~CSV
        Name,Email,MemberID,RegNo
        Conflict A,solo@example.test,009001,G9001
        Conflict B,solo@example.test,009002,G9001
      CSV
      conflict_preview = build_preview(target_event: event, source_scope: "gi", csv: conflict_csv, mapping: full_mapping)
      expect(conflict_preview.rows.pluck(:reason_code)).to eq(["conflicting_aliases", "conflicting_aliases"])

      bound_conflict_case = bind_privacy_case(
        privacy_request: solo_verified_case,
        target_event: event,
        reference_type: "member_id",
        reference_value: "009001",
        verification_basis: "official_registry_verified"
      )

      expect {
        RosterImports::IndividualEraser.call(
          event: event,
          privacy_request_id: bound_conflict_case.id,
          reference_type: "member_id",
          reference_value: "009001",
          actor: admin
        )
      }.to raise_error(RosterImports::IndividualEraser::Error) { |e|
        expect(e.code).to eq("conflicting_alias_group")
        expect(e.status).to eq(:conflict)
      }
      expect(conflict_preview.rows.count).to eq(2)

      # 2. Cross-preview partner-digest conflict (neither preview alone flagged conflicting_aliases)
      other_user = create(:user, email: "cross@example.test")
      cross_case = PrivacyRequest.create!(
        kind: "deletion", status: "verified", user: other_user,
        requester_email: other_user.email, verified_emails: [other_user.email],
        verified_at: base_time, verified_by: admin
      )
      p1 = build_preview(target_event: event, source_scope: "gi", csv: "Name,Email,MemberID,RegNo\nCross One,cross@example.test,007001,G7001\n", mapping: full_mapping)
      p2 = build_preview(target_event: event, source_scope: "gi", csv: "Name,Email,MemberID,RegNo\nCross Two,other2@example.test,007002,G7001\n", mapping: full_mapping)

      bind_privacy_case(
        privacy_request: cross_case,
        target_event: event,
        reference_type: "member_id",
        reference_value: "007001",
        verification_basis: "official_registry_verified"
      )
      expect {
        RosterImports::IndividualEraser.call(
          event: event,
          privacy_request_id: cross_case.id,
          reference_type: "member_id",
          reference_value: "007001",
          actor: admin
        )
      }.to raise_error(RosterImports::IndividualEraser::Error) { |e|
        expect(e.code).to eq("conflicting_alias_group")
        expect(e.status).to eq(:conflict)
      }
      expect(p1.rows.count).to eq(1)
      expect(p2.rows.count).to eq(1)

      # 3. Same Member ID carrying two distinct participant names (ambiguous match)
      ambig_user = create(:user, email: "ambig@example.test")
      ambig_case = PrivacyRequest.create!(
        kind: "deletion", status: "verified", user: ambig_user,
        requester_email: ambig_user.email, verified_emails: [ambig_user.email],
        verified_at: base_time, verified_by: admin
      )
      ambig_preview = build_preview(
        target_event: event,
        source_scope: "gi",
        csv: "Name,Email,MemberID\nSibling Alpha,ambig@example.test,008800\nSibling Beta,ambig@example.test,008800\n"
      )
      bind_privacy_case(
        privacy_request: ambig_case,
        target_event: event,
        reference_type: "member_id",
        reference_value: "008800",
        verification_basis: "guardian_authority_verified"
      )
      expect {
        RosterImports::IndividualEraser.call(
          event: event,
          privacy_request_id: ambig_case.id,
          reference_type: "member_id",
          reference_value: "008800",
          actor: admin
        )
      }.to raise_error(RosterImports::IndividualEraser::Error) { |e|
        expect(e.code).to eq("ambiguous_subject_match")
        expect(e.status).to eq(:conflict)
      }
      expect(ambig_preview.rows.count).to eq(2)
    end

    it "records complete untruncated chunked audit evidence for >200 rows and >200 previews, preserves atomicity, and supports lost-response recovery" do
      bind_official_case("005555")
      # 1. >200 rows (250 rows in one erasure across 2 previews -> 2 audit chunks, zero truncation)
      member_digest = RosterImports::AliasDigest.member_id(event_id: event.id, raw_value: "005555")
      registration_digest = RosterImports::AliasDigest.registration_number(event_id: event.id, source_scope: "no_gi", raw_value: "N5555")
      preview_one = build_preview(target_event: event, source_scope: "gi", csv: "Name,Email,MemberID\nBulk Athlete,solo@example.test,005555\n")
      preview_two = build_preview(target_event: event, source_scope: "no_gi",
        csv: "Name,Email,MemberID,RegNo\nBulk Athlete,solo@example.test,005555,N5555\n", mapping: full_mapping)

      now = base_time
      extra_rows = (2..249).map do |idx|
        {
          roster_import_preview_id: idx <= 125 ? preview_one.id : preview_two.id,
          event_id: event.id,
          row_number: idx + 10,
          outcome: "repeated",
          reason_code: idx <= 125 ? "duplicate_member_id" : "duplicate_registration_number",
          display_name: "Bulk Athlete",
          email: "solo@example.test",
          email_choice: "use_email",
          source_scope: idx <= 125 ? "gi" : "no_gi",
          member_id_digest: idx <= 125 ? member_digest : nil,
          registration_number_digest: idx <= 125 ? nil : registration_digest,
          duplicate_of_row_number: 1,
          created_at: now,
          updated_at: now
        }
      end
      RosterImportRow.insert_all!(extra_rows)
      linked_rows = RosterImportRow.where(roster_import_preview_id: [preview_one.id, preview_two.id]).order(:id)
      expected_250_row_ids = linked_rows.ids
      expect(expected_250_row_ids.size).to eq(250)

      # Verify atomicity: if the 2nd audit chunk write fails, the ENTIRE erasure rolls back cleanly
      call_count = 0
      allow(AuditLogger).to receive(:record!).and_wrap_original do |original, **kwargs|
        call_count += 1
        raise AuditLogger::WriteError, "Simulated 2nd chunk audit failure" if call_count == 2

        original.call(**kwargs)
      end

      expect {
        RosterImports::IndividualEraser.call(
          event: event,
          privacy_request_id: solo_verified_case.id,
          reference_type: "member_id",
          reference_value: "005555",
          actor: admin
        )
      }.to raise_error(AuditLogger::WriteError)

      expect(linked_rows.ids).to eq(expected_250_row_ids)
      expect(AuditLog.where(action: "roster_import.staged_rows_erased", event_id: event.id).count).to eq(0)
      expect(preview_one.reload.status).to eq("previewed")
      expect(preview_two.reload.status).to eq("previewed")

      # Restore normal AuditLogger and run the full 250-row erasure
      allow(AuditLogger).to receive(:record!).and_call_original

      result = RosterImports::IndividualEraser.call(
        event: event,
        privacy_request_id: solo_verified_case.id,
        reference_type: "member_id",
        reference_value: "005555",
        actor: admin
      )

      expect(result.erased_row_count).to eq(250)
      expect(result.evidence_chunk_count).to eq(2)
      expect(linked_rows.count).to eq(0)

      # Reconstruct from persisted AuditLogs (simulating lost HTTP response / restore reconciliation)
      logs = AuditLog.where(action: "roster_import.staged_rows_erased", event_id: event.id)
        .where("metadata ->> 'privacy_request_id' = ?", solo_verified_case.id.to_s)
        .order(:id)
        .to_a
      expect(logs.size).to eq(2)
      expect(logs.map { |l| l.metadata["erased_row_ids"].size }).to eq([200, 50])
      expect(logs.map { |l| l.metadata.to_s }.join).not_to include("005555", "solo@example.test", "Bulk Athlete")

      evidence = RosterImports::IndividualEraser.reconstruct_evidence(
        event_id: event.id,
        erasure_operation_id: logs.first.metadata.fetch("erasure_operation_id")
      )
      expect(evidence[:complete]).to be(true)
      expect(evidence[:erased_row_count]).to eq(250)
      expect(evidence[:erased_row_ids]).to eq(expected_250_row_ids)
      expect(evidence[:invalidated_preview_ids]).to eq([preview_one.id, preview_two.id].sort)

      # Similar-but-distinct erasure audit on the same event for another privacy case ensures our query filters accurately
      other_case_audit = AuditLogger.record!(
        action: "roster_import.staged_rows_erased",
        auditable: event,
        actor: admin,
        organization: organization,
        event: event,
        metadata: {
          erasure_operation_id: SecureRandom.uuid,
          privacy_request_id: solo_verified_case.id + 99_999,
          erased_row_count: 1,
          invalidated_preview_count: 1,
          evidence_chunk_index: 1,
          evidence_chunk_count: 1,
          chunk_erased_row_count: 1,
          chunk_invalidated_preview_count: 1,
          erased_row_ids: [999_999],
          invalidated_preview_ids: [999_999]
        }
      )

      # Retrying after a lost response cleanly reports no_matching_rows without duplicate writes
      expect {
        RosterImports::IndividualEraser.call(
          event: event,
          privacy_request_id: solo_verified_case.id,
          reference_type: "member_id",
          reference_value: "005555",
          actor: admin
        )
      }.to raise_error(RosterImports::IndividualEraser::Error) { |e|
        expect(e.code).to eq("no_matching_rows")
        expect(e.status).to eq(:not_found)
      }

      expect(linked_rows).to be_empty
      expect([preview_one.reload.revision, preview_two.reload.revision]).to eq([2, 2])
      logs_after_retry = AuditLog.where(action: "roster_import.staged_rows_erased", event_id: event.id)
        .where("metadata ->> 'privacy_request_id' = ?", solo_verified_case.id.to_s)
        .order(:id)
        .to_a
      expect(logs_after_retry.map { |l| [l.id, l.metadata] }).to eq(logs.map { |l| [l.id, l.metadata] })
      expect(logs_after_retry.map(&:id)).not_to include(other_case_audit.id)

      # 2. >200 previews (205 previews with 1 matching row each -> 2 audit chunks covering ALL 205 previews & rows)
      bind_official_case("006666")
      digest_205 = RosterImports::AliasDigest.member_id(event_id: event.id, raw_value: "006666")
      preview_attrs = Array.new(205) do
        {
          organization_id: organization.id,
          event_id: event.id,
          created_by_id: owner.id,
          source_scope: "gi",
          status: "previewed",
          revision: 1,
          eligible_only_confirmed: true,
          has_status_column: false,
          name_mode: "full",
          name_order: "given_first",
          accepted_status_count: 0,
          total_rows: 1,
          ready_count: 1,
          repeated_count: 0,
          excluded_count: 0,
          review_count: 0,
          invalid_count: 0,
          no_email_count: 0,
          expires_at: base_time + 72.hours,
          roster_deadline_at: event.ends_at + 14.days,
          created_at: base_time,
          updated_at: base_time
        }
      end
      inserted_previews = RosterImportPreview.insert_all!(preview_attrs, returning: %w[id])
      preview_205_ids = inserted_previews.rows.flatten.sort
      expect(preview_205_ids.size).to eq(205)

      row_205_attrs = preview_205_ids.map do |pid|
        {
          roster_import_preview_id: pid,
          event_id: event.id,
          row_number: 1,
          outcome: "ready",
          reason_code: nil,
          display_name: "Many Preview Athlete",
          email: "solo@example.test",
          email_choice: "use_email",
          source_scope: "gi",
          member_id_digest: digest_205,
          registration_number_digest: nil,
          duplicate_of_row_number: nil,
          created_at: base_time,
          updated_at: base_time
        }
      end
      RosterImportRow.insert_all!(row_205_attrs)
      expected_205_row_ids = RosterImportRow.where(event_id: event.id, member_id_digest: digest_205).order(:id).pluck(:id)

      result_205 = RosterImports::IndividualEraser.call(
        event: event,
        privacy_request_id: solo_verified_case.id,
        reference_type: "member_id",
        reference_value: "006666",
        actor: admin
      )
      expect(result_205.erased_row_count).to eq(205)
      expect(result_205.invalidated_preview_ids.size).to eq(205)
      expect(result_205.evidence_chunk_count).to eq(2)

      evidence_205 = RosterImports::IndividualEraser.reconstruct_evidence(
        event_id: event.id,
        erasure_operation_id: result_205.erasure_operation_id
      )
      expect(evidence_205[:complete]).to be(true)
      expect(evidence_205[:invalidated_preview_ids]).to eq(preview_205_ids)
      expect(evidence_205[:erased_row_ids]).to eq(expected_205_row_ids)
    end

    it "blocks unverified privacy requests, wrong case kinds, cross-event guest cases, email mismatches, legal holds, and malformed bindings" do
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

      bind_official_case("0099", privacy_case: guardian_verified_case)
      # Email mismatch between verified case (guardian@example.test) and matched row (other@example.test)
      expect {
        RosterImports::IndividualEraser.call(
          event: event, privacy_request_id: guardian_verified_case.id,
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

      # Malformed binding containing raw reference_value or non-staff verifier is refused
      other_user = create(:user, email: "other@example.test")
      bad_binding_case = PrivacyRequest.create!(
        kind: "deletion", status: "verified", user: other_user,
        requester_email: other_user.email, verified_emails: [other_user.email],
        verified_at: base_time, verified_by: admin,
        result: {
          RosterImports::IndividualEraser::SUBJECT_BINDING_KEY => {
            "event_id" => event.id,
            "reference_type" => "member_id",
            "source_scope" => nil,
            "reference_digest" => RosterImports::AliasDigest.member_id(event_id: event.id, raw_value: "0099"),
            "reference_value" => "0099",
            "verification_basis" => "official_registry_verified",
            "verified_by_id" => admin.id,
            "verified_at" => base_time.utc.iso8601
          }
        }
      )
      expect {
        RosterImports::IndividualEraser.call(
          event: event, privacy_request_id: bad_binding_case.id,
          reference_type: "member_id", reference_value: "0099", actor: admin
        )
      }.to raise_error(RosterImports::IndividualEraser::Error) { |e| expect(e.code).to eq("invalid_subject_binding") }

      # Active legal hold blocks erasure even for an unambiguous verified match
      other_clean_case = PrivacyRequest.create!(
        kind: "deletion", status: "verified", user: other_user,
        requester_email: other_user.email, verified_emails: [other_user.email],
        verified_at: base_time, verified_by: admin
      )
      bind_official_case("0099", privacy_case: other_clean_case)
      hold = LegalHold.place!(scope_type: "buyer_email", scope_value: "other@example.test", reason: "Synthetic hold blocking erasure", actor: admin)
      expect {
        RosterImports::IndividualEraser.call(
          event: event, privacy_request_id: other_clean_case.id,
          reference_type: "member_id", reference_value: "0099", actor: admin
        )
      }.to raise_error(RosterImports::IndividualEraser::Error) { |e|
        expect(e.code).to eq("legal_hold")
        expect(e.status).to eq(:conflict)
      }
      hold.release!(actor: admin)

      expect(preview.rows.count).to eq(1)
    end

    it "distinguishes absent, suppressed, and unknown contacts across discard, purge, erasure, inactive discard, and restore replay" do
      # 1. Mixed preview: ready row + excluded row with suppressed contact + excluded no-email row + invalid-email row
      mixed_csv = <<~CSV
        Name,Email,MemberID,Status
        Included Athlete,included@example.test,M100,Confirmed
        Excluded Contact,excluded-contact@example.test,M101,Cancelled
        Excluded NoEmail,,M102,Cancelled
        Invalid Email Athlete,bad-contact@localhost,M103,Confirmed
        No Email Athlete,,M104,Confirmed
      CSV
      mixed_preview = build_preview(
        target_event: event,
        csv: mixed_csv,
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2", status_column: "3" },
        accepted_statuses: ["Confirmed"]
      )

      rows_by_num = mixed_preview.rows.order(:row_number).index_by(&:row_number)
      expect(rows_by_num[1]).to have_attributes(email: "included@example.test", contact_hold_state: "present", contact_hold_digest: nil)
      expect(rows_by_num[2]).to have_attributes(email: nil, contact_hold_state: "suppressed")
      expect(rows_by_num[2].contact_hold_digest).to eq(
        RosterImports::AliasDigest.contact_hold_email(event_id: event.id, raw_value: "excluded-contact@example.test")
      )
      expect(rows_by_num[3]).to have_attributes(email: nil, contact_hold_state: "absent", contact_hold_digest: nil)
      expect(rows_by_num[4]).to have_attributes(email: nil, contact_hold_state: "suppressed")
      expect(rows_by_num[4].contact_hold_digest).to eq(
        RosterImports::AliasDigest.contact_hold_email(event_id: event.id, raw_value: "bad-contact@localhost")
      )
      expect(rows_by_num[5]).to have_attributes(email: nil, contact_hold_state: "absent", contact_hold_digest: nil)

      # Verify raw suppressed emails are never stored in DB columns
      raw_emails = ActiveRecord::Base.connection.select_values(
        "SELECT email FROM roster_import_rows WHERE roster_import_preview_id = #{mixed_preview.id} AND row_number IN (2, 3, 4, 5)"
      )
      expect(raw_emails).to all(be_nil)

      # 2. Unrelated cross-tenant buyer_email hold MUST NOT block no-email erasure, discard, or purge
      unrelated_hold = LegalHold.place!(
        scope_type: "buyer_email",
        scope_value: "cross-tenant-unrelated@other-org.test",
        reason: "Unrelated buyer email hold on another tenant",
        actor: admin
      )

      expect(RosterImports::LegalHoldGuard.preview_held?(organization: organization, event: event, preview: mixed_preview)).to be(false)

      # Exact no-email erasure (email column mapped and blank -> contact_hold_state: absent) succeeds under unrelated cross-tenant hold
      mapped_blank_email_preview = build_preview(
        target_event: event,
        csv: "Name,Email,MemberID\nNo Email Athlete,,M200\n",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2" }
      )
      expect(mapped_blank_email_preview.rows.first).to have_attributes(email: nil, contact_hold_state: "absent", contact_hold_digest: nil)

      # Unmapped email column (email_column omitted) records contact_hold_state: unknown (conservatively held under any buyer_email hold)
      unmapped_email_col_preview = build_preview(
        target_event: event,
        csv: "Name,MemberID\nNo Col Athlete,M201\n",
        mapping: { name_mode: "full", full_name_column: "0", member_id_column: "1" }
      )
      expect(unmapped_email_col_preview.rows.first).to have_attributes(email: nil, contact_hold_state: "unknown", contact_hold_digest: nil)
      expect(RosterImports::LegalHoldGuard.preview_held?(organization: organization, event: event, preview: unmapped_email_col_preview)).to be(true)

      no_email_case = PrivacyRequest.create!(
        kind: "deletion", status: "verified", user: guardian,
        requester_email: guardian.email, verified_emails: [guardian.email],
        verified_at: base_time, verified_by: admin
      )
      bind_privacy_case(
        privacy_request: no_email_case, target_event: event,
        reference_type: "member_id", reference_value: "M200",
        verification_basis: "official_registry_verified"
      )
      m200_row_id = mapped_blank_email_preview.rows.first.id
      m201_row_id = unmapped_email_col_preview.rows.first.id
      erased_no_col = RosterImports::IndividualEraser.call(
        event: event, privacy_request_id: no_email_case.id,
        reference_type: "member_id", reference_value: "M200", actor: admin
      )
      expect(erased_no_col.erased_row_count).to eq(1)
      expect(mapped_blank_email_preview.rows.reload.map(&:id)).not_to include(m200_row_id)
      expect(unmapped_email_col_preview.rows.reload.map(&:id)).to eq([m201_row_id])
      # Never audit raw contacts or keyed contact_hold_digest
      erasure_audits = AuditLog.where(action: "roster_import.staged_rows_erased").pluck(:metadata).to_json
      expect(erasure_audits).not_to include("contact_hold_digest", "excluded-contact@example.test", "bad-contact@localhost")

      # 3. Same-email hold matching suppressed excluded contact blocks discard, purge, and individual erasure
      excluded_hold = LegalHold.place!(
        scope_type: "buyer_email",
        scope_value: "excluded-contact@example.test",
        reason: "Exact hold on suppressed excluded contact",
        actor: admin
      )
      expect {
        RosterImports::PreviewDiscarder.call(
          organization: organization, event: event, preview: mixed_preview, actor: owner, at: base_time + 1.hour
        )
      }.to raise_error(RosterImports::PreviewDiscarder::Error) do |error|
        expect(error.code).to eq("legal_hold")
        expect(error.message).not_to include("excluded-contact@example.test", "buyer_email", "unknown")
      end

      purge_held = RosterImports::Purger.call(event_id: event.id, at: base_time + 73.hours, dry_run: false)
      expect(purge_held.deferred_scopes).to include(include(preview_id: mixed_preview.id, reason_code: "legal_hold"))
      expect(mixed_preview.reload.rows.count).to eq(5)

      excluded_case = PrivacyRequest.create!(
        kind: "deletion", status: "verified", user: guardian,
        requester_email: guardian.email, verified_emails: [guardian.email],
        verified_at: base_time, verified_by: admin
      )
      bind_privacy_case(
        privacy_request: excluded_case, target_event: event,
        reference_type: "member_id", reference_value: "M101",
        verification_basis: "official_registry_verified"
      )
      expect {
        RosterImports::IndividualEraser.call(
          event: event, privacy_request_id: excluded_case.id,
          reference_type: "member_id", reference_value: "M101", actor: admin
        )
      }.to raise_error(RosterImports::IndividualEraser::Error) { |e| expect(e.code).to eq("legal_hold") }

      # 4. Inactive discard evaluates preview_not_active BEFORE legal hold (no global oracle on inactive previews)
      expect {
        RosterImports::PreviewDiscarder.call(
          organization: organization, event: event, preview: mixed_preview, actor: owner, at: base_time + 73.hours
        )
      }.to raise_error(RosterImports::PreviewDiscarder::Error) { |e| expect(e.code).to eq("preview_not_active") }

      # Releasing matching excluded hold while unrelated cross-tenant hold remains allows erasing excluded row and discarding/purging!
      excluded_hold.release!(actor: admin)
      excluded_erasure = RosterImports::IndividualEraser.call(
        event: event, privacy_request_id: excluded_case.id,
        reference_type: "member_id", reference_value: "M101", actor: admin
      )
      expect(excluded_erasure.erased_row_count).to eq(1)

      # 5. Historical unknown row conservatively held while unrelated buyer_email hold exists, unblocked after release
      unknown_preview = build_preview(
        target_event: event,
        csv: "Name,MemberID\nHistorical Athlete,M300\n",
        mapping: { name_mode: "full", full_name_column: "0", member_id_column: "1" }
      )
      unknown_preview.rows.update_all(email: nil, contact_hold_state: "unknown", contact_hold_digest: nil)
      expect {
        RosterImports::PreviewDiscarder.call(
          organization: organization, event: event, preview: unknown_preview, actor: owner, at: base_time + 1.hour
        )
      }.to raise_error(RosterImports::PreviewDiscarder::Error) do |error|
        expect(error.code).to eq("legal_hold")
        expect(error.message).not_to include("cross-tenant-unrelated@other-org.test", "unknown")
      end

      # 6. Restore replay: verified committed no-email & excluded erasures replay cleanly under unrelated hold,
      #    while authentic related holds (suppressed contact match, case email, or event/org/user/order hold) refuse!
      restore_preview = build_preview(
        target_event: event,
        csv: "Name,Email,MemberID,Status\nRestore NoEmail,,M400,Confirmed\nRestore Excluded,restore-excluded@example.test,M401,Cancelled\n",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2", status_column: "3" },
        accepted_statuses: ["Confirmed"]
      )
      no_email_restore_row = restore_preview.rows.find_by!(row_number: 1)
      excluded_restore_row = restore_preview.rows.find_by!(row_number: 2)

      restore_no_email_case = PrivacyRequest.create!(
        kind: "deletion", status: "verified", user: guardian,
        requester_email: guardian.email, verified_emails: [guardian.email],
        verified_at: base_time, verified_by: admin
      )
      restore_solo_user = create(:user, email: "restore-solo@example.test")
      restore_excluded_case = PrivacyRequest.create!(
        kind: "deletion", status: "verified", user: restore_solo_user,
        requester_email: restore_solo_user.email, verified_emails: [restore_solo_user.email],
        verified_at: base_time, verified_by: admin
      )

      no_email_evidence = [{
        erasure_operation_id: SecureRandom.uuid,
        organization_id: organization.id,
        event_id: event.id,
        privacy_request_id: restore_no_email_case.id,
        erased_row_ids: [no_email_restore_row.id],
        invalidated_preview_ids: [restore_preview.id]
      }]
      excluded_evidence = [{
        erasure_operation_id: SecureRandom.uuid,
        organization_id: organization.id,
        event_id: event.id,
        privacy_request_id: restore_excluded_case.id,
        erased_row_ids: [excluded_restore_row.id],
        invalidated_preview_ids: [restore_preview.id]
      }]

      allow(ENV).to receive(:[]).with("ROSTER_IMPORT_INTAKE_ENABLED").and_return("false")
      allow(ENV).to receive(:[]).with("ROSTER_IMPORT_PURGE_ENABLED").and_return("false")
      db_name = ActiveRecord::Base.connection.select_value("SELECT current_database()")

      # Unrelated cross-tenant hold does NOT block restore replay of verified no-email erasure
      expect(RosterImports::RestoreReconciliation.replay!(no_email_evidence, expected_database: db_name)).to eq(1)
      expect(RosterImportRow.exists?(no_email_restore_row.id)).to be(false)

      # Missing privacy request in restored database stops replay even when row has no email/contact hold state
      missing_case_row = restore_preview.rows.create!(
        event: event,
        row_number: 99,
        outcome: "review",
        reason_code: "missing_email",
        display_name: "Missing Case Subject",
        email: nil,
        email_choice: "needs_resolution",
        contact_hold_state: "absent",
        source_scope: "gi"
      )
      missing_case_evidence = [{
        erasure_operation_id: SecureRandom.uuid,
        organization_id: organization.id,
        event_id: event.id,
        privacy_request_id: PrivacyRequest.maximum(:id).to_i + 9999,
        erased_row_ids: [missing_case_row.id],
        invalidated_preview_ids: [restore_preview.id]
      }]
      expect {
        RosterImports::RestoreReconciliation.replay!(missing_case_evidence, expected_database: db_name)
      }.to raise_error(RosterImports::RestoreReconciliation::Error, /verified deletion privacy request/)
      expect(RosterImportRow.exists?(missing_case_row.id)).to be(true)
      missing_case_row.destroy!

      # Authentic hold on suppressed excluded email DOES block restore replay
      authentic_hold = LegalHold.place!(
        scope_type: "buyer_email",
        scope_value: "restore-excluded@example.test",
        reason: "Authentic hold on restored suppressed contact",
        actor: admin
      )
      expect {
        RosterImports::RestoreReconciliation.replay!(excluded_evidence, expected_database: db_name)
      }.to raise_error(RosterImports::RestoreReconciliation::Error, /active hold/)
      expect(RosterImportRow.exists?(excluded_restore_row.id)).to be(true)

      # Authentic hold on privacy case email ALSO blocks restore replay
      authentic_hold.release!(actor: admin)
      case_email_hold = LegalHold.place!(
        scope_type: "buyer_email",
        scope_value: restore_solo_user.email,
        reason: "Authentic hold on privacy case verified email",
        actor: admin
      )
      expect {
        RosterImports::RestoreReconciliation.replay!(excluded_evidence, expected_database: db_name)
      }.to raise_error(RosterImports::RestoreReconciliation::Error, /active hold/)
      case_email_hold.release!(actor: admin)

      # Once authentic holds are released (even while unrelated cross-tenant hold stays active), replay succeeds!
      expect(RosterImports::RestoreReconciliation.replay!(excluded_evidence, expected_database: db_name)).to eq(1)
      expect(RosterImportRow.exists?(excluded_restore_row.id)).to be(false)

      # Release unrelated hold and confirm historical unknown preview can now be discarded
      unrelated_hold.release!(actor: admin)
      allow(ENV).to receive(:[]).with("ROSTER_IMPORT_INTAKE_ENABLED").and_return("true")
      expect(
        RosterImports::PreviewDiscarder.call(
          organization: organization, event: event, preview: unknown_preview, actor: owner, at: base_time + 1.hour
        ).status
      ).to eq("invalidated")
    end

    it "prevents suppressed-contact (invalid_email) rows from establishing new alias links even after issue_without_email, while preserving corroborated and legitimate no-email erasures" do
      full_mapping = {
        name_mode: "full",
        full_name_column: "0",
        email_column: "1",
        member_id_column: "2",
        registration_number_column: "3"
      }

      # 1. Suppressed-contact M1+G2 row (invalid_email) MUST NOT expand erasure to an unrelated G2-only no-email row
      bad_email_preview = build_preview(
        target_event: event,
        csv: "Full Name,Email,Member ID,Registration Number\n" \
             "Shared Name,wrong-person:bad@example.test,M-SUPP-1,G-OTHER-2\n",
        source_scope: "gi",
        mapping: full_mapping
      )
      other_reg_preview = build_preview(
        target_event: event,
        csv: "Full Name,Email,Member ID,Registration Number\n" \
             "Shared Name,,,G-OTHER-2\n",
        source_scope: "gi",
        mapping: full_mapping
      )

      supp_case = PrivacyRequest.create!(
        kind: :deletion, status: :verified, user: solo_athlete,
        requester_email: solo_athlete.email, verified_emails: [solo_athlete.email],
        verified_at: base_time,
        result: {
          "roster_subject_binding" => RosterImports::IndividualEraser.build_subject_binding(
            event: event,
            reference_type: "member_id",
            reference_value: "M-SUPP-1",
            verified_by: admin,
            verification_basis: "official_registry_verified",
            verified_at: base_time
          )
        }
      )

      expect {
        RosterImports::IndividualEraser.call(
          event: event,
          privacy_request_id: supp_case.id,
          reference_type: "member_id",
          reference_value: "M-SUPP-1",
          actor: admin
        )
      }.to raise_error(RosterImports::IndividualEraser::Error) { |e|
        expect(e.code).to eq("conflicting_alias_group")
      }
      expect(bad_email_preview.rows.count).to eq(1)
      expect(other_reg_preview.rows.count).to eq(1)

      # Even after selecting issue_without_email (outcome becomes ready), contact_hold_state stays suppressed and MUST still refuse
      RosterImports::EmailChoiceUpdater.call(
        organization: organization,
        event: event,
        preview: bad_email_preview,
        actor: owner,
        row_ids: [bad_email_preview.rows.first.id],
        choice: "issue_without_email",
        at: base_time + 1.minute
      )
      expect(bad_email_preview.rows.first.reload.outcome).to eq("ready")
      expect(bad_email_preview.rows.first.contact_hold_state).to eq("suppressed")

      expect {
        RosterImports::IndividualEraser.call(
          event: event,
          privacy_request_id: supp_case.id,
          reference_type: "member_id",
          reference_value: "M-SUPP-1",
          actor: admin
        )
      }.to raise_error(RosterImports::IndividualEraser::Error) { |e|
        expect(e.code).to eq("conflicting_alias_group")
      }
      expect(other_reg_preview.rows.count).to eq(1)

      # 2. Independent corroboration from a clean valid-email row allows erasing all three rows together
      corroborating_preview = build_preview(
        target_event: event,
        csv: "Full Name,Email,Member ID,Registration Number\n" \
             "Shared Name,#{solo_athlete.email},M-SUPP-1,G-OTHER-2\n",
        source_scope: "gi",
        mapping: full_mapping
      )
      corroborated_result = RosterImports::IndividualEraser.call(
        event: event,
        privacy_request_id: supp_case.id,
        reference_type: "member_id",
        reference_value: "M-SUPP-1",
        actor: admin
      )
      expect(corroborated_result.erased_row_count).to eq(3)
      expect(bad_email_preview.rows.count).to eq(0)
      expect(other_reg_preview.rows.count).to eq(0)
      expect(corroborating_preview.rows.count).to eq(0)

      # 3. Legitimate no-email subject (contact_hold_state: absent) still links M+G and erases cleanly
      no_email_pair_preview = build_preview(
        target_event: event,
        csv: "Full Name,Email,Member ID,Registration Number\n" \
             "No Email Athlete,,M-ABSENT-1,G-ABSENT-1\n",
        source_scope: "gi",
        mapping: full_mapping
      )
      no_email_reg_preview = build_preview(
        target_event: event,
        csv: "Full Name,Email,Member ID,Registration Number\n" \
             "No Email Athlete,,,G-ABSENT-1\n",
        source_scope: "gi",
        mapping: full_mapping
      )
      absent_case = PrivacyRequest.create!(
        kind: :deletion, status: :verified, user: guardian,
        requester_email: guardian.email, verified_emails: [guardian.email],
        verified_at: base_time,
        result: {
          "roster_subject_binding" => RosterImports::IndividualEraser.build_subject_binding(
            event: event,
            reference_type: "member_id",
            reference_value: "M-ABSENT-1",
            verified_by: admin,
            verification_basis: "guardian_authority_verified",
            verified_at: base_time
          )
        }
      )
      absent_result = RosterImports::IndividualEraser.call(
        event: event,
        privacy_request_id: absent_case.id,
        reference_type: "member_id",
        reference_value: "M-ABSENT-1",
        actor: admin
      )
      expect(absent_result.erased_row_count).to eq(2)
      expect(no_email_pair_preview.rows.count).to eq(0)
      expect(no_email_reg_preview.rows.count).to eq(0)

      # 4. Exercises contact_hold_state independently of reason_code: invalid_email via repeated/duplicate_member_id + malformed email
      repeated_suppressed_preview = build_preview(
        target_event: event,
        csv: "Full Name,Email,Member ID,Registration Number\n" \
             "Shared Repeated,,M-REP-1,\n" \
             "Shared Repeated,bad:email@example.test,M-REP-1,G-REP-2\n",
        source_scope: "gi",
        mapping: full_mapping
      )
      repeated_row = repeated_suppressed_preview.rows.order(:row_number).last
      expect(repeated_row).to have_attributes(
        outcome: "repeated",
        reason_code: "duplicate_member_id",
        contact_hold_state: "suppressed"
      )
      separate_g2_preview = build_preview(
        target_event: event,
        csv: "Full Name,Email,Member ID,Registration Number\n" \
             "Shared Repeated,,,G-REP-2\n",
        source_scope: "gi",
        mapping: full_mapping
      )
      rep_case = PrivacyRequest.create!(
        kind: :deletion, status: :verified, user: solo_athlete,
        requester_email: solo_athlete.email, verified_emails: [solo_athlete.email],
        verified_at: base_time,
        result: {
          "roster_subject_binding" => RosterImports::IndividualEraser.build_subject_binding(
            event: event,
            reference_type: "member_id",
            reference_value: "M-REP-1",
            verified_by: admin,
            verification_basis: "official_registry_verified",
            verified_at: base_time
          )
        }
      )
      rep_previews = [repeated_suppressed_preview, separate_g2_preview]
      rep_row_ids = rep_previews.map { |preview| preview.rows.ids }
      expect {
        RosterImports::IndividualEraser.call(
          event: event,
          privacy_request_id: rep_case.id,
          reference_type: "member_id",
          reference_value: "M-REP-1",
          actor: admin
        )
      }.to raise_error(RosterImports::IndividualEraser::Error) { |e|
        expect(e.code).to eq("conflicting_alias_group")
      }
      expect(rep_previews.map { |preview| preview.reload.rows.ids }).to eq(rep_row_ids)

      # 5. Unmapped email column produces contact_hold_state: unknown and MUST NOT establish a new M+G alias link
      unmapped_pair_preview = build_preview(
        target_event: event,
        csv: "Full Name,Email,Member ID,Registration Number\n" \
             "Unmapped Alias,real-person@example.test,M-UNMAP-ALIAS,G-UNMAP-ALIAS\n",
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", member_id_column: "2", registration_number_column: "3" }
      )
      expect(unmapped_pair_preview.rows.first.contact_hold_state).to eq("unknown")
      unmapped_reg_only_preview = build_preview(
        target_event: event,
        csv: "Full Name,Email,Member ID,Registration Number\n" \
             "Unmapped Alias,,,G-UNMAP-ALIAS\n",
        source_scope: "gi",
        mapping: full_mapping
      )
      unmapped_case = PrivacyRequest.create!(
        kind: :deletion, status: :verified, user: solo_athlete,
        requester_email: solo_athlete.email, verified_emails: [solo_athlete.email],
        verified_at: base_time,
        result: {
          "roster_subject_binding" => RosterImports::IndividualEraser.build_subject_binding(
            event: event,
            reference_type: "member_id",
            reference_value: "M-UNMAP-ALIAS",
            verified_by: admin,
            verification_basis: "official_registry_verified",
            verified_at: base_time
          )
        }
      )
      unmapped_previews = [unmapped_pair_preview, unmapped_reg_only_preview]
      unmapped_row_ids = unmapped_previews.map { |preview| preview.rows.ids }
      expect {
        RosterImports::IndividualEraser.call(
          event: event,
          privacy_request_id: unmapped_case.id,
          reference_type: "member_id",
          reference_value: "M-UNMAP-ALIAS",
          actor: admin
        )
      }.to raise_error(RosterImports::IndividualEraser::Error) { |e|
        expect(e.code).to eq("conflicting_alias_group")
      }
      expect(unmapped_previews.map { |preview| preview.reload.rows.ids }).to eq(unmapped_row_ids)
    end

    it "erases an invalid row with a malformed status when its valid official member ID digest was retained" do
      tab_status_preview = build_preview(
        target_event: event,
        csv: "Full Name,Member ID,Status\nInvalid Status Subject,M-TAB-77,\"Con\tfirmed\"\n",
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", member_id_column: "1", status_column: "2" },
        accepted_statuses: ["Confirmed"]
      )
      expect(tab_status_preview.rows.first.outcome).to eq("invalid")
      expect(tab_status_preview.rows.first.display_name).to eq("Invalid Status Subject")

      tab_case = PrivacyRequest.create!(
        kind: :deletion, status: :verified, user: solo_athlete,
        requester_email: solo_athlete.email, verified_emails: [solo_athlete.email],
        verified_at: base_time,
        result: {
          "roster_subject_binding" => RosterImports::IndividualEraser.build_subject_binding(
            event: event,
            reference_type: "member_id",
            reference_value: "M-TAB-77",
            verified_by: admin,
            verification_basis: "official_registry_verified",
            verified_at: base_time
          )
        }
      )

      result = RosterImports::IndividualEraser.call(
        event: event,
        privacy_request_id: tab_case.id,
        reference_type: "member_id",
        reference_value: "M-TAB-77",
        actor: admin
      )
      expect(result.erased_row_count).to eq(1)
      expect(tab_status_preview.rows.count).to eq(0)
    end

    it "stops restore replay for a scrubbed deletion case unless independently verified hold selectors are supplied, and enforces holds against those selectors" do
      original_email = "scrubbed-subject@example.test"
      scrubbed_preview = build_preview(
        target_event: event,
        csv: "Full Name,Email,Member ID\nScrubbed No-Email Athlete,,M-SCRUB-1\n",
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2" }
      )
      scrubbed_row = scrubbed_preview.rows.first
      expect(scrubbed_row.contact_hold_state).to eq("absent")

      scrubbed_case = PrivacyRequest.create!(
        kind: :deletion,
        status: :completed,
        user: solo_athlete,
        requester_email: "deleted+request-999@privacy.invalid",
        verified_emails: [],
        verified_at: base_time
      )

      evidence = [{
        erasure_operation_id: SecureRandom.uuid,
        organization_id: organization.id,
        event_id: event.id,
        privacy_request_id: scrubbed_case.id,
        erased_row_ids: [scrubbed_row.id],
        invalidated_preview_ids: [scrubbed_preview.id]
      }]

      original_email_hold = LegalHold.place!(
        scope_type: "buyer_email",
        scope_value: original_email,
        reason: "Post-scrub hold on original address",
        actor: admin
      )

      allow(ENV).to receive(:[]).with("ROSTER_IMPORT_INTAKE_ENABLED").and_return("false")
      allow(ENV).to receive(:[]).with("ROSTER_IMPORT_PURGE_ENABLED").and_return("false")
      db_name = ActiveRecord::Base.connection.select_value("SELECT current_database()")

      # Without verified_hold_selectors, replay MUST fail closed rather than checking only the @privacy.invalid placeholder
      expect {
        RosterImports::RestoreReconciliation.replay!(evidence, expected_database: db_name)
      }.to raise_error(RosterImports::RestoreReconciliation::Error, /un-scrubbed hold selectors/)
      expect(RosterImportRow.exists?(scrubbed_row.id)).to be(true)

      # With verified_hold_selectors supplying the original address, the active hold blocks replay
      expect {
        RosterImports::RestoreReconciliation.replay!(
          evidence,
          expected_database: db_name,
          verified_hold_selectors: { scrubbed_case.id => [original_email] }
        )
      }.to raise_error(RosterImports::RestoreReconciliation::Error, /active hold/)
      expect(RosterImportRow.exists?(scrubbed_row.id)).to be(true)

      # Repeated normalized selector keys (integer and string forms of the same privacy_request_id)
      # must merge email lists rather than overwriting the first key's address.
      other_email = "other-selector@example.test"
      expect {
        RosterImports::RestoreReconciliation.replay!(
          evidence,
          expected_database: db_name,
          verified_hold_selectors: { scrubbed_case.id => [original_email], scrubbed_case.id.to_s => [other_email] }
        )
      }.to raise_error(RosterImports::RestoreReconciliation::Error, /active hold/)
      expect(RosterImportRow.exists?(scrubbed_row.id)).to be(true)

      # Single-key control with both addresses also blocks while original_email is held
      expect {
        RosterImports::RestoreReconciliation.replay!(
          evidence,
          expected_database: db_name,
          verified_hold_selectors: { scrubbed_case.id => [original_email, other_email] }
        )
      }.to raise_error(RosterImports::RestoreReconciliation::Error, /active hold/)
      expect(RosterImportRow.exists?(scrubbed_row.id)).to be(true)

      # Release original_email hold and place a hold on other_email to prove the second key's address also reaches the hold check
      original_email_hold.release!(actor: admin)
      other_email_hold = LegalHold.place!(
        scope_type: "buyer_email",
        scope_value: other_email,
        reason: "Post-scrub hold on second merged selector address",
        actor: admin
      )
      expect {
        RosterImports::RestoreReconciliation.replay!(
          evidence,
          expected_database: db_name,
          verified_hold_selectors: { scrubbed_case.id => [original_email], scrubbed_case.id.to_s => [other_email] }
        )
      }.to raise_error(RosterImports::RestoreReconciliation::Error, /active hold/)
      expect(RosterImportRow.exists?(scrubbed_row.id)).to be(true)

      # Once all holds are released, replay with verified_hold_selectors succeeds
      other_email_hold.release!(actor: admin)
      expect(
        RosterImports::RestoreReconciliation.replay!(
          evidence,
          expected_database: db_name,
          verified_hold_selectors: { scrubbed_case.id => [original_email], scrubbed_case.id.to_s => [other_email] }
        )
      ).to eq(1)
      expect(RosterImportRow.exists?(scrubbed_row.id)).to be(false)
    end
  end
end
