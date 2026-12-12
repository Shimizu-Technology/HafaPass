# frozen_string_literal: true

class PromoterCommissionEntry < ApplicationRecord
  include AppendOnlyRecord

  belongs_to :promoter
  belongs_to :order
  belongs_to :refund, optional: true
  belongs_to :dispute, optional: true
  belongs_to :commission_adjustment, class_name: "PromoterCommissionAdjustment", optional: true
  belongs_to :authorized_by_user, class_name: "User", optional: true

  # p1.14 adds dispute_reversal (3) for lost-dispute deductions and
  # reversal_credit (4) for finance-authorized credits against over-reversal.
  enum :kind, { earned: 0, refund_reversal: 1, payout: 2, dispute_reversal: 3, reversal_credit: 4 }

  validates :amount_cents, numericality: { only_integer: true, other_than: 0 }
  validates :currency, presence: true, length: { is: 3 }
  validates :idempotency_key, presence: true, uniqueness: true
  validates :occurred_at, presence: true
  validates :authorization_reason, length: { maximum: 500 }, allow_nil: true
end
