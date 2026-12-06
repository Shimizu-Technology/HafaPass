# frozen_string_literal: true

require "rails_helper"

RSpec.describe SendTicketRemindersJob do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  let(:now) { Time.zone.parse("2027-03-10 09:00:00 UTC") }
  let(:event) do
    create(
      :event,
      :published,
      title: "Copa de Marianas 2027",
      venue_name: "UOG Calvo Field House",
      venue_address: "303 University Dr, Mangilao, GU 96923",
      venue_city: "Mangilao",
      latitude: 13.4312,
      longitude: 144.8015,
      getting_there_notes: "Enter through the north parking lot gate.",
      starts_at: now + 36.hours,
      ends_at: now + 42.hours,
      doors_open_at: now + 35.hours,
      timezone: "Pacific/Guam"
    )
  end
  let(:ticket_type) { create(:ticket_type, event: event, name: "General Admission", price_cents: 2500) }

  def with_ticket_reminders_flag(value)
    previous = ENV["EVENT_TICKET_REMINDER_EMAILS_ENABLED"]
    if value.nil?
      ENV.delete("EVENT_TICKET_REMINDER_EMAILS_ENABLED")
    else
      ENV["EVENT_TICKET_REMINDER_EMAILS_ENABLED"] = value
    end
    yield
  ensure
    if previous.nil?
      ENV.delete("EVENT_TICKET_REMINDER_EMAILS_ENABLED")
    else
      ENV["EVENT_TICKET_REMINDER_EMAILS_ENABLED"] = previous
    end
  end

  def create_order_with_ticket(event_record: event, ticket_type_record: ticket_type, order_attrs: {}, ticket_attrs: {})
    order = create(:order, { event: event_record, status: :completed }.merge(order_attrs))
    ticket = create(:ticket, { order: order, event: event_record, ticket_type: ticket_type_record, status: :issued }.merge(ticket_attrs))
    [order, ticket]
  end

  def create_roster_order(event_record: event, ticket_type_record: ticket_type, email: "athlete@example.com",
    confirmation_state: "held", participant_status: "active", no_email: false)
    allocation = InventoryAllocation.create!(
      ticket_type: ticket_type_record,
      name: "Roster Hold #{SecureRandom.hex(4)}",
      purpose: "comps",
      quantity: 10
    )
    order = create(
      :order,
      event: event_record,
      user: nil,
      status: :completed,
      source: "roster_import",
      buyer_email: email,
      buyer_name: "Roster Athlete",
      subtotal_cents: 0,
      service_fee_cents: 0,
      total_cents: 0,
      guest_access_expires_at: nil
    )
    ticket = create(:ticket, order: order, event: event_record, ticket_type: ticket_type_record, status: :issued,
      attendee_name: "Roster Athlete", attendee_email: email)
    participant = RosterParticipant.create!(
      organization: event_record.organization,
      event: event_record,
      active_order: order,
      active_ticket: ticket,
      display_name: "Roster Athlete",
      contact_email: no_email ? nil : email,
      contact_hold_state: no_email ? "absent" : "present",
      email_delivery_intent: no_email ? "no_email" : "held",
      issuance_status: participant_status == "active" ? "issued" : participant_status,
      source_channel: "bulk_import"
    )
    RosterParticipantTicket.create!(
      organization: event_record.organization,
      event: event_record,
      roster_participant: participant,
      order: order,
      ticket: ticket,
      inventory_allocation: allocation,
      issuance_kind: "bulk_import",
      email_intent: no_email ? "no_email" : "held",
      confirmation_state: no_email ? "no_email" : confirmation_state,
      confirmation_released_at: confirmation_state == "released" ? now - 1.hour : nil,
      status: participant_status
    )
    [order, ticket]
  end

  before do
    clear_enqueued_jobs
  end

  it "is scheduled hourly in config/recurring.yml across environments" do
    schedule = YAML.safe_load(Rails.root.join("config/recurring.yml").read, aliases: true)

    %w[production staging development test].each do |env_name|
      entry = schedule.fetch(env_name).fetch("ticket_reminders")
      expect(entry.fetch("class")).to eq("SendTicketRemindersJob")
      expect(entry.fetch("schedule")).to eq("every hour")
    end
  end

  describe "feature switch (OFF by default)" do
    it "stays strictly off unless EVENT_TICKET_REMINDER_EMAILS_ENABLED is exactly true" do
      order, _ticket = create_order_with_ticket(order_attrs: { buyer_email: "guest@example.com" })

      [nil, "", "false", "1", "TRUE", "yes"].each do |flag_value|
        with_ticket_reminders_flag(flag_value) do
          logged = []
          allow(Rails.logger).to receive(:info) { |msg| logged << msg }

          result = described_class.perform_now(at: now)

          expect(result).to have_attributes(
            events_checked: 0,
            enqueued: 0,
            skipped_existing: 0,
            skipped_ineligible: 0,
            skipped_suppressed: 0
          )
          expect(MessageDelivery.where(template: "ticket_reminder")).to be_empty
          expect(enqueued_jobs.select { |job| job["job_class"] == "MessageDeliveryJob" }).to be_empty
          expect(logged).to include("[TicketReminders] skipped=true reason=disabled")
          expect(EmailService.send_ticket_reminder_async(order, event: event, at: now)).to be_nil
        end
      end
    end

    it "halts already-queued ticket_reminder deliveries immediately at pre-lock when flipped OFF" do
      order, _ticket = create_order_with_ticket(order_attrs: { user: nil, buyer_email: "guest-pause@example.com", guest_access_expires_at: nil })
      delivery = nil

      with_ticket_reminders_flag("true") do
        described_class.perform_now(at: now)
        delivery = MessageDelivery.find_by!(order: order, template: "ticket_reminder")
      end

      with_ticket_reminders_flag("false") do
        allow(EmailService).to receive(:send_delivery_payload)
        allow(Resend::Emails).to receive(:send)

        MessageDeliveryJob.new.perform(delivery.id)

        expect(delivery.reload).to have_attributes(status: "queued", attempts: 0, sent_at: nil, provider_id: nil)
        expect(order.reload.guest_access_expires_at).to be_nil
        expect(EmailService).not_to have_received(:send_delivery_payload)
        expect(Resend::Emails).not_to have_received(:send)
      end
    end

    it "halts mid-flight at the dispatch gate right before provider I/O when flipped OFF after preparation" do
      order, _ticket = create_order_with_ticket(order_attrs: { user: nil, buyer_email: "midflight@example.com" })
      delivery = nil

      with_ticket_reminders_flag("true") do
        described_class.perform_now(at: now)
        delivery = MessageDelivery.find_by!(order: order, template: "ticket_reminder")
      end

      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend::Emails).to receive(:send)

      # Simulate flipping the env switch OFF mid-flight right after payload preparation
      # and lease claim, immediately before provider transport.
      allow(TicketReminders::Eligibility).to receive(:enabled?).and_return(true, true, false, false)

      travel_to(now) do
        MessageDeliveryJob.new.perform(delivery.id)
      end

      delivery.reload
      expect(delivery).to have_attributes(
        status: "queued",
        attempts: 0,
        sent_at: nil,
        provider_id: nil,
        send_lease_token: nil,
        send_lease_expires_at: nil,
        provider_outcome_unknown: false
      )
      expect(Resend::Emails).not_to have_received(:send)
    end

    it "prevents RuntimeRecoveryJob from re-enqueueing paused ticket_reminder deliveries while OFF" do
      order, _ticket = create_order_with_ticket(order_attrs: { buyer_email: "recovery-pause@example.com" })
      delivery = nil

      with_ticket_reminders_flag("true") do
        described_class.perform_now(at: now)
        delivery = MessageDelivery.find_by!(order: order, template: "ticket_reminder")
      end
      clear_enqueued_jobs

      allow(RuntimeConfiguration).to receive(:solid_queue?).and_return(true)
      allow(Admissions::ScanAccessBackfill).to receive(:within_post_boot_window?).and_return(false)

      with_ticket_reminders_flag(nil) do
        RuntimeRecoveryJob.new.perform
        expect(enqueued_jobs.select { |job| job["job_class"] == "MessageDeliveryJob" && job["arguments"] == [delivery.id] }).to be_empty
      end

      with_ticket_reminders_flag("true") do
        RuntimeRecoveryJob.new.perform
        expect(enqueued_jobs.select { |job| job["job_class"] == "MessageDeliveryJob" && job["arguments"] == [delivery.id] }.size).to eq(1)
      end
    end
  end

  describe "24-48h window, event status, order/ticket/roster eligibility, and suppression" do
    it "sends reminders only for published events in the 24-48h window" do
      in_window_lower = create(:event, :published, starts_at: now + 24.hours, ends_at: now + 28.hours)
      in_window_upper = create(:event, :published, starts_at: now + 48.hours, ends_at: now + 52.hours)
      too_soon = create(:event, :published, starts_at: now + 23.hours + 59.minutes, ends_at: now + 28.hours)
      too_far = create(:event, :published, starts_at: now + 48.hours + 1.minute, ends_at: now + 52.hours)
      draft_event = create(:event, status: :draft, starts_at: now + 36.hours, ends_at: now + 40.hours)
      cancelled_event = create(:event, :cancelled, starts_at: now + 36.hours, ends_at: now + 40.hours)
      postponed_event = create(:event, status: :postponed, starts_at: now + 36.hours, ends_at: now + 40.hours)
      archived_event = create(:event, status: :archived, starts_at: now + 36.hours, ends_at: now + 40.hours)
      ended_event = create(:event, :completed, starts_at: now - 4.hours, ends_at: now - 1.hour)

      [in_window_lower, in_window_upper, too_soon, too_far, draft_event, cancelled_event,
       postponed_event, archived_event, ended_event].each_with_index do |ev, idx|
        tt = create(:ticket_type, event: ev)
        create_order_with_ticket(event_record: ev, ticket_type_record: tt,
          order_attrs: { buyer_email: "buyer#{idx}@example.com" })
      end

      with_ticket_reminders_flag("true") do
        result = described_class.perform_now(at: now)
        expect(result.events_checked).to eq(2)
        expect(result.enqueued).to eq(2)
      end

      reminded_event_ids = MessageDelivery.where(template: "ticket_reminder").pluck(:event_id)
      expect(reminded_event_ids).to contain_exactly(in_window_lower.id, in_window_upper.id)
    end

    it "covers signed-in and guest orders (transactional without marketing opt-in) and skips ineligible orders" do
      buyer = create(:user, email: "account@example.com")
      other_user = create(:user, email: "transferee@example.com")

      signed_in_order, _t1 = create_order_with_ticket(
        order_attrs: { user: buyer, buyer_email: buyer.email, marketing_opt_in: false }
      )
      MarketingUnsubscribe.create!(organization: event.organization, email: buyer.email, unsubscribed_at: 1.day.ago)

      guest_order, _t2 = create_order_with_ticket(
        order_attrs: { user: nil, buyer_email: "guest@example.com", marketing_opt_in: false }
      )

      partial_refund_order, _t3 = create_order_with_ticket(
        order_attrs: { status: :partially_refunded, buyer_email: "partial@example.com" }
      )
      create(:ticket, order: partial_refund_order, event: event, ticket_type: ticket_type, status: :cancelled)

      released_roster_order, _t4 = create_roster_order(
        email: "released-athlete@example.com", confirmation_state: "released", participant_status: "active"
      )

      # Ineligible orders that MUST be skipped:
      create_order_with_ticket(order_attrs: { status: :pending, buyer_email: "pending@example.com" })
      create_order_with_ticket(order_attrs: { status: :cancelled, buyer_email: "cancelled@example.com" })
      create_order_with_ticket(order_attrs: { status: :refunded, buyer_email: "refunded@example.com" })
      create_order_with_ticket(order_attrs: { status: :expired, buyer_email: "expired@example.com" })
      create_order_with_ticket(order_attrs: { buyer_email: "zero-active@example.com" }, ticket_attrs: { status: :cancelled })
      create_order_with_ticket(order_attrs: { buyer_email: "checked-in@example.com" }, ticket_attrs: { status: :checked_in })
      create_order_with_ticket(order_attrs: { buyer_email: "transferred-status@example.com" }, ticket_attrs: { status: :transferred })
      create_order_with_ticket(
        order_attrs: { user: buyer, buyer_email: "transferred-away@example.com" },
        ticket_attrs: { holder_user: other_user, holder_email: other_user.email }
      )
      create(:order, event: event, status: :completed, buyer_email: "catalog-only@example.com") # 0 tickets

      disputed_order, _dt = create_order_with_ticket(order_attrs: { buyer_email: "disputed@example.com" })
      Dispute.create!(order: disputed_order, provider_dispute_id: "dp_test_1", amount_cents: 5250,
        status: :open, opened_at: now - 1.hour)

      held_roster_order, _ht = create_roster_order(
        email: "held-athlete@example.com", confirmation_state: "held", participant_status: "active"
      )
      create_roster_order(
        email: "no-email-roster-abc123@hafapass.invalid", confirmation_state: "released",
        participant_status: "active", no_email: true
      )
      create_roster_order(
        email: "voided-athlete@example.com", confirmation_state: "released", participant_status: "voided"
      )
      create_order_with_ticket(order_attrs: { buyer_email: "walkin-123@boxoffice.local" })
      create_order_with_ticket(order_attrs: { buyer_email: "deleted@privacy.invalid", retention_anonymized_at: 1.day.ago })

      # Suppressed recipients (hard bounce, provider suppression, privacy suppression):
      bounced_order, _bt = create_order_with_ticket(order_attrs: { buyer_email: "hardbounce@example.com" })
      create(:message_delivery, order: bounced_order, event: event, recipient: "hardbounce@example.com", status: :bounced)

      privacy_order, _pt = create_order_with_ticket(order_attrs: { buyer_email: "erased@example.com" })
      PrivacyEmailSuppression.suppress!("erased@example.com")

      # Transient bounce MUST NOT block the reminder:
      transient_order, _tt = create_order_with_ticket(order_attrs: { buyer_email: "transient@example.com" })
      create(
        :message_delivery,
        order: transient_order,
        event: event,
        recipient: "transient@example.com",
        status: :bounced,
        metadata: { "bounce_classification" => "transient" }
      )

      with_ticket_reminders_flag("true") do
        result = described_class.perform_now(at: now)
        expect(result.enqueued).to eq(5)
        expect(result.skipped_suppressed).to eq(2)
      end

      reminded_order_ids = MessageDelivery.where(template: "ticket_reminder").pluck(:order_id)
      expect(reminded_order_ids).to contain_exactly(
        signed_in_order.id,
        guest_order.id,
        partial_refund_order.id,
        released_roster_order.id,
        transient_order.id
      )
      # Held roster order must NEVER have guest access issued or leaked
      expect(held_roster_order.reload.guest_access_expires_at).to be_nil
      expect(MessageDelivery.where(order: held_roster_order, template: "ticket_reminder")).to be_empty
    end
  end

  describe "idempotency across retries, restarts, and concurrent runs" do
    it "sends at most one reminder per order + event window across repeated hourly ticks" do
      order, _ticket = create_order_with_ticket(order_attrs: { buyer_email: "idempotent@example.com" })

      with_ticket_reminders_flag("true") do
        first = described_class.perform_now(at: event.starts_at - 48.hours)
        second = described_class.perform_now(at: event.starts_at - 36.hours)
        third = described_class.perform_now(at: event.starts_at - 24.hours)

        expect(first.enqueued).to eq(1)
        expect(second).to have_attributes(enqueued: 0, skipped_existing: 1)
        expect(third).to have_attributes(enqueued: 0, skipped_existing: 1)
      end

      expect(MessageDelivery.where(order: order, event: event, template: "ticket_reminder").count).to eq(1)
      expect(enqueued_jobs.select { |job| job["job_class"] == "MessageDeliveryJob" }.size).to eq(1)
    end

    it "handles a concurrent RecordNotUnique race on idempotency_key without crashing or double-enqueueing" do
      order, _ticket = create_order_with_ticket(order_attrs: { buyer_email: "race@example.com" })
      key = TicketReminders::Eligibility.idempotency_key(order: order, event: event)
      existing = create(
        :message_delivery,
        order: order,
        event: event,
        template: "ticket_reminder",
        recipient: "race@example.com",
        idempotency_key: key,
        status: :queued
      )

      with_ticket_reminders_flag("true") do
        allow(EmailService).to receive(:create_delivery).and_raise(ActiveRecord::RecordNotUnique.new("duplicate key"))

        delivery = EmailService.send_ticket_reminder_async(order, event: event, at: now)

        expect(delivery.id).to eq(existing.id)
        expect(enqueued_jobs.select { |job| job["job_class"] == "MessageDeliveryJob" }).to be_empty
      end
    end

    it "sends one reminder per upcoming included night for multi-night pass orders" do
      pass_event = create(:event, :published, title: "Island Festival Pass", starts_at: now + 10.hours, ends_at: now + 90.hours)
      night_one = create(:event, :published, title: "Night 1", starts_at: now + 30.hours, ends_at: now + 34.hours)
      night_two = create(:event, :published, title: "Night 2", starts_at: now + 72.hours, ends_at: now + 76.hours)
      pass_type = create(:ticket_type, event: pass_event, name: "Weekend Pass", is_pass: true)
      pass_order = create(:order, event: pass_event, status: :completed, buyer_email: "passbuyer@example.com")
      parent = create(:ticket, order: pass_order, event: pass_event, ticket_type: pass_type, status: :issued)
      create(:ticket, order: pass_order, event: night_one, ticket_type: pass_type, parent_ticket: parent, status: :issued)
      create(:ticket, order: pass_order, event: night_two, ticket_type: pass_type, parent_ticket: parent, status: :issued)

      with_ticket_reminders_flag("true") do
        first = described_class.perform_now(at: now)
        expect(first.enqueued).to eq(1)
        expect(MessageDelivery.where(order: pass_order, template: "ticket_reminder").pluck(:event_id)).to eq([night_one.id])

        second = described_class.perform_now(at: now + 36.hours)
        expect(second.enqueued).to eq(1)
        expect(MessageDelivery.where(order: pass_order, template: "ticket_reminder").pluck(:event_id)).to contain_exactly(night_one.id, night_two.id)
      end
    end
  end

  describe "email content, GuestOrderAccess lock safety, Wallet guidance, and VenueDirections privacy" do
    it "delivers a signed-in buyer reminder with order + ticket links, Wallet guidance, and physical venue directions" do
      buyer = create(:user, email: "signedin@example.com")
      order, ticket = create_order_with_ticket(
        order_attrs: { user: buyer, buyer_email: buyer.email, buyer_name: "<b>Maria</b>" },
        ticket_attrs: { attendee_name: "Maria Cruz" }
      )
      allow(Wallet::ApplePassGenerator).to receive(:enabled?).and_return(true)
      allow(Wallet::GoogleSaveLink).to receive(:enabled?).and_return(true)

      with_ticket_reminders_flag("true") do
        travel_to(now) do
          described_class.perform_now(at: now)
          delivery = MessageDelivery.find_by!(order: order, template: "ticket_reminder")
          MessageDeliveryJob.new.perform(delivery.id)

          payload = delivery.reload.effective_outbound_payload
          html = payload.fetch("html")
          expect(delivery).to be_sent
          expect(payload.fetch("to")).to eq("signedin@example.com")
          expect(payload.fetch("subject")).to eq("Your tickets for Copa de Marianas 2027 — coming up soon")
          expect(html).to include(
            "&lt;b&gt;Maria&lt;/b&gt;",
            "/orders/#{order.id}/confirmation",
            "/tickets/#{ticket.display_credential}",
            "/my-tickets",
            "Apple Wallet or Google Wallet",
            "303 University Dr, Mangilao, GU 96923",
            "Enter through the north parking lot gate.",
            "https://www.google.com/maps/dir/?api=1&amp;destination=13.4312,144.8015"
          )
          expect(html).not_to include("#guest_token=")
          expect(html).not_to include("<b>Maria</b>")
        end
      end
    end

    it "refreshes guest access BEFORE taking the delivery lock and never calls GuestOrderAccess.issue! while locked" do
      order, _ticket = create_order_with_ticket(
        order_attrs: { user: nil, buyer_email: "guest-link@example.com", guest_access_expires_at: nil }
      )
      allow(Wallet::ApplePassGenerator).to receive(:enabled?).and_return(false)
      allow(Wallet::GoogleSaveLink).to receive(:enabled?).and_return(false)

      with_ticket_reminders_flag("true") do
        travel_to(now) do
          described_class.perform_now(at: now)
          delivery = MessageDelivery.find_by!(order: order, template: "ticket_reminder")

          expect(GuestOrderAccess).not_to receive(:issue!)
          MessageDeliveryJob.new.perform(delivery.id)

          expect(delivery.reload).to be_sent
          expect(order.reload.guest_access_expires_at).to be > event.ends_at

          html = delivery.effective_outbound_payload.fetch("html")
          match = html.match(%r{/orders/#{order.id}/confirmation#guest_token=([^"&'\s<>]+)})
          expect(match).to be_present
          token = CGI.unescape(match[1])
          expect(GuestOrderAccess.find(token)&.id).to eq(order.id)
          expect(html).to include("download a PDF copy for offline entry")
          expect(html).not_to include("Apple Wallet")
        end
      end
    end

    it "never mints a token for a revoked guest order and links to /orders/recover instead" do
      order, _ticket = create_order_with_ticket(
        order_attrs: {
          user: nil,
          buyer_email: "revoked-guest@example.com",
          guest_access_expires_at: 30.days.from_now,
          guest_access_revoked_at: 1.hour.ago
        }
      )

      with_ticket_reminders_flag("true") do
        travel_to(now) do
          described_class.perform_now(at: now)
          delivery = MessageDelivery.find_by!(order: order, template: "ticket_reminder")

          expect(GuestOrderAccess).not_to receive(:issue!)
          MessageDeliveryJob.new.perform(delivery.id)

          html = delivery.reload.effective_outbound_payload.fetch("html")
          expect(html).to include("/orders/recover")
          expect(html).not_to include("#guest_token=")
        end
      end
    end

    it "strictly withholds venue directions, coordinates, and getting_there_notes for TBA, Online, and Secret location events" do
      ["TBA", "Online", "Secret location"].each_with_index do |hidden_venue, idx|
        hidden_event = create(
          :event,
          :published,
          title: "Private Show #{idx}",
          venue_name: hidden_venue,
          venue_address: "999 Hidden Private Rd",
          venue_city: "Tamuning",
          latitude: 13.4891,
          longitude: 144.7822,
          getting_there_notes: "Secret alley behind the bakery.",
          starts_at: now + 36.hours,
          ends_at: now + 40.hours
        )
        tt = create(:ticket_type, event: hidden_event)
        order, _ticket = create_order_with_ticket(
          event_record: hidden_event,
          ticket_type_record: tt,
          order_attrs: { buyer_email: "hidden#{idx}@example.com" }
        )

        with_ticket_reminders_flag("true") do
          travel_to(now) do
            delivery = EmailService.send_ticket_reminder_async(order, event: hidden_event, at: now)
            MessageDeliveryJob.new.perform(delivery.id)

            html = delivery.reload.effective_outbound_payload.fetch("html")
            expect(html).to include("Private Show #{idx}")
            expect(html).not_to include("google.com/maps")
            expect(html).not_to include("13.4891")
            expect(html).not_to include("144.7822")
            expect(html).not_to include("999 Hidden Private Rd")
            expect(html).not_to include("Secret alley behind the bakery.")
          end
        end
      end
    end

    it "cancels queued reminders before send if order, tickets, recipient, or event become ineligible post-enqueue" do
      cancelled_order, _t1 = create_order_with_ticket(order_attrs: { buyer_email: "becomes-cancelled@example.com" })
      ticket_cancelled_order, t2 = create_order_with_ticket(order_attrs: { buyer_email: "ticket-cancelled@example.com" })
      email_changed_order, _t3 = create_order_with_ticket(order_attrs: { buyer_email: "old-email@example.com" })
      rescheduled_event = create(:event, :published, starts_at: now + 36.hours, ends_at: now + 40.hours)
      rescheduled_tt = create(:ticket_type, event: rescheduled_event)
      rescheduled_order, _t4 = create_order_with_ticket(
        event_record: rescheduled_event,
        ticket_type_record: rescheduled_tt,
        order_attrs: { buyer_email: "rescheduled@example.com" }
      )
      held_roster_order, _t5 = create_roster_order(email: "held-late@example.com", confirmation_state: "held")

      with_ticket_reminders_flag("true") do
        travel_to(now) do
          described_class.perform_now(at: now)
          d1 = MessageDelivery.find_by!(order: cancelled_order, template: "ticket_reminder")
          d2 = MessageDelivery.find_by!(order: ticket_cancelled_order, template: "ticket_reminder")
          d3 = MessageDelivery.find_by!(order: email_changed_order, template: "ticket_reminder")
          d4 = MessageDelivery.find_by!(order: rescheduled_order, template: "ticket_reminder")
          # Manually create a queued delivery for a held roster order to test defense-in-depth gate
          d5 = create(
            :message_delivery,
            order: held_roster_order,
            event: event,
            template: "ticket_reminder",
            recipient: held_roster_order.buyer_email,
            metadata: { "event_starts_at" => event.starts_at.utc.iso8601 }
          )

          cancelled_order.update!(status: :refunded)
          t2.update!(status: :cancelled)
          email_changed_order.update!(buyer_email: "corrected-email@example.com")
          rescheduled_event.update!(starts_at: now + 10.days, ends_at: now + 10.days + 4.hours)

          allow(EmailService).to receive(:send_delivery_payload)
          [d1, d2, d3, d4, d5].each { |d| MessageDeliveryJob.new.perform(d.id) }

          [d1, d2, d3, d4, d5].each do |d|
            expect(d.reload).to be_cancelled
          end
          expect(held_roster_order.reload.guest_access_expires_at).to be_nil
          expect(EmailService).not_to have_received(:send_delivery_payload)
        end
      end
    end

    it "stops replaying a prepared guest ticket reminder if the order is claimed or guest access rotated" do
      order, _ticket = create_order_with_ticket(order_attrs: { user: nil, buyer_email: "claimed-guest@example.com" })
      claimer = create(:user, email: "claimed-guest@example.com")

      with_ticket_reminders_flag("true") do
        travel_to(now) do
          described_class.perform_now(at: now)
          delivery = MessageDelivery.find_by!(order: order, template: "ticket_reminder")

          allow(EmailService).to receive(:configured?).and_return(true)
          allow(Resend::Emails).to receive(:send).and_raise(Net::ReadTimeout.new("timeout"))
          expect { MessageDeliveryJob.new.perform(delivery.id) }.to raise_error(Net::ReadTimeout)

          expect(delivery.reload).to be_failed
          expect(delivery.effective_outbound_payload.fetch("html")).to include("#guest_token=")

          # Guest claims the order into their account before retry
          order.update!(user: claimer)

          MessageDeliveryJob.new.perform(delivery.id)

          expect(delivery.reload).to be_cancelled
          expect(delivery.last_error).to include("Guest order confirmation link is no longer active")
          expect(Resend::Emails).to have_received(:send).once
        end
      end
    end

    it "suppresses a queued ticket reminder if the recipient hard-bounces or requests privacy deletion after enqueue" do
      order, _ticket = create_order_with_ticket(order_attrs: { buyer_email: "late-bounce@example.com" })
      privacy_order, _t2 = create_order_with_ticket(order_attrs: { buyer_email: "late-privacy@example.com" })

      with_ticket_reminders_flag("true") do
        travel_to(now) do
          described_class.perform_now(at: now)
          d1 = MessageDelivery.find_by!(order: order, template: "ticket_reminder")
          d2 = MessageDelivery.find_by!(order: privacy_order, template: "ticket_reminder")

          create(:message_delivery, order: order, event: event, recipient: "late-bounce@example.com", status: :bounced)
          PrivacyEmailSuppression.suppress!("late-privacy@example.com")

          allow(EmailService).to receive(:send_delivery_payload)
          MessageDeliveryJob.new.perform(d1.id)
          MessageDeliveryJob.new.perform(d2.id)

          expect(d1.reload).to be_suppressed
          expect(d2.reload).to be_suppressed
          expect(EmailService).not_to have_received(:send_delivery_payload)
        end
      end
    end

    it "truthfully names Apple Wallet or Google Wallet only when enabled" do
      order, _ticket = create_order_with_ticket(order_attrs: { buyer_email: "wallet-check@example.com" })

      allow(Wallet::ApplePassGenerator).to receive(:enabled?).and_return(true)
      allow(Wallet::GoogleSaveLink).to receive(:enabled?).and_return(false)
      apple_delivery = create(:message_delivery, order: order, event: event, template: "ticket_reminder",
        recipient: order.buyer_email)
      apple_html = EmailService.prepare_delivery_payload(apple_delivery).fetch("html")
      expect(apple_html).to include("Apple Wallet")
      expect(apple_html).not_to include("Google Wallet")

      allow(Wallet::ApplePassGenerator).to receive(:enabled?).and_return(false)
      allow(Wallet::GoogleSaveLink).to receive(:enabled?).and_return(true)
      google_delivery = create(:message_delivery, order: order, event: event, template: "ticket_reminder",
        recipient: order.buyer_email)
      google_html = EmailService.prepare_delivery_payload(google_delivery).fetch("html")
      expect(google_html).to include("Google Wallet")
      expect(google_html).not_to include("Apple Wallet")
    end

    it "logs only PII-free aggregate counts when running" do
      create_order_with_ticket(order_attrs: { buyer_email: "secret-buyer@example.com", buyer_name: "Private Person" })
      logged = []
      allow(Rails.logger).to receive(:info) { |msg| logged << msg }

      with_ticket_reminders_flag("true") do
        described_class.perform_now(at: now)
      end

      summary = logged.find { |line| line.to_s.include?("[TicketReminders]") }
      expect(summary).to include("events_checked=1", "enqueued=1")
      expect(summary).not_to include("secret-buyer@example.com", "Private Person", event.title)
    end
  end
end
