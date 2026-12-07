# frozen_string_literal: true

class EventChange < ApplicationRecord
  include AppendOnlyRecord

  belongs_to :event
  belongs_to :actor_user, class_name: "User", optional: true
  has_one :notice_dispatch, class_name: "EventNoticeDispatch", dependent: :restrict_with_error
  has_many :event_change_responses, dependent: :restrict_with_error

  # venue_changed notifies buyers without a self-serve refund; the policy
  # asks them to contact HåfaPass about other material changes.
  TYPES = %w[postponed rescheduled cancelled venue_changed age_restriction_changed].freeze

  # Organizers often fix a change with a second edit. Non-cancellation notices
  # wait this long, and a notice is replaced when a newer change for the same
  # event follows within the window; the newest notice then describes the
  # whole burst. The rule depends only on change times, never on when a job
  # happened to run.
  NOTICE_COALESCE_WINDOW = 10.minutes

  scope :buyer_visible, -> { where(change_type: TYPES) }

  validates :change_type, inclusion: { in: TYPES }
  validates :occurred_at, presence: true

  attr_readonly :event_id, :actor_user_id, :change_type, :reason, :before_data, :after_data, :occurred_at, :urgent

  def dispatch_notice!
    create_notice_dispatch!(dispatch_at: notice_at)
  end

  def notice_at
    immediate_notice? ? occurred_at : occurred_at + NOTICE_COALESCE_WINDOW
  end

  def immediate_notice?
    urgent? || change_type == "cancelled" || change_type == "age_restriction_changed"
  end

  NOTICE_TIME_KEYS = %w[starts_at doors_open_at ends_at].freeze
  NOTICE_VENUE_KEYS = %w[venue_name venue_address venue_city latitude longitude getting_there_notes].freeze
  NOTICE_VENUE_ADDRESS_KEYS = %w[venue_name venue_address venue_city].freeze
  NOTICE_COORDINATE_KEYS = %w[latitude longitude].freeze

  # What a buyer-facing snapshot comparison shows: moved times, a different
  # venue (only fields both snapshots recorded; older ones have no village)
  # and a status change.
  def self.changed_snapshot_keys(before, after)
    before = before.to_h.stringify_keys
    after = after.to_h.stringify_keys
    shared = ->(keys) { keys.select { |key| before.key?(key) && after.key?(key) } }
    keys = shared.call(NOTICE_TIME_KEYS).reject { |key| parse_snapshot_time(before[key]) == parse_snapshot_time(after[key]) }
    keys << "venue" if venue_snapshot_changed?(before, after, shared)
    keys << "status" if shared.call(%w[status]).any? { |key| before[key].to_s != after[key].to_s }
    keys
  end

  # Only changes to an existing pin or existing getting-there notes count as a
  # venue change; adding a first pin or notes when none existed does not.
  def self.venue_snapshot_changed?(before, after, shared)
    return true if shared.call(NOTICE_VENUE_ADDRESS_KEYS).any? do |key|
      normalize_venue_value(key, before[key]) != normalize_venue_value(key, after[key])
    end

    if shared.call(NOTICE_COORDINATE_KEYS).size == NOTICE_COORDINATE_KEYS.size
      before_coords = VenueDirections.formatted_coordinates(before["latitude"], before["longitude"])
      after_coords = VenueDirections.formatted_coordinates(after["latitude"], after["longitude"])
      return true if before_coords.present? && before_coords != after_coords
    end

    if before.key?("getting_there_notes") && after.key?("getting_there_notes")
      before_notes = normalize_venue_value("getting_there_notes", before["getting_there_notes"])
      after_notes = normalize_venue_value("getting_there_notes", after["getting_there_notes"])
      return true if before_notes.present? && before_notes != after_notes
    end

    false
  end

  def self.normalize_venue_value(key, value)
    return VenueDirections.format_coord(value).to_s if NOTICE_COORDINATE_KEYS.include?(key)

    value.to_s.strip
  end

  def self.parse_snapshot_time(value)
    Time.zone.parse(value.to_s) if value.present?
  rescue ArgumentError
    value
  end

  def superseded_notice?
    return false if immediate_notice?

    later_changes.where.not(change_type: "age_restriction_changed")
      .where(occurred_at: ...(occurred_at + NOTICE_COALESCE_WINDOW)).exists?
  end

  # This change and the earlier changes whose notices it replaced, oldest
  # first. A cancellation is never folded into a schedule or venue notice.
  def notice_burst
    burst = [self]
    return burst if change_type == "cancelled" || change_type == "age_restriction_changed"

    earlier_changes.where.not(change_type: %w[cancelled age_restriction_changed]).order(occurred_at: :desc, id: :desc).each do |previous|
      break if previous.immediate_notice?
      break unless burst.last.occurred_at - previous.occurred_at < NOTICE_COALESCE_WINDOW

      burst << previous
    end
    burst.reverse
  end

  # The changes one recipient's notice describes: the burst, less any change
  # made before their order was placed (they bought the event as it was then).
  def notice_burst_for(order)
    burst = notice_burst
    return burst unless order&.created_at

    burst.select { |item| item.occurred_at > order.created_at }.presence || [self]
  end

  # The state the notice compares with the current one.
  def notice_before_data(order = nil)
    notice_burst_for(order).first.before_data.to_h.stringify_keys
  end

  # A burst that nets to nothing for this recipient (a start time moved and
  # put back, say) sends no notice. Cancellations always do.
  def notice_needed?(order = nil)
    return true if change_type == "cancelled"

    self.class.changed_snapshot_keys(notice_before_data(order), after_data).any?
  end

  private

  def later_changes
    event.event_changes.buyer_visible.where.not(id: id)
      .where("occurred_at > :at OR (occurred_at = :at AND id > :id)", at: occurred_at, id: id)
  end

  def earlier_changes
    event.event_changes.buyer_visible.where.not(id: id)
      .where("occurred_at < :at OR (occurred_at = :at AND id < :id)", at: occurred_at, id: id)
  end
end
