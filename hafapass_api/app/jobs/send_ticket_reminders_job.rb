# frozen_string_literal: true

class SendTicketRemindersJob < ApplicationJob
  ENV_FLAG = TicketReminders::Eligibility::ENV_FLAG
  MAX_PER_RUN_ENV = "EVENT_TICKET_REMINDER_MAX_PER_RUN"
  DEFAULT_MAX_PER_RUN = 250
  MIN_MAX_PER_RUN = 1
  MAX_MAX_PER_RUN = 5_000
  WINDOW_MIN = TicketReminders::Eligibility::WINDOW_MIN
  WINDOW_MAX = TicketReminders::Eligibility::WINDOW_MAX
  ORDER_BATCH_SIZE = 200

  Result = Data.define(
    :events_checked,
    :enqueued,
    :skipped_existing,
    :skipped_ineligible,
    :skipped_suppressed,
    :failed,
    :cap_reached
  )

  queue_as :default
  limits_concurrency to: 1, key: ->(*_args) { "all" }, duration: 10.minutes, group: name

  def self.enabled?(env: ENV)
    TicketReminders::Eligibility.enabled?(env: env)
  end

  def self.max_per_run(env: ENV)
    raw = Integer(env[MAX_PER_RUN_ENV].to_s.strip, 10, exception: false)
    return DEFAULT_MAX_PER_RUN if raw.nil?

    raw.clamp(MIN_MAX_PER_RUN, MAX_MAX_PER_RUN)
  end

  def perform(at: Time.current)
    unless self.class.enabled?
      Rails.logger.info("[TicketReminders] skipped=true reason=disabled")
      return Result.new(
        events_checked: 0,
        enqueued: 0,
        skipped_existing: 0,
        skipped_ineligible: 0,
        skipped_suppressed: 0,
        failed: 0,
        cap_reached: false
      )
    end

    upcoming_events = Event.published
      .where("starts_at >= ? AND starts_at <= ?", at + WINDOW_MIN, at + WINDOW_MAX)
      .where("ends_at IS NULL OR ends_at > ?", at)
      .order(:starts_at, :id)
      .to_a

    limit = self.class.max_per_run
    enqueued = 0
    skipped_existing = 0
    skipped_ineligible = 0
    skipped_suppressed = 0
    failed = 0
    cap_reached = false

    if upcoming_events.any?
      payment_mode = SiteSetting.pick(:payment_mode) || "simulate"

      upcoming_events.each do |event|
        if enqueued >= limit
          cap_reached = true
          break
        end

        begin
          order_ids = candidate_order_ids_for(event)
          date_key = TicketReminders::Eligibility.event_date_key(event)

          order_ids.each_slice(ORDER_BATCH_SIZE) do |batch_order_ids|
            if enqueued >= limit
              cap_reached = true
              break
            end

            batch_counts = process_order_batch(
              event,
              batch_order_ids,
              date_key: date_key,
              payment_mode: payment_mode,
              at: at,
              remaining_budget: limit - enqueued
            )
            enqueued += batch_counts[:enqueued]
            skipped_existing += batch_counts[:skipped_existing]
            skipped_ineligible += batch_counts[:skipped_ineligible]
            skipped_suppressed += batch_counts[:skipped_suppressed]
            failed += batch_counts[:failed]
            cap_reached ||= batch_counts[:cap_reached]
          end
        rescue StandardError => e
          failed += 1
          report_failure(e, event_id: event.id)
        end
      end
    end

    result = Result.new(
      events_checked: upcoming_events.size,
      enqueued: enqueued,
      skipped_existing: skipped_existing,
      skipped_ineligible: skipped_ineligible,
      skipped_suppressed: skipped_suppressed,
      failed: failed,
      cap_reached: cap_reached
    )
    Rails.logger.info(
      "[TicketReminders] events_checked=#{result.events_checked} enqueued=#{result.enqueued} " \
      "skipped_existing=#{result.skipped_existing} skipped_ineligible=#{result.skipped_ineligible} " \
      "skipped_suppressed=#{result.skipped_suppressed} failed=#{result.failed} cap_reached=#{result.cap_reached}"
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

  def process_order_batch(event, batch_order_ids, date_key:, payment_mode:, at:, remaining_budget:)
    counts = {
      enqueued: 0,
      skipped_existing: 0,
      skipped_ineligible: 0,
      skipped_suppressed: 0,
      failed: 0,
      cap_reached: false
    }

    keys_by_order_id = batch_order_ids.index_with do |order_id|
      TicketReminders::Eligibility.idempotency_key(order_id: order_id, event: event, date_key: date_key)
    end
    existing_keys = MessageDelivery.where(idempotency_key: keys_by_order_id.values).pluck(:idempotency_key).to_set
    remaining_order_ids = batch_order_ids.reject do |order_id|
      if existing_keys.include?(keys_by_order_id.fetch(order_id))
        counts[:skipped_existing] += 1
        true
      else
        false
      end
    end
    return counts if remaining_order_ids.empty?

    orders = Order.where(id: remaining_order_ids)
      .includes(:disputes, :refunds, :payments, roster_participant_ticket: :active_message_delivery)
      .order(:id)
      .to_a

    tickets_by_order = event.tickets.scannable
      .where(order_id: remaining_order_ids, status: :issued)
      .includes(:ticket_type, :inventory_retention, :pending_refund_tickets,
        parent_ticket: [:inventory_retention, :pending_refund_tickets])
      .order(:id)
      .group_by(&:order_id)

    pending = []
    orders.each do |order|
      begin
        reason = TicketReminders::Eligibility.order_level_ineligibility_reason(
          order,
          event: event,
          at: at,
          require_window: true
        )
        if reason.present?
          counts[:skipped_ineligible] += 1
          next
        end

        active_tickets = TicketReminders::Eligibility.eligible_tickets(
          order,
          event: event,
          tickets: tickets_by_order.fetch(order.id, []),
          payment_mode: payment_mode
        )
        if active_tickets.empty?
          counts[:skipped_ineligible] += 1
          next
        end

        pending << [order, active_tickets]
      rescue StandardError => e
        counts[:failed] += 1
        report_failure(e, event_id: event.id, order_id: order.id)
      end
    end
    return counts if pending.empty?

    suppressed = TicketReminders::Eligibility.suppressed_emails(pending.map { |order, _| order.buyer_email })

    pending.each do |order, active_tickets|
      if counts[:enqueued] >= remaining_budget
        counts[:cap_reached] = true
        break
      end

      email = order.buyer_email.to_s.strip.downcase
      if suppressed.include?(email)
        counts[:skipped_suppressed] += 1
        next
      end

      begin
        delivery = EmailService.send_ticket_reminder_async(
          order,
          event: event,
          tickets: active_tickets,
          payment_mode: payment_mode,
          at: at
        )
        if delivery.nil?
          counts[:skipped_ineligible] += 1
        elsif delivery.previously_new_record? && delivery.queued?
          counts[:enqueued] += 1
        elsif delivery.previously_new_record? && delivery.suppressed?
          counts[:skipped_suppressed] += 1
        elsif delivery.failed?
          counts[:failed] += 1
        else
          counts[:skipped_existing] += 1
        end
      rescue StandardError => e
        counts[:failed] += 1
        report_failure(e, event_id: event.id, order_id: order.id)
      end
    end

    counts
  end

  def report_failure(error, event_id:, order_id: nil)
    extra = { event_id: event_id }
    extra[:order_id] = order_id if order_id
    Rails.logger.error(
      "[TicketReminders] failed event_id=#{event_id}" \
      "#{order_id ? " order_id=#{order_id}" : ""} error=#{error.class}"
    )
    Sentry.capture_exception(error, extra: extra) if defined?(Sentry)
  end
end
