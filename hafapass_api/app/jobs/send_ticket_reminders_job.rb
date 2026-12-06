# frozen_string_literal: true

class SendTicketRemindersJob < ApplicationJob
  ENV_FLAG = TicketReminders::Eligibility::ENV_FLAG
  WINDOW_MIN = TicketReminders::Eligibility::WINDOW_MIN
  WINDOW_MAX = TicketReminders::Eligibility::WINDOW_MAX
  ORDER_BATCH_SIZE = 200

  Result = Data.define(:events_checked, :enqueued, :skipped_existing, :skipped_ineligible, :skipped_suppressed)

  queue_as :default
  limits_concurrency to: 1, key: ->(*_args) { "all" }, duration: 10.minutes, group: name

  def self.enabled?(env: ENV)
    TicketReminders::Eligibility.enabled?(env: env)
  end

  def perform(at: Time.current)
    unless self.class.enabled?
      Rails.logger.info("[TicketReminders] skipped=true reason=disabled")
      return Result.new(events_checked: 0, enqueued: 0, skipped_existing: 0, skipped_ineligible: 0, skipped_suppressed: 0)
    end

    upcoming_events = Event.published
      .where("starts_at >= ? AND starts_at <= ?", at + WINDOW_MIN, at + WINDOW_MAX)
      .where("ends_at IS NULL OR ends_at > ?", at)
      .order(:starts_at, :id)
      .to_a

    enqueued = 0
    skipped_existing = 0
    skipped_ineligible = 0
    skipped_suppressed = 0

    if upcoming_events.any?
      payment_mode = SiteSetting.instance.payment_mode

      upcoming_events.each do |event|
        order_ids = candidate_order_ids_for(event)
        order_ids.each_slice(ORDER_BATCH_SIZE) do |batch_order_ids|
          batch_counts = process_order_batch(event, batch_order_ids, payment_mode: payment_mode, at: at)
          enqueued += batch_counts[:enqueued]
          skipped_existing += batch_counts[:skipped_existing]
          skipped_ineligible += batch_counts[:skipped_ineligible]
          skipped_suppressed += batch_counts[:skipped_suppressed]
        end
      end
    end

    result = Result.new(
      events_checked: upcoming_events.size,
      enqueued: enqueued,
      skipped_existing: skipped_existing,
      skipped_ineligible: skipped_ineligible,
      skipped_suppressed: skipped_suppressed
    )
    Rails.logger.info(
      "[TicketReminders] events_checked=#{result.events_checked} enqueued=#{result.enqueued} " \
      "skipped_existing=#{result.skipped_existing} skipped_ineligible=#{result.skipped_ineligible} " \
      "skipped_suppressed=#{result.skipped_suppressed}"
    )
    result
  end

  private

  def candidate_order_ids_for(event)
    event.tickets.scannable
      .where(status: :issued)
      .joins(:order)
      .where(orders: {
        status: TicketReminders::Eligibility::ELIGIBLE_ORDER_STATUSES,
        never_fulfilled_at: nil,
        retention_anonymized_at: nil
      })
      .distinct
      .order(:order_id)
      .pluck(:order_id)
  end

  def process_order_batch(event, batch_order_ids, payment_mode:, at:)
    counts = { enqueued: 0, skipped_existing: 0, skipped_ineligible: 0, skipped_suppressed: 0 }

    orders = Order.where(id: batch_order_ids)
      .includes(:event, :disputes, :refunds, :payments, :roster_participant_ticket)
      .order(:id)
      .to_a

    tickets_by_order = event.tickets.scannable
      .where(order_id: batch_order_ids, status: :issued)
      .includes(:ticket_type, :inventory_retention, :pending_refund_tickets,
        parent_ticket: [:inventory_retention, :pending_refund_tickets])
      .order(:id)
      .group_by(&:order_id)

    candidates = []
    orders.each do |order|
      reason = TicketReminders::Eligibility.order_ineligibility_reason(
        order,
        event: event,
        tickets: tickets_by_order.fetch(order.id, []),
        payment_mode: payment_mode,
        at: at,
        require_window: true
      )
      if reason.present?
        counts[:skipped_ineligible] += 1
        next
      end

      candidates << [order, TicketReminders::Eligibility.idempotency_key(order: order, event: event)]
    end
    return counts if candidates.empty?

    existing_keys = MessageDelivery.where(idempotency_key: candidates.map(&:last)).pluck(:idempotency_key).to_set
    pending = candidates.reject do |_order, key|
      if existing_keys.include?(key)
        counts[:skipped_existing] += 1
        true
      else
        false
      end
    end
    return counts if pending.empty?

    suppressed = TicketReminders::Eligibility.suppressed_emails(pending.map { |order, _| order.buyer_email })

    pending.each do |order, _key|
      email = order.buyer_email.to_s.strip.downcase
      if suppressed.include?(email)
        counts[:skipped_suppressed] += 1
        next
      end

      delivery = EmailService.send_ticket_reminder_async(order, event: event, payment_mode: payment_mode, at: at)
      if delivery&.previously_new_record?
        counts[:enqueued] += 1
      elsif delivery.present?
        counts[:skipped_existing] += 1
      else
        counts[:skipped_ineligible] += 1
      end
    end

    counts
  end
end
