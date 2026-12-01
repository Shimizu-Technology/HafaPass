# frozen_string_literal: true

class Refund < ApplicationRecord
  belongs_to :order
  belongs_to :payment, optional: true

  # Rows on the order's sale, never those on a payment-scope never-fulfilled
  # capture (UnfulfilledCapture.excluding_isolated).
  scope :excluding_isolated_payments, -> { UnfulfilledCapture.excluding_isolated(self, :payment_id) }
  # Refunds on the sale of their own order: with a recorded fulfilling
  # payment only its refunds; otherwise every non-isolated refund.
  scope :on_sale, -> {
    excluding_isolated_payments.joins(:order).where("orders.fulfilled_by_payment_id IS NULL OR refunds.payment_id IS NULL " \
      "OR refunds.payment_id = orders.fulfilled_by_payment_id")
  }
  # Refunds from the payment that owns the sale (or from no payment: cash and
  # manual returns). A no-op unless another payment on the order has one.
  scope :owned_by_sale, -> { where("refunds.payment_id IS NULL OR hafapass_sale_owner_payment(refunds.payment_id)") }
  scope :excluding_repayment_fenced, -> { where("refunds.payment_id IS NULL OR NOT hafapass_fenced_payment(refunds.payment_id)") }
  belongs_to :requested_by, class_name: "User", optional: true
  belongs_to :repayment_operation, optional: true
  has_many :refund_items, dependent: :restrict_with_error
  has_many :refund_tickets, dependent: :restrict_with_error
  has_many :promoter_commission_entries, dependent: :restrict_with_error
  has_many :tickets, through: :refund_tickets

  enum :status, { pending: 0, succeeded: 1, failed: 2, cancelled: 3 }

  def organizer_ticket_selection?
    provider_payload["organizer_ticket_selection"] == true
  end

  def preserves_tickets?
    provider_payload["preserve_tickets"] == true
  end

  # A pro-rated pass refund for one cancelled included night:
  # { "event_id" => night id, "shares" => { "<pass ticket id>" => cents } }.
  def pass_night
    provider_payload["pass_night"].presence
  end

  def pass_night_shares
    pass_night&.fetch("shares", nil).to_h.transform_keys(&:to_i)
  end

  validates :provider, :idempotency_key, :currency, presence: true
  validates :idempotency_key, uniqueness: true
  validates :provider_refund_id, uniqueness: { scope: :provider }, allow_nil: true
  validates :amount_cents, numericality: { only_integer: true, greater_than: 0 }
  validates :currency, length: { is: 3 }

  after_save -> { Wallet::PassSync.tickets_changed(order.tickets.select(:id)) },
    if: -> { previously_new_record? || saved_change_to_status? }
  # A refund of a repayment operation carries its outcome to the operation
  # in the same transaction, whichever writer recorded it.
  after_save -> { Commerce::BuyerRepayment.record_outcome!(self) },
    if: -> { repayment_operation_id.present? && saved_change_to_status? && !pending? }
  # Flagged on save: the refund writers reload the row before their
  # transaction commits, which clears saved_change_to_status?.
  after_save -> { @resume_cancellation_runs = true }, if: -> { saved_change_to_status? && (succeeded? || failed? || cancelled?) }
  after_commit :resume_event_cancellation_refunds, if: -> { @resume_cancellation_runs }

  def historical_observation?
    provider_payload["historical_observation"] == true
  end

  # A pass order can have items in its own event's run and in each cancelled
  # included night's run.
  def resume_event_cancellation_refunds
    @resume_cancellation_runs = false
    EventCancellationRefundItem.resume_runs_for_order!(order_id)
  end

  attr_readonly :order_id, :payment_id, :requested_by_id, :provider, :idempotency_key, :amount_cents, :currency
end
