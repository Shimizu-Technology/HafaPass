# frozen_string_literal: true

class RosterImportPreview < ApplicationRecord
  SOURCE_SCOPES = %w[gi no_gi].freeze
  STATUSES = %w[previewed expired purged invalidated].freeze
  NAME_MODES = %w[full split].freeze
  NAME_ORDERS = %w[given_first family_first].freeze

  belongs_to :organization
  belongs_to :event
  belongs_to :created_by, class_name: "User"
  has_many :rows, class_name: "RosterImportRow", dependent: :delete_all

  validates :source_scope, inclusion: { in: SOURCE_SCOPES }
  validates :status, inclusion: { in: STATUSES }
  validates :name_mode, inclusion: { in: NAME_MODES }
  validates :name_order, inclusion: { in: NAME_ORDERS }
  validates :revision, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validates :accepted_status_count, :total_rows, :ready_count, :repeated_count, :already_issued_count,
    :excluded_count, :review_count, :invalid_count, :no_email_count,
    numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :expires_at, :roster_deadline_at, presence: true
  validate :valid_deadlines

  scope :unpurged, -> { where(staging_purged_at: nil) }
  scope :expired_staging, ->(at = Time.current) { unpurged.where("expires_at <= ?", at) }
  scope :past_roster_deadline, ->(at = Time.current) { where("roster_deadline_at <= ?", at) }
  scope :active, ->(at = Time.current) { where(status: "previewed", staging_purged_at: nil).where("expires_at > ?", at) }

  def self.including_pass_event_ids_for(event_id)
    TicketTypeIncludedEvent
      .joins(:ticket_type)
      .where(included_event_id: event_id)
      .distinct
      .pluck("ticket_types.event_id")
  end

  # The caller holds the parent event lock(s) (or Organization FOR UPDATE in
  # EventLifecycle). Persist reductions so a subsequent extension cannot reopen
  # staging or retention deadlines after a shorter cutoff.
  def self.shorten_deadlines_for!(*events)
    target_events = events.flatten.compact.uniq(&:id)
    return if target_events.empty?

    org_by_event_id = target_events.each_with_object({}) { |ev, map| map[ev.id] = ev.organization_id }
    event_ids_with_previews = where(event_id: org_by_event_id.keys).distinct.pluck(:event_id)
    return if event_ids_with_previews.empty?

    cutoffs_by_event_id = {}
    event_ids_with_previews.each do |event_id|
      # Re-read the event without stale association caches so effective_ends_at
      # sees ticket-type/included-night updates committed inside this transaction.
      fresh_event = Event.find_by(id: event_id, organization_id: org_by_event_id[event_id])
      next unless fresh_event

      event_end = RosterImports::Config.event_end_anchor(fresh_event)
      next unless event_end

      cutoffs_by_event_id[event_id] = [event_end, event_end + RosterImports::Config::ROSTER_DEADLINE_AFTER_EVENT]
    end
    return if cutoffs_by_event_id.empty?

    conditions = cutoffs_by_event_id.map do |event_id, (event_end, deadline)|
      sanitize_sql_array([
        "(event_id = ? AND organization_id = ? AND (expires_at > ? OR roster_deadline_at > ?))",
        event_id, org_by_event_id[event_id], event_end, deadline
      ])
    end

    locked_pairs = where(conditions.join(" OR "))
      .order(:id)
      .lock("FOR UPDATE")
      .pluck(:id, :event_id)
    return if locked_pairs.empty?

    locked_pairs.group_by(&:last).each do |event_id, pairs|
      event_end, deadline = cutoffs_by_event_id.fetch(event_id)
      preview_ids = pairs.map(&:first)
      # A backdated schedule edit can precede preview creation. Keep the stored
      # columns within their DB constraints and apply the exact cap at runtime.
      where(id: preview_ids).update_all(sanitize_sql_array([<<~SQL.squish, event_end, deadline]))
        expires_at = LEAST(expires_at, GREATEST(?, created_at + interval '1 microsecond')),
        roster_deadline_at = LEAST(roster_deadline_at, GREATEST(?, created_at + interval '1 microsecond'))
      SQL
    end
  end

  def effective_expires_at(event_end: RosterImports::Config.event_end_anchor(event))
    event_end ? [expires_at, event_end].min : expires_at
  end

  def effective_roster_deadline_at(event_end: RosterImports::Config.event_end_anchor(event))
    event_end ? [roster_deadline_at, event_end + RosterImports::Config::ROSTER_DEADLINE_AFTER_EVENT].min : roster_deadline_at
  end

  def active?(at: Time.current, event_end: RosterImports::Config.event_end_anchor(event))
    status == "previewed" && staging_purged_at.nil? && effective_expires_at(event_end: event_end) > at
  end

  def expired?(at: Time.current, event_end: RosterImports::Config.event_end_anchor(event))
    status == "expired" || effective_expires_at(event_end: event_end) <= at
  end

  def effective_status(at: Time.current, event_end: RosterImports::Config.event_end_anchor(event))
    return "expired" if status == "previewed" && expired?(at: at, event_end: event_end)

    status
  end

  def recompute_counts!
    grouped = rows.group(:outcome).count
    no_email = rows.where(email_choice: "issue_without_email").count
    update!(
      total_rows: grouped.values.sum,
      ready_count: grouped.fetch("ready", 0),
      repeated_count: grouped.fetch("repeated", 0),
      already_issued_count: grouped.fetch("already_issued", 0),
      excluded_count: grouped.fetch("excluded", 0),
      review_count: grouped.fetch("review", 0),
      invalid_count: grouped.fetch("invalid", 0),
      no_email_count: no_email
    )
  end

  private

  def valid_deadlines
    return if expires_at.blank? || roster_deadline_at.blank?

    anchor = created_at || Time.current
    errors.add(:expires_at, "must be after preview creation") if expires_at <= anchor
    errors.add(:roster_deadline_at, "must not be earlier than expires_at") if roster_deadline_at < expires_at
  end
end
