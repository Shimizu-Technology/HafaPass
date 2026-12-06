# frozen_string_literal: true

# Finance's audited decision for a completed cash return recorded by amount
# only (no tickets selected): how many paid ticket units it returned. Without
# one, OrganizerFees::CashTicketCount neither counts nor excludes that return
# and blocks the fee statement. Append-only: a wrong count is corrected by a
# new decision that supersedes it (one original per refund, each decision
# superseded at most once), and the latest decision is the one counted.
class OrganizerFeeUnitReconciliation < ApplicationRecord
  belongs_to :organizer_fee_agreement
  belongs_to :refund
  belongs_to :supersedes, class_name: "OrganizerFeeUnitReconciliation", optional: true
  belongs_to :created_by_user, class_name: "User", optional: true

  validates :excluded_units, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :reason, presence: true

  before_update { raise ActiveRecord::ReadOnlyRecord, "Organizer fee unit reconciliations are append-only" }
  before_destroy { raise ActiveRecord::ReadOnlyRecord, "Organizer fee unit reconciliations are append-only" }
end
