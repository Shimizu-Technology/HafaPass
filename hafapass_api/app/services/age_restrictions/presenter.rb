# frozen_string_literal: true

module AgeRestrictions
  class Presenter
    PHOTO_ID_NOTICE = "Valid government-issued photo ID is required at the door."
    NO_REFUND_NOTICE = "Tickets denied entry for not meeting the age rule or without valid photo ID are non-refundable."

    class << self
      def badge_for(min_age)
        age = min_age.to_i
        return nil unless Acknowledgement::VALID_MIN_AGES.include?(age)

        "#{age}+ · photo ID required"
      end

      def copy_for(no_refund_disclosed:)
        if no_refund_disclosed
          {
            heading: "Age requirement & photo ID",
            photo_id_notice: PHOTO_ID_NOTICE,
            no_refund_notice: NO_REFUND_NOTICE,
            checkbox_label_18: "I confirm everyone on this order meets the 18+ age rule, must bring valid photo ID, and understand tickets denied entry for age or missing photo ID are non-refundable.",
            checkbox_label_21: "I confirm everyone on this order meets the 21+ age rule, must bring valid photo ID, and understand tickets denied entry for age or missing photo ID are non-refundable.",
            checkbox_label_mixed: "I confirm everyone on this order meets the age rule for each restricted night above, must bring valid photo ID, and understand tickets denied entry for age or missing photo ID are non-refundable."
          }
        else
          {
            heading: "Age requirement & photo ID",
            photo_id_notice: PHOTO_ID_NOTICE,
            no_refund_notice: nil,
            checkbox_label_18: "I confirm everyone on this order meets the 18+ age rule and must bring valid photo ID.",
            checkbox_label_21: "I confirm everyone on this order meets the 21+ age rule and must bring valid photo ID.",
            checkbox_label_mixed: "I confirm everyone on this order meets the age rule for each restricted night above and must bring valid photo ID."
          }
        end
      end

      def for_event(event, ticket_types:, locale: AppLocale::DEFAULT, policy_approval: PolicyRegistry::ProductionApproval.new)
        disclosure = Resolver.disclosure_for(event: event, policy_approval: policy_approval)
        event_min_age = Resolver.effective_min_age(event: event)
        event_rule = if event_min_age
          {
            admission_event_id: event.id,
            min_age: event_min_age,
            rule_version: event.age_rule_version,
            timezone: event.timezone,
            disclosure_version: disclosure.fetch(:disclosure_version),
            no_refund_disclosed: disclosure.fetch(:no_refund_disclosed),
            badge: badge_for(event_min_age)
          }
        end

        entries = build_entries(
          event: event,
          ticket_types: ticket_types,
          locale: locale,
          policy_approval: policy_approval
        )

        {
          disclosure_version: disclosure.fetch(:disclosure_version),
          no_refund_disclosed: disclosure.fetch(:no_refund_disclosed),
          event_rule: event_rule,
          copy: copy_for(no_refund_disclosed: disclosure.fetch(:no_refund_disclosed)),
          entries: entries
        }
      end

      def for_ticket_type(event:, ticket_type:, locale: AppLocale::DEFAULT, policy_approval: PolicyRegistry::ProductionApproval.new)
        return nil unless event && ticket_type

        entries = build_entries(
          event: event,
          ticket_types: [ticket_type],
          locale: locale,
          policy_approval: policy_approval
        )
        return nil if entries.empty?

        total_nights_count = ticket_type.pass? ? Resolver.admission_events_for(event: event, ticket_type: ticket_type).map(&:id).uniq.size : 1
        all_nights_restricted = !ticket_type.pass? || (total_nights_count.positive? && entries.size == total_nights_count)
        distinct_ages = entries.map { |entry| entry.fetch(:min_age) }.uniq
        summary_badge = all_nights_restricted && distinct_ages.size == 1 ? badge_for(distinct_ages.first) : nil
        disclosure = Resolver.disclosure_for(event: event, policy_approval: policy_approval)

        {
          is_pass: ticket_type.pass?,
          total_nights_count: total_nights_count,
          restricted_nights_count: entries.size,
          all_nights_restricted: all_nights_restricted,
          summary_badge: summary_badge,
          disclosure_version: disclosure.fetch(:disclosure_version),
          no_refund_disclosed: disclosure.fetch(:no_refund_disclosed),
          entries: entries
        }
      end

      def for_pass_night(included_event:, ticket_type: nil, policy_approval: PolicyRegistry::ProductionApproval.new)
        return nil unless included_event

        min_age = Resolver.effective_min_age(event: included_event, ticket_type: ticket_type)
        return nil if min_age.nil?

        disclosure = Resolver.disclosure_for(event: included_event, policy_approval: policy_approval)
        {
          admission_event_id: included_event.id,
          min_age: min_age,
          rule_version: included_event.age_rule_version,
          timezone: included_event.timezone,
          disclosure_version: disclosure.fetch(:disclosure_version),
          no_refund_disclosed: disclosure.fetch(:no_refund_disclosed),
          badge: badge_for(min_age)
        }
      end

      def for_ticket(ticket, children: nil, policy_approval: PolicyRegistry::ProductionApproval.new)
        return nil unless ticket&.event && ticket.ticket_type
        return for_pass_parent(ticket, children: children, policy_approval: policy_approval) if ticket.pass_parent?

        min_age = Resolver.effective_min_age(event: ticket.event, ticket_type: ticket.ticket_type)
        return nil if min_age.nil?

        disclosure = Resolver.disclosure_for(event: ticket.event, policy_approval: policy_approval)
        {
          selling_ticket_type_id: ticket.ticket_type_id,
          selling_ticket_type_name: ticket.ticket_type.name,
          admission_event_id: ticket.event_id,
          admission_event_title: ticket.event.title,
          admission_starts_at: ticket.event.starts_at,
          is_pass_night: ticket.pass_child?,
          min_age: min_age,
          rule_version: ticket.event.age_rule_version,
          timezone: ticket.event.timezone,
          disclosure_version: disclosure.fetch(:disclosure_version),
          no_refund_disclosed: disclosure.fetch(:no_refund_disclosed),
          badge: badge_for(min_age)
        }
      end

      def for_pass_parent(ticket, children: nil, policy_approval: PolicyRegistry::ProductionApproval.new)
        return nil unless ticket&.event && ticket.ticket_type

        child_list = if children.nil?
          ticket.association(:child_tickets).loaded? ? ticket.child_tickets.to_a : ticket.child_tickets.includes(:event, :ticket_type).to_a
        else
          Array(children)
        end

        if child_list.any?
          total_nights_count = child_list.map(&:event_id).uniq.size
          by_pair = {}
          child_list.each do |child|
            next unless child.event && child.ticket_type

            pair_key = [child.ticket_type_id, child.event_id]
            next if by_pair.key?(pair_key)

            entry = for_ticket(child, policy_approval: policy_approval)
            by_pair[pair_key] = entry if entry
          end
          entries = by_pair.keys.sort.map { |key| by_pair.fetch(key) }
        else
          entries = build_entries(
            event: ticket.event,
            ticket_types: [ticket.ticket_type],
            locale: AppLocale::DEFAULT,
            policy_approval: policy_approval
          )
          total_nights_count = Resolver.admission_events_for(event: ticket.event, ticket_type: ticket.ticket_type).map(&:id).uniq.size
        end

        return nil if entries.empty?

        all_nights_restricted = total_nights_count.positive? && entries.size == total_nights_count
        distinct_ages = entries.map { |entry| entry.fetch(:min_age) }.uniq
        summary_badge = all_nights_restricted && distinct_ages.size == 1 ? badge_for(distinct_ages.first) : nil

        {
          is_pass: true,
          total_nights_count: total_nights_count,
          restricted_nights_count: entries.size,
          all_nights_restricted: all_nights_restricted,
          summary_badge: summary_badge,
          entries: entries
        }
      end

      def for_order(order, tickets: nil, policy_approval: PolicyRegistry::ProductionApproval.new)
        return nil unless order&.event

        entries, partial_pass = resolve_order_entries(order, tickets: tickets, policy_approval: policy_approval)
        stored_scope = Array(order.age_acknowledgement_scope).select { |entry| entry.is_a?(Hash) }
        return nil if entries.empty? && stored_scope.empty?

        acknowledged_no_refund = order.age_acknowledgement_status == "acknowledged" &&
          stored_scope.any? { |entry| entry["no_refund_disclosed"] == true }
        disclosure = Resolver.disclosure_for(event: order.event, policy_approval: policy_approval)
        copy = copy_for(no_refund_disclosed: acknowledged_no_refund)

        distinct_ages = entries.map { |entry| entry.fetch(:min_age) }.uniq
        summary_badge = entries.any? && !partial_pass && distinct_ages.size == 1 ? badge_for(distinct_ages.first) : nil

        {
          acknowledgement_status: order.age_acknowledgement_status,
          acknowledged_at: order.age_acknowledged_at,
          disclosure_version: disclosure.fetch(:disclosure_version),
          no_refund_disclosed: acknowledged_no_refund,
          photo_id_notice: copy.fetch(:photo_id_notice),
          no_refund_notice: acknowledged_no_refund ? copy.fetch(:no_refund_notice) : nil,
          summary_badge: summary_badge,
          entries: entries,
          recorded_scope: stored_scope
        }
      end

      def entry_label(entry)
        return nil unless entry

        badge = entry[:badge] || badge_for(entry[:min_age])
        return nil unless badge

        if entry[:is_pass_night]
          [entry[:selling_ticket_type_name], entry[:admission_event_title]].compact_blank.join(" — ") + " (#{badge})"
        elsif entry[:selling_ticket_type_name].present?
          "#{entry[:selling_ticket_type_name]} — #{badge}"
        else
          badge
        end
      end

      def plain_lines_for_order(disclosure)
        return [] unless disclosure && Array(disclosure[:entries]).any?

        lines = ["Age requirement & photo ID:"]
        disclosure[:entries].each do |entry|
          label = entry_label(entry)
          lines << "  #{label}" if label
        end
        lines << "  #{disclosure[:photo_id_notice]}" if disclosure[:photo_id_notice].present?
        lines << "  #{disclosure[:no_refund_notice]}" if disclosure[:no_refund_disclosed] && disclosure[:no_refund_notice].present?
        lines
      end

      def plain_lines_for_ticket(disclosure)
        return [] unless disclosure

        if disclosure[:is_pass]
          entries = Array(disclosure[:entries])
          return [] if entries.empty?

          entries.filter_map { |entry| entry_label(entry) }
        else
          [disclosure[:badge]].compact
        end
      end

      private

      def build_entries(event:, ticket_types:, locale:, policy_approval:)
        types = Array(ticket_types).compact.uniq(&:id)
        return [] if types.empty?

        types_by_id = types.index_by(&:id)
        events_by_id = { event.id => event }
        types.each do |ticket_type|
          next unless ticket_type.pass?

          Resolver.admission_events_for(event: event, ticket_type: ticket_type).each do |included|
            events_by_id[included.id] ||= included
          end
        end

        Resolver.resolve_scope(
          event: event,
          ticket_types: types,
          events_by_id: events_by_id,
          policy_approval: policy_approval
        ).map do |entry|
          ticket_type = types_by_id[entry.fetch("selling_ticket_type_id")]
          admission_event = events_by_id[entry.fetch("admission_event_id")]
          type_name = localized_ticket_type_name(ticket_type, locale)
          event_title = localized_event_title(admission_event, locale)
          {
            selling_ticket_type_id: entry.fetch("selling_ticket_type_id"),
            selling_ticket_type_name: type_name,
            admission_event_id: entry.fetch("admission_event_id"),
            admission_event_title: event_title,
            admission_starts_at: admission_event&.starts_at,
            is_pass_night: ticket_type&.pass? || entry.fetch("admission_event_id") != event.id,
            min_age: entry.fetch("min_age"),
            rule_version: entry.fetch("rule_version"),
            timezone: entry.fetch("timezone"),
            disclosure_version: entry.fetch("disclosure_version"),
            no_refund_disclosed: entry.fetch("no_refund_disclosed"),
            badge: badge_for(entry.fetch("min_age"))
          }
        end
      end

      def resolve_order_entries(order, tickets:, policy_approval:)
        ticket_list = if tickets.nil?
          if order.association(:tickets).loaded?
            order.tickets.to_a
          else
            order.tickets.includes(:event, :ticket_type).to_a
          end
        else
          Array(tickets)
        end

        if ticket_list.any?
          by_pair = {}
          pass_parents_with_children = ticket_list.select(&:pass_child?).map(&:parent_ticket_id).compact.to_set
          pass_child_nights_by_type = Hash.new { |hash, key| hash[key] = Set.new }
          restricted_pass_nights_by_type = Hash.new { |hash, key| hash[key] = Set.new }
          fallback_pass_types = []

          ticket_list.each do |ticket|
            next unless ticket.event && ticket.ticket_type

            if ticket.pass_parent?
              next if pass_parents_with_children.include?(ticket.id)

              fallback_pass_types << ticket.ticket_type
              build_entries(
                event: order.event,
                ticket_types: [ticket.ticket_type],
                locale: AppLocale::DEFAULT,
                policy_approval: policy_approval
              ).each do |entry|
                by_pair[[entry[:selling_ticket_type_id], entry[:admission_event_id]]] ||= entry
              end
              next
            end

            pass_child_nights_by_type[ticket.ticket_type_id] << ticket.event_id if ticket.pass_child?
            pair_key = [ticket.ticket_type_id, ticket.event_id]
            next if by_pair.key?(pair_key)

            entry = for_ticket(ticket, policy_approval: policy_approval)
            if entry
              by_pair[pair_key] = entry
              restricted_pass_nights_by_type[ticket.ticket_type_id] << ticket.event_id if ticket.pass_child?
            end
          end

          entries = by_pair.keys.sort.map { |key| by_pair.fetch(key) }
          partial_pass = pass_child_nights_by_type.any? do |type_id, all_nights|
            restricted = restricted_pass_nights_by_type[type_id]
            restricted.any? && restricted.size < all_nights.size
          end || fallback_pass_types.uniq(&:id).any? do |ticket_type|
            total = Resolver.admission_events_for(event: order.event, ticket_type: ticket_type).map(&:id).uniq.size
            restricted = entries.count { |entry| entry[:selling_ticket_type_id] == ticket_type.id }
            restricted.positive? && restricted < total
          end
          return [entries, partial_pass]
        end

        return [[], false] unless tickets.nil?

        ticket_items = if order.association(:order_items).loaded?
          loaded_items = order.order_items.select(&:item_ticket?)
          if loaded_items.any?
            ActiveRecord::Associations::Preloader.new(
              records: loaded_items,
              associations: { ticket_type: { ticket_type_included_events: :included_event } }
            ).call
          end
          loaded_items
        else
          order.order_items.where(item_kind: :ticket).includes(ticket_type: { ticket_type_included_events: :included_event }).to_a
        end
        return [[], false] if ticket_items.empty?

        ticket_types = ticket_items.filter_map(&:ticket_type).uniq(&:id)
        entries = build_entries(
          event: order.event,
          ticket_types: ticket_types,
          locale: AppLocale::DEFAULT,
          policy_approval: policy_approval
        )
        partial_pass = ticket_types.select(&:pass?).any? do |ticket_type|
          total = Resolver.admission_events_for(event: order.event, ticket_type: ticket_type).map(&:id).uniq.size
          restricted = entries.count { |entry| entry[:selling_ticket_type_id] == ticket_type.id }
          restricted.positive? && restricted < total
        end
        [entries, partial_pass]
      end

      def localized_ticket_type_name(ticket_type, locale)
        return nil unless ticket_type
        return ticket_type.name if locale == AppLocale::DEFAULT || !ticket_type.respond_to?(:content_for)

        ticket_type.content_for(locale)[:name].presence || ticket_type.name
      end

      def localized_event_title(event, locale)
        return nil unless event
        return event.title if locale == AppLocale::DEFAULT || !event.respond_to?(:content_for)

        event.content_for(locale)[:title].presence || event.title
      end
    end
  end
end
