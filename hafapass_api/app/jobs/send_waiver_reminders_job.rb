# frozen_string_literal: true

class SendWaiverRemindersJob < ApplicationJob
  queue_as :default

  REMINDER_72H_WINDOW = 72.hours
  REMINDER_24H_WINDOW = 24.hours

  def perform(at: Time.current)
    counts = { reminder_72h: 0, reminder_24h: 0 }

    Event.published
      .where("starts_at > ? AND starts_at <= ?", at, at + REMINDER_72H_WINDOW)
      .joins(:event_waivers)
      .where(event_waivers: { active: true, required: true })
      .distinct
      .find_each do |event|
        milestone = event.starts_at <= at + REMINDER_24H_WINDOW ? :reminder_24h : :reminder_72h
        timestamp_column = milestone == :reminder_24h ? :reminder_24h_sent_at : :reminder_72h_sent_at
        required_waivers = event.event_waivers.published.where(required: true).to_a
        next if required_waivers.empty?

        event.tickets.scannable.where(status: :issued)
          .joins(:order)
          .where(orders: { status: [Order.statuses.fetch("completed"), Order.statuses.fetch("partially_refunded")] })
          .includes(:order, :ticket_type, :waiver_acceptances, :waiver_signing_links, order: :waiver_acceptances)
          .find_each do |ticket|
            status = Waivers::TicketStatus.for(ticket, required_waivers: required_waivers)
            next unless status.waiver_required? && !status.waiver_signed?

            sent = send_reminder_for_ticket(ticket, milestone: milestone, timestamp_column: timestamp_column, at: at)
            counts[milestone] += 1 if sent
          end
      end

    counts
  end

  private

  def send_reminder_for_ticket(ticket, milestone:, timestamp_column:, at:)
    sent = false
    ticket.with_entry_lock do
      ticket.reload
      next unless ticket.issued?
      next if ticket.order.cancelled? || ticket.order.refunded? || ticket.order.expired?
      next if Waivers::TicketStatus.for(ticket).waiver_signed?

      link = ticket.waiver_signing_links
        .where(holder_generation: ticket.waiver_generation, used_at: nil, revoked_at: nil)
        .lock.order(:id).last

      if link&.expired?(at: at)
        link.revoke!(at: at)
        link = nil
      end

      if link.nil?
        issued = Waivers::SigningLinks.issue!(
          ticket: ticket,
          recipient_email: ticket.attendee_email.presence || ticket.order.buyer_email,
          participant_name: ticket.attendee_name,
          locale: ticket.order.locale,
          send_email: false
        )
        link = issued[:link]
        link.lock!
      end

      next if link.used_at.present? || link.revoked_at.present? || link.expired?(at: at)
      next if link.public_send(timestamp_column).present?

      link.update!(timestamp_column => at)
      EmailService.send_waiver_reminder_async(link, milestone: milestone)
      sent = true
    end
    sent
  end
end
