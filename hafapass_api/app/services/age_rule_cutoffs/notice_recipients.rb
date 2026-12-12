# frozen_string_literal: true

module AgeRuleCutoffs
  class NoticeRecipients
    Target = Data.define(:email, :order, :ticket, :audience)

    def initialize(admission_event:, selling_ticket_type_ids:, cutoff:)
      @admission_event = admission_event
      @selling_ticket_type_ids = Array(selling_ticket_type_ids).map(&:to_i).uniq
      @cutoff = cutoff
    end

    def call
      targets = {}
      buyer_emails = Set.new

      add = ->(email, order, ticket, audience) do
        key = email.to_s.strip.downcase
        return unless key.match?(URI::MailTo::EMAIL_REGEXP)
        return if key.end_with?(MessageDelivery::PLACEHOLDER_EMAIL_DOMAIN, "@privacy.invalid", "@boxoffice.local")

        if ticket.nil?
          buyer_emails.add(key)
          target_key = "order/#{order.id}"
        else
          return if buyer_emails.include?(key)
          target_key = key
        end
        targets[target_key] ||= Target.new(email: key, order: order, ticket: ticket, audience: audience)
      end

      affected_pass_children.includes(:ticket_type, order: :disputes).find_each do |ticket|
        next if ticket.order.ticket_access_blocked?

        add.call(ticket.order.buyer_email, ticket.order, nil, "pass_buyer")
        EventNotices::Recipients.holder_emails(ticket, ticket.order).each do |email|
          add.call(email, ticket.order, ticket, "pass_holder")
        end
      end

      affected_direct_tickets.includes(:ticket_type, order: :disputes).find_each do |ticket|
        next if ticket.order.ticket_access_blocked?

        add.call(ticket.order.buyer_email, ticket.order, nil, "buyer")
        EventNotices::Recipients.holder_emails(ticket, ticket.order).each do |email|
          add.call(email, ticket.order, ticket, "holder")
        end
      end

      targets
    end

    private

    def active_orders
      Order.where(status: %i[completed partially_refunded])
        .then { |scope| @cutoff ? scope.where(completed_at: ..@cutoff) : scope }
    end

    def active_tickets(scope)
      scope.left_outer_joins(:inventory_retention)
        .where(ticket_inventory_retentions: { id: nil })
        .where(status: %i[issued checked_in])
    end

    def affected_pass_children
      parent_scope = active_tickets(Ticket.all).where(ticket_type_id: @selling_ticket_type_ids)
      active_tickets(
        @admission_event.tickets
          .where.not(parent_ticket_id: nil)
          .where(parent_ticket_id: parent_scope.select(:id))
          .where(order_id: active_orders.select(:id))
      )
    end

    def affected_direct_tickets
      active_tickets(
        @admission_event.tickets
          .where(parent_ticket_id: nil)
          .where(ticket_type_id: @selling_ticket_type_ids)
          .where(order_id: active_orders.select(:id))
      )
    end
  end
end
