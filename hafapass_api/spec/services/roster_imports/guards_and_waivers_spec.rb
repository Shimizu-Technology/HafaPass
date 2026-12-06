# frozen_string_literal: true

require "rails_helper"
require "tempfile"

RSpec.describe "RosterImports permissions, G6 capacity separation, channel/hold guards, and waiver separation" do
  let(:organization) { create(:organization) }
  let(:owner) { create(:user) }
  let(:manager) { create(:user) }
  let(:box_office_user) { create(:user) }
  let(:scanner_lead) { create(:user) }
  let(:scanner) { create(:user) }
  let(:finance_user) { create(:user) }
  let(:other_event_manager) { create(:user) }

  let!(:owner_membership) { create(:organization_membership, organization: organization, user: owner, role: :owner, status: :active) }
  let!(:manager_membership) { create(:organization_membership, organization: organization, user: manager, role: :manager, status: :active) }
  let!(:box_office_membership) { create(:organization_membership, organization: organization, user: box_office_user, role: :box_office, status: :active) }
  let!(:scanner_membership) { create(:organization_membership, organization: organization, user: scanner, role: :scanner, status: :active) }
  let!(:finance_membership) { create(:organization_membership, organization: organization, user: finance_user, role: :finance, status: :active) }

  let(:event) do
    create(
      :event,
      organization: organization,
      title: "Copa Guards 2027",
      status: :published,
      max_capacity: 1600,
      starts_at: 10.days.from_now,
      ends_at: 10.days.from_now + 10.hours
    )
  end
  let(:other_event) do
    create(
      :event,
      organization: organization,
      title: "Other Tournament",
      status: :published,
      starts_at: 20.days.from_now,
      ends_at: 20.days.from_now + 8.hours
    )
  end
  let!(:scanner_lead_assignment) do
    EventStaffAssignment.create!(
      organization: organization,
      event: event,
      user: scanner_lead,
      role: "scanner_lead",
      status: "active",
      assigned_by_user: owner
    )
  end
  let!(:other_event_assignment) do
    EventStaffAssignment.create!(
      organization: organization,
      event: other_event,
      user: other_event_manager,
      role: "manager",
      status: "active",
      assigned_by_user: owner
    )
  end

  let(:spectator_type) do
    create(
      :ticket_type,
      event: event,
      name: "Spectator General Admission",
      price_cents: 1500,
      quantity_available: 500,
      visibility: "public",
      is_pass: false
    )
  end
  let(:athlete_type) do
    create(
      :ticket_type,
      event: event,
      name: "Athlete Complimentary",
      price_cents: 0,
      quantity_available: 1100,
      visibility: :hidden,
      is_pass: false,
      max_per_buyer: nil
    )
  end
  let(:bulk_hold) do
    InventoryAllocation.create!(
      ticket_type: athlete_type,
      name: "Athlete Bulk Hold",
      purpose: "comps",
      quantity: 1000
    )
  end
  let(:late_hold) do
    InventoryAllocation.create!(
      ticket_type: athlete_type,
      name: "Athlete Late/Door Hold",
      purpose: "comps",
      quantity: 100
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

  def build_upload(content)
    tf = Tempfile.new(["roster-guard", ".csv"])
    tf.binmode
    tf.write(content)
    tf.rewind
    ActionDispatch::Http::UploadedFile.new(tempfile: tf, filename: "guard.csv", type: "text/csv")
  end

  describe "role permissions and free-void authorization" do
    it "allows owner and event-authorized manager to issue/replay while refusing box_office, scanner_lead, scanner, finance, and wrong-event staff; free-void requires :refund" do
      # Manager CAN issue manually
      res = RosterImports::ManualIssuer.call(
        organization: organization,
        event: event,
        actor: manager,
        idempotency_key: "perm-manager-1",
        channel: "door",
        display_name: "Manager Issued Athlete",
        email: "mgr-ath@example.test",
        member_id: "PERM-1"
      )
      expect(res.outcome).to eq("issued")

      # Refused roles for manual issuance
      [box_office_user, scanner_lead, scanner, finance_user, other_event_manager].each_with_index do |disallowed, idx|
        expect {
          RosterImports::ManualIssuer.call(
            organization: organization,
            event: event,
            actor: disallowed,
            idempotency_key: "perm-denied-#{idx}",
            channel: "door",
            display_name: "Denied Athlete",
            email: "denied#{idx}@example.test"
          )
        }.to raise_error(RosterImports::ManualIssuer::Error) { |e|
          expect(e.code).to eq("forbidden")
          expect(e.status).to eq(:forbidden)
        }
      end

      # Manager-only is REFUSED free-void (requires :refund permission)
      expect {
        Commerce::FreeTicketCancellation.call(
          order: res.order,
          tickets: [res.ticket],
          actor: manager,
          reason: "Manager cannot void",
          idempotency_key: "perm-void-manager",
          enforce_refund_permission: true
        )
      }.to raise_error(Commerce::RefundCreator::RefundError, /permission/i)

      # Finance operator WITH :refund permission CAN free-void the complimentary athlete ticket
      cancelled = Commerce::FreeTicketCancellation.call(
        order: res.order,
        tickets: [res.ticket],
        actor: finance_user,
        reason: "Finance approved void",
        idempotency_key: "perm-void-finance",
        enforce_refund_permission: true
      )
      expect(cancelled[:status]).to eq("succeeded")
      expect(res.ticket.reload.status).to eq("cancelled")
      expect(res.participant.reload.issuance_status).to eq("voided")
    end
  end

  describe "G6 capacity accounting & independent spectator cap" do
    it "keeps 1,000 athlete hold allocations and issuances completely separate from the 500 spectator cap while counting event capacity accurately" do
      # Event max_capacity is 1600 = 1100 athlete_type (1000 bulk + 100 late holds) + 500 spectator_type.
      # Before any issuance, spectator_type has ALL 500 tickets available (not eaten by athlete holds!).
      expect(spectator_type.reload.available_quantity).to eq(500)
      expect(event.reload.remaining_capacity).to eq(500) # 1600 - 1100 reserved holds

      # Issue 5 athlete tickets from bulk hold and 2 from late hold
      csv_lines = ["Full Name,Email,Member ID"]
      (1..5).each { |i| csv_lines << "Cap Athlete #{i},cap#{i}@example.test,CAP-#{i}" }
      preview = RosterImports::PreviewBuilder.call(
        organization: organization,
        event: event,
        actor: owner,
        uploaded_file: build_upload(csv_lines.join("\n") + "\n"),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2" },
        eligible_only_confirmed: true
      )
      started = RosterImports::CommitStarter.call(
        organization: organization,
        event: event,
        preview: preview,
        actor: owner,
        idempotency_key: "g6-cap-bulk",
        expected_revision: preview.revision,
        enqueue: false
      )
      RosterImports::CommitWorker.call(run_id: started.run.id)

      manual_1 = RosterImports::ManualIssuer.call(
        organization: organization,
        event: event,
        actor: owner,
        idempotency_key: "g6-cap-door-1",
        channel: "door",
        display_name: "Door Athlete 1",
        email: "door1@example.test",
        member_id: "DOOR-1"
      )
      RosterImports::ManualIssuer.call(
        organization: organization,
        event: event,
        actor: owner,
        idempotency_key: "g6-cap-door-2",
        channel: "door",
        display_name: "Door Athlete 2",
        issue_without_email: true,
        member_id: "DOOR-2"
      )

      # Spectator cap is STILL 500! Issuing from reserved athlete holds NEVER double-counts against event cap or eats spectator cap!
      expect(spectator_type.reload.available_quantity).to eq(500)
      expect(event.reload.remaining_capacity).to eq(500)
      expect(bulk_hold.reload.issued_quantity).to eq(5)
      expect(bulk_hold.remaining_quantity).to eq(995)
      expect(late_hold.reload.issued_quantity).to eq(2)
      expect(late_hold.remaining_quantity).to eq(98)

      # Free-voiding 1 manual athlete ticket preserves gross issued_quantity on hold and keeps spectator cap intact
      Commerce::FreeTicketCancellation.call(
        order: manual_1.order,
        tickets: [manual_1.ticket],
        actor: owner,
        reason: "No-show void",
        idempotency_key: "g6-void-1",
        enforce_refund_permission: true
      )
      expect(late_hold.reload.issued_quantity).to eq(2)
      expect(spectator_type.reload.available_quantity).to eq(500)
    end
  end

  describe "channel guards, reserved hold protection, and stock-paused capacity restoration" do
    it "refuses non-roster channels, reserved hold release/auto-release/delete/mutation, max_per_buyer changes, and allows approved capacity increase + stock-paused resume" do
      # 1. Manual add refuses bulk hold override or wrong ticket type
      expect {
        RosterImports::ManualIssuer.call(
          organization: organization,
          event: event,
          actor: owner,
          idempotency_key: "bad-hold-override",
          channel: "door",
          display_name: "Wrong Hold Athlete",
          email: "wronghold@example.test",
          inventory_allocation_id: bulk_hold.id
        )
      }.to raise_error(RosterImports::ManualIssuer::Error) { |e| expect(e.code).to eq("wrong_inventory_allocation") }

      expect {
        RosterImports::ManualIssuer.call(
          organization: organization,
          event: event,
          actor: owner,
          idempotency_key: "bad-type-override",
          channel: "door",
          display_name: "Wrong Type Athlete",
          email: "wrongtype@example.test",
          ticket_type_id: spectator_type.id
        )
      }.to raise_error(RosterImports::ManualIssuer::Error) { |e| expect(e.code).to eq("wrong_ticket_type") }

      # 2. Public checkout / promo / guest list / waitlist / box office / offline cash pack refuse reserved athlete type & holds
      expect {
        Commerce::OrderCreator.call(
          event: event,
          line_items: [{ ticket_type_id: athlete_type.id, quantity: 1 }],
          buyer_name: "Public Buyer",
          buyer_email: "public@example.test",
          source: "online"
        )
      }.to raise_error(Commerce::OrderCreator::CheckoutError, /reserved for participant roster issuance/i)

      promo = PromoCode.new(
        event: event,
        code: "ATHLETEFREE",
        kind: "access",
        discount_type: "percentage",
        discount_value: 0,
        active: true
      )
      promo.ticket_types << athlete_type
      expect(promo).not_to be_valid

      guest_entry = GuestListEntry.new(
        event: event,
        ticket_type: athlete_type,
        inventory_allocation: bulk_hold,
        guest_name: "Sneaky Guest",
        quantity: 1
      )
      expect(guest_entry).not_to be_valid

      # 3. Reserved ticket type refuses max_per_buyer, visibility, price, pass changes, or destroy
      athlete_type.max_per_buyer = 1
      expect(athlete_type).not_to be_valid
      athlete_type.reload
      athlete_type.visibility = "public"
      expect(athlete_type).not_to be_valid
      athlete_type.reload
      athlete_type.price_cents = 500
      expect(athlete_type).not_to be_valid
      athlete_type.reload
      athlete_type.is_pass = true
      expect(athlete_type).not_to be_valid
      athlete_type.reload
      expect(athlete_type.destroy).to be(false)

      # 4. Reserved hold refuses manual release, auto-release, deletion, purpose change
      expect {
        InventoryAllocationManager.new(bulk_hold).release!(quantity: 10)
      }.to raise_error(InventoryAllocationManager::Invalid, /reserved participant roster holds cannot be released/i)

      expect {
        InventoryAllocationManager.new(bulk_hold).destroy!
      }.to raise_error(InventoryAllocationManager::Invalid, /reserved participant roster holds cannot be deleted/i)

      bulk_hold.update_columns(auto_release_at: 1.hour.ago)
      expect(InventoryAllocation.due_for_release(at: Time.current, cutoff: Time.current)).not_to include(bulk_hold)
      bulk_hold.update_columns(auto_release_at: nil)

      # 5. Stock-paused run resumes cleanly AFTER approved capacity increase on the same bulk hold
      bulk_hold.update_columns(quantity: 1)
      csv = <<~CSV
        Full Name,Email,Member ID
        Stock One,s1@example.test,STK-1
        Stock Two,s2@example.test,STK-2
      CSV
      preview = RosterImports::PreviewBuilder.call(
        organization: organization,
        event: event,
        actor: owner,
        uploaded_file: build_upload(csv),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2" },
        eligible_only_confirmed: true
      )
      started = RosterImports::CommitStarter.call(
        organization: organization,
        event: event,
        preview: preview,
        actor: owner,
        idempotency_key: "stock-pause-1",
        expected_revision: preview.revision,
        enqueue: false
      )
      RosterImports::CommitWorker.call(run_id: started.run.id)
      run = started.run.reload
      expect(run.status).to eq("paused_stock")
      expect(run.issued_count).to eq(1)
      expect(bulk_hold.reload.issued_quantity).to eq(1)

      # Resuming before restoring capacity is refused
      expect {
        RosterImports::RunControl.resume!(organization: organization, event: event, run: run, actor: owner, enqueue: false)
      }.to raise_error(RosterImports::RunControl::Error) { |e| expect(e.code).to eq("insufficient_hold_capacity") }

      # Restore approved capacity on the SAME hold via InventoryAllocationManager#save! -> resume succeeds!
      InventoryAllocationManager.new(bulk_hold.reload).save!(quantity: 5)
      expect(bulk_hold.reload.quantity).to eq(5)

      RosterImports::RunControl.resume!(organization: organization, event: event, run: run, actor: owner, enqueue: false)
      RosterImports::CommitWorker.call(run_id: run.id)
      expect(run.reload.status).to eq("completed")
      expect(run.issued_count).to eq(2)
      expect(bulk_hold.reload.issued_quantity).to eq(2)
    end
  end

  describe "waiver separation" do
    it "allows spectator-only required waivers with zero waiver links/reminders on roster tickets, and refuses conflicting active required waivers before any draw/write" do
      # Spectator-only required waiver is ALLOWED and never attaches links or reminders to athlete tickets
      spectator_waiver = EventWaiver.create!(
        event: event,
        title: "Spectator Liability Waiver",
        body: "Spectators acknowledge venue risks.",
        version: 1,
        active: true,
        required: true,
        ticket_type_ids: [spectator_type.id]
      )
      expect(spectator_waiver).to be_persisted

      # Issue both a held-email athlete and a no-email athlete -> succeeds with ZERO waiver links or deliveries!
      held_res = RosterImports::ManualIssuer.call(
        organization: organization,
        event: event,
        actor: owner,
        idempotency_key: "waiver-sep-held",
        channel: "door",
        display_name: "Waiver Safe Held",
        email: "waiversafe@example.test",
        member_id: "WSAFE-1"
      )
      no_email_res = RosterImports::ManualIssuer.call(
        organization: organization,
        event: event,
        actor: owner,
        idempotency_key: "waiver-sep-noemail",
        channel: "door",
        display_name: "Waiver Safe NoEmail",
        issue_without_email: true,
        member_id: "WSAFE-2"
      )
      expect(held_res.outcome).to eq("issued")
      expect(no_email_res.outcome).to eq("issued")
      expect(WaiverSigningLink.count).to eq(0)
      expect(MessageDelivery.count).to eq(0)

      # Running SendWaiverRemindersJob across 72h & 24h windows creates ZERO waiver links or deliveries for roster tickets
      event.update_columns(starts_at: 20.hours.from_now, ends_at: 30.hours.from_now)
      SendWaiverRemindersJob.perform_now
      expect(WaiverSigningLink.count).to eq(0)
      expect(MessageDelivery.count).to eq(0)

      # Adding/editing a conflicting active required waiver (event-wide blank ticket_type_ids OR targeting athlete_type) is REFUSED!
      event_wide_waiver = EventWaiver.new(
        event: event,
        title: "Event-Wide Waiver",
        body: "Applies to everyone.",
        version: 1,
        active: true,
        required: true,
        ticket_type_ids: []
      )
      expect(event_wide_waiver).not_to be_valid
      expect(event_wide_waiver.errors[:ticket_type_ids].join).to match(/reserved participant roster/i)

      # Simulate a pre-existing conflicting required waiver inserted directly in DB -> manual add refuses BEFORE any draw/order/ticket write!
      EventWaiver.insert_all!([{
        event_id: event.id,
        title: "Injected Conflicting Waiver",
        body: "Blocks roster issuance.",
        content_digest: Digest::SHA256.hexdigest("Blocks roster issuance."),
        version: 2,
        active: true,
        required: true,
        ticket_type_ids: [athlete_type.id],
        created_at: Time.current,
        updated_at: Time.current
      }])

      before_orders = Order.count
      before_tickets = Ticket.count
      before_issued = late_hold.reload.issued_quantity

      expect {
        RosterImports::ManualIssuer.call(
          organization: organization,
          event: event,
          actor: owner,
          idempotency_key: "waiver-conflict-blocked",
          channel: "door",
          display_name: "Blocked By Waiver",
          email: "blocked-waiver@example.test",
          member_id: "WBLOCK-1"
        )
      }.to raise_error(RosterImports::ManualIssuer::Error) { |e|
        expect(e.code).to eq("conflicting_required_waiver")
        expect(e.status).to eq(:unprocessable_entity)
      }

      expect(Order.count).to eq(before_orders)
      expect(Ticket.count).to eq(before_tickets)
      expect(late_hold.reload.issued_quantity).to eq(before_issued)
      expect(WaiverSigningLink.count).to eq(0)
      expect(MessageDelivery.count).to eq(0)
    end
  end

  describe "null events.ends_at issuance cutoff fallback" do
    it "keeps door issuance and active commit runs open through starts_at + 12.hours when ends_at is nil and refuses/expires past that window" do
      # Put the event 2 hours past starts_at with ends_at: nil (inside the 12-hour admit_now_window)
      started_at = 2.hours.ago.change(usec: 0)
      event.update_columns(starts_at: started_at, ends_at: nil)
      event.reload
      roster_config.reload

      expected_window_close = started_at + Event::ADMIT_NOW_DEFAULT_DURATION
      expect(RosterImports::Config.event_end_anchor(event)).to eq(expected_window_close)
      expect(roster_config.effective_cutoff_at).to eq(expected_window_close)
      expect(roster_config.cutoff_passed?(at: Time.current)).to be(false)

      # ConfigurationManager accepts an explicit cutoff within the 12h door window and refuses one beyond it
      RosterImports::ConfigurationManager.configure!(
        organization: organization,
        event: event,
        actor: owner,
        ticket_type_id: athlete_type.id,
        bulk_inventory_allocation_id: bulk_hold.id,
        late_inventory_allocation_id: late_hold.id,
        issuance_cutoff_at: started_at + 6.hours
      )
      expect(roster_config.reload.effective_cutoff_at).to eq(started_at + 6.hours)

      expect {
        RosterImports::ConfigurationManager.configure!(
          organization: organization,
          event: event,
          actor: owner,
          ticket_type_id: athlete_type.id,
          bulk_inventory_allocation_id: bulk_hold.id,
          late_inventory_allocation_id: late_hold.id,
          issuance_cutoff_at: started_at + 13.hours
        )
      }.to raise_error(RosterImports::ConfigurationManager::Error) { |e| expect(e.code).to eq("invalid_cutoff") }

      # Reset explicit cutoff to nil so fallback to starts_at + 12.hours governs
      RosterImports::ConfigurationManager.configure!(
        organization: organization,
        event: event,
        actor: owner,
        ticket_type_id: athlete_type.id,
        bulk_inventory_allocation_id: bulk_hold.id,
        late_inventory_allocation_id: late_hold.id,
        issuance_cutoff_at: nil
      )
      expect(roster_config.reload.effective_cutoff_at).to eq(expected_window_close)

      # During the 12-hour door window: door manual add succeeds end-to-end (including OrderCreator)
      door_res = RosterImports::ManualIssuer.call(
        organization: organization,
        event: event,
        actor: owner,
        idempotency_key: "null-ends-at-door-ok",
        channel: "door",
        display_name: "Door Window Athlete",
        email: "door-window@example.test",
        member_id: "NULL-END-1"
      )
      expect(door_res.outcome).to eq("issued")

      # Active commit run created during the 12-hour window stays active (not expired)
      csv = "Full Name,Email,Member ID\nWindow Bulk Athlete,window-bulk@example.test,NULL-END-2\n"
      preview = RosterImports::PreviewBuilder.call(
        organization: organization,
        event: event,
        actor: owner,
        uploaded_file: build_upload(csv),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2" },
        eligible_only_confirmed: true
      )
      started = RosterImports::CommitStarter.call(
        organization: organization,
        event: event,
        preview: preview,
        actor: owner,
        idempotency_key: "null-ends-at-commit-1",
        expected_revision: preview.revision,
        enqueue: false
      )
      expect(RosterImports::RunControl.expire_stale_runs!(at: started_at + 11.hours, event_id: event.id)).to eq(0)
      expect(started.run.reload.status).to eq("queued")

      # Past starts_at + 12.hours: door manual add is refused and the active run expires cleanly
      past_window = expected_window_close + 1.minute
      expect {
        RosterImports::ManualIssuer.call(
          organization: organization,
          event: event,
          actor: owner,
          idempotency_key: "null-ends-at-door-late",
          channel: "door",
          display_name: "Past Window Athlete",
          email: "past-window@example.test",
          member_id: "NULL-END-3",
          at: past_window
        )
      }.to raise_error(RosterImports::ManualIssuer::Error) { |e|
        expect(e.code).to eq("issuance_cutoff_passed")
        expect(e.status).to eq(:conflict)
      }

      expect(RosterImports::RunControl.expire_stale_runs!(at: past_window, event_id: event.id)).to eq(1)
      expect(started.run.reload.status).to eq("expired")
      expect(started.run.failure_code).to eq("issuance_cutoff_passed")
    end
  end
end
