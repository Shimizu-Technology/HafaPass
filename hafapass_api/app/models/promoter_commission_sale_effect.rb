# frozen_string_literal: true

# p1.14. One row per applied refund or dispute reversal, recorded once by the
# shared commission reversal evaluator across the direct webhook and the held
# release. Exactly one of `refund_id`/`dispute_id` is set per row, and the
# matching unique partial index pairs the source to its reversal exactly once.
class PromoterCommissionSaleEffect < ApplicationRecord
  include AppendOnlyRecord

  belongs_to :order
  belongs_to :referral_attribution
  belongs_to :promoter
  belongs_to :refund, optional: true
  belongs_to :dispute, optional: true

  validates :reversed_cents, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :applied_at, presence: true
  validate :exactly_one_source

  private

  def exactly_one_source
    present = [refund_id, dispute_id].count { |id| !id.nil? }
    return if present == 1

    errors.add(:base, "must reference exactly one of refund or dispute")
  end
end
