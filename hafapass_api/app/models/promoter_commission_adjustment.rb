# frozen_string_literal: true

# p1.14. One record per finance-authorized commission adjustment. The
# authorized budget caps the total credit that can be posted against this
# adjustment across keys and retries; the matching `reversal_credit` ledger
# rows carry the actual booked credits. A late-win approval links its owning
# dispute here, never on the ledger row.
class PromoterCommissionAdjustment < ApplicationRecord
  include AppendOnlyRecord

  belongs_to :order
  belongs_to :referral_attribution
  belongs_to :authorized_by_user, class_name: "User"
  belongs_to :reconciliation_exception
  belongs_to :dispute, optional: true

  has_many :promoter_commission_entries, foreign_key: :commission_adjustment_id, dependent: :restrict_with_error

  validates :request_key, :request_digest, :approved_reason, :approved_at, presence: true
  # Scoped per-order to match the DB index. A cross-tenant key reuse raises
  # a normal 404/422 at the service layer, not a 500 on an unscoped
  # validation that confirms the key exists elsewhere.
  validates :request_key, uniqueness: { scope: :order_id }
  validates :authorized_credit_cents, numericality: { only_integer: true, greater_than_or_equal_to: 0 }

  def credited_cents
    promoter_commission_entries.reversal_credit.sum(:amount_cents)
  end

  def remaining_cents
    [authorized_credit_cents - credited_cents, 0].max
  end
end
