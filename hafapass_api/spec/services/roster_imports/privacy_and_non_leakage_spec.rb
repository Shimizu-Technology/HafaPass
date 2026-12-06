# frozen_string_literal: true

require "rails_helper"
require "tempfile"

RSpec.describe "RosterImports privacy, placeholder non-leakage, retention, erasure, and door admission" do
  let(:organization) { create(:organization) }
  let(:owner) { create(:user) }
  let(:admin) { create(:user, role: :admin) }
  let!(:owner_membership) { create(:organization_membership, organization: organization, user: owner, role: :owner, status: :active) }
  let(:event) do
    create(
      :event,
      organization: organization,
      title: "Copa Privacy 2027",
      status: :published,
      max_capacity: 500,
      starts_at: 10.days.from_now,
      ends_at: 10.days.from_now + 10.hours
    )
  end
  let(:athlete_type) do
    create(
      :ticket_type,
      event: event,
      name: "Athlete Comp",
      price_cents: 0,
      quantity_available: 200,
      visibility: :hidden,
      is_pass: false,
      max_per_buyer: nil
    )
  end
  let(:bulk_hold) do
    InventoryAllocation.create!(
      ticket_type: athlete_type,
      name: "Bulk Hold",
      purpose: "comps",
      quantity: 100
    )
  end
  let(:late_hold) do
    InventoryAllocation.create!(
      ticket_type: athlete_type,
      name: "Late Hold",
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
    tf = Tempfile.new(["roster-priv", ".csv"])
    tf.binmode
    tf.write(content)
    tf.rewind
    ActionDispatch::Http::UploadedFile.new(tempfile: tf, filename: "priv.csv", type: "text/csv")
  end

  describe "no-email non-leakage, held-confirmation isolation, and door admission" do
    it "never leaks placeholder addresses, blocks all email/recovery/resend paths even after staging purge, and admits manual door athlete cleanly" do
      # Issue 1 held-email athlete and 1 no-email athlete via bulk commit, plus 1 door no-email athlete
      csv = <<~CSV
        Full Name,Email,Member ID,Reg #,Academy,Division
        Held Athlete,held.athlete@example.test,P1001,G1001,Guam BJJ,Adult Gi
        NoMail Athlete,,P1002,G1002,Saipan BJJ,Masters Gi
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
          registration_number_column: "3",
          academy_column: "4",
          division_column: "5"
        },
        eligible_only_confirmed: true
      )
      no_email_row_ids = preview.rows.where(reason_code: "missing_email").pluck(:id)
      RosterImports::EmailChoiceUpdater.call(
        organization: organization,
        event: event,
        preview: preview,
        actor: owner,
        row_ids: no_email_row_ids,
        choice: "issue_without_email"
      )
      preview.reload

      started = RosterImports::CommitStarter.call(
        organization: organization,
        event: event,
        preview: preview,
        actor: owner,
        idempotency_key: "priv-bulk-1",
        expected_revision: preview.revision,
        enqueue: false
      )
      RosterImports::CommitWorker.call(run_id: started.run.id)

      held_participant = RosterParticipant.find_by!(
        id: RosterParticipantAlias.find_by!(
          event: event,
          alias_kind: "member_id",
          alias_digest: RosterImports::AliasDigest.member_id(event_id: event.id, raw_value: "P1001")
        ).roster_participant_id
      )
      no_email_participant = RosterParticipant.find_by!(
        id: RosterParticipantAlias.find_by!(
          event: event,
          alias_kind: "member_id",
          alias_digest: RosterImports::AliasDigest.member_id(event_id: event.id, raw_value: "P1002")
        ).roster_participant_id
      )

      held_order = held_participant.active_order
      no_email_order = no_email_participant.active_order
      no_email_ticket = no_email_participant.active_ticket

      # 1. No-email ticket has nil attendee_email and holder_email; placeholder uses @hafapass.invalid
      expect(no_email_order.buyer_email).to end_with("@hafapass.invalid")
      expect(no_email_order.public_buyer_email).to be_nil
      expect(no_email_ticket.attendee_email).to be_nil
      expect(no_email_ticket.holder_email).to be_nil

      # 2. Placeholder never leaks into OrderPresenter, OrganizerSalesExport, or Admissions Manifest/DoorPayload
      presented = OrderPresenter.call(no_email_order)
      expect(presented.to_json).not_to include("hafapass.invalid")

      sales_query = OrganizerSalesQuery.new(event: event, params: {}, attendee_access: true)
      export_rows = OrganizerSalesExport.new(
        query: sales_query,
        columns: %w[name email order_number ticket_type],
        finance: false,
        attendees: true
      ).each_row.to_a
      expect(export_rows.to_json).not_to include("hafapass.invalid")

      # SF4: FinanceExports CSV rows and EventReportExport also blank reserved @hafapass.invalid placeholders
      finance_rows = FinanceExports.each_order_row([event]).map { |r| FinanceExports.order_csv_values(r) }
      expect(finance_rows.to_json).not_to include("hafapass.invalid", "no-email-roster")

      # OrganizerSalesQuery search must not match internal @hafapass.invalid placeholder addresses
      placeholder_search = OrganizerSalesQuery.new(event: event, params: { "search" => "hafapass.invalid" }, attendee_access: true)
      expect(placeholder_search.count).to eq(0)

      # N7: GuestPurchaseRecovery MUST exclude held-confirmation and no-email roster orders before a1.03 release
      athlete_user = create(:user, email: "held.athlete@example.test")
      allow(ClerkIdentity).to receive(:verified_email_addresses)
        .with(athlete_user.clerk_id, require_available: true)
        .and_return(["held.athlete@example.test", no_email_order.buyer_email])
      recovery = GuestPurchaseRecovery.call(user: athlete_user)
      expect(recovery).to eq(recovered_orders_count: 0, recovered_tickets_count: 0)
      expect(held_order.reload.user_id).to be_nil
      expect(no_email_order.reload.user_id).to be_nil

      # 3. Direct email dispatch, FulfillmentResender, EventNotices, OrderRecoveryRequestJob emit ZERO deliveries for no-email AND held orders
      expect(EmailService.send_order_confirmation(no_email_order)).to be_nil
      expect(EmailService.send_order_confirmation(held_order)).to be_nil
      expect(EmailService.send_ticket_email(no_email_ticket)).to be_nil

      expect {
        FulfillmentResender.call(order: no_email_order, requested_by: owner)
      }.to raise_error(FulfillmentResender::NotAvailable, /no deliverable email/i)

      expect {
        FulfillmentResender.call(order: held_order, requested_by: owner)
      }.to raise_error(FulfillmentResender::NotAvailable, /held/i)

      # OrderRecoveryRequestJob produces ZERO deliveries for held or placeholder emails
      OrderRecoveryRequestJob.perform_now(email: "held.athlete@example.test")
      OrderRecoveryRequestJob.perform_now(email: no_email_order.buyer_email)
      expect(MessageDelivery.count).to eq(0)

      # EventNotices::Recipients excludes placeholder email
      recipients = EventNotices::Recipients.new(event, broadcast: true).call.values
      expect(recipients.map(&:email)).not_to include(no_email_order.buyer_email)

      # 4. Purging staging preview & rows does NOT unlock generic sending or order recovery!
      RosterImports::Purger.call(at: event.ends_at + 15.days, dry_run: false, event_id: event.id)
      expect(RosterImportPreview.where(event: event).count).to eq(0)
      expect(RosterImportRow.where(event: event).count).to eq(0)
      # Canonical archive survives staging purge!
      expect(RosterParticipant.where(event: event).count).to eq(2)

      expect(EmailService.send_order_confirmation(held_order.reload)).to be_nil
      expect {
        FulfillmentResender.call(order: held_order, requested_by: owner)
      }.to raise_error(FulfillmentResender::NotAvailable, /held/i)
      OrderRecoveryRequestJob.perform_now(email: "held.athlete@example.test")
      expect(MessageDelivery.count).to eq(0)

      # 5. Door manual add (G5): bumps admission_manifest_generation, scanner manifest includes allowed fields only, admits once, stamps admitted_at
      gen_before = event.reload.admission_manifest_generation
      door_res = RosterImports::ManualIssuer.call(
        organization: organization,
        event: event,
        actor: owner,
        idempotency_key: "door-admit-1",
        channel: "door",
        display_name: "Door Walkup Athlete",
        issue_without_email: true,
        member_id: "DOOR-999",
        academy: "Secret Academy",
        division: "Black Belt Adult"
      )
      expect(event.reload.admission_manifest_generation).to be > gen_before

      device = create(:scanner_device, organization: organization, event: event, user: owner, name: "Door Phone 1")
      manifest = Admissions::ManifestBuilder.call(event: event, actor: owner)
      entry = manifest.payload["tickets"].find { |t| t["ticket_id"] == door_res.ticket.id }
      expect(entry).to be_present
      expect(entry["attendee_name"]).to eq("Door Walkup Athlete")
      # Scanner payload NEVER exposes email, academy, division, or ASJJF IDs
      expect(entry.to_json).not_to include("hafapass.invalid", "Secret Academy", "Black Belt Adult", "DOOR-999")

      # Admit once at the door
      scan1 = Admissions::Reconciler.call(
        device: device,
        actor: owner,
        actions: [{
          action_uuid: SecureRandom.uuid,
          kind: "admit",
          source: "online",
          sequence: 1,
          manifest_version: manifest.version,
          ticket_id: door_res.ticket.id,
          credential_hash: Digest::SHA256.hexdigest(door_res.ticket.scan_credential),
          occurred_at: Time.current.iso8601(6)
        }]
      )
      expect(scan1.first.action).to be_result_accepted
      expect(door_res.participant.reload.admitted_at).to be_present
    end
  end

  describe "cutoff, terminal staging expiry, 7-year archive anonymization, and verified individual privacy erasure" do
    it "fences in-flight runs at terminal staging expiry (with DataRetention.destructive_enabled? false), anonymizes archive after 7 years, and erases verified individual subjects cleanly" do
      expect(DataRetention.destructive_enabled?).to be(false)

      # 1. Shared guardian email with two siblings (Sibling A & Sibling B) + a no-email manual door athlete
      csv = <<~CSV
        Full Name,Email,Member ID,Reg #
        Sibling One,guardian@example.test,SIB-1,G-SIB-1
        Sibling Two,guardian@example.test,SIB-2,G-SIB-2
      CSV
      preview = RosterImports::PreviewBuilder.call(
        organization: organization,
        event: event,
        actor: owner,
        uploaded_file: build_upload(csv),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2", registration_number_column: "3" },
        eligible_only_confirmed: true
      )
      started = RosterImports::CommitStarter.call(
        organization: organization,
        event: event,
        preview: preview,
        actor: owner,
        idempotency_key: "erasure-bulk-1",
        expected_revision: preview.revision,
        enqueue: false
      )
      RosterImports::CommitWorker.call(run_id: started.run.id)

      manual_no_email = RosterImports::ManualIssuer.call(
        organization: organization,
        event: event,
        actor: owner,
        idempotency_key: "erasure-manual-noemail",
        channel: "door",
        display_name: "Standalone NoEmail Athlete",
        issue_without_email: true,
        member_id: "SOLO-99"
      )

      # SF5: ManualIssuer uses keyed HMAC-SHA256 digests (never unkeyed SHA-256)
      unkeyed_key_digest = Digest::SHA256.hexdigest("roster-manual/#{event.id}/erasure-manual-noemail")
      unkeyed_request_digest = Digest::SHA256.hexdigest(JSON.generate({
        event_id: event.id,
        channel: "door",
        display_name: "Standalone NoEmail Athlete",
        email: nil,
        no_email: true,
        source_scope: nil,
        member_id: "SOLO-99",
        registration_number: nil,
        academy: nil,
        division: nil,
        ticket_type_id: nil,
        inventory_allocation_id: nil
      }))
      pre_erasure_request_digest = manual_no_email.manual_request.request_digest
      expect(manual_no_email.manual_request.idempotency_key_digest).not_to eq(unkeyed_key_digest)
      expect(pre_erasure_request_digest).not_to eq(unkeyed_request_digest)

      # Preserve email preference & suppression to verify zero collateral writes
      email_pref = EmailPreference.create!(email: "guardian@example.test", all_unsubscribed: true)
      suppression = PrivacyEmailSuppression.suppress!("guardian@example.test")

      # 2. Verified deletion case for Sibling One ONLY (shared guardian address)
      guardian_user = create(:user, email: "guardian@example.test")
      case_sib1 = PrivacyRequest.create!(
        kind: "deletion",
        status: "verified",
        user: guardian_user,
        requester_email: "guardian@example.test",
        verified_emails: ["guardian@example.test"],
        verified_at: Time.current,
        verified_by: admin,
        result: {
          "roster_subject_binding" => RosterImports::IndividualEraser.build_subject_binding(
            event: event,
            reference_type: "member_id",
            reference_value: "SIB-1",
            verified_by: admin,
            verification_basis: "guardian_authority_verified"
          )
        }
      )

      erasure1 = RosterImports::IndividualEraser.call(
        event: event,
        privacy_request_id: case_sib1.id,
        reference_type: "member_id",
        reference_value: "SIB-1",
        actor: admin
      )
      expect(erasure1.erased_row_count).to eq(1)
      expect(erasure1.erased_participant_count).to eq(1)
      expect(preview.reload.status).to eq("invalidated")

      # Sibling One's roster participant & aliases are GONE, while Sibling Two's staged row & participant SURVIVE!
      sib1_digest = RosterImports::AliasDigest.member_id(event_id: event.id, raw_value: "SIB-1")
      sib2_digest = RosterImports::AliasDigest.member_id(event_id: event.id, raw_value: "SIB-2")
      expect(RosterParticipantAlias.where(event: event, alias_digest: sib1_digest)).to be_empty
      expect(RosterParticipantAlias.where(event: event, alias_digest: sib2_digest)).to exist
      expect(preview.rows.where(member_id_digest: sib2_digest).count).to eq(1)
      # Orders, EmailPreference, PrivacyEmailSuppression are untouched
      expect(event.orders.count).to eq(3)
      expect(EmailPreference.exists?(email_pref.id)).to be(true)
      expect(PrivacyEmailSuppression.exists?(suppression.id)).to be(true)

      # 3. Verified deletion case for standalone no-email manual athlete -> erases canonical record & refuses replay with 410!
      solo_requester = create(:user, email: "privacy-intake@example.test")
      case_solo = PrivacyRequest.create!(
        kind: "deletion",
        status: "verified",
        user: solo_requester,
        requester_email: "privacy-intake@example.test",
        verified_emails: ["privacy-intake@example.test"],
        verified_at: Time.current,
        verified_by: admin,
        result: {
          "roster_subject_binding" => RosterImports::IndividualEraser.build_subject_binding(
            event: event,
            reference_type: "member_id",
            reference_value: "SOLO-99",
            verified_by: admin,
            verification_basis: "official_registry_verified"
          )
        }
      )
      erasure_solo = RosterImports::IndividualEraser.call(
        event: event,
        privacy_request_id: case_solo.id,
        reference_type: "member_id",
        reference_value: "SOLO-99",
        actor: admin
      )
      expect(erasure_solo.erased_row_count).to eq(0)
      expect(erasure_solo.erased_participant_count).to eq(1)
      expect(erasure_solo.erased_manual_request_count).to eq(1)

      # SF5: IndividualEraser scrubs request_digest on the erased manual request while keeping replay refusal
      erased_manual_req = manual_no_email.manual_request.reload
      expect(erased_manual_req.status).to eq("erased")
      expect(erased_manual_req.request_digest).to match(/\A[0-9a-f]{64}\z/)
      expect(erased_manual_req.request_digest).not_to eq(pre_erasure_request_digest)

      # Replaying the erased manual request returns 410 erased_manual_result
      expect {
        RosterImports::ManualIssuer.call(
          organization: organization,
          event: event,
          actor: owner,
          idempotency_key: "erasure-manual-noemail",
          channel: "door",
          display_name: "Standalone NoEmail Athlete",
          issue_without_email: true,
          member_id: "SOLO-99"
        )
      }.to raise_error(RosterImports::ManualIssuer::Error) { |e|
        expect(e.code).to eq("erased_manual_result")
        expect(e.status).to eq(:gone)
      }

      # 4. Terminal staging expiry fences unfinished commit runs even while DataRetention.destructive_enabled? is false
      p_exp = RosterImports::PreviewBuilder.call(
        organization: organization,
        event: event,
        actor: owner,
        uploaded_file: build_upload("Full Name,Email,Member ID\nLate Run,laterun@example.test,LRUN-1\n"),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2" },
        eligible_only_confirmed: true
      )
      active_run = RosterImports::CommitStarter.call(
        organization: organization,
        event: event,
        preview: p_exp,
        actor: owner,
        idempotency_key: "exp-run-1",
        expected_revision: p_exp.revision,
        enqueue: false
      ).run

      purge_res = RosterImports::Purger.call(at: event.ends_at + 1.hour, dry_run: false, event_id: event.id)
      expect(purge_res.purged_expired_previews).to be >= 1
      expect(active_run.reload.status).to eq("expired")
      expect(active_run.failure_code).to eq("staging_expired")
      # Repeat staging cleanup is safe & idempotent
      repeat_purge = RosterImports::Purger.call(at: event.ends_at + 2.hours, dry_run: false, event_id: event.id)
      expect(repeat_purge.purged_expired_previews).to eq(0)

      # Manual attempt after issuance cutoff is refused cleanly
      expect {
        RosterImports::ManualIssuer.call(
          organization: organization,
          event: event,
          actor: owner,
          idempotency_key: "post-cutoff-manual",
          channel: "door",
          display_name: "After Cutoff",
          email: "after@example.test",
          at: event.ends_at + 1.minute
        )
      }.to raise_error(RosterImports::ManualIssuer::Error) { |e| expect(e.code).to eq("issuance_cutoff_passed") }

      # 5. Private participant archive anonymizes on 7-year ticket-class schedule via DataRetentionPurgeJob
      sib2 = RosterParticipant.where(event: event).first!
      sib2.update_columns(created_at: 8.years.ago)
      event.update_columns(starts_at: 8.years.ago, ends_at: 8.years.ago + 8.hours)

      # Enable destructive retention temporarily to verify 7-year anonymization
      site_setting = SiteSetting.first || create(:site_setting)
      site_setting.update!(retention_purge_enabled: true)
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return("true")
      allow(ENV).to receive(:[]).with("DATA_RETENTION_DRY_RUN").and_return("false")

      DataRetentionPurgeJob.perform_now(at: Time.current)
      sib2.reload
      expect(sib2.retention_anonymized_at).to be_present
      expect(sib2.display_name).to be_nil
      expect(sib2.contact_email).to be_nil
      expect(sib2.asjjf_member_id).to be_nil
      expect(sib2.aliases.count).to eq(0)
    end
  end
end
