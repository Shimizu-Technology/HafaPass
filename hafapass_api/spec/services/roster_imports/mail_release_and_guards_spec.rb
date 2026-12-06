# frozen_string_literal: true

require "rails_helper"
require "tempfile"

RSpec.describe "RosterImports a1.03 mail release, idempotency, guards, and existing link compatibility" do
  include ActiveJob::TestHelper

  let(:organization) { create(:organization) }
  let(:owner) { create(:user) }
  let!(:owner_membership) { create(:organization_membership, organization: organization, user: owner, role: :owner, status: :active) }
  let(:event) do
    create(
      :event,
      organization: organization,
      title: "Copa de Marianas 2027",
      status: :published,
      max_capacity: 500,
      starts_at: 7.days.from_now,
      ends_at: 7.days.from_now + 8.hours
    )
  end
  let(:athlete_type) do
    create(
      :ticket_type,
      event: event,
      name: "Athlete Comp Pass",
      price_cents: 0,
      quantity_available: 100,
      visibility: :hidden,
      is_pass: false,
      max_per_buyer: nil
    )
  end
  let(:spectator_type) do
    create(
      :ticket_type,
      event: event,
      name: "Spectator GA",
      price_cents: 2500,
      quantity_available: 200,
      visibility: "public",
      is_pass: false
    )
  end
  let(:bulk_hold) do
    InventoryAllocation.create!(ticket_type: athlete_type, name: "Bulk Hold", purpose: "comps", quantity: 80)
  end
  let(:late_hold) do
    InventoryAllocation.create!(ticket_type: athlete_type, name: "Late Hold", purpose: "comps", quantity: 20)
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

  let(:standard_mapping) do
    {
      name_mode: "full",
      full_name_column: "0",
      email_column: "1",
      member_id_column: "2",
      registration_number_column: "3",
      status_column: "4"
    }
  end

  def build_upload(content, filename: "roster.csv")
    tf = Tempfile.new(["roster-a103", ".csv"])
    tf.binmode
    tf.write(content)
    tf.rewind
    ActionDispatch::Http::UploadedFile.new(tempfile: tf, filename: filename, type: "text/csv")
  end

  def with_mail_release_enabled(enabled = true)
    previous = ENV["ROSTER_IMPORT_MAIL_RELEASE_ENABLED"]
    ENV["ROSTER_IMPORT_MAIL_RELEASE_ENABLED"] = enabled ? "true" : nil
    yield
  ensure
    if previous.nil?
      ENV.delete("ROSTER_IMPORT_MAIL_RELEASE_ENABLED")
    else
      ENV["ROSTER_IMPORT_MAIL_RELEASE_ENABLED"] = previous
    end
  end

  def issue_manual_participant!(name:, email: nil, issue_without_email: false, member_id: nil)
    RosterImports::ManualIssuer.call(
      organization: organization,
      event: event,
      actor: owner,
      channel: "pre_event",
      display_name: name,
      email: email,
      issue_without_email: issue_without_email,
      member_id: member_id,
      idempotency_key: "manual-#{SecureRandom.uuid}"
    )
  end

  before do
    clear_enqueued_jobs
  end

  describe "default-OFF feature switch and authorization" do
    it "is strictly OFF by default and refuses release until ROSTER_IMPORT_MAIL_RELEASE_ENABLED=true" do
      ENV.delete("ROSTER_IMPORT_MAIL_RELEASE_ENABLED")
      expect(RosterImports::Config.mail_release_enabled?).to be(false)

      issued = issue_manual_participant!(name: "Held Athlete", email: "held@example.test", member_id: "M-1001")
      pt = RosterParticipantTicket.find_by!(order_id: issued.order.id)

      expect {
        RosterImports::MailReleaser.call(
          organization: organization,
          event: event,
          actor: owner,
          participant_ticket_ids: [pt.id]
        )
      }.to raise_error(RosterImports::Config::FeatureDisabledError)

      expect(MessageDelivery.count).to eq(0)
      expect(pt.reload.confirmation_state).to eq("held")
    end

    it "refuses platform admin without explicit org owner or event-authorized manager role (allow_platform_admin: false)" do
      platform_admin = create(:user, role: :admin)
      box_office_user = create(:user)
      create(:organization_membership, organization: organization, user: box_office_user, role: :box_office, status: :active)

      issued = issue_manual_participant!(name: "Auth Athlete", email: "auth@example.test", member_id: "M-1002")
      pt = RosterParticipantTicket.find_by!(order_id: issued.order.id)

      with_mail_release_enabled(true) do
        [platform_admin, box_office_user].each do |unauthorized|
          expect {
            RosterImports::MailReleaser.call(
              organization: organization,
              event: event,
              actor: unauthorized,
              participant_ticket_ids: [pt.id]
            )
          }.to raise_error(RosterImports::MailReleaser::Error) { |err| expect(err.code).to eq("forbidden") }
        end
      end
    end
  end

  describe "re-running a1.02 silent issuance, spectator-only waiver, and placeholder cases with paced mail enabled" do
    it "keeps bulk/manual issuance silent, honors spectator-only waivers, and never emails placeholder no-email tickets" do
      # Active required waiver scoped ONLY to spectators (not athlete_type)
      EventWaiver.create!(
        event: event,
        title: "Spectator Liability Waiver",
        body: "Spectators only.",
        version: 1,
        required: true,
        active: true,
        ticket_type_ids: [spectator_type.id]
      )

      with_mail_release_enabled(true) do
        csv = <<~CSV
          Full Name,Email,Member ID,Reg #,Status
          Maria Santos,maria@example.test,M-2001,G-2001,Confirmed
          NoEmail Athlete,,M-2002,G-2002,Confirmed
        CSV

        preview = RosterImports::PreviewBuilder.call(
          organization: organization,
          event: event,
          actor: owner,
          uploaded_file: build_upload(csv),
          source_scope: "gi",
          mapping: standard_mapping,
          accepted_statuses: ["Confirmed"]
        )

        no_email_row = preview.rows.find_by!(reason_code: "missing_email")
        RosterImports::EmailChoiceUpdater.call(
          organization: organization,
          event: event,
          preview: preview,
          actor: owner,
          row_ids: [no_email_row.id],
          choice: "issue_without_email"
        )

        started = RosterImports::CommitStarter.call(
          organization: organization,
          event: event,
          preview: preview.reload,
          actor: owner,
          expected_revision: preview.revision,
          idempotency_key: "commit-#{SecureRandom.uuid}"
        )
        RosterImports::CommitWorker.call(run_id: started.run.id)

        # Issuance remains strictly silent even with paced mail enabled
        expect(MessageDelivery.count).to eq(0)
        expect(enqueued_jobs.select { |j| j[:job] == MessageDeliveryJob }).to be_empty

        held_pt = RosterParticipantTicket.find_by!(confirmation_state: "held")
        no_email_pt = RosterParticipantTicket.find_by!(confirmation_state: "no_email")
        expect(no_email_pt.order.buyer_email).to end_with("@hafapass.invalid")
        expect(no_email_pt.ticket.attendee_name).to eq("NoEmail Athlete")
        expect(no_email_pt.ticket.admission_allowed?).to be(true)

        # Recovering held and no-email orders creates zero mail
        OrderRecoveryRequestJob.perform_now(email: "maria@example.test", request_id: "rec-held-1")
        OrderRecoveryRequestJob.perform_now(email: no_email_pt.order.buyer_email, request_id: "rec-noemail-1")
        expect(EmailService.send_order_recovery_async([held_pt.order, no_email_pt.order])).to be_nil
        expect(MessageDelivery.count).to eq(0)

        # Explicitly targeting no-email for release is refused; ticket remains valid at the door
        expect {
          RosterImports::MailReleaser.call(
            organization: organization,
            event: event,
            actor: owner,
            participant_ticket_ids: [no_email_pt.id]
          )
        }.to raise_error(RosterImports::MailReleaser::Error) { |err| expect(err.code).to eq("no_email_participant") }
        expect(no_email_pt.reload.confirmation_state).to eq("no_email")
        expect(no_email_pt.ticket.admission_allowed?).to be(true)
        expect(MessageDelivery.count).to eq(0)
      end
    end
  end

  describe "double-release idempotency and expiry/erasure refusals" do
    it "releases one held order twice and creates exactly one delivery journal and one eligible send" do
      issued = issue_manual_participant!(name: "Double Release Athlete", email: "double@example.test", member_id: "M-3001")
      pt = RosterParticipantTicket.find_by!(order_id: issued.order.id)

      with_mail_release_enabled(true) do
        first = RosterImports::MailReleaser.call(
          organization: organization,
          event: event,
          actor: owner,
          participant_ticket_ids: [pt.id],
          release_reference: "pilot-release-001"
        )
        second = RosterImports::MailReleaser.call(
          organization: organization,
          event: event,
          actor: owner,
          participant_ticket_ids: [pt.id],
          release_reference: "pilot-release-002"
        )

        expect(first.released_count).to eq(1)
        expect(second.released_count).to eq(0)
        expect(second.already_released_count).to eq(1)
        expect(second.items.sole.delivery_id).to eq(first.items.sole.delivery_id)

        deliveries = MessageDelivery.where(order_id: issued.order.id)
        expect(deliveries.count).to eq(1)
        delivery = deliveries.sole
        expect(delivery.delivery_lane).to eq("bulk_transactional")
        expect(delivery.release_reference).to eq("pilot-release-001")
        expect(delivery.roster_participant_ticket_id).to eq(pt.id)
        expect(enqueued_jobs.count { |j| j[:job] == MessageDeliveryJob }).to eq(1)
      end
    end

    it "refuses release after event end and cancels an unsent queued delivery if event ends before dispatch" do
      issued = issue_manual_participant!(name: "Expiry Athlete", email: "expiry@example.test", member_id: "M-3002")
      pt = RosterParticipantTicket.find_by!(order_id: issued.order.id)

      with_mail_release_enabled(true) do
        past_end = event.ends_at + 1.minute
        expect {
          RosterImports::MailReleaser.call(
            organization: organization,
            event: event,
            actor: owner,
            participant_ticket_ids: [pt.id],
            at: past_end
          )
        }.to raise_error(RosterImports::MailReleaser::Error) { |err| expect(err.code).to eq("event_mail_expired") }
        expect(MessageDelivery.count).to eq(0)

        # Now release before event end, then advance past event end before worker runs
        released = RosterImports::MailReleaser.call(
          organization: organization,
          event: event,
          actor: owner,
          participant_ticket_ids: [pt.id]
        )
        delivery = MessageDelivery.find(released.items.sole.delivery_id)

        event.update_columns(starts_at: 2.days.ago, ends_at: 1.hour.ago)
        MessageDeliveryJob.perform_now(delivery.id)
        expect(delivery.reload.status).to eq("cancelled")
        expect(delivery.last_error).to include("Event ended")
      end
    end

    it "refuses release after individual roster erasure" do
      issued = issue_manual_participant!(name: "Erased Athlete", email: "erased@example.test", member_id: "M-3003")
      pt = RosterParticipantTicket.find_by!(order_id: issued.order.id)
      admin = create(:user, role: :admin)
      binding = RosterImports::IndividualEraser.build_subject_binding(
        event: event,
        reference_type: "member_id",
        reference_value: "M-3003",
        verified_by: admin,
        verification_basis: "official_registry_verified"
      )
      requester = create(:user, email: "erased@example.test")
      privacy_case = PrivacyRequest.create!(
        kind: "deletion",
        status: "verified",
        user: requester,
        requester_email: "erased@example.test",
        verified_at: Time.current,
        verified_by: admin,
        verified_emails: ["erased@example.test"],
        result: { RosterImports::IndividualEraser::SUBJECT_BINDING_KEY => binding }
      )
      RosterImports::IndividualEraser.call(
        event: event,
        privacy_request_id: privacy_case.id,
        reference_type: "member_id",
        reference_value: "M-3003",
        actor: admin
      )

      with_mail_release_enabled(true) do
        expect {
          RosterImports::MailReleaser.call(
            organization: organization,
            event: event,
            actor: owner,
            participant_ticket_ids: [pt.id]
          )
        }.to raise_error(RosterImports::MailReleaser::Error) { |err| expect(err.code).to eq("participant_erased") }
        expect(MessageDelivery.count).to eq(0)
      end
    end
  end

  describe "existing guest, online door-card, and authorized resend links (including older orders)" do
    it "keeps existing guest, online door-card, and recoverable older-order resend links opening cleanly" do
      # 1. Existing guest order
      guest_order = create(:order, event: event, user: nil, status: :completed, buyer_email: "guest@example.test")
      create(:ticket, order: guest_order, event: event, ticket_type: spectator_type)
      guest_delivery = EmailService.send_order_confirmation_async(guest_order)
      MessageDeliveryJob.perform_now(guest_delivery.id)
      guest_token = guest_delivery.reload.effective_outbound_payload["html"][/#guest_token=([^"&'\s<>]+)/, 1]
      expect(GuestOrderAccess.find(CGI.unescape(guest_token))&.id).to eq(guest_order.id)

      # 2. Online door-card order completed via OrderLifecycle (no token at checkout creation)
      door_order = create(
        :order,
        event: event,
        user: nil,
        status: :pending,
        source: "box_office",
        payment_method: "door_card_link",
        buyer_email: "doorcard@example.test",
        subtotal_cents: 2500,
        service_fee_cents: 0,
        total_cents: 2500,
        expires_at: 15.minutes.from_now,
        guest_access_expires_at: nil
      )
      door_item = create(:order_item, order: door_order, ticket_type: spectator_type, quantity: 1, unit_price_cents: 2500, subtotal_cents: 2500)
      InventoryHold.create!(order: door_order, event: event, order_item: door_item, ticket_type: spectator_type, quantity: 1, expires_at: 15.minutes.from_now)
      door_payment = create(:payment, order: door_order, amount_cents: 2500, status: :pending, provider: "stripe")
      expect(Commerce::OrderLifecycle.complete!(door_order, payment: door_payment)).to eq(:completed)
      door_delivery = MessageDelivery.find_by!(order_id: door_order.id, template: "order_confirmation")
      MessageDeliveryJob.perform_now(door_delivery.id)
      door_token = door_delivery.reload.effective_outbound_payload["html"][/#guest_token=([^"&'\s<>]+)/, 1]
      expect(GuestOrderAccess.find(CGI.unescape(door_token))&.id).to eq(door_order.id)

      # 3. Recoverable older guest order whose guest_access_expires_at was nil
      legacy_order = create(
        :order,
        event: event,
        user: nil,
        status: :completed,
        buyer_email: "legacy@example.test",
        guest_access_expires_at: nil
      )
      create(:ticket, order: legacy_order, event: event, ticket_type: spectator_type)
      resend_delivery = FulfillmentResender.call(order: legacy_order, requested_by: owner)
      MessageDeliveryJob.perform_now(resend_delivery.id)
      legacy_token = resend_delivery.reload.effective_outbound_payload["html"][/#guest_token=([^"&'\s<>]+)/, 1]
      expect(GuestOrderAccess.find(CGI.unescape(legacy_token))&.id).to eq(legacy_order.id)
    end
  end
end
