# frozen_string_literal: true

class Dispute < ApplicationRecord
  belongs_to :order
  belongs_to :payment, optional: true

  # Rows on the order's sale, never those on a payment-scope never-fulfilled
  # capture (UnfulfilledCapture.excluding_isolated).
  scope :excluding_isolated_payments, -> { UnfulfilledCapture.excluding_isolated(self, :payment_id) }
  scope :on_sale, -> {
    excluding_isolated_payments.joins(:order).where("orders.fulfilled_by_payment_id IS NULL OR disputes.payment_id IS NULL " \
      "OR disputes.payment_id = orders.fulfilled_by_payment_id")
  }
  # Disputes on the payment that owns the sale (or on no payment), the rule
  # Refund.owned_by_sale and the database's sale-effect guard share.
  scope :owned_by_sale, -> { where("disputes.payment_id IS NULL OR hafapass_sale_owner_payment(disputes.payment_id)") }
  scope :excluding_repayment_fenced, -> { where("disputes.payment_id IS NULL OR NOT hafapass_fenced_payment(disputes.payment_id)") }

  enum :status, { open: 0, won: 1, lost: 2 }

  validates :provider, :provider_dispute_id, :currency, :opened_at, presence: true
  validates :provider_dispute_id, uniqueness: { scope: :provider }
  validates :amount_cents, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :currency, length: { is: 3 }

  after_save -> { Wallet::PassSync.tickets_changed(order.tickets.select(:id)) },
    if: -> { previously_new_record? || saved_change_to_status? }
  after_commit :resume_event_cancellation_refunds, if: :saved_change_to_status?

  # Every run waiting on this order's dispute, including the cancelled
  # nights' runs that hold a pass order's share.
  def resume_event_cancellation_refunds
    EventCancellationRefundItem.resume_runs_for_order!(order_id)
  end

  attr_readonly :order_id, :payment_id, :provider, :provider_dispute_id, :amount_cents, :currency, :opened_at
end
