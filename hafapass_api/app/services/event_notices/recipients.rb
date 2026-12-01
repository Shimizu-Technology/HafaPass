# frozen_string_literal: true

module EventNotices
  class Recipients
    Target = Data.define(:email, :order, :ticket, :audience)

    def initialize(event, cancellation: false, cutoff: nil, recipient: nil, broadcast: false)
      @event = event
      @cancellation = cancellation
      @cutoff = cutoff
      @recipient = recipient
      @broadcast = broadcast
    end

    def call
      targets = {}
      buyer_emails = Set.new
      add = ->(email, order, ticket, audience) do
        key = email.to_s.strip.downcase
        return if @recipient && @recipient != key
        return unless key.match?(URI::MailTo::EMAIL_REGEXP)
        return if key.end_with?(MessageDelivery::PLACEHOLDER_EMAIL_DOMAIN, "@privacy.invalid", "@boxoffice.local")

        if @broadcast
          target_key = key
        elsif ticket.nil?
          buyer_emails.add(key)
          target_key = self.class.buyer_key(order.id)
        else
          return if buyer_emails.include?(key)

          target_key = key
        end
        targets[target_key] ||= Target.new(email: key, order:, ticket:, audience:)
      end
      orders = direct_orders
      matching_buyers(orders).includes(:disputes).find_each do |order|
        add.call(order.buyer_email, order, nil, "buyer") unless order.ticket_access_blocked? && !@cancellation
      end

      passes = []
      matching_tickets(pass_children, include_buyer: true).includes(:ticket_type, order: :disputes).find_each do |ticket|
        next if ticket.order.ticket_access_blocked?

        passes << ticket
        add.call(ticket.order.buyer_email, ticket.order, nil, "pass_buyer")
      end
      direct_tickets = active_tickets(@event.tickets.where(parent_ticket_id: nil, order_id: orders.select(:id)))
      matching_tickets(direct_tickets).includes(:ticket_type, order: :disputes).find_each do |ticket|
        next if ticket.order.ticket_access_blocked? && !@cancellation

        self.class.holder_emails(ticket, ticket.order).each { |email| add.call(email, ticket.order, ticket, "holder") }
      end

      passes.each do |ticket|
        self.class.holder_emails(ticket, ticket.order).each { |email| add.call(email, ticket.order, ticket, "pass_holder") }
      end
      # Single-recipient checks run just before delivery. The job checks
      # provider and privacy suppression separately at that boundary.
      return targets if @recipient

      suppressed = suppressed_emails(targets.values.map(&:email).uniq).to_set
      targets.reject { |_, target| suppressed.include?(target.email) }
    end

    def self.buyer_key(order_id)
      "order/#{order_id}"
    end

    def pass_children
      parent_ids = active_tickets(Ticket.all, cancellation: false).select(:id)
      scope = @event.tickets.where.not(parent_ticket_id: nil)
        .where(parent_ticket_id: parent_ids, order_id: active_orders.select(:id))
      active_tickets(scope)
    end

    def self.holder_emails(ticket, order)
      return [ticket.holder_email] if ticket.transferred_away_from?(order)

      # Ticket creation also stores the buyer's email as a fallback. Only use
      # the attendee value when the ticket type actually collected email.
      return [ticket.holder_email, ticket.attendee_email] if ticket.pass_child?
      ticket.ticket_type.attendee_info_mode == "name_and_email" ? [ticket.attendee_email] : []
    end

    private

    def matching_buyers(orders)
      return orders unless @recipient

      orders.where("LOWER(BTRIM(orders.buyer_email)) = ?", @recipient)
    end

    def matching_tickets(tickets, include_buyer: false)
      return tickets unless @recipient

      clauses = ["LOWER(BTRIM(tickets.holder_email)) = :email", "LOWER(BTRIM(tickets.attendee_email)) = :email"]
      if include_buyer
        tickets = tickets.joins(:order)
        clauses << "LOWER(BTRIM(orders.buyer_email)) = :email"
      end
      tickets.where(clauses.join(" OR "), email: @recipient)
    end

    def active_orders
      scope = Order.where(status: %i[completed partially_refunded])
      @cutoff ? scope.where(created_at: ..@cutoff) : scope
    end

    def direct_orders
      orders = active_orders.where(event: @event)
      return orders unless @cancellation

      # The cancellation refund task can finish before the notice dispatcher.
      # Include orders refunded by this cancellation, but not older reversals.
      cancelled_order_ids = Refund.where(reason: "event_cancelled", status: :succeeded).select(:order_id)
      orders.or(@event.orders.where(status: :refunded, id: cancelled_order_ids))
    end

    def active_tickets(scope, cancellation: @cancellation)
      scope = scope.left_outer_joins(:inventory_retention).where(ticket_inventory_retentions: { id: nil })
      active = scope.where(status: %i[issued checked_in])
      cancellation ? active.or(scope.where(status: :cancelled, cancellation_reason: "event_cancelled")) : active
    end

    def suppressed_emails(emails)
      emails.each_slice(1000).flat_map do |slice|
        blocked, complained = MessageDelivery.recipient_block_history(MessageDelivery.where("LOWER(recipient) IN (?)", slice))
        privacy_digests = slice.index_by { |email| PrivacyEmailSuppression.digest(email) }
        blocked = blocked.or(complained.where(template: MessageDelivery::EVENT_NOTICE_TEMPLATES)) if @broadcast
        blocked.distinct.pluck(Arel.sql("LOWER(recipient)")) +
          PrivacyEmailSuppression.where(email_digest: privacy_digests.keys).pluck(:email_digest).map { |key| privacy_digests.fetch(key) }
      end
    end
  end
end
