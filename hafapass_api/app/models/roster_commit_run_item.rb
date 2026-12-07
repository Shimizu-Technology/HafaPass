# frozen_string_literal: true

class RosterCommitRunItem < ApplicationRecord
  STATUSES = %w[pending issued already_issued skipped conflict failed].freeze

  belongs_to :roster_commit_run
  belongs_to :roster_import_row, optional: true
  belongs_to :event
  belongs_to :roster_participant, optional: true
  belongs_to :order, optional: true
  belongs_to :ticket, optional: true

  validates :row_number, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validates :status, inclusion: { in: STATUSES }

  scope :pending, -> { where(status: "pending") }
end
