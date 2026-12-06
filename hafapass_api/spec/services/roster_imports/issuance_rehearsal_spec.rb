# frozen_string_literal: true

require "rails_helper"
require "tempfile"

RSpec.describe "RosterImports 1,000-row issuance rehearsal, repeat detection, and pause/resume" do
  let(:organization) { create(:organization) }
  let(:owner) { create(:user) }
  let!(:owner_membership) { create(:organization_membership, organization: organization, user: owner, role: :owner, status: :active) }
  let(:event) do
    create(
      :event,
      organization: organization,
      title: "Copa de Marianas 2027",
      status: :published,
      max_capacity: 2000,
      starts_at: 10.days.from_now,
      ends_at: 10.days.from_now + 10.hours
    )
  end
  let(:athlete_type) do
    create(
      :ticket_type,
      event: event,
      name: "Athlete Comp Pass",
      price_cents: 0,
      quantity_available: 1200,
      visibility: :hidden,
      is_pass: false,
      max_per_buyer: nil
    )
  end
  let(:bulk_hold) do
    InventoryAllocation.create!(
      ticket_type: athlete_type,
      name: "Copa Athlete Bulk Hold",
      purpose: "comps",
      quantity: 1000
    )
  end
  let(:late_hold) do
    InventoryAllocation.create!(
      ticket_type: athlete_type,
      name: "Copa Athlete Late/Door Hold",
      purpose: "comps",
      quantity: 200
    )
  end
  let!(:roster_config) do
    RosterImports::ConfigurationManager.configure!(
      organization: organization,
      event: event,
      actor: owner,
      ticket_type_id: athlete_type.id,
      bulk_inventory_allocation_id: bulk_hold.id,
      late_inventory_allocation_id: late_hold.id
    )
  end

  def build_upload(content, filename: "synthetic_1000.csv")
    tf = Tempfile.new(["roster-a102", ".csv"])
    tf.binmode
    tf.write(content)
    tf.rewind
    ActionDispatch::Http::UploadedFile.new(tempfile: tf, filename: filename, type: "text/csv")
  end

  let(:standard_mapping) do
    {
      name_mode: "full",
      full_name_column: "0",
      email_column: "1",
      member_id_column: "2",
      registration_number_column: "3",
      status_column: "4",
      academy_column: "5",
      division_column: "6"
    }
  end

  describe "1,000-row synthetic rehearsal" do
    it "issues 920 complimentary tickets (900 held, 20 no-email), emits zero deliveries/jobs, records lock metrics, and marks re-upload Already issued with zero new draws" do
      lines = ["Full Name,Email,Member ID,Reg #,Status,Academy,Division"]

      # 900 eligible distinct people with valid email
      (1..900).each do |i|
        id_str = format("%06d", i)
        name = case i % 3
        when 0 then "田中 太郎 #{id_str}"
        when 1 then "José María #{id_str}"
        else "Athlete #{id_str}"
        end
        lines << "#{name},athlete#{i}@example.test,#{id_str},G#{id_str},Confirmed,Guam BJJ,Adult Gi"
      end

      # 20 eligible distinct people with missing email (will be explicitly marked issue_without_email)
      (901..920).each do |i|
        id_str = format("%06d", i)
        lines << "NoEmail Athlete #{id_str},,#{id_str},G#{id_str},Confirmed,Saipan BJJ,Masters Gi"
      end

      # 60 verified within-file repeats (same Member ID + Reg # as rows 1..60)
      (1..60).each do |i|
        id_str = format("%06d", i)
        lines << "Repeat Athlete #{id_str},repeat#{i}@example.test,#{id_str},G#{id_str},Confirmed,Guam BJJ,Absolute"
      end

      # 10 excluded status rows
      (1..10).each do |i|
        id_str = format("%06d", 3000 + i)
        lines << "Excluded #{id_str},ex#{i}@example.test,#{id_str},G#{id_str},Withdrawn,Guam BJJ,Adult Gi"
      end

      # 10 unresolved review rows (5 invalid email + 3 name/email clue + 2 conflicting aliases)
      (1..5).each do |i|
        id_str = format("%06d", 4000 + i)
        lines << "BadEmail #{id_str},not-an-email-#{i},#{id_str},G#{id_str},Confirmed,Guam BJJ,Adult Gi"
      end
      (1..3).each do |i|
        orig_id = format("%06d", 800 + i)
        new_id = format("%06d", 5000 + i)
        orig_name = case (800 + i) % 3
        when 0 then "田中 太郎 #{orig_id}"
        when 1 then "José María #{orig_id}"
        else "Athlete #{orig_id}"
        end
        lines << "#{orig_name},athlete#{800 + i}@example.test,#{new_id},G#{new_id},Confirmed,Guam BJJ,Adult Gi"
      end
      lines << "Conflict A,conflicta@example.test,009001,G009001,Confirmed,Guam BJJ,Adult Gi"
      lines << "Conflict B,conflictb@example.test,009002,G009001,Confirmed,Guam BJJ,Adult Gi"

      expect(lines.size - 1).to eq(1000)
      csv = "\xEF\xBB\xBF".b + lines.join("\n").b

      preview = RosterImports::PreviewBuilder.call(
        organization: organization,
        event: event,
        actor: owner,
        uploaded_file: build_upload(csv),
        source_scope: "gi",
        mapping: standard_mapping,
        accepted_statuses: ["Confirmed"]
      )
      expect(preview.total_rows).to eq(1000)
      expect(preview.ready_count).to eq(900)
      expect(preview.repeated_count).to eq(60)
      expect(preview.excluded_count).to eq(10)
      expect(preview.review_count).to eq(30)

      # Explicitly approve the 20 missing-email rows as issue_without_email
      no_email_ids = preview.rows.where(reason_code: "missing_email").pluck(:id)
      expect(no_email_ids.size).to eq(20)
      RosterImports::EmailChoiceUpdater.call(
        organization: organization,
        event: event,
        preview: preview,
        actor: owner,
        row_ids: no_email_ids,
        choice: "issue_without_email"
      )
      preview.reload
      expect(preview.ready_count).to eq(920)
      expect(preview.no_email_count).to eq(20)
      expect(preview.review_count).to eq(10)

      # Start and execute bulk commit run
      started = RosterImports::CommitStarter.call(
        organization: organization,
        event: event,
        preview: preview,
        actor: owner,
        idempotency_key: "rehearsal-1000-v1",
        expected_revision: preview.revision,
        enqueue: false
      )
      expect(started.replayed).to be(false)

      ActiveJob::Base.queue_adapter.enqueued_jobs.clear
      rehearsal_started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      RosterImports::CommitWorker.call(run_id: started.run.id)
      rehearsal_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - rehearsal_started) * 1000).round(1)

      run = started.run.reload
      expect(run.status).to eq("completed")
      expect(run.total_eligible_rows).to eq(920)
      expect(run.processed_count).to eq(920)
      expect(run.issued_count).to eq(920)
      expect(run.already_issued_count).to eq(0)
      expect(run.failed_count).to eq(0)
      expect(run.held_confirmation_count).to eq(900)
      expect(run.no_email_count).to eq(20)

      # Inventory & tickets invariants
      expect(bulk_hold.reload.issued_quantity).to eq(920)
      expect(bulk_hold.remaining_quantity).to eq(80)
      expect(late_hold.reload.issued_quantity).to eq(0)
      expect(event.tickets.count).to eq(920)
      expect(event.orders.count).to eq(920)
      expect(RosterParticipant.where(event: event, issuance_status: "issued").count).to eq(920)
      expect(RosterParticipantTicket.where(event: event, confirmation_state: "held").count).to eq(900)
      expect(RosterParticipantTicket.where(event: event, confirmation_state: "no_email").count).to eq(20)

      # Zero confirmation deliveries or confirmation jobs before a1.03
      expect(MessageDelivery.count).to eq(0)
      enqueued_classes = ActiveJob::Base.queue_adapter.enqueued_jobs.map { |j| j[:job].name }
      expect(enqueued_classes).not_to include("MessageDeliveryJob")

      # No-email tickets keep attendee_email and holder_email nil
      no_email_tickets = Ticket.where(
        id: RosterParticipantTicket.where(event: event, email_intent: "no_email").select(:ticket_id)
      )
      expect(no_email_tickets.count).to eq(20)
      expect(no_email_tickets.where.not(attendee_email: nil).count).to eq(0)
      expect(no_email_tickets.where.not(holder_email: nil).count).to eq(0)

      # Rehearsal lock metrics recorded
      expect(run.metrics["event_lock_max_ms"]).to be_a(Numeric)
      expect(run.metrics["event_lock_p95_ms"]).to be_a(Numeric)
      expect(run.metrics["lock_retry_count"]).to eq(0)
      Rails.logger.info(
        "[A1.02 1000-ROW REHEARSAL] elapsed_ms=#{rehearsal_ms} " \
        "event_lock_max_ms=#{run.metrics['event_lock_max_ms']} " \
        "event_lock_p95_ms=#{run.metrics['event_lock_p95_ms']} " \
        "lock_retry_count=#{run.metrics['lock_retry_count']}"
      )

      # Re-upload the same CSV -> all 920 eligible rows classify as Already issued with ZERO new draws
      reupload = RosterImports::PreviewBuilder.call(
        organization: organization,
        event: event,
        actor: owner,
        uploaded_file: build_upload(csv, filename: "reupload_1000.csv"),
        source_scope: "gi",
        mapping: standard_mapping,
        accepted_statuses: ["Confirmed"]
      )
      expect(reupload.already_issued_count).to eq(920)
      expect(reupload.ready_count).to eq(0)
      expect(reupload.repeated_count).to eq(60)
      expect(reupload.excluded_count).to eq(10)
      expect(reupload.review_count).to eq(10)
      expect(bulk_hold.reload.issued_quantity).to eq(920)
    end
  end

  describe "repeat detection edge cases across imports, corrected addresses, shared names, and voids" do
    let(:simple_mapping) do
      {
        name_mode: "full",
        full_name_column: "0",
        email_column: "1",
        member_id_column: "2",
        registration_number_column: "3"
      }
    end

    def preview_and_commit!(csv, source_scope:, key:)
      preview = RosterImports::PreviewBuilder.call(
        organization: organization,
        event: event,
        actor: owner,
        uploaded_file: build_upload(csv),
        source_scope: source_scope,
        mapping: simple_mapping,
        eligible_only_confirmed: true
      )
      return [preview, nil] if preview.ready_count.zero?

      started = RosterImports::CommitStarter.call(
        organization: organization,
        event: event,
        preview: preview,
        actor: owner,
        idempotency_key: key,
        expected_revision: preview.revision,
        enqueue: false
      )
      RosterImports::CommitWorker.call(run_id: started.run.id)
      [preview, started.run.reload]
    end

    it "handles cross-source IDs, later Member ID enrichment, corrected CSV address, two distinct people sharing name & address, and voided matches" do
      # Initial Gi CSV:
      # - Alice: Member ID + Gi Reg #
      # - Bob: Gi Reg # ONLY (no Member ID yet)
      # - John Sr: Member ID 0003 + shared family email
      # - Voided Athlete: Member ID 0004
      gi_csv = <<~CSV
        Full Name,Email,Member ID,Reg #
        Alice Cruz,alice.old@example.test,0001,G100
        Bob Reyes,bob@example.test,,G200
        John Santos,family@example.test,0003,G300
        Voided Athlete,voided@example.test,0004,G400
      CSV
      _p1, run1 = preview_and_commit!(gi_csv, source_scope: "gi", key: "edge-1")
      expect(run1.issued_count).to eq(4)
      expect(bulk_hold.reload.issued_quantity).to eq(4)

      # Void "Voided Athlete" via FreeTicketCancellation (owner has :refund permission)
      voided_participant = RosterParticipant.find_by!(
        id: RosterParticipantAlias.find_by!(
          event: event,
          alias_kind: "member_id",
          alias_digest: RosterImports::AliasDigest.member_id(event_id: event.id, raw_value: "0004")
        ).roster_participant_id
      )
      Commerce::FreeTicketCancellation.call(
        order: voided_participant.active_order,
        tickets: [voided_participant.active_ticket],
        actor: owner,
        reason: "Withdrawn athlete",
        idempotency_key: "rehearsal-void-1",
        enforce_refund_permission: true
      )
      expect(voided_participant.reload.issuance_status).to eq("voided")

      # 1. Cross-source No-Gi CSV for Alice (same Member ID 0001, brand new No-Gi Reg NG100, corrected email)
      nogi_csv = <<~CSV
        Full Name,Email,Member ID,Reg #
        Alice Cruz,alice.new@example.test,0001,NG100
      CSV
      p_nogi, _r = preview_and_commit!(nogi_csv, source_scope: "no_gi", key: "edge-nogi")
      expect(p_nogi.already_issued_count).to eq(1)
      expect(p_nogi.ready_count).to eq(0)
      expect(bulk_hold.reload.issued_quantity).to eq(4)

      # 2. Follow-up Gi CSV:
      # - Alice with corrected email -> already_issued
      # - Bob now carrying his later Member ID 0002 alongside Gi Reg G200 -> already_issued
      # - John Jr: SAME name & SAME family email as John Sr, DIFFERENT Member ID 0005 -> ready (distinct person!)
      # - Voided Athlete -> review (previously_voided), ZERO new draws!
      followup_gi_csv = <<~CSV
        Full Name,Email,Member ID,Reg #
        Alice Cruz,alice.corrected@example.test,0001,G100
        Bob Reyes,bob@example.test,0002,G200
        John Santos,family@example.test,0005,G500
        Voided Athlete,voided@example.test,0004,G400
      CSV
      p2, run2 = preview_and_commit!(followup_gi_csv, source_scope: "gi", key: "edge-2")
      rows2 = p2.rows.order(:row_number).to_a
      expect(rows2[0].outcome).to eq("already_issued")
      expect(rows2[1].outcome).to eq("already_issued")
      expect(rows2[2].outcome).to eq("ready") # John Jr with distinct Member ID 0005!
      expect(rows2[3].outcome).to eq("review")
      expect(rows2[3].reason_code).to eq("previously_voided")

      expect(run2.issued_count).to eq(1) # ONLY John Jr was issued
      expect(bulk_hold.reload.issued_quantity).to eq(5)
      expect(RosterParticipant.where(event: event, issuance_status: "issued").count).to eq(4) # Alice, Bob, John Sr, John Jr
    end
  end

  describe "mid-flight pause and resume" do
    it "pauses cleanly while keeping already-issued tickets valid, then resumes to finish remaining rows with zero duplicates" do
      csv = <<~CSV
        Full Name,Email,Member ID,Reg #
        Athlete One,one@example.test,0011,G011
        Athlete Two,two@example.test,0012,G012
        Athlete Three,three@example.test,0013,G013
        Athlete Four,four@example.test,0014,G014
      CSV
      preview = RosterImports::PreviewBuilder.call(
        organization: organization,
        event: event,
        actor: owner,
        uploaded_file: build_upload(csv),
        source_scope: "gi",
        mapping: {
          name_mode: "full",
          full_name_column: "0",
          email_column: "1",
          member_id_column: "2",
          registration_number_column: "3"
        },
        eligible_only_confirmed: true
      )

      started = RosterImports::CommitStarter.call(
        organization: organization,
        event: event,
        preview: preview,
        actor: owner,
        idempotency_key: "pause-resume-1",
        expected_revision: preview.revision,
        enqueue: false
      )

      # Process only 2 items, then pause the run mid-flight
      RosterImports::CommitWorker.call(run_id: started.run.id, max_items: 2)
      run = started.run.reload
      expect(run.issued_count).to eq(2)
      expect(run.items.where(status: "pending").count).to eq(2)

      RosterImports::RunControl.pause!(
        organization: organization,
        event: event,
        run: run,
        actor: owner,
        reason: "Verify mid-batch count"
      )
      expect(run.reload.status).to eq("paused_operator")
      expect(event.tickets.where(status: :issued).count).to eq(2)

      # Resume and complete the remaining 2 items
      RosterImports::RunControl.resume!(
        organization: organization,
        event: event,
        run: run,
        actor: owner,
        enqueue: false
      )
      expect(run.reload.status).to eq("queued")

      RosterImports::CommitWorker.call(run_id: run.id)
      expect(run.reload.status).to eq("completed")
      expect(run.issued_count).to eq(4)
      expect(run.already_issued_count).to eq(0)
      expect(bulk_hold.reload.issued_quantity).to eq(4)
      expect(event.tickets.where(status: :issued).count).to eq(4)
    end
  end
end
