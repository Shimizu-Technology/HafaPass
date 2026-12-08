# frozen_string_literal: true

module Commerce
  module OfflineCash
    # Classifies each line of an offline journal upload against the shared
    # age-rule cutoff history. The pack-level bounds come from the pack and
    # its signed opening/issue time; a sync is the upper bound; the server
    # receipt before cutoff may provide a proven upper bound from earlier.
    # Any mixed-cart journal with a single post-cutoff or ambiguous line is
    # routed to manager reconciliation with no automatic admission for the
    # whole tender.
    module Classifier
      Decision = Struct.new(:ticket_type_id, :result, :reason, keyword_init: true)

      module_function

      def classify_lines(pack:, line_items:, upper_bound_at:, lower_bound_at: nil)
        line_items.map do |item|
          type_id = Integer(item[:ticket_type_id] || item["ticket_type_id"])
          pair_result = AgeRuleCutoffs::Classifier.classify(
            admission_event_id: pack.event_id,
            selling_ticket_type_id: type_id,
            upper_bound_at: upper_bound_at,
            lower_bound_at: lower_bound_at
          )
          Decision.new(ticket_type_id: type_id, result: pair_result, reason: reason_for(pair_result))
        end
      end

      def cart_decision(decisions)
        results = decisions.map(&:result)
        return :ambiguous if results.include?(:ambiguous)
        return :post_cutoff if results.include?(:post_cutoff)

        :eligible
      end

      def reason_for(result)
        case result
        when :post_cutoff then "age_rule_cutoff_post"
        when :ambiguous then "age_rule_cutoff_time_ambiguous"
        end
      end
    end
  end
end
