# frozen_string_literal: true

module AgeRuleCutoffs
  module RefundException
    module_function

    def qualifies?(order:, ticket_type:, admission_event:, denial_rule_version: nil, denial_min_age: nil)
      return false unless order && ticket_type && admission_event

      tightening = find_qualifying_tightening(
        admission_event_id: admission_event.id,
        selling_ticket_type_id: ticket_type.id,
        denial_rule_version: denial_rule_version,
        completed_at: order.completed_at
      )
      return false unless tightening

      return false unless order.completed_at && order.completed_at < tightening.effective_at

      disqualified_by_acknowledgement?(order, ticket_type.id, admission_event.id, tightening) == false
    end

    def find_qualifying_tightening(admission_event_id:, selling_ticket_type_id:, denial_rule_version: nil, completed_at: nil)
      scope = AgeRuleCutoff.where(
        admission_event_id: admission_event_id,
        selling_ticket_type_id: selling_ticket_type_id,
        provenance: "locked_edit"
      ).where("current_min_age > previous_min_age").where.not(effective_at: nil)

      scope = scope.where("revision <= ?", denial_rule_version) if denial_rule_version

      if completed_at
        scope = scope.where("effective_at > ?", completed_at)
      end

      scope.order(effective_at: :desc).first
    end

    def disqualified_by_acknowledgement?(order, selling_ticket_type_id, admission_event_id, tightening)
      return false unless order.age_acknowledgement_status == "acknowledged"
      return false unless order.age_acknowledged_at.present?

      scope = order.age_acknowledgement_scope
      return false unless scope.is_a?(Array)

      pair_entry = scope.find do |entry|
        entry["selling_ticket_type_id"].to_i == selling_ticket_type_id &&
          entry["admission_event_id"].to_i == admission_event_id
      end
      return false unless pair_entry

      (pair_entry["min_age"].to_i >= tightening.current_min_age)
    end
  end
end
