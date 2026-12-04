# frozen_string_literal: true

module AgeRestrictions
  class Presenter
    PHOTO_ID_NOTICE = "Valid government-issued photo ID is required at the door."
    NO_REFUND_NOTICE = "Tickets denied entry for not meeting the age rule or without valid photo ID are non-refundable."

    class << self
      def badge_for(min_age, locale: AppLocale::DEFAULT)
        age = min_age.to_i
        return nil unless Acknowledgement::VALID_MIN_AGES.include?(age)

        I18n.t(
          "emails.age_disclosure.badge",
          age: age,
          locale: AppLocale.enabled_i18n_locale(locale),
          default: "#{age}+ · photo ID required"
        )
      end

      def copy_for(no_refund_disclosed:, locale: AppLocale::DEFAULT)
        heading = I18n.t(
          "emails.age_disclosure.heading",
          locale: AppLocale.enabled_i18n_locale(locale),
          default: "Age requirement & photo ID"
        )
        if no_refund_disclosed
          {
            heading: heading,
            photo_id_notice: PHOTO_ID_NOTICE,
            no_refund_notice: NO_REFUND_NOTICE,
            checkbox_label_18: "I confirm everyone on this order meets the 18+ age rule, must bring valid photo ID, and understand tickets denied entry for age or missing photo ID are non-refundable.",
            checkbox_label_21: "I confirm everyone on this order meets the 21+ age rule, must bring valid photo ID, and understand tickets denied entry for age or missing photo ID are non-refundable.",
            checkbox_label_mixed: "I confirm everyone on this order meets the age rule for each restricted night above, must bring valid photo ID, and understand tickets denied entry for age or missing photo ID are non-refundable."
          }
        else
          {
            heading: heading,
            photo_id_notice: PHOTO_ID_NOTICE,
            no_refund_notice: nil,
            checkbox_label_18: "I confirm everyone on this order meets the 18+ age rule and must bring valid photo ID.",
            checkbox_label_21: "I confirm everyone on this order meets the 21+ age rule and must bring valid photo ID.",
            checkbox_label_mixed: "I confirm everyone on this order meets the age rule for each restricted night above and must bring valid photo ID."
          }
        end
      end

      def publicly_visible_pass_night?(event)
        event.present? && !event.draft? && !event.archived? && event.policy_hold_scope != "hidden"
      end

      def for_event(event, ticket_types:, locale: AppLocale::DEFAULT, policy_approval: Resolver.read_only_policy_approval, public_only: false)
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
            badge: badge_for(event_min_age, locale: locale)
          }
        end

        entries = build_entries(
          event: event,
          ticket_types: ticket_types,
          locale: locale,
          policy_approval: policy_approval,
          public_only: public_only
        )

        {
          disclosure_version: disclosure.fetch(:disclosure_version),
          no_refund_disclosed: disclosure.fetch(:no_refund_disclosed),
          event_rule: event_rule,
          copy: copy_for(no_refund_disclosed: disclosure.fetch(:no_refund_disclosed), locale: locale),
          entries: entries
        }
      end

      def for_ticket_type(event:, ticket_type:, locale: AppLocale::DEFAULT, policy_approval: Resolver.read_only_policy_approval, public_only: false)
        return nil unless event && ticket_type

        entries = build_entries(
          event: event,
          ticket_types: [ticket_type],
          locale: locale,
          policy_approval: policy_approval,
          public_only: public_only
        )
        return nil if entries.empty?

        total_nights_count = if ticket_type.pass?
          admission_events = Resolver.admission_events_for(event: event, ticket_type: ticket_type)
          admission_events = admission_events.select { |included| publicly_visible_pass_night?(included) } if public_only
          admission_events.map(&:id).uniq.size
        else
          1
        end
        all_nights_restricted = !ticket_type.pass? || (total_nights_count.positive? && entries.size == total_nights_count)
        distinct_ages = entries.map { |entry| entry.fetch(:min_age) }.uniq
        summary_badge = all_nights_restricted && distinct_ages.size == 1 ? badge_for(distinct_ages.first, locale: locale) : nil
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

      def for_pass_night(included_event:, ticket_type: nil, locale: AppLocale::DEFAULT, policy_approval: Resolver.read_only_policy_approval)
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
          badge: badge_for(min_age, locale: locale)
        }
      end

      def for_ticket(ticket, children: nil, order: nil, locale: AppLocale::DEFAULT, policy_approval: Resolver.read_only_policy_approval)
        return nil unless ticket&.event && ticket.ticket_type
        return for_pass_parent(ticket, children: children, order: order, locale: locale, policy_approval: policy_approval) if ticket.pass_parent?

        min_age = Resolver.effective_min_age(event: ticket.event, ticket_type: ticket.ticket_type)
        return nil if min_age.nil?

        ticket_order = order || (ticket.order_id.present? ? ticket.order : nil)
        transferred_away = ticket_order.present? && (
          ticket.transferred_away_from?(ticket_order) || ticket.parent_ticket&.transferred_away_from?(ticket_order)
        )
        live_disclosure = Resolver.disclosure_for(event: ticket.event, policy_approval: policy_approval)
        resolved = resolve_pair_evidence(
          order: ticket_order,
          selling_ticket_type_id: ticket.ticket_type_id,
          admission_event_id: ticket.event_id,
          min_age: min_age,
          rule_version: ticket.event.age_rule_version,
          live_disclosure: live_disclosure,
          transferred_away: transferred_away
        )

        {
          selling_ticket_type_id: ticket.ticket_type_id,
          selling_ticket_type_name: ticket.ticket_type.name,
          admission_event_id: ticket.event_id,
          admission_event_title: localized_event_title(ticket.event, locale),
          admission_starts_at: ticket.event.starts_at,
          is_pass_night: ticket.pass_child?,
          min_age: min_age,
          rule_version: ticket.event.age_rule_version,
          timezone: ticket.event.timezone,
          disclosure_version: resolved.fetch(:disclosure_version),
          no_refund_disclosed: resolved.fetch(:no_refund_disclosed),
          badge: badge_for(min_age, locale: locale)
        }
      end

      def for_pass_parent(ticket, children: nil, order: nil, locale: AppLocale::DEFAULT, policy_approval: Resolver.read_only_policy_approval)
        return nil unless ticket&.event && ticket.ticket_type

        ticket_order = order || (ticket.order_id.present? ? ticket.order : nil)
        child_list = if children.nil?
          ticket.association(:child_tickets).loaded? ? ticket.child_tickets.to_a : ticket.child_tickets.includes(:event, :ticket_type).to_a
        else
          Array(children)
        end

        if child_list.any?
          total_nights_count = child_list.map(&:event_id).uniq.size
          by_pair = {}
          transferred_pairs = Set.new
          child_list.each do |child|
            next unless child.event && child.ticket_type

            pair_key = [child.ticket_type_id, child.event_id]
            if ticket_order && (child.transferred_away_from?(ticket_order) || ticket.transferred_away_from?(ticket_order))
              transferred_pairs << pair_key
            end
            next if by_pair.key?(pair_key)

            entry = for_ticket(child, order: ticket_order, locale: locale, policy_approval: policy_approval)
            by_pair[pair_key] = entry if entry
          end
          entries = by_pair.keys.sort.map do |key|
            entry = by_pair.fetch(key)
            if transferred_pairs.include?(key) && entry[:no_refund_disclosed]
              entry.merge(disclosure_version: Resolver::INITIAL_DISCLOSURE_VERSION, no_refund_disclosed: false)
            else
              entry
            end
          end
        else
          entries = build_entries(
            event: ticket.event,
            ticket_types: [ticket.ticket_type],
            locale: locale,
            policy_approval: policy_approval,
            localize_ticket_names: false
          ).map do |entry|
            reconcile_order_entry(
              order: ticket_order,
              entry: entry,
              transferred_away: ticket_order.present? && ticket.transferred_away_from?(ticket_order)
            )
          end
          total_nights_count = Resolver.admission_events_for(event: ticket.event, ticket_type: ticket.ticket_type).map(&:id).uniq.size
        end

        return nil if entries.empty?

        all_nights_restricted = total_nights_count.positive? && entries.size == total_nights_count
        distinct_ages = entries.map { |entry| entry.fetch(:min_age) }.uniq
        summary_badge = all_nights_restricted && distinct_ages.size == 1 ? badge_for(distinct_ages.first, locale: locale) : nil

        {
          is_pass: true,
          total_nights_count: total_nights_count,
          restricted_nights_count: entries.size,
          all_nights_restricted: all_nights_restricted,
          summary_badge: summary_badge,
          entries: entries
        }
      end

      def for_order(order, tickets: nil, locale: AppLocale::DEFAULT, policy_approval: Resolver.read_only_policy_approval)
        return nil unless order&.event

        effective_locale = locale == AppLocale::DEFAULT && order.respond_to?(:locale) && order.locale.present? ? order.locale : locale
        entries, partial_pass = resolve_order_entries(order, tickets: tickets, locale: effective_locale, policy_approval: policy_approval)
        stored_scope = Array(order.age_acknowledgement_scope).select { |entry| entry.is_a?(Hash) }
        return nil if entries.empty? && stored_scope.empty?

        historical_acknowledgement = build_historical_acknowledgement(
          order: order,
          tickets: tickets,
          stored_scope: stored_scope,
          locale: effective_locale
        )

        if entries.any?
          matched_versions = entries.map { |entry| entry.fetch(:disclosure_version) }.uniq
          all_current_no_refund = entries.all? { |entry| entry[:no_refund_disclosed] == true } && matched_versions.size == 1
          order_disclosure_version = all_current_no_refund ? matched_versions.first : Resolver::INITIAL_DISCLOSURE_VERSION
          copy = copy_for(no_refund_disclosed: all_current_no_refund, locale: effective_locale)
          photo_id_notice = copy.fetch(:photo_id_notice)
          no_refund_notice = all_current_no_refund ? copy.fetch(:no_refund_notice) : nil
        else
          all_current_no_refund = false
          order_disclosure_version = nil
          photo_id_notice = nil
          no_refund_notice = nil
        end

        distinct_ages = entries.map { |entry| entry.fetch(:min_age) }.uniq
        summary_badge = entries.any? && !partial_pass && distinct_ages.size == 1 ? badge_for(distinct_ages.first, locale: effective_locale) : nil

        {
          acknowledgement_status: order.age_acknowledgement_status,
          acknowledged_at: order.age_acknowledged_at,
          disclosure_version: order_disclosure_version,
          no_refund_disclosed: all_current_no_refund,
          photo_id_notice: photo_id_notice,
          no_refund_notice: no_refund_notice,
          summary_badge: summary_badge,
          entries: entries,
          recorded_scope: stored_scope,
          historical_acknowledgement: historical_acknowledgement
        }
      end

      def entry_label(entry, locale: AppLocale::DEFAULT)
        return nil unless entry

        badge = entry[:badge] || badge_for(entry[:min_age], locale: locale)
        return nil unless badge

        if entry[:is_pass_night]
          [entry[:selling_ticket_type_name], entry[:admission_event_title]].compact_blank.join(" — ") + " (#{badge})"
        elsif entry[:selling_ticket_type_name].present?
          "#{entry[:selling_ticket_type_name]} — #{badge}"
        else
          badge
        end
      end

      def historical_entry_label(entry)
        return nil unless entry

        age = entry[:min_age].to_i
        return nil unless Acknowledgement::VALID_MIN_AGES.include?(age)

        details = ["#{age}+"]
        details << "v#{entry[:rule_version]}" if entry[:rule_version].present?
        details << entry[:disclosure_version] if entry[:disclosure_version].present?
        summary = details.join(" · ")
        subject = [entry[:selling_ticket_type_name], entry[:admission_event_title]].compact_blank.uniq.join(" — ")
        subject.present? ? "#{subject} (#{summary})" : summary
      end

      def plain_lines_for_order(disclosure, locale: I18n.locale)
        return [] unless disclosure

        i18n_locale = AppLocale.enabled_i18n_locale(locale)
        entries = Array(disclosure[:entries])
        if entries.any?
          heading = I18n.t("emails.age_disclosure.heading", locale: i18n_locale, default: "Age requirement & photo ID")
          lines = ["#{heading}:"]
          entries.each do |entry|
            label = entry_label(entry, locale: i18n_locale)
            lines << "  #{label}" if label
          end
          lines << "  #{disclosure[:photo_id_notice]}" if disclosure[:photo_id_notice].present?
          lines << "  #{disclosure[:no_refund_notice]}" if disclosure[:no_refund_disclosed] && disclosure[:no_refund_notice].present?
          return lines
        end

        historical = disclosure[:historical_acknowledgement]
        return [] unless historical.is_a?(Hash) && Array(historical[:entries]).any?

        heading = I18n.t(
          "emails.age_disclosure.historical_heading",
          locale: i18n_locale,
          default: "Age disclosure recorded at purchase"
        )
        lines = ["#{heading}:"]
        historical[:entries].each do |entry|
          label = historical_entry_label(entry)
          lines << "  #{label}" if label
        end
        if historical[:no_refund_disclosed] && historical[:no_refund_notice].present?
          lines << "  #{I18n.t(
            'emails.age_disclosure.historical_no_refund_prefix',
            locale: i18n_locale,
            notice: historical[:no_refund_notice],
            default: "Recorded at purchase for the listed item(s): #{historical[:no_refund_notice]}"
          )}"
        elsif historical[:photo_id_notice].present?
          lines << "  #{I18n.t(
            'emails.age_disclosure.historical_photo_id_prefix',
            locale: i18n_locale,
            notice: historical[:photo_id_notice],
            default: "Recorded at purchase for the listed item(s): #{historical[:photo_id_notice]}"
          )}"
        end
        lines
      end

      def plain_lines_for_ticket(disclosure, locale: I18n.locale, pdf: false)
        return [] unless disclosure

        i18n_locale = AppLocale.enabled_i18n_locale(locale)
        if disclosure[:is_pass]
          entries = Array(disclosure[:entries])
          return [] if entries.empty?

          entries.filter_map do |entry|
            if pdf
              badge = pdf_badge_for(entry[:min_age], locale: i18n_locale)
              entry_label(entry.merge(badge: badge), locale: i18n_locale)
            else
              entry_label(entry, locale: i18n_locale)
            end
          end
        else
          badge = pdf ? pdf_badge_for(disclosure[:min_age], locale: i18n_locale) : (disclosure[:badge] || badge_for(disclosure[:min_age], locale: i18n_locale))
          [badge].compact
        end
      end

      private

      def pdf_badge_for(min_age, locale:)
        age = min_age.to_i
        return nil unless Acknowledgement::VALID_MIN_AGES.include?(age)

        I18n.t(
          "ticket_documents.pdf.age_badge",
          age: age,
          locale: locale,
          default: I18n.t("ticket_documents.pdf.age_badge", age: age, locale: :en, default: "#{age}+ · photo ID required")
        )
      end

      def recorded_no_refund_entry?(record)
        record.is_a?(Hash) &&
          record["no_refund_disclosed"] == true &&
          record["disclosure_version"].is_a?(String) &&
          record["disclosure_version"].start_with?(Resolver::NO_REFUND_DISCLOSURE_PREFIX)
      end

      def stored_scope_by_pair(order)
        return {} unless order

        Array(order.age_acknowledgement_scope).each_with_object({}) do |record, index|
          next unless record.is_a?(Hash)

          type_id = record["selling_ticket_type_id"].to_i
          event_id = record["admission_event_id"].to_i
          next unless type_id.positive? && event_id.positive?

          index[[type_id, event_id]] ||= record
        end
      end

      def resolve_pair_evidence(order:, selling_ticket_type_id:, admission_event_id:, min_age:, rule_version:, live_disclosure:, transferred_away: false)
        if order.present? && !transferred_away &&
            order.age_acknowledgement_status == "acknowledged" && order.age_acknowledged_at.present?
          record = stored_scope_by_pair(order)[[selling_ticket_type_id.to_i, admission_event_id.to_i]]
          if record.present? &&
              record["min_age"].to_i == min_age.to_i &&
              record["rule_version"].to_i == rule_version.to_i &&
              recorded_no_refund_entry?(record) &&
              live_disclosure[:no_refund_disclosed] == true &&
              record["disclosure_version"] == live_disclosure[:disclosure_version]
            return {
              disclosure_version: record["disclosure_version"],
              no_refund_disclosed: true
            }
          end
        end

        {
          disclosure_version: Resolver::INITIAL_DISCLOSURE_VERSION,
          no_refund_disclosed: false
        }
      end

      def reconcile_order_entry(order:, entry:, transferred_away: false)
        resolved = resolve_pair_evidence(
          order: order,
          selling_ticket_type_id: entry.fetch(:selling_ticket_type_id),
          admission_event_id: entry.fetch(:admission_event_id),
          min_age: entry.fetch(:min_age),
          rule_version: entry.fetch(:rule_version),
          live_disclosure: {
            disclosure_version: entry.fetch(:disclosure_version),
            no_refund_disclosed: entry.fetch(:no_refund_disclosed)
          },
          transferred_away: transferred_away
        )
        entry.merge(
          disclosure_version: resolved.fetch(:disclosure_version),
          no_refund_disclosed: resolved.fetch(:no_refund_disclosed)
        )
      end

      def build_historical_acknowledgement(order:, tickets:, stored_scope:, locale:)
        return nil unless order.age_acknowledgement_status == "acknowledged" && order.age_acknowledged_at.present? && stored_scope.any?

        historical_entries = build_historical_entries(order: order, tickets: tickets, stored_scope: stored_scope, locale: locale)
        return nil if historical_entries.empty?

        historical_no_refund = stored_scope.any? { |record| recorded_no_refund_entry?(record) }
        recorded_versions = stored_scope.filter_map { |record| record["disclosure_version"].presence }.uniq
        {
          acknowledged_at: order.age_acknowledged_at,
          disclosure_versions: recorded_versions,
          no_refund_disclosed: historical_no_refund,
          photo_id_notice: PHOTO_ID_NOTICE,
          no_refund_notice: historical_no_refund ? NO_REFUND_NOTICE : nil,
          entries: historical_entries
        }
      end

      def build_historical_entries(order:, tickets:, stored_scope:, locale:)
        types_by_id = {}
        events_by_id = { order.event_id => order.event }

        ticket_source = if tickets.nil?
          order.association(:tickets).loaded? ? order.tickets.to_a : order.tickets.includes(:event, :ticket_type).to_a
        else
          Array(tickets)
        end
        ticket_source.each do |ticket|
          types_by_id[ticket.ticket_type_id] ||= ticket.ticket_type if ticket.ticket_type
          events_by_id[ticket.event_id] ||= ticket.event if ticket.event
        end

        items_source = if order.association(:order_items).loaded?
          order.order_items.select(&:item_ticket?)
        else
          order.order_items.where(item_kind: :ticket).includes(ticket_type: { ticket_type_included_events: :included_event }).to_a
        end
        items_source.each do |item|
          tt = item.ticket_type
          next unless tt

          types_by_id[tt.id] ||= tt
          next unless tt.pass? && tt.association(:ticket_type_included_events).loaded?

          tt.ticket_type_included_events.each do |link|
            included = link.included_event
            next unless included && publicly_visible_pass_night?(included)

            events_by_id[included.id] ||= included
          end
        end

        stored_scope.filter_map do |record|
          type_id = record["selling_ticket_type_id"].to_i
          event_id = record["admission_event_id"].to_i
          min_age = record["min_age"].to_i
          next unless type_id.positive? && event_id.positive? && Acknowledgement::VALID_MIN_AGES.include?(min_age)

          tt = types_by_id[type_id]
          ev = events_by_id[event_id]
          {
            selling_ticket_type_id: type_id,
            selling_ticket_type_name: tt&.name,
            admission_event_id: event_id,
            admission_event_title: localized_event_title(ev, locale),
            is_pass_night: tt&.pass? || event_id != order.event_id,
            min_age: min_age,
            rule_version: record["rule_version"]&.to_i,
            timezone: record["timezone"].presence || ev&.timezone,
            disclosure_version: record["disclosure_version"].presence,
            no_refund_disclosed: recorded_no_refund_entry?(record)
          }
        end
      end

      def build_entries(event:, ticket_types:, locale:, policy_approval:, public_only: false, localize_ticket_names: true)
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
        ).filter_map do |entry|
          ticket_type = types_by_id[entry.fetch("selling_ticket_type_id")]
          admission_event = events_by_id[entry.fetch("admission_event_id")]
          is_pass_night = ticket_type&.pass? || entry.fetch("admission_event_id") != event.id
          next if public_only && is_pass_night && !publicly_visible_pass_night?(admission_event)

          type_name = localize_ticket_names ? localized_ticket_type_name(ticket_type, locale) : ticket_type&.name
          event_title = localized_event_title(admission_event, locale)
          {
            selling_ticket_type_id: entry.fetch("selling_ticket_type_id"),
            selling_ticket_type_name: type_name,
            admission_event_id: entry.fetch("admission_event_id"),
            admission_event_title: event_title,
            admission_starts_at: admission_event&.starts_at,
            is_pass_night: is_pass_night,
            min_age: entry.fetch("min_age"),
            rule_version: entry.fetch("rule_version"),
            timezone: entry.fetch("timezone"),
            disclosure_version: entry.fetch("disclosure_version"),
            no_refund_disclosed: entry.fetch("no_refund_disclosed"),
            badge: badge_for(entry.fetch("min_age"), locale: locale)
          }
        end
      end

      def resolve_order_entries(order, tickets:, locale:, policy_approval:)
        ticket_list = if tickets.nil?
          if order.association(:tickets).loaded?
            order.tickets.to_a
          else
            order.tickets.includes(:event, :ticket_type, :parent_ticket).to_a
          end
        else
          Array(tickets)
        end

        if ticket_list.any?
          by_pair = {}
          transferred_pairs = Set.new
          pass_parents_with_children = ticket_list.select(&:pass_child?).map(&:parent_ticket_id).compact.to_set
          pass_child_nights_by_type = Hash.new { |hash, key| hash[key] = Set.new }
          restricted_pass_nights_by_type = Hash.new { |hash, key| hash[key] = Set.new }
          fallback_pass_types = []

          ticket_list.each do |ticket|
            next unless ticket.event && ticket.ticket_type

            if ticket.pass_parent?
              next if pass_parents_with_children.include?(ticket.id)

              fallback_pass_types << ticket.ticket_type
              parent_transferred = ticket.transferred_away_from?(order)
              build_entries(
                event: order.event,
                ticket_types: [ticket.ticket_type],
                locale: locale,
                policy_approval: policy_approval,
                localize_ticket_names: false
              ).each do |entry|
                pair_key = [entry[:selling_ticket_type_id], entry[:admission_event_id]]
                transferred_pairs << pair_key if parent_transferred
                by_pair[pair_key] ||= reconcile_order_entry(order: order, entry: entry, transferred_away: parent_transferred)
              end
              next
            end

            pass_child_nights_by_type[ticket.ticket_type_id] << ticket.event_id if ticket.pass_child?
            pair_key = [ticket.ticket_type_id, ticket.event_id]
            if ticket.transferred_away_from?(order) || ticket.parent_ticket&.transferred_away_from?(order)
              transferred_pairs << pair_key
            end
            next if by_pair.key?(pair_key)

            entry = for_ticket(ticket, order: order, locale: locale, policy_approval: policy_approval)
            if entry
              by_pair[pair_key] = entry
              restricted_pass_nights_by_type[ticket.ticket_type_id] << ticket.event_id if ticket.pass_child?
            end
          end

          entries = by_pair.keys.sort.map do |key|
            entry = by_pair.fetch(key)
            if transferred_pairs.include?(key) && entry[:no_refund_disclosed]
              entry.merge(disclosure_version: Resolver::INITIAL_DISCLOSURE_VERSION, no_refund_disclosed: false)
            else
              entry
            end
          end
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
          locale: locale,
          policy_approval: policy_approval,
          localize_ticket_names: false
        ).map { |entry| reconcile_order_entry(order: order, entry: entry) }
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
