# frozen_string_literal: true

# One append-only movement on an event's organizer fee account. Together the
# entries are the single durable record of what was charged, credited,
# deducted from this event's card proceeds, invoiced and collected by hand.
# Every amount is positive; due_delta_cents and invoice_delta_cents carry the
# direction (the database checks they match the kind):
#
#   charge / credit                 amount due up / down (per fee line)
#   deduction / deduction_reversal  taken from / returned to this event's card
#                                   proceeds through a linked balance adjustment
#   collection / collection_refund  paid outside HåfaPass (invoice payment,
#                                   manual settlement) / handed back
#   invoice / invoice_void          amount handed to an invoice / withdrawn
#
# Amount due is the sum of due deltas; the open invoice balance is the sum of
# invoice deltas. Only what is due and not invoiced may be deducted, so a
# reserve release, a retry or another event's payout never collects an
# invoiced amount again.
class OrganizerFeeEntry < ApplicationRecord
  KINDS = %w[charge credit deduction deduction_reversal collection collection_refund invoice invoice_void].freeze
  SOURCES = %w[assessment manual settlement].freeze

  belongs_to :organization
  belongs_to :event
  belongs_to :organizer_fee_agreement
  belongs_to :balance_adjustment, optional: true
  belongs_to :created_by_user, class_name: "User", optional: true

  validates :kind, inclusion: { in: KINDS }
  validates :source, inclusion: { in: SOURCES }
  validates :line, inclusion: { in: OrganizerFeeAgreement::LINES }, allow_nil: true
  validates :amount_cents, numericality: { only_integer: true, greater_than: 0 }
  validates :sequence, numericality: { only_integer: true, greater_than: 0 }
  validates :idempotency_key, presence: true

  before_update { raise ActiveRecord::ReadOnlyRecord, "Organizer fee entries are append-only" }
  before_destroy { raise ActiveRecord::ReadOnlyRecord, "Organizer fee entries are append-only" }
end
