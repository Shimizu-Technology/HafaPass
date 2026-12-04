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
  validates :accepted_status_count, :total_rows, :ready_count, :repeated_count,
    :excluded_count, :review_count, :invalid_count, :no_email_count,
    numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :expires_at, :roster_deadline_at, presence: true
  validate :valid_deadlines

  scope :unpurged, -> { where(staging_purged_at: nil) }
  scope :expired_staging, ->(at = Time.current) { unpurged.where("expires_at <= ?", at) }
  scope :past_roster_deadline, ->(at = Time.current) { where("roster_deadline_at <= ?", at) }
  scope :active, ->(at = Time.current) { where(status: "previewed", staging_purged_at: nil).where("expires_at > ?", at) }

  def active?(at: Time.current)
    status == "previewed" && staging_purged_at.nil? && expires_at > at
  end

  def expired?(at: Time.current)
    status == "expired" || expires_at <= at
  end

  def effective_status(at: Time.current)
    return "expired" if status == "previewed" && expires_at <= at

    status
  end

  def recompute_counts!
    grouped = rows.group(:outcome).count
    no_email = rows.where(email_choice: "issue_without_email").count
    update!(
      total_rows: grouped.values.sum,
      ready_count: grouped.fetch("ready", 0),
      repeated_count: grouped.fetch("repeated", 0),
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
