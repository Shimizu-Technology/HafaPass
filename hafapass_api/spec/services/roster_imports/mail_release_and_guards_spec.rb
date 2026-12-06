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

    it "rejects > 500 explicit participant_ticket_ids or order_ids with 422 batch_too_large (SF-2)" do
      with_mail_release_enabled(true) do
        expect {
          RosterImports::MailReleaser.call(
            organization: organization,
            event: event,
            actor: owner,
            participant_ticket_ids: (1..501).to_a
          )
        }.to raise_error(RosterImports::MailReleaser::Error) do |err|
          expect(err.code).to eq("batch_too_large")
          expect(err.status).to eq(:unprocessable_entity)
        end

        expect {
          RosterImports::MailReleaser.call(
            organization: organization,
            event: event,
            actor: owner,
            order_ids: (1..501).to_a
          )
        }.to raise_error(RosterImports::MailReleaser::Error) do |err|
          expect(err.code).to eq("batch_too_large")
          expect(err.status).to eq(:unprocessable_entity)
        end
      end
    end

    it "pre-validates explicit multi-target batches so one erased target fails with 422 and commits zero releases (SF-3)" do
      valid_issued = issue_manual_participant!(name: "Valid Target", email: "valid-sf3@example.test", member_id: "M-SF3-1")
      erased_issued = issue_manual_participant!(name: "Erased Target", email: "erased-sf3@example.test", member_id: "M-SF3-2")
      valid_pt = RosterParticipantTicket.find_by!(order_id: valid_issued.order.id)
      erased_pt = RosterParticipantTicket.find_by!(order_id: erased_issued.order.id)
      erased_pt.update!(status: "erased", confirmation_state: "erased", erased_at: Time.current)

      with_mail_release_enabled(true) do
        expect {
          RosterImports::MailReleaser.call(
            organization: organization,
            event: event,
            actor: owner,
            participant_ticket_ids: [valid_pt.id, erased_pt.id]
          )
        }.to raise_error(RosterImports::MailReleaser::Error) do |err|
          expect(err.code).to eq("participant_erased")
          expect(err.status).to eq(:unprocessable_entity)
        end

        expect(valid_pt.reload.confirmation_state).to eq("held")
        expect(valid_pt.active_message_delivery_id).to be_nil
        expect(erased_pt.reload.confirmation_state).to eq("erased")
        expect(MessageDelivery.count).to eq(0)
        expect(enqueued_jobs.select { |j| j[:job] == MessageDeliveryJob }).to be_empty
      end
    end

    it "enqueues already-committed deliveries in ensure if a concurrent mid-batch error interrupts an explicit release (SF-3)" do
      first_issued = issue_manual_participant!(name: "First Target", email: "first-sf3@example.test", member_id: "M-SF3-3")
      second_issued = issue_manual_participant!(name: "Second Target", email: "second-sf3@example.test", member_id: "M-SF3-4")
      first_pt = RosterParticipantTicket.find_by!(order_id: first_issued.order.id)
      second_pt = RosterParticipantTicket.find_by!(order_id: second_issued.order.id)

      with_mail_release_enabled(true) do
        releaser = RosterImports::MailReleaser.new(
          organization: organization,
          event: event,
          actor: owner,
          participant_ticket_ids: [first_pt.id, second_pt.id]
        )
        call_count = 0
        allow(releaser).to receive(:release_one!).and_wrap_original do |orig, target, **kwargs|
          call_count += 1
          if call_count == 2
            second_pt.update!(status: "erased", confirmation_state: "erased", erased_at: Time.current)
          end
          orig.call(target, **kwargs)
        end

        # A later under-lock rejection after a commit returns a partial result
        # naming both the released and the rejected target.
        result = releaser.call
        expect(result.released_count).to eq(1)
        expect(result.rejected_count).to eq(1)
        expect(result.items.map { |item| [item.participant_ticket_id, item.outcome, item.reason_code] })
          .to eq([[first_pt.id, "released", nil], [second_pt.id, "rejected", "participant_erased"]])

        # First target committed before the concurrent race on target 2 AND was enqueued (not stranded)
        expect(first_pt.reload.confirmation_state).to eq("released")
        first_delivery = first_pt.active_message_delivery
        expect(first_delivery).to be_present
        enqueued_delivery_ids = enqueued_jobs.select { |j| j[:job] == MessageDeliveryJob }.map { |j| j[:args].first }
        expect(enqueued_delivery_ids).to eq([first_delivery.id])
      end
    end

    it "enqueues already-committed deliveries in ensure when an unexpected error interrupts the batch (SF-3)" do
      first_issued = issue_manual_participant!(name: "First Crash", email: "first-crash@example.test", member_id: "M-SF3-5")
      second_issued = issue_manual_participant!(name: "Second Crash", email: "second-crash@example.test", member_id: "M-SF3-6")
      first_pt = RosterParticipantTicket.find_by!(order_id: first_issued.order.id)
      second_pt = RosterParticipantTicket.find_by!(order_id: second_issued.order.id)

      with_mail_release_enabled(true) do
        releaser = RosterImports::MailReleaser.new(
          organization: organization, event: event, actor: owner, participant_ticket_ids: [first_pt.id, second_pt.id]
        )
        call_count = 0
        allow(releaser).to receive(:release_one!).and_wrap_original do |orig, target, **kwargs|
          call_count += 1
          raise ActiveRecord::ConnectionNotEstablished, "connection lost" if call_count == 2

          orig.call(target, **kwargs)
        end

        expect { releaser.call }.to raise_error(ActiveRecord::ConnectionNotEstablished)
        first_delivery = first_pt.reload.active_message_delivery
        expect(first_pt.confirmation_state).to eq("released")
        expect(second_pt.reload.confirmation_state).to eq("held")
        enqueued_delivery_ids = enqueued_jobs.select { |j| j[:job] == MessageDeliveryJob }.map { |j| j[:args].first }
        expect(enqueued_delivery_ids).to eq([first_delivery.id])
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

    it "extends guest-link expiry for postponed events on event_change and direct order_access_url while taking zero order locks inside delivery lock (SF1)" do
      guest_order = create(
        :order,
        event: event,
        user: nil,
        status: :completed,
        buyer_email: "postponed-guest@example.test",
        guest_access_expires_at: 30.days.from_now
      )
      create(:ticket, order: guest_order, event: event, ticket_type: spectator_type)
      original_expiry = guest_order.guest_access_expires_at

      # Postpone event well past the original guest access window
      new_start = 90.days.from_now.change(usec: 0)
      new_end = new_start + 8.hours
      event.update!(starts_at: new_start, ends_at: new_end)
      expected_min_expiry = new_end + GuestOrderAccess::AFTER_EVENT

      # 1. Direct order_access_url (outside delivery lock) extends guest expiry
      direct_order = create(
        :order,
        event: event,
        user: nil,
        status: :completed,
        buyer_email: "direct-postponed@example.test",
        guest_access_expires_at: original_expiry
      )
      direct_url = EmailService.send(:order_access_url, direct_order)
      expect(direct_order.reload.guest_access_expires_at).to be >= expected_min_expiry - 1.second
      direct_token = CGI.unescape(direct_url[/#guest_token=([^"&'\s<>]+)/, 1])
      expect(GuestOrderAccess.find(direct_token)&.id).to eq(direct_order.id)

      # 2. MessageDeliveryJob for postponed event_change extends guest expiry
      # BEFORE acquiring the delivery lock, and rendering under the delivery lock
      # takes ZERO order locks.
      change = EventChange.create!(
        event: event,
        change_type: "postponed",
        occurred_at: Time.current,
        before_data: { "starts_at" => 7.days.from_now.iso8601 },
        after_data: { "starts_at" => new_start.iso8601 }
      )
      change_delivery = MessageDelivery.create!(
        order: guest_order,
        event: event,
        channel: "email",
        template: "event_change",
        recipient: guest_order.buyer_email,
        provider: "simulated",
        idempotency_key: "sf1-postponed-change/#{change.id}/#{guest_order.id}",
        metadata: { "event_change_id" => change.id, "audience" => "buyer" },
        status: :queued
      )

      # Scope the monitor to the job's own prepare_delivery_payload call (the
      # job renders a separately loaded instance, not change_delivery).
      order_locks_during_render = 0
      monitored_renders = []
      rendering = false
      allow(EmailService).to receive(:prepare_delivery_payload).and_wrap_original do |orig, d|
        monitored_renders << d.rendering_under_delivery_lock
        rendering = true
        orig.call(d)
      ensure
        rendering = false
      end
      subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |*, payload|
        order_locks_during_render += 1 if rendering && payload[:sql].to_s.match?(/FROM "orders".*FOR (NO KEY )?UPDATE/i)
      end

      begin
        MessageDeliveryJob.perform_now(change_delivery.id)
      ensure
        ActiveSupport::Notifications.unsubscribe(subscriber)
      end

      expect(monitored_renders).to eq([true])
      expect(order_locks_during_render).to eq(0)
      expect(change_delivery.reload.status).to eq("sent")
      expect(guest_order.reload.guest_access_expires_at).to be >= expected_min_expiry - 1.second

      raw_token = change_delivery.effective_outbound_payload["html"][/#guest_token=([^"&'\s<>]+)/, 1]
      expect(raw_token).to be_present
      cred = GuestOrderAccess.challenge_credential(CGI.unescape(raw_token))
      expect(cred.expires_at).to be >= expected_min_expiry - 1.second
    end
  end

  describe "non-confirmation mail eligibility for released roster participants (B2)" do
    it "delivers single and multi-order recovery, event change, reminder, cancellation, and refund notices to released participants while blocking held/no-email/erased confirmations" do
      with_mail_release_enabled(true) do
        issued = issue_manual_participant!(name: "Released Athlete", email: "released-b2@example.test", member_id: "B2-REL-1")
        pt = RosterParticipantTicket.find_by!(order_id: issued.order.id)

        rel = RosterImports::MailReleaser.call(
          organization: organization, event: event, actor: owner, participant_ticket_ids: [pt.id]
        )
        confirmation_delivery = MessageDelivery.find(rel.items.sole.delivery_id)
        MessageDeliveryJob.perform_now(confirmation_delivery.id)
        expect(confirmation_delivery.reload.status).to eq("sent")
        expect(pt.reload.active_message_delivery_id).to eq(confirmation_delivery.id)

        # (a1) Single-order self-service order recovery for released roster participant
        clear_enqueued_jobs
        OrderRecoveryRequestJob.perform_now(email: "released-b2@example.test", request_id: "b2-single-rec")
        single_rec = MessageDelivery.where(template: "order_recovery", recipient: "released-b2@example.test").order(:id).last
        expect(single_rec).to be_present
        MessageDeliveryJob.perform_now(single_rec.id)
        expect(single_rec.reload.status).to eq("sent")

        # (a2) Multi-order self-service order recovery (released roster order + normal paid order)
        # Ensure paid_order is older so the released roster order is the primary delivery.order
        released_order = issued.order.reload
        paid_order = create(:order, event: event, user: nil, status: :completed, buyer_email: "released-b2@example.test", created_at: 1.hour.ago)
        create(:ticket, order: paid_order, event: event, ticket_type: spectator_type)
        GuestOrderAccess.issue!(paid_order)
        multi_rec = EmailService.send_order_recovery_async([released_order, paid_order])
        expect(multi_rec).to be_present
        expect(multi_rec.order_id).to eq(released_order.id)
        expect(multi_rec.metadata["order_ids"]).to contain_exactly(released_order.id, paid_order.id)
        MessageDeliveryJob.perform_now(multi_rec.id)
        expect(multi_rec.reload.status).to eq("sent")

        # (b1) Event change notice (reschedule/postponement)
        new_start = 20.days.from_now.change(usec: 0)
        event.update!(starts_at: new_start, ends_at: new_start + 8.hours)
        reschedule = EventChange.create!(
          event: event,
          change_type: "postponed",
          occurred_at: Time.current,
          before_data: { "starts_at" => 7.days.from_now.iso8601 },
          after_data: { "starts_at" => new_start.iso8601 }
        )
        change_delivery = MessageDelivery.create!(
          order: issued.order,
          event: event,
          channel: "email",
          template: "event_change",
          recipient: "released-b2@example.test",
          provider: "simulated",
          idempotency_key: "b2-event-change/#{reschedule.id}/#{issued.order.id}",
          metadata: { "event_change_id" => reschedule.id, "audience" => "buyer" },
          status: :queued
        )
        MessageDeliveryJob.perform_now(change_delivery.id)
        expect(change_delivery.reload.status).to eq("sent")

        # (b2) Event reminder notice
        reminder_user = create(:user, email: "released-b2@example.test")
        reminder = EventReminder.create!(event: event, user: reminder_user, remind_at: 1.hour.ago, status: :pending)
        reminder_delivery = MessageDelivery.create!(
          order: issued.order,
          event: event,
          requested_by: reminder_user,
          channel: "email",
          template: "event_reminder",
          recipient: "released-b2@example.test",
          provider: "simulated",
          idempotency_key: "b2-event-reminder/#{reminder.id}",
          metadata: { "event_reminder_id" => reminder.id, "scheduled_for" => reminder.remind_at.iso8601(6) },
          status: :queued
        )
        MessageDeliveryJob.perform_now(reminder_delivery.id)
        expect(reminder_delivery.reload.status).to eq("sent")

        # (c1) Event cancellation notice (even after event is cancelled!)
        event.update!(status: :cancelled)
        cancellation = EventChange.create!(
          event: event,
          change_type: "cancelled",
          occurred_at: Time.current,
          before_data: { "status" => "published" },
          after_data: { "status" => "cancelled" }
        )
        cancel_delivery = MessageDelivery.create!(
          order: issued.order,
          event: event,
          channel: "email",
          template: "event_change",
          recipient: "released-b2@example.test",
          provider: "simulated",
          idempotency_key: "b2-event-cancel/#{cancellation.id}/#{issued.order.id}",
          metadata: { "event_change_id" => cancellation.id, "audience" => "buyer" },
          status: :queued
        )
        MessageDeliveryJob.perform_now(cancel_delivery.id)
        expect(cancel_delivery.reload.status).to eq("sent")

        # (c2) Refund notification (even after order/event cancelled & refunded)
        payment = create(:payment, order: issued.order, amount_cents: 1000, status: :succeeded, provider: "stripe")
        refund = Refund.create!(
          order: issued.order,
          payment: payment,
          amount_cents: 1000,
          status: :succeeded,
          reason: "Event cancelled",
          idempotency_key: "b2-refund/#{SecureRandom.uuid}"
        )
        issued.order.update!(status: :refunded)
        refund_delivery = EmailService.send_refund_notification_async(issued.order, refund: refund)
        MessageDeliveryJob.perform_now(refund_delivery.id)
        expect(refund_delivery.reload.status).to eq("sent")

        # (d) Held, no-email, and erased roster confirmations remain strictly blocked!
        event.update!(status: :published)
        held_issued = issue_manual_participant!(name: "Held Guard", email: "held-b2@example.test", member_id: "B2-HELD-1")
        held_direct = MessageDelivery.create!(
          order: held_issued.order,
          event: event,
          channel: "email",
          template: "order_confirmation",
          recipient: "held-b2@example.test",
          provider: "simulated",
          idempotency_key: "b2-held-direct/#{held_issued.order.id}",
          status: :queued
        )
        MessageDeliveryJob.perform_now(held_direct.id)
        expect(held_direct.reload.status).to eq("cancelled")
        expect(held_direct.last_error).to include("held")

        no_email_issued = issue_manual_participant!(
          name: "NoEmail Guard", email: nil, member_id: "B2-NOEMAIL-1", issue_without_email: true
        )
        no_email_direct = MessageDelivery.create!(
          order: no_email_issued.order,
          event: event,
          channel: "email",
          template: "fulfillment_resend",
          recipient: "override-attempt@example.test",
          provider: "simulated",
          idempotency_key: "b2-noemail-direct/#{no_email_issued.order.id}",
          status: :queued
        )
        MessageDeliveryJob.perform_now(no_email_direct.id)
        expect(no_email_direct.reload.status).to eq("cancelled")
        expect(no_email_direct.last_error).to include("no-email")

        erased_issued = issue_manual_participant!(name: "Erased Guard", email: "erased-b2@example.test", member_id: "B2-ERASED-1")
        erased_pt = RosterParticipantTicket.find_by!(order_id: erased_issued.order.id)
        erased_pt.update!(status: "erased", confirmation_state: "erased", erased_at: Time.current)
        erased_direct = MessageDelivery.create!(
          order: erased_issued.order,
          event: event,
          channel: "email",
          template: "order_confirmation",
          recipient: "erased-b2@example.test",
          provider: "simulated",
          idempotency_key: "b2-erased-direct/#{erased_issued.order.id}",
          status: :queued
        )
        MessageDeliveryJob.perform_now(erased_direct.id)
        expect(erased_direct.reload.status).to eq("cancelled")
        expect(erased_direct.last_error).to include("erased")
      end
    end
  end
end
