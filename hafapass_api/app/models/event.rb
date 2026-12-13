class Event < ApplicationRecord
  include OperationalAuditable
  include PublicEventCacheBuster

  PUBLIC_AVAILABILITY_ATTRIBUTES = %w[status max_capacity published_at starts_at ends_at sales_suspended_at
    organizer_sales_suspended_at policy_hold_at policy_hold_scope age_restriction age_rule_version
    organizer_profile_id live_money_proof_candidate].freeze
  busts_public_event_cache on: :update, condition: -> { saved_changes.keys.intersect?(PUBLIC_AVAILABILITY_ATTRIBUTES) }

  # Source identity is transient, supplied by the clone operation before save.
  attr_accessor :audit_clone_source, :audit_sales_note
  before_save :stamp_suspension_lifted_at
  before_update :advance_age_rule_version, if: -> { will_save_change_to_age_restriction? && !will_save_change_to_age_rule_version? }
  after_update :audit_sales_suspension_change

  audits_operations :event,
    fields: %w[organization_id organizer_profile_id venue_id starts_at ends_at doors_open_at timezone
      category age_restriction max_capacity fee_policy buyer_fee_percent is_featured show_attendees online_door_card_enabled
      transfers_enabled re_entry_mode re_entry_max_count re_entry_cutoff_time
      re_entry_cooldown_minutes recurrence_parent_id recurrence_rule recurrence_end_date supported_locales],
    observe: %w[title slug description short_description cover_image_url venue_name venue_address venue_city
      latitude longitude getting_there_notes localized_content box_office_locations]

  has_one :event_cancellation_refund_run, dependent: :restrict_with_error
  include PublicSlug
  include Translatable
  include EventPageCustomization

  CONTENT_FIELDS = %w[title short_description description].freeze
  translates(*CONTENT_FIELDS, context: "Public listing for an event sold on HåfaPass, a ticketing site in Guam. " \
    "Keep names of people, performers, venues, villages, organizations and brands as written, and keep CHamoru words as written.")

  has_many :message_deliveries, dependent: :restrict_with_error
  has_many :support_notes, dependent: :restrict_with_error
  belongs_to :organizer_profile
  belongs_to :organization
  belongs_to :venue, optional: true
  belongs_to :policy_hold_by_user, class_name: "User", optional: true
  belongs_to :recurrence_parent, class_name: "Event", optional: true
  has_many :recurrence_children, class_name: "Event", foreign_key: "recurrence_parent_id", dependent: :nullify
  # Codes first: their ticket type links restrict deleting those types.
  has_many :promo_codes, dependent: :destroy
  has_many :ticket_types, dependent: :destroy
  has_many :pass_inclusions, class_name: "TicketTypeIncludedEvent", foreign_key: :included_event_id, dependent: :restrict_with_error
  has_many :orders, dependent: :restrict_with_error
  has_many :tickets, dependent: :restrict_with_error
  has_many :inventory_allocations, through: :ticket_types
  has_many :inventory_holds, dependent: :restrict_with_error
  has_many :sponsor_packages, dependent: :restrict_with_error
  has_many :guest_list_entries, dependent: :destroy
  has_many :roster_import_previews, dependent: :restrict_with_error
  has_many :roster_import_rows, dependent: :restrict_with_error
  has_one :roster_event_configuration, dependent: :restrict_with_error
  has_many :roster_participants, dependent: :restrict_with_error
  has_many :roster_participant_aliases, dependent: :restrict_with_error
  has_many :roster_participant_tickets, dependent: :restrict_with_error
  has_many :roster_commit_runs, dependent: :restrict_with_error
  has_many :roster_manual_requests, dependent: :restrict_with_error
  has_many :waitlist_entries, dependent: :destroy
  has_many :event_state_changes, dependent: :restrict_with_error
  has_many :event_updates, dependent: :restrict_with_error
  has_many :event_changes, dependent: :restrict_with_error
  has_many :event_staff_assignments, dependent: :restrict_with_error
  has_many :event_scanner_invite_links, dependent: :restrict_with_error
  has_many :event_scanner_invite_redemptions, dependent: :restrict_with_error
  has_many :settlements, dependent: :restrict_with_error
  has_many :payouts, dependent: :restrict_with_error
  has_many :balance_adjustments, dependent: :restrict_with_error
  has_many :scanner_devices, dependent: :restrict_with_error
  has_many :admission_manifests, dependent: :restrict_with_error
  has_many :admission_actions, dependent: :restrict_with_error
  has_many :card_present_payment_attempts, dependent: :restrict_with_error
  has_many :ticket_transfers, through: :tickets
  has_many :waitlist_offers, dependent: :restrict_with_error
  has_many :catalog_items, dependent: :restrict_with_error
  has_many :registration_questions, dependent: :restrict_with_error
  has_many :event_waivers, dependent: :restrict_with_error
  has_many :waiver_signing_links, dependent: :restrict_with_error
  has_many :promoters, dependent: :restrict_with_error
  has_many :partner_stats_links, dependent: :restrict_with_error
  has_many :communication_campaigns, dependent: :restrict_with_error
  has_many :marketplace_collection_events, dependent: :restrict_with_error
  has_many :marketplace_collections, through: :marketplace_collection_events
  has_many :event_series_memberships, -> { order(:position, :id) }, dependent: :destroy
  has_many :event_series, through: :event_series_memberships
  has_many :event_favorites, dependent: :destroy
  has_many :event_reminders, dependent: :destroy
  has_many :distribution_links, dependent: :restrict_with_error
  has_many :marketplace_funnel_events, dependent: :restrict_with_error
  has_many :event_referrals, dependent: :restrict_with_error
  has_one :event_seating_configuration, dependent: :restrict_with_error
  has_many :event_seats, through: :event_seating_configuration
  has_many :seat_audit_events, dependent: :restrict_with_error
  has_many :pilot_readiness_reviews, dependent: :restrict_with_error
  has_many :pilot_validation_reviews, dependent: :restrict_with_error
  has_many :event_day_rehearsal_reviews, dependent: :restrict_with_error
  has_many :live_money_proof_authorizations, dependent: :restrict_with_error
  has_many :live_money_proof_reviews, foreign_key: :proof_event_id, dependent: :restrict_with_error,
    inverse_of: :proof_event
  has_many :live_pilot_reviews, dependent: :restrict_with_error
  has_many :live_pilot_runs, dependent: :restrict_with_error
  has_many :live_pilot_run_actions, dependent: :restrict_with_error
  has_many :live_pilot_incidents, dependent: :restrict_with_error
  has_many :live_pilot_metric_snapshots, dependent: :restrict_with_error
  has_many :pilot_closeout_reviews, dependent: :restrict_with_error
  # Only events that were once public keep retired links, and those events
  # cannot be deleted; a draft's rows (from a reclaimed link) go with it.
  has_many :slug_redirects, class_name: "EventSlugRedirect", dependent: :delete_all
  has_many :offline_cash_packs, dependent: :restrict_with_error
  has_many :age_rule_cutoffs, foreign_key: :admission_event_id, dependent: :restrict_with_error, inverse_of: :admission_event
  public_slug_redirects :slug_redirects

  RECURRENCE_RULES = %w[weekly biweekly monthly].freeze
  RE_ENTRY_MODES = %w[off exit_scan cooldown].freeze
  RE_ENTRY_ROLLOVER_HOUR = 5
  RE_ENTRY_CUTOFF_TIME_REGEX = /\A([01]\d|2[0-3]):[0-5]\d\z/
  DEFAULT_BOX_OFFICE_LOCATIONS = [{ "name" => "Door", "admits_at_door" => true }.freeze].freeze
  DEFAULT_ADMITTING_LOCATION_NAME = "Door"
  UNSPECIFIED_BOX_OFFICE_LOCATION = "Unspecified"
  ADMIT_NOW_DEFAULT_LEAD_TIME = 4.hours
  ADMIT_NOW_DEFAULT_DURATION = 12.hours
  MAX_BOX_OFFICE_LOCATIONS = 20
  MAX_BOX_OFFICE_LOCATION_LENGTH = 60
  # A platform-admin policy hold: "sales" stops all sales but leaves the event
  # page up; "hidden" also removes it from public pages and discovery.
  POLICY_HOLD_SCOPES = %w[sales hidden].freeze
  CATEGORY_LABELS = {
    "nightlife" => "Nightlife",
    "concert" => "Music & Concerts",
    "festival" => "Festivals & Culture",
    "dining" => "Food & Drink",
    "sports" => "Sports & Fitness",
    "workshop" => "Classes & Workshops",
    "fundraiser" => "Fundraisers & Nonprofits",
    "family" => "Family",
    "business" => "Business & Networking",
    "other" => "Other"
  }.freeze
  validates :recurrence_rule, inclusion: { in: RECURRENCE_RULES }, allow_nil: true

  enum :status, { draft: 0, published: 1, cancelled: 2, completed: 3, postponed: 4, archived: 5 }
  INELIGIBLE_PASS_NIGHT_STATUSES = %i[cancelled archived].freeze
  enum :category, {
    nightlife: 0, concert: 1, festival: 2, dining: 3, sports: 4, other: 5,
    workshop: 6, fundraiser: 7, family: 8, business: 9
  }
  enum :age_restriction, { all_ages: 0, eighteen_plus: 1, twenty_one_plus: 2 }
  enum :fee_policy, { buyer_pays: 0, organizer_absorbs: 1, split_fees: 2 }

  validates :title, presence: true
  validates :slug, presence: true
  validates :slug, uniqueness: { message: "is already used by another event" }, unless: :slug_chosen?
  validate :chosen_slug_is_available, if: :slug_chosen?
  validates :max_capacity, numericality: { only_integer: true, greater_than: 0, less_than_or_equal_to: 2_147_483_647 }, allow_nil: true
  validates :age_rule_version, numericality: { only_integer: true, greater_than: 0 }
  validates :buyer_fee_percent, numericality: { only_integer: true, in: 0..100 }
  validates :re_entry_mode, inclusion: { in: RE_ENTRY_MODES }
  validates :re_entry_max_count, numericality: { only_integer: true, greater_than: 0, less_than_or_equal_to: 1000 }, allow_nil: true
  validates :re_entry_cooldown_minutes, numericality: { only_integer: true, greater_than: 0, less_than_or_equal_to: 1440 }, allow_nil: true
  validates :re_entry_cutoff_time, format: { with: RE_ENTRY_CUTOFF_TIME_REGEX, message: "must be a 24-hour time (HH:MM)" }, allow_nil: true
  validate :re_entry_cooldown_required_for_cooldown_mode
  validate :capacity_covers_committed_inventory
  validate :fee_policy_matches_percent
  validate :supported_locales_are_known
  validate :localized_content_is_valid
  validate :valid_iana_timezone
  validate :chronological_event_times
  validate :live_money_candidate_flag_immutable_after_orders
  validate :online_door_card_incompatible_with_live_money_proof_candidate,
    if: -> { will_save_change_to_online_door_card_enabled? || will_save_change_to_live_money_proof_candidate? }
  validate :page_customization_is_valid, if: :will_save_change_to_page_customization?
  validate :cover_image_is_approved
  validate :box_office_locations_are_valid
  validate :preserve_held_box_office_locations, if: -> { persisted? && will_save_change_to_box_office_locations? }

  include MappableCoordinates

  validates :getting_there_notes, length: { maximum: 500 }, allow_blank: true
  before_validation :normalize_getting_there_notes
  before_validation :assign_slug
  before_validation :normalize_box_office_locations
  before_validation :clamp_page_focal_point, if: :will_save_change_to_page_customization?

  def cover_image_is_approved
    return unless new_record? || will_save_change_to_cover_image_url?
    return if cover_image_url.blank? || ApprovedImageUrl.valid?(cover_image_url, organization_id: organization_id)

    errors.add(:cover_image_url, ApprovedImageUrl::MESSAGE)
  end
  before_save :record_localized_content_sources, if: :will_save_change_to_localized_content?
  before_validation :copy_venue_details, if: -> { venue_id_changed? && venue.present? }
  after_update :refresh_wallet_passes

  scope :published, -> { where(status: :published) }
  scope :upcoming, -> { where("starts_at > ?", Time.current) }
  scope :past, -> { where("starts_at <= ?", Time.current) }
  scope :featured, -> { where(is_featured: true) }
  scope :without_hidden_policy_hold, -> { where("events.policy_hold_scope IS DISTINCT FROM 'hidden'") }
  # Keep discovery and direct public URLs on the same production gate as sales.
  # Buyer-owned records deliberately do not use this scope.
  scope :with_public_organizer, -> {
    OrganizerProfile.verification_gate_enabled? ? where(organizer_profile_id: OrganizerProfile.verification_status_verified.select(:id)) : all
  }
  scope :publicly_visible, -> {
    where(status: [:published, :completed], live_money_proof_candidate: false)
      .without_hidden_policy_hold.with_public_organizer
  }
  # A direct event link keeps working after a postponement or cancellation so
  # ticket holders can read the status. Sales stay closed (sales_open? needs
  # a published event), and discovery, the sitemap and checkout keep using
  # publicly_visible, published or discoverable.
  scope :publicly_showable, -> {
    where(status: [:published, :completed, :postponed, :cancelled], live_money_proof_candidate: false)
      .without_hidden_policy_hold.with_public_organizer
  }
  scope :discoverable_base, ->(at = Time.current) {
    ineligible_statuses = Event.statuses.values_at(*INELIGIBLE_PASS_NIGHT_STATUSES)
    published
      .where(live_money_proof_candidate: false)
      .with_public_organizer
      .where(policy_hold_at: nil)
      .where(sales_suspended_at: nil, organizer_sales_suspended_at: nil)
      .joins(:ticket_types)
      .where(ticket_types: { visibility: "public" })
      .where(<<~SQL.squish, at: at, ineligible_statuses: ineligible_statuses)
        (
          (
            ticket_types.is_pass = FALSE
            AND (
              COALESCE(events.ends_at, events.starts_at) > :at
              OR EXISTS (
                SELECT 1
                FROM ticket_types event_pass_tt
                INNER JOIN ticket_type_included_events event_ttie ON event_ttie.ticket_type_id = event_pass_tt.id
                INNER JOIN events event_inc ON event_inc.id = event_ttie.included_event_id
                WHERE event_pass_tt.event_id = events.id
                  AND event_pass_tt.is_pass = TRUE
                  AND event_inc.status NOT IN (:ineligible_statuses)
                  AND COALESCE(event_inc.ends_at, event_inc.starts_at) > :at
              )
            )
          )
          OR (
            ticket_types.is_pass = TRUE
            AND EXISTS (
              SELECT 1
              FROM ticket_type_included_events ttie
              INNER JOIN events inc ON inc.id = ttie.included_event_id
              WHERE ttie.ticket_type_id = ticket_types.id
                AND inc.status NOT IN (:ineligible_statuses)
                AND (COALESCE(inc.ends_at, inc.starts_at) > :at OR events.starts_at > :at)
            )
          )
        )
      SQL
      .where("ticket_types.sales_start_at IS NULL OR ticket_types.sales_start_at <= ?", at)
      .where("ticket_types.sales_end_at IS NULL OR ticket_types.sales_end_at > ?", at)
      .distinct
  }
  DISCOVERABLE_REMAINING_CAPACITY = <<~SQL.squish.freeze
    (capacity_event.max_capacity - COALESCE((
      SELECT SUM(all_ticket_types.quantity_sold)
      FROM ticket_types all_ticket_types
      WHERE all_ticket_types.event_id = capacity_event.id
    ), 0) - COALESCE((
      SELECT SUM(event_holds.quantity)
      FROM inventory_holds event_holds
      WHERE event_holds.event_id = capacity_event.id
        AND event_holds.status = 0
        AND event_holds.expires_at > :at
    ), 0) - COALESCE((
      SELECT SUM(event_offers.quantity)
      FROM waitlist_offers event_offers
      WHERE event_offers.event_id = capacity_event.id
        AND event_offers.status = 0
        AND event_offers.expires_at > :at
    ), 0) - COALESCE((
      SELECT COUNT(*)
      FROM seat_holds capacity_seat_holds
      INNER JOIN seat_hold_sessions capacity_sessions
        ON capacity_sessions.id = capacity_seat_holds.seat_hold_session_id
      INNER JOIN event_seats capacity_event_seats
        ON capacity_event_seats.id = capacity_seat_holds.event_seat_id
      INNER JOIN event_seating_configurations capacity_configurations
        ON capacity_configurations.id = capacity_event_seats.event_seating_configuration_id
      WHERE capacity_configurations.event_id = capacity_event.id
        AND capacity_seat_holds.status = 0
        AND capacity_sessions.status = 0
        AND capacity_sessions.expires_at > :at
    ), 0) - COALESCE((
      SELECT COUNT(*)
      FROM tickets pass_child_tickets
      WHERE pass_child_tickets.event_id = capacity_event.id
        AND pass_child_tickets.parent_ticket_id IS NOT NULL
        AND pass_child_tickets.status <> :cancelled
    ), 0) - COALESCE((
      SELECT SUM(pass_holds.quantity * pass_hold_types.admissions_per_night)
      FROM inventory_holds pass_holds
      JOIN ticket_types pass_hold_types ON pass_hold_types.id = pass_holds.ticket_type_id
      INNER JOIN ticket_type_included_events pass_links
        ON pass_links.ticket_type_id = pass_holds.ticket_type_id
      WHERE pass_links.included_event_id = capacity_event.id
        AND pass_holds.status = 0
        AND pass_holds.expires_at > :at
    ), 0) - COALESCE((
      SELECT SUM(#{InventoryAllocation::COMMITTED_SQL})
      FROM inventory_allocations JOIN ticket_types allocation_types ON allocation_types.id = inventory_allocations.ticket_type_id
      WHERE allocation_types.event_id = capacity_event.id
    ), 0) - COALESCE((
      SELECT SUM((#{InventoryAllocation::COMMITTED_SQL}) * pass_allocation_types.admissions_per_night)
      FROM inventory_allocations JOIN ticket_types pass_allocation_types ON pass_allocation_types.id = inventory_allocations.ticket_type_id
      JOIN ticket_type_included_events allocation_links
        ON allocation_links.ticket_type_id = inventory_allocations.ticket_type_id
      WHERE allocation_links.included_event_id = capacity_event.id
    ), 0) - COALESCE((
      SELECT SUM(pass_offers.quantity * pass_offer_types.admissions_per_night)
      FROM waitlist_offers pass_offers JOIN ticket_types pass_offer_types ON pass_offer_types.id = pass_offers.ticket_type_id
      JOIN ticket_type_included_events offer_links ON offer_links.ticket_type_id = pass_offers.ticket_type_id
      WHERE offer_links.included_event_id = capacity_event.id AND pass_offers.status = 0 AND pass_offers.expires_at > :at
    ), 0))
  SQL
  # Built once from the constant above so the scope passes a fixed string to
  # where. The event itself is checked through the same capacity_event alias.
  DISCOVERABLE_CAPACITY_CONDITION = <<~SQL.squish.freeze
    NOT EXISTS (
      SELECT 1 FROM events capacity_event
      WHERE capacity_event.id = events.id
        AND capacity_event.max_capacity IS NOT NULL
        AND #{DISCOVERABLE_REMAINING_CAPACITY} <= 0
    )
    AND (
      NOT ticket_types.is_pass OR ticket_types.admissions_per_night = 1 OR NOT EXISTS (
        SELECT 1 FROM ticket_type_included_events family_links
        JOIN events capacity_event ON capacity_event.id = family_links.included_event_id
        WHERE family_links.ticket_type_id = ticket_types.id
          AND capacity_event.status NOT IN (:ineligible_statuses)
          AND capacity_event.max_capacity IS NOT NULL
          AND #{DISCOVERABLE_REMAINING_CAPACITY} < ticket_types.admissions_per_night
      )
    )
  SQL
  private_constant :DISCOVERABLE_REMAINING_CAPACITY, :DISCOVERABLE_CAPACITY_CONDITION

  scope :discoverable, ->(at = Time.current) {
    # Sold counts include offline overflow. The configured limits in both
    # listing predicates exclude that bookkeeping allowance from new sales.
    capacity_binds = { at: at, cancelled: Ticket.statuses.fetch("cancelled"),
      ineligible_statuses: Event.statuses.values_at(*INELIGIBLE_PASS_NIGHT_STATUSES) }
    discoverable_base(at)
      .where(<<~SQL.squish, at: at)
        (ticket_types.quantity_available - ticket_types.quantity_sold - COALESCE((
          SELECT SUM(inventory_holds.quantity)
          FROM inventory_holds
          WHERE inventory_holds.ticket_type_id = ticket_types.id
            AND inventory_holds.status = 0
            AND inventory_holds.expires_at > :at
        ), 0) - COALESCE((
          SELECT SUM(waitlist_offers.quantity)
          FROM waitlist_offers
          WHERE waitlist_offers.ticket_type_id = ticket_types.id
            AND waitlist_offers.status = 0
            AND waitlist_offers.expires_at > :at
        ), 0) - COALESCE((
          SELECT COUNT(*)
          FROM seat_holds
          INNER JOIN seat_hold_sessions ON seat_hold_sessions.id = seat_holds.seat_hold_session_id
          INNER JOIN event_seats ON event_seats.id = seat_holds.event_seat_id
          WHERE event_seats.ticket_type_id = ticket_types.id
            AND seat_holds.status = 0
            AND seat_hold_sessions.status = 0
            AND seat_hold_sessions.expires_at > :at
        ), 0) - COALESCE((
          SELECT SUM(#{InventoryAllocation::COMMITTED_SQL})
          FROM inventory_allocations
          WHERE inventory_allocations.ticket_type_id = ticket_types.id
        ), 0) > 0)
      SQL
      .where(ticket_types: { sales_paused_at: nil })
      .where(DISCOVERABLE_CAPACITY_CONDITION, **capacity_binds)
  }

  # True once a payout has reserved or sent this event's money to the organizer.
  # Later card refunds then come out of the platform's Stripe balance.
  def paid_out_to_organizer?
    payouts.where(status: Payout::MONEY_RESERVED_STATUSES).exists? ||
      settlements.status_finalized.where("paid_cents > 0").exists?
  end

  def category_label
    CATEGORY_LABELS.fetch(category)
  end

  def effective_box_office_locations
    list = Array(box_office_locations).filter_map { |entry| self.class.coerce_box_office_location(entry) }
    list.any? ? list : DEFAULT_BOX_OFFICE_LOCATIONS.map(&:dup)
  end

  def effective_box_office_location_names
    effective_box_office_locations.map { |entry| entry.fetch("name") }
  end

  def default_box_office_location
    effective_box_office_locations.first.fetch("name")
  end

  def find_box_office_location(input)
    candidate = input.to_s.strip
    return effective_box_office_locations.first if candidate.blank?

    effective_box_office_locations.find { |entry| entry.fetch("name").casecmp?(candidate) }
  end

  def resolve_box_office_location(input)
    find_box_office_location(input)&.fetch("name")
  end

  def location_admits_at_door?(input)
    find_box_office_location(input)&.fetch("admits_at_door", false) == true
  end

  # Window during which sell-and-admit is allowed at an admitting door table.
  # Opens at doors_open_at when set, otherwise 4 hours before starts_at; closes
  # at ends_at (or 12 hours after starts_at when ends_at is unset).
  def admit_now_window
    return nil unless starts_at.present?

    opens_at = doors_open_at.presence || (starts_at - ADMIT_NOW_DEFAULT_LEAD_TIME)
    closes_at = ends_at.presence || (starts_at + ADMIT_NOW_DEFAULT_DURATION)
    return nil if closes_at <= opens_at

    { opens_at: opens_at, closes_at: closes_at }
  end

  def admit_now_open?(at: Time.current)
    window = admit_now_window
    return false unless window

    at >= window[:opens_at] && at < window[:closes_at]
  end

  def self.coerce_box_office_location(entry)
    case entry
    when String
      name = entry.strip.gsub(/\s+/, " ")
      return nil if name.blank?

      { "name" => name, "admits_at_door" => name.casecmp?(DEFAULT_ADMITTING_LOCATION_NAME) }
    when Hash
      raw_name = entry.key?("name") ? entry["name"] : entry[:name]
      return nil unless raw_name.is_a?(String)

      name = raw_name.strip.gsub(/\s+/, " ")
      return nil if name.blank?

      has_flag = entry.key?("admits_at_door") || entry.key?(:admits_at_door)
      raw_flag = entry.key?("admits_at_door") ? entry["admits_at_door"] : entry[:admits_at_door]
      admits = if has_flag && !raw_flag.nil?
        ActiveModel::Type::Boolean.new.cast(raw_flag) == true
      else
        name.casecmp?(DEFAULT_ADMITTING_LOCATION_NAME)
      end
      { "name" => name, "admits_at_door" => admits }
    end
  end

  def normalize_box_office_locations
    return unless respond_to?(:box_office_locations)

    raw = box_office_locations
    if raw.nil?
      self.box_office_locations = DEFAULT_BOX_OFFICE_LOCATIONS.map(&:dup)
      return
    end
    return unless raw.is_a?(Array) && raw.all? { |entry| entry.is_a?(String) || entry.is_a?(Hash) }

    seen = {}
    cleaned = raw.each_with_object([]) do |entry, result|
      coerced = self.class.coerce_box_office_location(entry)
      next unless coerced

      key = coerced.fetch("name").downcase
      next if seen[key]

      seen[key] = true
      result << coerced
    end
    self.box_office_locations = cleaned.any? ? cleaned : DEFAULT_BOX_OFFICE_LOCATIONS.map(&:dup)
  end

  def preserve_held_box_office_locations
    previous = Array(box_office_locations_in_database).filter_map { |entry| self.class.coerce_box_office_location(entry) }
    previous = DEFAULT_BOX_OFFICE_LOCATIONS if previous.empty?
    removed = previous.map { |entry| entry.fetch("name") } - effective_box_office_location_names
    return if removed.empty?

    location = inventory_allocations.unsettled.where.not(sales_location: nil).distinct.pluck(:sales_location)
      .find { |name| removed.any? { |old_name| old_name.casecmp?(name) } }
    return unless location

    errors.add(:base, "Release or move the active holds for #{location} before renaming or removing the location.")
  end

  def box_office_locations_are_valid
    return unless respond_to?(:box_office_locations)

    unless box_office_locations.is_a?(Array) && box_office_locations.any? &&
        box_office_locations.all? { |entry|
          entry.is_a?(Hash) && entry["name"].is_a?(String) && entry["name"].strip.present? &&
            [true, false].include?(entry["admits_at_door"])
        }
      errors.add(:box_office_locations, "must be a list of location names")
      return
    end
    if box_office_locations.any? { |entry| entry["name"].casecmp?(UNSPECIFIED_BOX_OFFICE_LOCATION) }
      errors.add(:box_office_locations, "cannot use the reserved name #{UNSPECIFIED_BOX_OFFICE_LOCATION}")
    end
    if box_office_locations.size > MAX_BOX_OFFICE_LOCATIONS
      errors.add(:box_office_locations, "cannot have more than #{MAX_BOX_OFFICE_LOCATIONS} locations")
    end
    if box_office_locations.any? { |entry| entry["name"].length > MAX_BOX_OFFICE_LOCATION_LENGTH }
      errors.add(:box_office_locations, "names must be #{MAX_BOX_OFFICE_LOCATION_LENGTH} characters or fewer")
    end
  end

  def re_entry_enabled?
    re_entry_mode != "off"
  end

  def re_entry_exit_scan?
    re_entry_mode == "exit_scan"
  end

  def re_entry_cooldown?
    re_entry_mode == "cooldown"
  end

  def event_time_zone
    ActiveSupport::TimeZone[timezone.presence || "Pacific/Guam"] || ActiveSupport::TimeZone["Pacific/Guam"]
  end

  def single_session_re_entry?
    starts_at.present? && (ends_at.blank? || (ends_at - starts_at) <= 24.hours)
  end

  def single_session_start_anchor
    if doors_open_at.present? && starts_at.present? && doors_open_at < starts_at
      doors_open_at
    else
      starts_at
    end
  end

  def re_entry_rollover_hour
    if single_session_re_entry?
      start_hour = single_session_start_anchor.in_time_zone(event_time_zone).hour
      return start_hour if start_hour < RE_ENTRY_ROLLOVER_HOUR
    end
    RE_ENTRY_ROLLOVER_HOUR
  end

  # Business-day rollover tied to the event's service day in its time zone.
  # Single-session events (<= 24 h, or missing ends_at treated as start + 24 h) keep one
  # service day across midnight and past 05:00; multi-day events roll over at 05:00 local time.
  def occupancy_day_for(at = Time.current)
    tz = event_time_zone
    window = single_session_occupancy_window
    return starts_at.in_time_zone(tz).to_date if window&.cover?(at)

    (at - RE_ENTRY_ROLLOVER_HOUR.hours).in_time_zone(tz).to_date
  end

  # The inclusive window (both ends) in which a single-session event keeps its
  # start date as the service day. Admissions::ReEntryReport ends the session's
  # combined-peak day one microsecond after `window.end` to match.
  def single_session_occupancy_window
    return nil unless single_session_re_entry?

    window_end = ends_at.present? ? (ends_at + 6.hours) : (starts_at + 24.hours)
    (single_session_start_anchor - 6.hours)..window_end
  end

  # Per-service-day cutoff timestamp in the event's time zone.
  # For single-session events on their session day, the cutoff is the first HH:MM at or
  # after the session start (doors_open_at when earlier than starts_at, else starts_at),
  # so late-night events running past 05:00 (e.g. 22:00-07:00 with 06:00 cutoff) resolve
  # cleanly to the next morning. Multi-day and non-session days use the 05:00 rollover rule.
  def re_entry_cutoff_for_day(day)
    return nil unless re_entry_cutoff_time.present? && day.present?

    tz = event_time_zone
    hour, minute = re_entry_cutoff_time.split(":").map(&:to_i)
    if single_session_re_entry? && day == starts_at.in_time_zone(tz).to_date
      anchor = single_session_start_anchor
      anchor_date = anchor.in_time_zone(tz).to_date
      candidate = tz.local(anchor_date.year, anchor_date.month, anchor_date.day, hour, minute, 0)
      if candidate < anchor
        next_date = anchor_date + 1.day
        candidate = tz.local(next_date.year, next_date.month, next_date.day, hour, minute, 0)
      end
      return candidate
    end

    target_date = hour < RE_ENTRY_ROLLOVER_HOUR ? (day + 1.day) : day
    tz.local(target_date.year, target_date.month, target_date.day, hour, minute, 0)
  end

  def re_entry_cutoff_passed?(at = Time.current, day: nil)
    cutoff = re_entry_cutoff_for_day(day || occupancy_day_for(at))
    cutoff.present? && at > cutoff
  end

  def re_entry_cooldown_required_for_cooldown_mode
    return unless re_entry_cooldown? && re_entry_cooldown_minutes.blank?

    errors.add(:re_entry_cooldown_minutes, "is required when Cool-down re-entry mode is enabled")
  end

  # Production's one sales gate: HåfaPass has verified the organizer (one
  # admin action; suspending verification pauses all of the organizer's sales).
  # It is not tied to deploys or event edits. Elsewhere nothing extra applies.
  def sales_open?(at: Time.current)
    end_anchor = effective_ends_at
    published? && !sales_suspended? && policy_hold_at.nil? && !no_eligible_pass_nights? &&
      end_anchor.present? && end_anchor > at && organizer_sales_verified?
  end

  def organizer_sales_verified?
    !OrganizerProfile.verification_gate_enabled? || organizer_profile.verification_status_verified?
  end

  def publicly_visible?
    !live_money_proof_candidate? && %w[published completed].include?(status) &&
      policy_hold_scope != "hidden" && organizer_sales_verified?
  end

  # Shared public-visibility/proof-event gate for pass-night metadata and
  # public age-disclosure entries. Authorized live-money proof reads opt in
  # explicitly via allow_live_money_proof: true.
  def publicly_showable_pass_night?(allow_live_money_proof: false)
    !draft? && !archived? && policy_hold_scope != "hidden" &&
      (allow_live_money_proof || !live_money_proof_candidate?) &&
      organizer_sales_verified?
  end

  def publicly_showable?
    !live_money_proof_candidate? && %w[published completed postponed cancelled].include?(status) &&
      policy_hold_scope != "hidden" && organizer_sales_verified?
  end

  def private_preview_eligible?
    published? && !organizer_profile.verification_status_suspended? &&
      policy_hold_scope != "hidden" && !live_money_proof_candidate?
  end

  def preview_token
    token = Rails.application.message_verifier("event-preview").generate([id, preview_token_version])
    digest = Digest::SHA256.hexdigest(token)
    update_column(:preview_token_digest, digest) if preview_token_digest != digest
    token
  end

  def valid_preview_token?(token)
    return false if token.blank? || preview_token_digest.blank?

    digest = Digest::SHA256.hexdigest(token.to_s)
    return false unless ActiveSupport::SecurityUtils.secure_compare(preview_token_digest, digest)

    Rails.application.message_verifier("event-preview").verified(token) == [id, preview_token_version]
  end

  def rotate_preview_token!
    with_lock do
      update_columns(preview_token_version: preview_token_version + 1, preview_token_digest: nil)
      preview_token
    end
  end

  def paid_event?
    ticket_types.any? do |ticket_type|
      ticket_type.price_cents.positive? || ticket_type.pricing_tiers.any? { |tier| tier.price_cents.positive? }
    end
  end

  # Why a published event is not selling, in organizer language. nil when the
  # event can sell. Checked in the order buyers and organizers would fix them.
  # Platform facts read once per request when many events are serialized.
  def self.sales_context
    { policy_approved: !Rails.env.production? || PolicyRegistry.production_approved?,
      stripe_enabled: SiteSetting.instance.stripe_enabled?, payout_ready: {} }
  end

  def sales_blocker(at: Time.current, context: nil)
    return :not_published unless published?
    unless organizer_sales_verified?
      return :organizer_paused if organizer_profile.verification_status_suspended?
      return :organizer_verification_requested if organizer_profile.verification_status_pending?

      return :organizer_not_verified
    end
    return :event_paused if policy_hold?
    return :sales_paused if sales_suspended?
    if no_eligible_pass_nights?
      archive_statuses = context&.dig(:archive_from_statuses)
      return all_pass_nights_cancelled?(archive_from_statuses: archive_statuses) ? :pass_nights_cancelled : :sales_closed
    end
    end_anchor = effective_ends_at
    return :sales_closed if end_anchor.blank? || end_anchor <= at

    context ||= self.class.sales_context
    return :platform_setup unless context[:policy_approved]
    return nil unless paid_event?
    return :payments_off if Rails.env.production? && !context[:stripe_enabled]

    payout_ready = context[:payout_ready].fetch(organization_id) do
      context[:payout_ready][organization_id] = organization.payout_ready?
    end
    return :payout_details_missing unless payout_ready

    nil
  end

  SALES_STATUS_MESSAGES = {
    not_published: "Not on sale: the event is not published.",
    event_paused: "Visible but not on sale: sales paused by HåfaPass.",
    pass_nights_cancelled: "All included nights for this pass have been cancelled",
    sales_closed: "Not on sale: sales for this event have ended.",
    organizer_not_verified: "Private preview only: request organizer verification to go public and start selling.",
    organizer_verification_requested: "Private preview only: HåfaPass is reviewing your organizer account.",
    organizer_paused: "Hidden from public pages: HåfaPass suspended your organizer account and paused sales.",
    platform_setup: "Visible but not on sale yet: HåfaPass is finishing platform setup.",
    payments_off: "Visible but not on sale yet: HåfaPass has not turned on payments.",
    payout_details_missing: "Visible but not on sale yet: add your payout details in Settings → Payouts for paid tickets."
  }.freeze

  GATE_I_SUSPENSION_PREFIX = "[GATE I] "

  def sales_status(at: Time.current, context: nil)
    reason = sales_blocker(at: at, context: context)
    { on_sale: reason.nil?, reason: reason&.to_s, message: sales_status_message(reason) }
  end

  def sales_suspended?
    sales_suspended_at.present? || organizer_sales_suspended_at.present?
  end

  # The existing fields are reserved for platform restrictions. Keep ambiguous
  # legacy pauses in place until an administrator reviews and lifts them.
  def sales_status_message(reason)
    return "On sale." unless reason
    return SALES_STATUS_MESSAGES.fetch(reason) unless reason == :sales_paused

    text = (sales_suspended_at.present? ? sales_suspension_reason : organizer_sales_suspension_reason).to_s
    by_hafapass = sales_suspended_at.present?
    detail = text.delete_prefix(GATE_I_SUSPENSION_PREFIX).strip.presence
    [by_hafapass ? "Sales paused by HåfaPass" : "Sales paused", detail].compact.join(": ") + "."
  end

  def policy_hold?
    policy_hold_at.present?
  end

  # Organizers see the scope, reason and time; only admins see who placed it.
  def policy_hold_summary(include_actor: false)
    return nil unless policy_hold?

    summary = { scope: policy_hold_scope, reason: policy_hold_reason, placed_at: policy_hold_at }
    include_actor ? summary.merge(placed_by: policy_hold_by_user&.email) : summary
  end

  # The stored setting only takes effect while the platform allows transfers.
  def transfers_available?
    transfers_enabled? && LaunchCapabilities.enabled?(:ticket_transfers)
  end

  def assigned_seating?
    event_seating_configuration&.status_active? || false
  end

  RETRANSLATE_REFUSALS = {
    unavailable: ["Automatic translation is not available right now. Buyers see your English text.", :unprocessable_entity],
    not_public: ["Automatic translation starts when the event is published.", :unprocessable_entity],
    recently_requested: ["A translation was requested in the last few minutes. Try again shortly.", :too_many_requests]
  }.freeze

  # Queues a full machine re-translation of the event and its ticket types.
  # Returns :queued or the reason it was refused (see Translatable#retranslate!).
  def self.retranslate_with_ticket_types(event)
    outcome = event.retranslate!
    event.ticket_types.publicly_listed.find_each { |ticket_type| ticket_type.queue_translation!(nil, force: true) } if outcome == :queued
    outcome
  end

  # Only text buyers can already see is sent for machine translation.
  def machine_translation_eligible?
    publicly_visible? && !policy_hold?
  end

  def machine_translation_event_id
    id
  end

  # Public text in a buyer's language: the organizer's own translation first,
  # then a current machine translation, then the English original. Languages
  # not enabled on the server (HAFAPASS_ENABLED_LOCALES) read as English.
  def content_for(locale)
    code = AppLocale.content_locale(locale, record: self)
    provided = supported_locales.include?(code) ? localized_content.fetch(code, {}) : {}
    machine_translated = false
    content = CONTENT_FIELDS.to_h do |field|
      next [field.to_sym, provided[field]] if provided[field].present?

      value, machine = translated_value(field, code)
      machine_translated ||= machine
      [field.to_sym, value]
    end
    content.merge(locale: code, machine_translated: machine_translated)
  end

  # { locale => [fields] } of organizer wording written for English that has
  # since changed, so the organizer can review it.
  def stale_localized_content
    localized_content.each_with_object({}) do |(locale, fields), stale|
      changed = fields.keys.select do |field|
        source = localized_content_sources.dig(locale, field)
        source.present? && source != Translatable.digest(self[field])
      end
      stale[locale] = changed if changed.any?
    end
  end

  # Effective localized event titles shown on saved wallet passes for enabled
  # non-default locales. Mirrors content_for(code)[:title] without mutating the
  # record so callbacks and out-of-band translation writes can compare
  # before/after snapshots without triggering unrelated refresh fan-out.
  def effective_wallet_localized_titles(
    title: self.title,
    supported_locales: self.supported_locales,
    localized_content: self.localized_content,
    translations: self.translations
  )
    targets = AppLocale.enabled - [AppLocale::DEFAULT]
    return {} if targets.empty?

    supported = Array(supported_locales)
    overrides = localized_content.is_a?(Hash) ? localized_content : {}
    machine_entry = wallet_machine_title_entry(title: title, translations: translations)

    targets.index_with do |code|
      entry = supported.include?(code) ? overrides[code] : nil
      override = entry.is_a?(Hash) ? entry["title"] : nil
      if override.present?
        override
      elsif machine_entry && machine_entry[code].present?
        machine_entry[code]
      else
        title
      end
    end
  end

  # Enabled non-default locales whose effective wallet pass title changed
  # between two `translations` snapshots (used by out-of-band machine
  # translation writes that bypass Active Record update callbacks).
  def wallet_localized_title_change_locales_for(previous_translations:, new_translations:)
    return [] if previous_translations == new_translations

    before_titles = effective_wallet_localized_titles(translations: previous_translations)
    return [] if before_titles.empty?

    after_titles = effective_wallet_localized_titles(translations: new_translations)
    after_titles.keys.select { |code| before_titles[code] != after_titles[code] }.sort
  end

  def has_available_inventory?(at: Time.current)
    return false unless sales_open?(at: at)
    return false unless remaining_capacity(at: at).positive?

    ticket_types.any? { |ticket_type| ticket_type.publicly_listed? && ticket_type.on_sale?(at: at) && ticket_type.available_quantity.positive? }
  end

  def remaining_capacity(at: Time.current)
    EventCapacity.remaining_for(self, at: at)
  end

  scope :effectively_ending_after, ->(at = Time.current) {
    ineligible_statuses = Event.statuses.values_at(*INELIGIBLE_PASS_NIGHT_STATUSES)
    where(<<~SQL.squish, at: at, ineligible_statuses: ineligible_statuses)
      (
        CASE
          WHEN EXISTS (SELECT 1 FROM ticket_types tt_p WHERE tt_p.event_id = events.id AND tt_p.is_pass = TRUE)
           AND NOT EXISTS (SELECT 1 FROM ticket_types tt_r WHERE tt_r.event_id = events.id AND tt_r.is_pass = FALSE)
          THEN
            CASE
              WHEN (
                SELECT MAX(COALESCE(inc.ends_at, inc.starts_at))
                FROM ticket_types tt_m
                INNER JOIN ticket_type_included_events ttie_m ON ttie_m.ticket_type_id = tt_m.id
                INNER JOIN events inc ON inc.id = ttie_m.included_event_id
                WHERE tt_m.event_id = events.id
                  AND tt_m.is_pass = TRUE
                  AND inc.status NOT IN (:ineligible_statuses)
              ) IS NOT NULL
              THEN GREATEST(
                events.starts_at,
                (
                  SELECT MAX(COALESCE(inc.ends_at, inc.starts_at))
                  FROM ticket_types tt_m
                  INNER JOIN ticket_type_included_events ttie_m ON ttie_m.ticket_type_id = tt_m.id
                  INNER JOIN events inc ON inc.id = ttie_m.included_event_id
                  WHERE tt_m.event_id = events.id
                    AND tt_m.is_pass = TRUE
                    AND inc.status NOT IN (:ineligible_statuses)
                )
              )
              WHEN EXISTS (
                SELECT 1
                FROM ticket_types tt_i
                INNER JOIN ticket_type_included_events ttie_i ON ttie_i.ticket_type_id = tt_i.id
                WHERE tt_i.event_id = events.id
                  AND tt_i.is_pass = TRUE
              )
              THEN COALESCE(events.starts_at, events.ends_at)
              ELSE COALESCE(events.ends_at, events.starts_at)
            END
          WHEN (
            SELECT MAX(COALESCE(inc.ends_at, inc.starts_at))
            FROM ticket_types tt_m
            INNER JOIN ticket_type_included_events ttie_m ON ttie_m.ticket_type_id = tt_m.id
            INNER JOIN events inc ON inc.id = ttie_m.included_event_id
            WHERE tt_m.event_id = events.id
              AND tt_m.is_pass = TRUE
              AND inc.status NOT IN (:ineligible_statuses)
          ) IS NOT NULL
          THEN GREATEST(
            COALESCE(events.ends_at, events.starts_at),
            (
              SELECT MAX(COALESCE(inc.ends_at, inc.starts_at))
              FROM ticket_types tt_m
              INNER JOIN ticket_type_included_events ttie_m ON ttie_m.ticket_type_id = tt_m.id
              INNER JOIN events inc ON inc.id = ttie_m.included_event_id
              WHERE tt_m.event_id = events.id
                AND tt_m.is_pass = TRUE
                AND inc.status NOT IN (:ineligible_statuses)
            )
          )
          ELSE COALESCE(events.ends_at, events.starts_at)
        END
      ) > :at
    SQL
  }

  scope :completion_anchor_at_or_before, ->(cutoff) {
    ineligible_statuses = Event.statuses.values_at(*INELIGIBLE_PASS_NIGHT_STATUSES)
    where(<<~SQL.squish, cutoff: cutoff, ineligible_statuses: ineligible_statuses)
      (
        CASE
          WHEN EXISTS (SELECT 1 FROM ticket_types tt_p WHERE tt_p.event_id = events.id AND tt_p.is_pass = TRUE)
           AND NOT EXISTS (SELECT 1 FROM ticket_types tt_r WHERE tt_r.event_id = events.id AND tt_r.is_pass = FALSE)
          THEN
            CASE
              WHEN (
                SELECT MAX(COALESCE(inc.ends_at, inc.starts_at))
                FROM ticket_types tt_m
                INNER JOIN ticket_type_included_events ttie_m ON ttie_m.ticket_type_id = tt_m.id
                INNER JOIN events inc ON inc.id = ttie_m.included_event_id
                WHERE tt_m.event_id = events.id
                  AND tt_m.is_pass = TRUE
                  AND inc.status NOT IN (:ineligible_statuses)
              ) IS NOT NULL
              THEN GREATEST(
                events.starts_at,
                (
                  SELECT MAX(COALESCE(inc.ends_at, inc.starts_at))
                  FROM ticket_types tt_m
                  INNER JOIN ticket_type_included_events ttie_m ON ttie_m.ticket_type_id = tt_m.id
                  INNER JOIN events inc ON inc.id = ttie_m.included_event_id
                  WHERE tt_m.event_id = events.id
                    AND tt_m.is_pass = TRUE
                    AND inc.status NOT IN (:ineligible_statuses)
                )
              )
              WHEN EXISTS (
                SELECT 1
                FROM ticket_types tt_i
                INNER JOIN ticket_type_included_events ttie_i ON ttie_i.ticket_type_id = tt_i.id
                WHERE tt_i.event_id = events.id
                  AND tt_i.is_pass = TRUE
              )
              THEN COALESCE(events.starts_at, events.ends_at)
              ELSE COALESCE(events.ends_at, events.starts_at)
            END
          ELSE events.ends_at
        END
      ) <= :cutoff
    SQL
  }

  def pass_included_events
    Event.joins(:pass_inclusions)
      .where(ticket_type_included_events: { ticket_type_id: ticket_types.select(:id) })
      .distinct
  end

  def eligible_pass_night?
    !cancelled? && !archived?
  end

  # True when this event was cancelled and later archived via EventLifecycle.
  # Completed-then-archived nights return false so they do not falsely trigger
  # all_pass_nights_cancelled?.
  def archived_from_cancelled?
    return false unless archived? && persisted?

    latest_archive = if event_state_changes.loaded?
      event_state_changes.select { |change| change.action == "archive" }
        .max_by { |change| [change.occurred_at || Time.at(0), change.id || 0] }
    else
      event_state_changes.where(action: "archive").order(:occurred_at, :id).last
    end
    latest_archive&.from_status == "cancelled"
  end

  def cancelled_or_archived_from_cancelled?
    cancelled? || archived_from_cancelled?
  end

  def cancelled_for_pass?
    cancelled_or_archived_from_cancelled?
  end

  # Returns { event_id => from_status } for the latest archive transition per event,
  # preserving the (occurred_at DESC, id DESC) tie-break in a single query.
  def self.latest_archive_from_statuses_by_event_id(event_ids)
    ids = Array(event_ids).compact.uniq
    return {} if ids.empty?

    EventStateChange
      .select("DISTINCT ON (event_id) event_id, from_status")
      .where(event_id: ids, action: "archive")
      .order(Arel.sql("event_id, occurred_at DESC, id DESC"))
      .each_with_object({}) { |change, map| map[change.event_id] = change.from_status }
  end

  def pass_only_event?
    if ticket_types.loaded?
      ticket_types.any?(&:is_pass?) && ticket_types.all?(&:is_pass?)
    else
      ticket_types.where(is_pass: true).exists? && ticket_types.where(is_pass: false).none?
    end
  end

  def no_eligible_pass_nights?
    return false unless persisted? && pass_only_event?

    if (included = preloaded_pass_included_events)
      return included.any? && included.none?(&:eligible_pass_night?)
    end

    pass_included_events.exists? && !pass_included_events.where.not(status: INELIGIBLE_PASS_NIGHT_STATUSES).exists?
  end

  def all_pass_nights_cancelled?(archive_from_statuses: nil)
    return false unless persisted? && pass_only_event?

    if (included = preloaded_pass_included_events)
      return false if included.empty? || included.any?(&:eligible_pass_night?)

      archived_nights = included.select(&:archived?)
      return true if archived_nights.empty?

      return archived_nights_from_cancelled?(archived_nights, archive_from_statuses: archive_from_statuses)
    end

    return false unless pass_included_events.exists?
    return false if pass_included_events.where.not(status: INELIGIBLE_PASS_NIGHT_STATUSES).exists?

    archived_ids = pass_included_events.where(status: :archived).pluck(:id)
    return true if archived_ids.empty?

    statuses = archive_from_statuses || self.class.latest_archive_from_statuses_by_event_id(archived_ids)
    archived_ids.all? { |night_id| statuses[night_id] == "cancelled" }
  end

  def active_included_pass_nights?
    pass_included_events.where(status: [:published, :postponed]).exists?
  end

  # Latest end time for this event, derived dynamically from configured ends_at
  # and live eligible (non-cancelled, non-archived) included nights so configured
  # events.ends_at is never overwritten and cancelling/archiving/moving a night
  # never leaves a stale extension.
  def effective_ends_at
    has_pass = ticket_types.loaded? ? ticket_types.any?(&:is_pass?) : ticket_types.where(is_pass: true).exists?
    if has_pass && persisted?
      if (included = preloaded_pass_included_events)
        included_max = included.select(&:eligible_pass_night?)
          .filter_map { |event| event.ends_at || event.starts_at }
          .max
        has_included = included.any?
      else
        included_max = pass_included_events.where.not(status: INELIGIBLE_PASS_NIGHT_STATUSES)
          .maximum(Arel.sql("COALESCE(events.ends_at, events.starts_at)"))
        has_included = pass_only_event? && included_max.nil? ? pass_included_events.exists? : false
      end
      if pass_only_event?
        return [starts_at, included_max].compact.max if included_max
        return starts_at || ends_at if has_included
      elsif included_max
        return [ends_at || starts_at, included_max].compact.max
      end
    end

    ends_at || starts_at
  end

  def preloaded_pass_included_events
    return nil unless ticket_types.loaded?

    pass_types = ticket_types.select(&:is_pass?)
    return [] if pass_types.empty?
    return nil unless pass_types.all? { |tt| tt.association(:ticket_type_included_events).loaded? }

    links = pass_types.flat_map(&:ticket_type_included_events)
    return nil unless links.all? { |link| link.association(:included_event).loaded? }

    links.filter_map(&:included_event).uniq(&:id)
  end

  def upcoming?(at: Time.current)
    anchor = effective_ends_at
    anchor.present? && anchor > at
  end

  # The detailed launch-gate reviews (pilot readiness, validation, rehearsal,
  # live-money proof, bounded pilot) are optional records now; they never
  # block publishing or sales. Organizer verification is the one admin step.
  def publish_checklist(at: Time.current, organizer_agreement: nil, pass_committed: nil)
    paid_event = paid_event?
    configured_inventory = ticket_types.sum(&:quantity_available)
    committed_pass_units = if !pass_committed.nil?
      pass_committed
    elsif persisted?
      EventCapacity.pass_committed_for(self, at: at)
    else
      0
    end
    checklist = [
      checklist_item("launch_scope", "Event features supported for this release", LaunchCapabilities.event_supported?(self)),
      # In production an unverified organizer may publish (to preview and
      # share); tickets go on sale once HåfaPass verifies them. Elsewhere
      # verification is still required to publish.
      checklist_item("organizer_verified", "Organizer identity verified", organizer_profile.verification_status_verified?,
        required_to_publish: !OrganizerProfile.verification_gate_enabled?),
      checklist_item("policy_accepted", "Organizer policy accepted",
        organizer_profile.policy_accepted?(current: organizer_agreement || PolicyRegistry.organizer_agreement)),
      checklist_item("title", "Event title added", title.present?),
      checklist_item("description", "Event description added", description.present?),
      checklist_item("venue", "Venue name and address added", venue_name.present? && venue_address.present? && venue_city.present?),
      checklist_item("schedule", "Future start and valid end time added", starts_at.present? && starts_at > at && ends_at.present? && ends_at > starts_at),
      checklist_item("timezone", "Valid IANA timezone selected", timezone_valid?),
      checklist_item("tickets", "At least one ticket type added", ticket_types.any?),
      checklist_item("capacity", "Event capacity added and ticket inventory fits",
        max_capacity.present? && configured_inventory.positive? && (configured_inventory + committed_pass_units) <= max_capacity),
      checklist_item("sales_window", "Ticket sales windows are valid", valid_ticket_sales_windows?(at: at)),
      checklist_item("live_money_candidate_scope", "Live-money proof event is hidden, single-ticket, and capped at $5",
        !live_money_proof_candidate? || live_money_proof_candidate_configured?),
      checklist_item("payout", paid_event ? "Payout details on file for paid sales" : "No payout details needed for a free event",
        !paid_event || organization.payout_ready?)
    ]
    if ticket_types.any? { |type| type.is_pass? && type.ticket_type_included_events.empty? }
      checklist << checklist_item("pass_included_nights", "Add at least one included night to each pass ticket type", false)
    end
    checklist
  end

  def ready_to_publish?(at: Time.current)
    publish_checklist(at: at).all? { |item| item[:complete] || !item[:required_to_publish] }
  end

  def online_door_card_available?
    online_door_card_enabled? && !live_money_proof_candidate?
  end

  def live_money_proof_candidate_configured?
    types = ticket_types.to_a
    type = types.one? ? types.first : nil
    buyer_fee = Commerce::ServiceFee.for_event(self, type.price_cents).buyer_fee_cents if type
    live_money_proof_candidate? && title.start_with?("[LIVE MONEY TEST]") && max_capacity == 1 &&
      type.present? && type.price_cents.between?(1, 500) && type.quantity_available == 1 &&
      type.price_cents + buyer_fee <= LiveMoneyProofAuthorization::MAX_AMOUNT_CENTS && type.max_per_order == 1 &&
      type.max_per_buyer == 1 && type.pricing_tiers.empty? && catalog_items.none? && promo_codes.none? &&
      event_seating_configuration.nil?
  end

  # Check if tickets are available and notify next waitlisted people
  def notify_waitlist_if_available
    return unless WaitlistDelivery.address_ready?(self)
    # Hidden types sell only with an access code, so the waitlist never alerts for them.
    ticket_types.select(&:publicly_listed?).each do |tt|
      next unless tt.available_quantity > 0

      entries = waitlist_entries
        .where(status: :waiting)
        .where("ticket_type_id = ? OR ticket_type_id IS NULL", tt.id)
        .order(:position)
        .limit(tt.available_quantity)

      entries.each do |entry|
        entry.notify_and_queue!
      rescue WaitlistDelivery::AddressMissing
        break
      end
    end
  end

  # Published, postponed, cancelled and completed events were public at some
  # point. Archived events count when their history shows a publish.
  def ever_published?
    return true if published_at.present? || %w[published postponed cancelled completed].include?(status_in_database)
    return false if new_record?

    event_state_changes.exists?(to_status: "published")
  end

  def slug_follows_title?
    !custom_slug? && !ever_published?
  end

  def effective_latitude
    latitude.present? ? latitude : venue&.latitude
  end

  def effective_longitude
    longitude.present? ? longitude : venue&.longitude
  end

  def has_coordinates?
    effective_latitude.present? && effective_longitude.present?
  end

  private

  def archived_nights_from_cancelled?(archived_nights, archive_from_statuses: nil)
    if archive_from_statuses
      return archived_nights.all? { |night| archive_from_statuses[night.id] == "cancelled" }
    end

    loaded, unloaded = archived_nights.partition { |night| night.event_state_changes.loaded? }
    return false unless loaded.all?(&:archived_from_cancelled?)
    return true if unloaded.empty?

    statuses = self.class.latest_archive_from_statuses_by_event_id(unloaded.map(&:id))
    unloaded.all? { |night| statuses[night.id] == "cancelled" }
  end

  def audit_sales_suspension_change
    return unless saved_change_to_sales_suspended_at?

    AuditLogger.record!(action: sales_suspended_at ? "event.sales_suspended" : "event.sales_resumed",
      auditable: self, event: self,
      before_data: { sales_suspended_at: sales_suspended_at_before_last_save,
        sales_suspension_reason: sales_suspension_reason_before_last_save }.compact,
      after_data: { sales_suspended_at: sales_suspended_at, sales_suspension_reason: sales_suspension_reason }.compact,
      metadata: { note: audit_sales_note }.compact)
  end

  def stamp_suspension_lifted_at
    return if new_record? || will_save_change_to_suspension_lifted_at?

    # Only archived and cancelled events cut off volunteer scanning.
    return unless will_save_change_to_status? &&
      %w[archived cancelled].include?(status_in_database) && !archived? && !cancelled?

    self.suspension_lifted_at = Time.current
  end

  def advance_age_rule_version
    self.age_rule_version = (age_rule_version_in_database || age_rule_version || 0) + 1
  end

  def operational_audit_action(operation)
    if operation == :create
      return "event.recurrence_created" if recurrence_parent_id.present?
      return "event.cloned" if audit_clone_source
    end

    super
  end

  def operational_audit_metadata(operation)
    return { source_event_id: audit_clone_source.id } if operation == :create && audit_clone_source

    super
  end

  def active_seat_holds_count(at: Time.current)
    return 0 unless event_seating_configuration

    SeatHold.status_active.joins(:seat_hold_session, :event_seat)
      .where(event_seats: { event_seating_configuration_id: event_seating_configuration.id })
      .where(seat_hold_sessions: { status: SeatHoldSession.statuses[:active] })
      .where("seat_hold_sessions.expires_at > ?", at).count
  end

  def live_money_candidate_flag_immutable_after_orders
    return unless live_money_proof_candidate_changed? && persisted?

    if !draft?
      errors.add(:live_money_proof_candidate, "can only change while the event is a draft")
    elsif orders.exists?
      errors.add(:live_money_proof_candidate, "cannot change after the event has orders")
    end
  end

  def online_door_card_incompatible_with_live_money_proof_candidate
    return unless online_door_card_enabled? && live_money_proof_candidate?

    if will_save_change_to_live_money_proof_candidate? && !will_save_change_to_online_door_card_enabled?
      errors.add(:live_money_proof_candidate, "cannot be enabled while online door card sales are enabled")
    else
      errors.add(:online_door_card_enabled, "cannot be enabled on a live-money proof candidate")
    end
  end

  def refresh_wallet_passes
    if wallet_visible_change?
      Wallet::PassSync.event_changed(self)
      return
    end

    changed_locales = wallet_localized_title_change_locales
    Wallet::PassSync.event_changed(self, locales: changed_locales) if changed_locales.any?
  end

  def wallet_visible_change?
    %w[status title starts_at ends_at venue_id venue_name venue_address latitude longitude getting_there_notes].any? do |attribute|
      saved_change_to_attribute?(attribute)
    end
  end

  def normalize_getting_there_notes
    self.getting_there_notes = getting_there_notes.to_s.strip.presence if getting_there_notes.is_a?(String)
  end

  def wallet_localized_title_change_locales
    return [] unless %w[localized_content supported_locales translations].any? { |attribute| saved_change_to_attribute?(attribute) }

    previous_value = ->(attribute) { saved_change_to_attribute?(attribute) ? attribute_before_last_save(attribute) : self[attribute] }
    before_titles = effective_wallet_localized_titles(
      title: previous_value.call("title"),
      supported_locales: previous_value.call("supported_locales"),
      localized_content: previous_value.call("localized_content"),
      translations: previous_value.call("translations")
    )
    after_titles = effective_wallet_localized_titles
    after_titles.keys.select { |code| before_titles[code] != after_titles[code] }
  end

  def wallet_machine_title_entry(title:, translations:)
    return nil unless AppLocale.machine_translation_enabled? && title.present? && translations.is_a?(Hash)

    entry = translations["title"]
    return nil unless entry.is_a?(Hash) && entry[Translatable::WITHHELD_KEY] != true && entry[Translatable::DIGEST_KEY] == Translatable.digest(title)

    entry
  end

  def copy_venue_details
    self.venue_name = venue.name
    self.venue_address = venue.address
    self.venue_city = venue.village
    return if latitude_changed? || longitude_changed?

    # Switching to a saved venue clears any previous event-level pin override so
    # the new venue's pin takes effect unless new coordinates were explicitly set.
    self.latitude = nil
    self.longitude = nil
  end

  def fee_policy_matches_percent
    errors.add(:buyer_fee_percent, "must be 100 when the buyer pays fees") if buyer_pays? && buyer_fee_percent != 100
    errors.add(:buyer_fee_percent, "must be 0 when the organizer absorbs fees") if organizer_absorbs? && buyer_fee_percent != 0
    if split_fees? && !buyer_fee_percent.between?(1, 99)
      errors.add(:buyer_fee_percent, "must be between 1 and 99 for split fees")
    end
  end

  def translation_became_eligible?
    return false unless machine_translation_eligible?
    return true if new_record?
    return false unless %w[status policy_hold_at policy_hold_scope live_money_proof_candidate organizer_profile_id].any? do |attribute|
      will_save_change_to_attribute?(attribute)
    end

    !self.class.find(id).machine_translation_eligible?
  end

  # Ticket types were not sent while the event was private.
  def translation_cascade
    ticket_types.publicly_listed.find_each { |ticket_type| ticket_type.queue_translation!(nil) }
  end

  # Remembers which English each piece of organizer wording was written for.
  def record_localized_content_sources
    # A copy carries the original English digests, including stale translations.
    return if new_record? && audit_clone_source

    before = localized_content_in_database || {}
    self.localized_content_sources = localized_content.to_h do |locale, fields|
      kept = localized_content_sources.fetch(locale, {})
      [locale, fields.to_h do |field, value|
        unchanged = before.dig(locale, field) == value && kept[field].present?
        [field, unchanged ? kept[field] : Translatable.digest(self[field])]
      end]
    end
  end

  def supported_locales_are_known
    values = Array(supported_locales)
    errors.add(:supported_locales, "must include English") unless values.include?("en")
    unless (values - [AppLocale::DEFAULT] - AppLocale::ORGANIZER_CONTENT_LOCALES).empty?
      errors.add(:supported_locales, "contains an unsupported locale")
    end
  end

  def localized_content_is_valid
    unless localized_content.is_a?(Hash) && (localized_content.keys - AppLocale::ORGANIZER_CONTENT_LOCALES).empty?
      errors.add(:localized_content, "may only contain supported languages")
      return
    end

    valid = localized_content.values.all? do |translation|
      translation.is_a?(Hash) && (translation.keys - CONTENT_FIELDS).empty? &&
        translation.values.all? { |value| value.is_a?(String) }
    end
    errors.add(:localized_content, "has an invalid translation shape") unless valid
  end

  def checklist_item(code, label, complete, required_to_publish: true)
    { code: code, label: label, complete: !!complete, required_to_publish: required_to_publish }
  end

  def valid_ticket_sales_windows?(at: Time.current)
    return false if ticket_types.empty?

    ticket_types.all? do |ticket_type|
      starts_before_end = ticket_type.sales_start_at.blank? || ticket_type.sales_end_at.blank? ||
        ticket_type.sales_start_at < ticket_type.sales_end_at
      starts_before_event_end = ticket_type.sales_start_at.blank? || ends_at.blank? ||
        ticket_type.sales_start_at < ends_at
      ends_before_event = ticket_type.sales_end_at.blank? || ends_at.blank? || ticket_type.sales_end_at <= ends_at
      sale_still_possible = ticket_type.sales_end_at.blank? || ticket_type.sales_end_at > at
      starts_before_end && starts_before_event_end && ends_before_event && sale_still_possible
    end
  end

  def timezone_valid?
    TZInfo::Timezone.get(timezone.presence || "Pacific/Guam")
    true
  rescue TZInfo::InvalidTimezoneIdentifier
    false
  end

  def valid_iana_timezone
    errors.add(:timezone, "must be a valid IANA timezone") unless timezone_valid?
  end

  def chronological_event_times
    errors.add(:ends_at, "must be after the start time") if starts_at && ends_at && ends_at <= starts_at
    errors.add(:doors_open_at, "must be at or before the start time") if starts_at && doors_open_at && doors_open_at > starts_at
  end

  def capacity_covers_committed_inventory
    return if max_capacity.blank? || !persisted?

    committed = EventCapacity.committed_for(self, at: Time.current)
    errors.add(:max_capacity, "cannot be less than sold and actively held inventory") if max_capacity < committed
  end

  # Links are generated from the title. A draft's link follows title edits
  # until the organizer picks a link name; once an event has ever been public,
  # its link changes only when someone deliberately chooses a new one.
  def assign_slug
    @slug_chosen = slug_changed? && slug.present? && slug != @generated_slug
    if @slug_chosen
      self.slug = self.class.normalize_public_slug(slug)
      self.custom_slug = true
    elsif slug.blank? || (title_changed? && slug_follows_title? && @slug_generated_from != title)
      @slug_generated_from = title
      self.slug = @generated_slug = unique_generated_slug(title, fallback: "event")
    end
  end

  def slug_chosen?
    @slug_chosen == true
  end

  def generated_slug_source
    [title, "event"]
  end

  def chosen_slug_is_available
    problem = self.class.public_slug_problem(slug, record: self)
    errors.add(:slug, problem) if problem
  end

  def retain_previous_slug?
    ever_published?
  end
end
