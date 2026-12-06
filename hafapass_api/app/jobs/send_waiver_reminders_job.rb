# frozen_string_literal: true

class SendWaiverRemindersJob < ApplicationJob
  queue_as :default

  REMINDER_72H_WINDOW = 72.hours
  REMINDER_24H_WINDOW = 24.hours

  def perform(at: Time.current)
    counts = { reminder_72h: 0, reminder_24h: 0 }

    # Consider upcoming published events within 72h that either have their own
    # required waivers OR are included nights of a pass whose pass event has
    # required waivers.
    upcoming_events = Event.published
      .where("starts_at > ? AND starts_at <= ?", at, at + REMINDER_72H_WINDOW)
      .where(
        "EXISTS (SELECT 1 FROM event_waivers WHERE event_waivers.event_id = events.id AND event_waivers.active = TRUE AND event_waivers.required = TRUE) " \
        "OR EXISTS (" \
        "  SELECT 1 FROM ticket_type_included_events ttie " \
        "  INNER JOIN ticket_types tt ON tt.id = ttie.ticket_type_id " \
        "  INNER JOIN event_waivers ew ON ew.event_id = tt.event_id " \
        "  WHERE ttie.included_event_id = events.id AND ew.active = TRUE AND ew.required = TRUE" \
        ")"
      )
      .order(:starts_at, :id)
      .to_a
    return counts if upcoming_events.empty?

    # Deduplicate by [signing_ticket.id, pass_admission_number] so a regular
    # multi-night pass receives ONE reminder series across all nights, while a
    # family pass (admissions_per_night > 1) receives one reminder series per
    # unsigned admission, keyed to its most urgent upcoming milestone (24h > 72h).
    candidates_by_key = {}

    upcoming_events.each do |event|
      milestone = event.starts_at <= at + REMINDER_24H_WINDOW ? :reminder_24h : :reminder_72h
      required_waivers_by_event = Waivers::TicketStatus.required_waivers_by_event_for_event(event)
      next if required_waivers_by_event.empty?

      event.tickets.scannable.where(status: :issued)
        .joins(:order)
        .where(orders: { status: [Order.statuses.fetch("completed"), Order.statuses.fetch("partially_refunded")] })
        .includes(
          :order, :ticket_type, :waiver_acceptances, :waiver_signing_links,
          parent_ticket: [:order, :ticket_type, :waiver_acceptances, :waiver_signing_links],
          order: :waiver_acceptances
        )
        .find_each do |ticket|
          status = Waivers::TicketStatus.for(
            ticket,
            required_waivers_by_event: required_waivers_by_event,
            include_active_link: true
          )
          next unless status.waiver_required? && !status.waiver_signed?

          signing_ticket = Waivers::TicketStatus.signing_ticket_for(ticket)
          effective_email = status.active_link&.recipient_email.to_s.strip.downcase.presence ||
            ticket.attendee_email.to_s.strip.downcase.presence ||
            signing_ticket.attendee_email.to_s.strip.downcase.presence ||
            signing_ticket.order.buyer_email.to_s.strip.downcase
          next if effective_email.blank? || MessageDelivery.placeholder_email?(effective_email)

          admission_number = Waivers::TicketStatus.admission_number_for(ticket)
          key = [signing_ticket.id, admission_number]
          existing = candidates_by_key[key]
          if existing.nil? || (existing[:milestone] == :reminder_72h && milestone == :reminder_24h)
            candidates_by_key[key] = {
              signing_ticket: signing_ticket,
              pass_admission_number: admission_number,
              attendee_email: ticket.attendee_email,
              attendee_name: ticket.attendee_name,
              milestone: milestone,
              preloaded_link: status.active_link
            }
          end
        end
    end

    candidates_by_key.each_value do |candidate|
      signing_ticket = candidate[:signing_ticket]
      admission_number = candidate[:pass_admission_number]
      milestone = candidate[:milestone]
      timestamp_column = milestone == :reminder_24h ? :reminder_24h_sent_at : :reminder_72h_sent_at
      preloaded_link = candidate[:preloaded_link]

      # Check preloaded link/reminder state BEFORE acquiring any event or
      # ticket lock so already-reminded tickets never take locks.
      next if preloaded_link.present? && !preloaded_link.expired?(at: at) && preloaded_link.public_send(timestamp_column).present?

      sent = send_reminder_for_ticket(
        signing_ticket,
        pass_admission_number: admission_number,
        attendee_email: candidate[:attendee_email],
        attendee_name: candidate[:attendee_name],
        milestone: milestone,
        timestamp_column: timestamp_column,
        at: at
      )
      counts[milestone] += 1 if sent
    end

    counts
  end

  private

  def send_reminder_for_ticket(signing_ticket, pass_admission_number:, attendee_email:, attendee_name:, milestone:, timestamp_column:, at:)
    sent = false
    signing_ticket.with_entry_lock do
      signing_ticket.reload
      next unless signing_ticket.issued?
      next if signing_ticket.order.cancelled? || signing_ticket.order.refunded? || signing_ticket.order.expired?
      next if Waivers::TicketStatus.for(signing_ticket, pass_admission_number: pass_admission_number, include_active_link: false).waiver_signed?

      link = signing_ticket.waiver_signing_links
        .where(
          holder_generation: signing_ticket.waiver_generation,
          pass_admission_number: pass_admission_number,
          used_at: nil,
          revoked_at: nil
        )
        .lock.order(:id).last

      if link&.expired?(at: at)
        link.revoke!(at: at)
        link = nil
      end

      if link.nil?
        target_email = attendee_email.to_s.strip.downcase.presence ||
          signing_ticket.attendee_email.to_s.strip.downcase.presence ||
          signing_ticket.order.buyer_email.to_s.strip.downcase
        next if target_email.blank? || MessageDelivery.placeholder_email?(target_email)

        issued = Waivers::SigningLinks.issue!(
          ticket: signing_ticket,
          pass_admission_number: pass_admission_number,
          recipient_email: target_email,
          participant_name: attendee_name.presence || signing_ticket.attendee_name,
          locale: signing_ticket.order.locale,
          send_email: false
        )
        link = issued[:link]
        link.lock!
      end

      next if link.used_at.present? || link.revoked_at.present? || link.expired?(at: at)
      next if link.recipient_email.blank? || MessageDelivery.placeholder_email?(link.recipient_email)
      next if link.public_send(timestamp_column).present?

      link.update!(timestamp_column => at)
      EmailService.send_waiver_reminder_async(link, milestone: milestone)
      sent = true
    end
    sent
  end
end
