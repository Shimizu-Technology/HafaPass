# frozen_string_literal: true

# The same allowlisted relation drives the list, CSV, and printable door list.
# Filtering happens before pagination. Exports snapshot at most 100,000 ordered
# IDs (a few megabytes), then load records in bounded batches.
class OrganizerSalesQuery
  class InvalidFilter < ArgumentError; end
  MAX_SNAPSHOT_IDS = 100_000

  SORTS = {
    "name" => ["COALESCE(NULLIF(tickets.attendee_name, ''), orders.buyer_name)", "orders.buyer_name"],
    "purchase_date" => ["COALESCE(orders.completed_at, orders.created_at)", "COALESCE(orders.completed_at, orders.created_at)"],
    "ticket_type" => [
      "ticket_types.name",
      "COALESCE((SELECT MIN(tt.name) FROM tickets st JOIN ticket_types tt ON tt.id = st.ticket_type_id WHERE st.order_id = orders.id), (SELECT MIN(oi.name) FROM order_items oi WHERE oi.order_id = orders.id))"
    ],
    "amount" => ["order_items.unit_price_cents - (order_items.discount_cents / NULLIF(order_items.quantity, 0))", "orders.total_cents"],
    "check_in_time" => ["tickets.checked_in_at", "(SELECT MAX(st.checked_in_at) FROM tickets st WHERE st.order_id = orders.id)"]
  }.freeze
  FILTER_KEYS = %w[search ticket_type status channel promo_code purchased_from purchased_to payment_environment sort direction view question_id answer_value].freeze
  CHANNELS = %w[online box_office guest_list].freeze
  STATUSES = %w[paid refunded partially_refunded cancelled checked_in not_checked_in transferred issued].freeze

  attr_reader :filters, :view, :event

  def initialize(event:, params:, attendee_access:, active_only: false)
    @event = event
    @attendee_access = attendee_access
    @active_only = active_only
    input = params.respond_to?(:to_unsafe_h) ? params.to_unsafe_h : params.to_h
    input = input.stringify_keys
    if input["ticket_type_id"].present?
      id = input["ticket_type_id"].to_s
      raise InvalidFilter, "Invalid ticket type" unless id.match?(/\A[1-9][0-9]*\z/) && @event.ticket_types.exists?(id)

      input["ticket_type"] = id
    end
    @filters = input.slice(*FILTER_KEYS).transform_values { |value| value.to_s.strip }
    @filters["answer_value"] = input["answer_value"].to_s if input.key?("answer_value")
    @filters.reject! { |_key, value| value.blank? }
    @view = filters.fetch("view", "tickets")
    validate!
  end

  def relation
    @relation ||= begin
      tickets = @event.tickets.joins(:order, :ticket_type).left_joins(:order_item)
        .where(orders: { event_id: Event.where(organization_id: @event.organization_id).select(:id) })
      tickets = EventReportingService.active_tickets(@event, tickets) if @active_only
      tickets = apply_filters(tickets)
      if view == "orders"
        orders = @event.orders.where(id: tickets.select(:order_id))
        unless ticket_only_filter?
          orders = orders.or(ticketless_orders)
        end
        orders = orders.order(Arel.sql(order_clause("orders.id", order_grain: true)))
        orders
      else
        tickets.order(Arel.sql(order_clause("tickets.id")))
      end
    end
  end

  def count
    relation.count
  end

  def page(number:, per_page:)
    relation.offset((number - 1) * per_page).limit(per_page)
  end

  def each_batch(size: 500, on_batch: nil)
    return enum_for(:each_batch, size: size, on_batch: on_batch) unless block_given?

    ids = relation.limit(MAX_SNAPSHOT_IDS + 1).pluck(:id)
    raise InvalidFilter, "Sales export is limited to #{MAX_SNAPSHOT_IDS} rows" if ids.length > MAX_SNAPSHOT_IDS

    ids.each_slice(size) do |slice|
      records = relation.except(:order).where(id: slice).includes(view == "orders" ?
        [:promo_code, :registration_responses, :order_items,
          { tickets: [:ticket_type, :pricing_tier, :ticket_transfers] }] :
        [:ticket_type, :pricing_tier, :order_item, :ticket_transfers,
          { order: [:promo_code, :registration_responses, :order_items] }]).index_by(&:id)
      batch = slice.filter_map { |id| records[id] }
      on_batch&.call(batch)
      batch.each { |record| yield record }
    end
  end

  private

  def validate!
    raise InvalidFilter, "Invalid view" unless %w[tickets orders].include?(view)
    statuses = @active_only ? EventReportingService::STATUSES : STATUSES
    raise InvalidFilter, "Invalid status" if filters["status"] && !statuses.include?(filters["status"])
    validate_answer_filter!
    raise InvalidFilter, "Invalid channel" if filters["channel"] && !CHANNELS.include?(filters["channel"])
    raise InvalidFilter, "Invalid sort" if filters["sort"] && !SORTS.key?(filters["sort"])
    raise InvalidFilter, "Name sorting requires attendee access" if filters["sort"] == "name" && !@attendee_access
    raise InvalidFilter, "Invalid sort direction" if filters["direction"] && !%w[asc desc].include?(filters["direction"])
    raise InvalidFilter, "Invalid payment environment" if filters["payment_environment"] && !%w[live test all].include?(filters["payment_environment"])
    raise InvalidFilter, "Search is too long" if filters["search"]&.length.to_i > 200
    %w[purchased_from purchased_to].each { |key| Date.iso8601(filters[key]) if filters[key] }
    if filters["ticket_type"] && !allowed_ticket_type?(filters["ticket_type"])
      raise InvalidFilter, "Invalid ticket type"
    end
  rescue Date::Error
    raise InvalidFilter, "Invalid purchase date"
  end

  def validate_answer_filter!
    return unless filters.key?("question_id") || filters.key?("answer_value")

    raise InvalidFilter, "Answer filtering requires attendee access" unless @attendee_access
    id = filters["question_id"].to_s
    raise InvalidFilter, "Select a question and answer" unless id.match?(/\A[1-9][0-9]*\z/) && filters["answer_value"].present?
    raise InvalidFilter, "Answer is too long" if filters["answer_value"].length > 4_000

    @question = @event.registration_questions.find_by(id: id)
    raise InvalidFilter, "Invalid registration question" unless @question
  end

  def allowed_ticket_type?(ticket_type_id)
    return true if @event.ticket_types.where(id: ticket_type_id).exists?

    @event.pass_inclusions.where(ticket_type_id: ticket_type_id).exists?
  end

  def apply_filters(tickets)
    tickets = tickets.where(ticket_type_id: filters["ticket_type"]) if filters["ticket_type"]
    tickets = @active_only ? EventReportingService.filter_status(tickets, filters["status"]) : apply_status(tickets)
    tickets = EventReportRegistrations.filter(tickets, @question, filters.fetch("answer_value")) if @question
    tickets = tickets.merge(EventReportingService.filter_channel(Order.all, filters["channel"])) if filters["channel"]
    if filters["promo_code"]
      codes = @event.promo_codes.where("LOWER(code) = ?", filters["promo_code"].downcase).select(:id)
      tickets = tickets.where(orders: { promo_code_id: codes })
    end
    zone = ActiveSupport::TimeZone[@event.timezone] || Time.zone
    if filters["purchased_from"]
      tickets = tickets.where("COALESCE(orders.completed_at, orders.created_at) >= ?", zone.parse(filters["purchased_from"]).utc)
    end
    if filters["purchased_to"]
      tickets = tickets.where("COALESCE(orders.completed_at, orders.created_at) < ?", (zone.parse(filters["purchased_to"]) + 1.day).utc)
    end
    tickets = filter_payment_environment(tickets) unless @active_only
    if filters["search"]
      pattern = "%#{ActiveRecord::Base.sanitize_sql_like(filters['search'])}%"
      search_clause = if @attendee_access
        "tickets.attendee_name ILIKE :q OR tickets.attendee_email ILIKE :q OR " \
          "tickets.holder_email ILIKE :q OR orders.buyer_name ILIKE :q OR " \
          "(orders.buyer_email ILIKE :q AND LOWER(orders.buyer_email) NOT LIKE '%@hafapass.invalid') OR " \
          "orders.reference ILIKE :q"
      else
        "orders.reference ILIKE :q"
      end
      tickets = tickets.where(search_clause, q: pattern)
    end
    tickets
  end

  def filter_payment_environment(tickets)
    environment = filters.fetch("payment_environment", "live")
    nonlive_orders = Payment.nonlive_stripe.select(:order_id)
    live_capture = Payment.live_or_legacy_capture.select(:order_id)
    case environment
    when "test" then tickets.where(orders: { id: nonlive_orders }).where.not(orders: { id: live_capture })
    when "live" then tickets.where.not(orders: { id: nonlive_orders }).or(tickets.where(orders: { id: live_capture }))
    else tickets
    end
  end

  def apply_status(tickets)
    return tickets unless filters["status"]

    OrganizerTicketSalesStatus.filter(tickets, filters["status"], event_cancelled: @event.cancelled?)
  end

  def ticket_only_filter?
    filters["ticket_type"].present? ||
      %w[checked_in not_checked_in transferred issued].include?(filters["status"]) ||
      (@question && (@question.scope_ticket? || @question.ticket_type_ids.present?))
  end

  def ticketless_orders
    orders = @event.orders
      .where.not(id: Ticket.where(event_id: @event.id).select(:order_id))
      .where(id: OrderItem.where.not(item_kind: OrderItem.item_kinds[:ticket]).select(:order_id))
    orders = apply_ticketless_status(orders)
    orders = EventReportRegistrations.filter_orders(orders, @question, filters.fetch("answer_value")) if @question
    orders = EventReportingService.filter_channel(orders, filters["channel"]) if filters["channel"]
    if filters["promo_code"]
      codes = @event.promo_codes.where("LOWER(code) = ?", filters["promo_code"].downcase).select(:id)
      orders = orders.where(promo_code_id: codes)
    end
    zone = ActiveSupport::TimeZone[@event.timezone] || Time.zone
    if filters["purchased_from"]
      orders = orders.where("COALESCE(orders.completed_at, orders.created_at) >= ?", zone.parse(filters["purchased_from"]).utc)
    end
    if filters["purchased_to"]
      orders = orders.where("COALESCE(orders.completed_at, orders.created_at) < ?", (zone.parse(filters["purchased_to"]) + 1.day).utc)
    end
    orders = filter_order_payment_environment(orders) unless @active_only
    if filters["search"]
      pattern = "%#{ActiveRecord::Base.sanitize_sql_like(filters['search'])}%"
      search_clause = if @attendee_access
        "orders.buyer_name ILIKE :q OR " \
          "(orders.buyer_email ILIKE :q AND LOWER(orders.buyer_email) NOT LIKE '%@hafapass.invalid') OR " \
          "orders.reference ILIKE :q"
      else
        "orders.reference ILIKE :q"
      end
      orders = orders.where(search_clause, q: pattern)
    end
    orders
  end

  def apply_ticketless_status(orders)
    if @active_only
      return orders.none if @event.cancelled?

      orders = orders.where(status: [:completed, :partially_refunded])
      return orders unless filters["status"]

      return filters["status"] == "paid" ? orders : orders.none
    end

    orders = orders.where(status: [:completed, :partially_refunded, :refunded, :cancelled])
    return orders unless filters["status"]

    status = filters["status"]
    if @event.cancelled?
      return orders.where(status: status) if %w[refunded partially_refunded].include?(status)
      return orders.where.not(status: [:refunded, :partially_refunded]) if status == "cancelled"

      return orders.none
    end

    case status
    when "paid" then orders.where(status: :completed)
    when "refunded", "partially_refunded", "cancelled" then orders.where(status: status)
    else orders.none
    end
  end

  def filter_order_payment_environment(orders)
    environment = filters.fetch("payment_environment", "live")
    nonlive_orders = Payment.nonlive_stripe.select(:order_id)
    live_capture = Payment.live_or_legacy_capture.select(:order_id)
    case environment
    when "test" then orders.where(id: nonlive_orders).where.not(id: live_capture)
    when "live" then orders.where.not(id: nonlive_orders).or(orders.where(id: live_capture))
    else orders
    end
  end

  def order_clause(id_column, order_grain: false)
    column = SORTS.fetch(filters.fetch("sort", "purchase_date"))[order_grain ? 1 : 0]
    direction = filters.fetch("direction", "desc").upcase
    "#{column} #{direction} NULLS LAST, #{id_column} #{direction}"
  end
end
