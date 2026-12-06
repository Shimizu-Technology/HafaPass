# frozen_string_literal: true

module Events
  class SetupCopy
    EVENT_FIELDS = %w[title description short_description cover_image_url page_customization venue_id venue_name
      venue_address venue_city timezone category age_restriction max_capacity fee_policy buyer_fee_percent
      re_entry_mode re_entry_max_count re_entry_cutoff_time re_entry_cooldown_minutes box_office_locations show_attendees
      organizer_profile_id organization_id supported_locales translations localized_content localized_content_sources].freeze
    TICKET_FIELDS = %w[name description price_cents quantity_available door_allocation max_per_order max_per_buyer
      attendee_info_mode door_check_mode door_alert_label door_instructions scanner_show_buyer sort_order is_pass admissions_per_night pass_transfer_cap translations
      visibility kind].freeze
    PROMO_FIELDS = %w[code kind discount_type discount_value discount_scope max_uses usage_unit max_per_buyer].freeze

    attr_reader :warnings

    def initialize(source)
      @source = source
      @ticket_type_ids = {}
      @pass_types = {}
      @warnings = []
    end

    def call(overrides)
      attributes = @source.attributes.slice(*EVENT_FIELDS)
      if @source.registration_without_door?
        attributes["registration_only"] = true
      end
      @destination = Event.new(attributes.merge(overrides).merge(
        status: :draft,
        transfers_enabled: LaunchCapabilities.enabled?(:ticket_transfers) && @source.transfers_enabled?
      ))
      @destination.audit_clone_source = @source
      Event.transaction(requires_new: true) do
        next unless @destination.save

        copy_ticket_types!
        copy_questions!
        copy_waivers!
        copy_catalog!
        copy_promos!
        warnings << "pass_nights_unlinked" if @pass_types.any?
        warnings << "online_door_card_approval_required" if @source.online_door_card_enabled?
      end
      @destination
    end

    def link_pass_nights!(destinations_by_source)
      return if @pass_types.empty?

      needs_links = @pass_types.map do |ticket_type, links|
        groups = links.map { |link| destinations_by_source.fetch(link.included_event_id, []) }
        # A repeated template can supply several regular nights. Include all
        # its copies in occurrence order, without linking to the source.
        groups.flat_map { |group| group.sort_by(&:starts_at) }.each_with_index do |event, position|
          ticket_type.ticket_type_included_events.create!(included_event: event, position: position)
        end
        groups.empty? || groups.any?(&:empty?)
      end
      @warnings -= ["pass_nights_unlinked"] unless needs_links.any?
    end

    private

    def copy_ticket_types!
      @source.ticket_types.includes(:pricing_tiers, :ticket_type_included_events).each do |original|
        copy = @destination.ticket_types.create!(original.attributes.slice(*TICKET_FIELDS).merge(
          quantity_sold: 0, sales_start_at: shift(original.sales_start_at), sales_end_at: shift(original.sales_end_at)
        ))
        @ticket_type_ids[original.id] = copy.id
        @pass_types[copy] = original.ticket_type_included_events.to_a if original.is_pass?
        original.pricing_tiers.each do |tier|
          starts_at = shift(tier.starts_at)
          ends_at = shift(tier.ends_at)
          # An undated draft has no anchor for copying a price window.
          next if tier.time_based? && starts_at.nil? && ends_at.nil?

          copy.pricing_tiers.create!(tier.attributes.slice("name", "price_cents", "tier_type", "quantity_limit", "position").merge(
            quantity_sold: 0, starts_at: starts_at, ends_at: ends_at
          ))
        end
      end
    end

    def copy_questions!
      @source.registration_questions.each do |question|
        ids = @ticket_type_ids.values_at(*question.ticket_type_ids).compact
        if ids.empty? && question.ticket_type_ids.any?
          warnings << "question_targets_missing"
          next
        end

        @destination.registration_questions.create!(question.attributes.slice(
          "prompt", "help_text", "kind", "required", "active", "position", "scope", "show_on_scanner", "options", "validation_rules"
        ).merge(ticket_type_ids: ids))
      end
      warnings.uniq!
    end

    def copy_waivers!
      # Active versions are the waivers currently shown at checkout.
      @source.event_waivers.published.each do |waiver|
        ids = @ticket_type_ids.values_at(*waiver.ticket_type_ids).compact
        next if ids.empty? && waiver.ticket_type_ids.any?

        @destination.event_waivers.create!(
          waiver.attributes.slice("title", "body", "version", "required", "active", "collect_minor_age_mode")
            .merge(ticket_type_ids: ids)
        )
      end
    end

    def copy_catalog!
      unless LaunchCapabilities.enabled?(:advanced_sales_tools)
        warnings << "catalog_unavailable" if @source.catalog_items.exists?
        return
      end

      @source.catalog_items.each do |item|
        @destination.catalog_items.create!(item.attributes.slice(
          "name", "description", "kind", "price_cents", "minimum_price_cents", "maximum_price_cents",
          "inventory_quantity", "position", "active"
        ).merge(quantity_sold: 0))
      end
    end

    # Codes copy switched off, each limited to the copies of its ticket types
    # (every ticket type is copied first). Generated single-use codes (a
    # batch) are not copied: they were handed to particular people for this
    # date, so the organizer generates a fresh batch for the new one.
    def copy_promos!
      @source.promo_codes.includes(:promo_code_ticket_types).each do |promo|
        if promo.batch_id.present?
          warnings << "generated_codes_not_copied"
          next
        end

        copy = @destination.promo_codes.build(promo.attributes.slice(*PROMO_FIELDS).merge(
          current_uses: 0, active: false, starts_at: shift(promo.starts_at), expires_at: shift(promo.expires_at)
        ))
        promo.scoped_ticket_type_ids.each do |id|
          copy.promo_code_ticket_types.build(ticket_type: @destination.ticket_types.find { |type| type.id == @ticket_type_ids.fetch(id) })
        end
        copy.save!
      end
      warnings.uniq!
    end

    def shift(value)
      return if value.blank? || @source.starts_at.blank? || @destination.starts_at.blank?

      @destination.starts_at + (value - @source.starts_at)
    end
  end
end
