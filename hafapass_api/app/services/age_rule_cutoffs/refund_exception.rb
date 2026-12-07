# frozen_string_literal: true

module AgeRuleCutoffs
  module RefundException
    module_function

    def qualifies?(order:, ticket_type:, admission_event:, denial_rule_version: nil)
      return false unless order && ticket_type && admission_event

      tightening = find_qualifying_tightening(
        admission_event_id: admission_event.id,
        selling_ticket_type_id: ticket_type.id,
        denial_rule_version: denial_rule_version
      )
      return false unless tightening

      return false unless order.completed_at && order.completed_at < tightening.effective_at

      ack = order_acknowledgement_for(order, ticket_type.id, admission_event.id)
      return false if ack == :acknowledged

      true
    end

    def find_qualifying_tightening(admission_event_id:, selling_ticket_type_id:, denial_rule_version: nil)
      scope = AgeRuleCutoff.where(
        admission_event_id: admission_event_id,
        selling_ticket_type_id: selling_ticket_type_id,
        provenance: "locked_edit"
      ).where("current_min_age > previous_min_age").where.not(effective_at: nil)

      if denial_rule_version
        scope = scope.where("revision <= ?", denial_rule_version)
      end

      scope.order(effective_at: :asc).first
    end

    def order_acknowledgement_for(order, selling_ticket_type_id, admission_event_id)
      return :not_collected unless order.age_acknowledgement_status.present?

      scope = order.age_acknowledgement_scope
      return :not_collected unless scope.is_a?(Array)

      pair_entry = scope.find do |entry|
        entry["selling_ticket_type_id"].to_i == selling_ticket_type_id &&
          entry["admission_event_id"].to_i == admission_event_id
      end
      return :not_collected unless pair_entry

      order.age_acknowledgement_status == "acknowledged" ? :acknowledged : :not_collected
    end
  end
end
