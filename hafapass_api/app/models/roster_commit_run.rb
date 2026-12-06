# frozen_string_literal: true

class RosterCommitRun < ApplicationRecord
  ACTIVE_STATUSES = %w[queued running paused_stock paused_operator].freeze
  TERMINAL_STATUSES = %w[completed failed cancelled expired].freeze
  STATUSES = (ACTIVE_STATUSES + TERMINAL_STATUSES).freeze

  belongs_to :organization
  belongs_to :event
  belongs_to :roster_import_preview, optional: true
  belongs_to :roster_event_configuration
  belongs_to :inventory_allocation
  belongs_to :initiated_by, class_name: "User"
  has_many :items, class_name: "RosterCommitRunItem", dependent: :delete_all
  has_many :participant_tickets, class_name: "RosterParticipantTicket", dependent: :nullify

  validates :status, inclusion: { in: STATUSES }
  validates :idempotency_key_digest, :request_digest, presence: true, length: { is: 64 }
  validates :preview_revision, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validates :lease_epoch, numericality: { only_integer: true, greater_than_or_equal_to: 0 }

  scope :active, -> { where(status: ACTIVE_STATUSES) }
  scope :recoverable, ->(at = Time.current) {
    where(status: %w[queued running]).where("lease_expires_at IS NULL OR lease_expires_at <= ?", at)
  }

  def active?
    ACTIVE_STATUSES.include?(status)
  end

  def terminal?
    TERMINAL_STATUSES.include?(status)
  end

  def paused?
    %w[paused_stock paused_operator].include?(status)
  end

  # Terminal expiry deadline for an unfinished run: earlier of 7 days from start/pause
  # or the event's issuance close (explicit cutoff or event end).
  def terminal_expiry_at(config: roster_event_configuration, event: self.event)
    lifetime_anchor = [created_at, paused_at].compact.min || Time.current
    lifetime_deadline = lifetime_anchor + RosterImports::Config::COMMIT_RUN_MAX_LIFETIME
    issuance_close = config&.effective_cutoff_at || (event ? RosterImports::Config.event_end_anchor(event) : nil)
    [lifetime_deadline, issuance_close].compact.min
  end

  def expired_by_lifetime_or_cutoff?(at: Time.current, config: roster_event_configuration, event: self.event)
    cutoff = terminal_expiry_at(config: config, event: event)
    cutoff.present? && at >= cutoff
  end

  def lease_valid?(token:, epoch:, at: Time.current)
    status == "running" &&
      lease_token.present? &&
      token.present? &&
      ActiveSupport::SecurityUtils.secure_compare(lease_token, token) &&
      lease_epoch == epoch &&
      lease_expires_at.present? &&
      lease_expires_at > at
  end

  def recompute_progress_from_items!
    counts = items.group(:status).count
    processed = counts.except("pending").values.sum
    issued_item_ids = items.where(status: "issued").select(:ticket_id)
    held_count = RosterParticipantTicket.where(roster_commit_run_id: id, ticket_id: issued_item_ids, email_intent: "held").count
    no_email_issued = RosterParticipantTicket.where(roster_commit_run_id: id, ticket_id: issued_item_ids, email_intent: "no_email").count
    last_row = items.where.not(status: "pending").maximum(:row_number) || 0

    update!(
      processed_count: processed,
      issued_count: counts.fetch("issued", 0),
      already_issued_count: counts.fetch("already_issued", 0),
      skipped_count: counts.fetch("skipped", 0) + counts.fetch("conflict", 0),
      failed_count: counts.fetch("failed", 0),
      held_confirmation_count: held_count,
      no_email_count: no_email_issued,
      last_processed_row_number: last_row
    )
  end
end
