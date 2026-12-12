# frozen_string_literal: true

module AgeRuleCutoffs
  module NoticeEligibility
    module_function

    def eligible?(delivery, change)
      return false unless delivery && change
      return false unless change.change_type == "age_restriction_changed"

      rules = change.after_data.to_h["rules"]
      return false unless rules.is_a?(Array) && rules.any?

      selling_type_ids = rules.map { |r| r["selling_ticket_type_id"] }.compact.uniq
      admission_event_id = change.event_id
      return false if selling_type_ids.empty?

      order = delivery.order
      return false unless order
      return false unless order.completed? || order.partially_refunded?
      return false if order.ticket_access_blocked?

      ticket = delivery.ticket
      if ticket
        eligible_ticket?(ticket, selling_type_ids, admission_event_id)
      else
        eligible_buyer?(order, selling_type_ids, admission_event_id)
      end
    end

    def eligible_ticket?(ticket, selling_type_ids, admission_event_id)
      return false unless ticket.issued? || ticket.checked_in?
      return false if retained?(ticket)

      if ticket.pass_child?
        return false unless ticket.event_id == admission_event_id
        parent = ticket.parent_ticket
        return false unless parent
        return false unless selling_type_ids.include?(parent.ticket_type_id)
      else
        return false unless selling_type_ids.include?(ticket.ticket_type_id)
        return false unless ticket.event_id == admission_event_id
      end

      true
    end

    def eligible_buyer?(order, selling_type_ids, admission_event_id)
      base = order.tickets.where(status: %i[issued checked_in])
        .left_outer_joins(:inventory_retention)
        .where(ticket_inventory_retentions: { id: nil })

      pass_children = base.where.not(parent_ticket_id: nil).where(event_id: admission_event_id)
        .joins("INNER JOIN tickets AS parents ON parents.id = tickets.parent_ticket_id")
        .where("parents.ticket_type_id IN (?)", selling_type_ids)

      direct = base.where(parent_ticket_id: nil, event_id: admission_event_id)
        .where(ticket_type_id: selling_type_ids)

      pass_children.exists? || direct.exists?
    end

    def retained?(ticket)
      ticket.respond_to?(:inventory_retention) && ticket.inventory_retention.present?
    rescue ActiveRecord::AssociationNotFoundError
      false
    end
  end
end
