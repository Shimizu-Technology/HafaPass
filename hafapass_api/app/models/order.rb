class Order < ApplicationRecord
  attr_accessor :skip_allocation_stock_increment, :correction_pass_basis, :correction_pass_child_slots
  ONLINE_DOOR_CARD_METHODS = %w[door_card_link door_card_keyed].freeze
  AGE_ACKNOWLEDGEMENT_STATUSES = %w[acknowledged not_collected exempt].freeze
  ROSTER_SOURCES = %w[roster_import roster_manual].freeze
  # Reports show both in the one "Comp / guest list" channel, keyed guest_list.
  COMP_SOURCES = %w[guest_list sponsor_comp sponsor_claim].freeze

  def online_door_card?
    ONLINE_DOOR_CARD_METHODS.include?(payment_method)
  end

  def roster_order?
    ROSTER_SOURCES.include?(source.to_s)
  end

  def roster_placeholder_email?
    MessageDelivery.roster_placeholder_email?(buyer_email)
  end

  def public_buyer_email
    roster_placeholder_email? ? nil : buyer_email
  end

  def roster_no_email?
    roster_order? && (roster_placeholder_email? || roster_participant_ticket&.no_email? == true)
  end

  # Fails closed: any roster order with a real email stays held until a1.03
  # explicitly marks its durable RosterParticipantTicket as confirmation_state="released".
  # Purging staging previews/rows never clears this state and never unlocks generic sending.
  def roster_confirmation_held?
    return false unless roster_order?
    return false if roster_no_email?

    roster_participant_ticket&.confirmation_released? != true
  end

  def roster_generic_recovery_blocked?
    return true if MessageDelivery.placeholder_email?(buyer_email)
    return false unless roster_order?
    return true if roster_no_email?

    pt = roster_participant_ticket
    return true unless pt&.confirmation_released? && pt.active_status?

    false
  end

  after_create :audit_buyer_agreement

  def audit_buyer_agreement
    return unless buyer_terms_version.present? && buyer_terms_digest.present? && buyer_terms_accepted_at.present?

    AuditLogger.record!(action: "order.agreement_accepted", auditable: self, event: event, source: "system",
      after_data: { policy_version: buyer_terms_version, policy_digest: buyer_terms_digest, accepted_at: buyer_terms_accepted_at },
      deduplication_key: "order-agreement/#{id}")
  end
  private :audit_buyer_agreement

  attr_readonly :checkout_key_digest, :checkout_request_digest, :checkout_recovery_expires_at,
    :processing_fee_bearer_snapshot

  has_one :live_money_proof_authorization, dependent: :restrict_with_error
  belongs_to :user, optional: true
  belongs_to :sold_by, class_name: "User", optional: true
  belongs_to :event
  belongs_to :promo_code, optional: true
  has_many :order_items, dependent: :restrict_with_error
  has_many :fee_components, dependent: :restrict_with_error
  has_many :inventory_holds, dependent: :restrict_with_error
  has_many :payments, dependent: :restrict_with_error
  has_many :refunds, dependent: :restrict_with_error
  has_many :tickets, dependent: :restrict_with_error
  has_many :event_change_responses, dependent: :restrict_with_error
  has_many :disputes, dependent: :restrict_with_error
  has_many :message_deliveries, dependent: :restrict_with_error
  has_many :support_notes, dependent: :restrict_with_error
  has_one :promo_redemption, dependent: :restrict_with_error
  has_many :reconciliation_exceptions, dependent: :restrict_with_error
  has_many :card_present_payment_attempts, dependent: :restrict_with_error
  has_many :catalog_item_holds, dependent: :restrict_with_error
  has_many :registration_responses, dependent: :restrict_with_error
  has_many :waiver_acceptances, dependent: :restrict_with_error
  has_many :waiver_signing_links, dependent: :restrict_with_error
  has_one :referral_attribution, dependent: :restrict_with_error
  has_many :promoter_commission_entries, dependent: :restrict_with_error
  has_one :waitlist_offer, dependent: :restrict_with_error
  has_one :acquisition_attribution, dependent: :restrict_with_error
  has_many :marketplace_funnel_events, dependent: :restrict_with_error
  has_one :seat_hold_session, dependent: :restrict_with_error
  has_many :unfulfilled_captures, dependent: :restrict_with_error
  has_one :roster_participant_ticket, dependent: :restrict_with_error
  belongs_to :sponsor_claim, optional: true
  # Set once by the completion transaction; the database rejects another
  # order's payment, a classified payment and any later change.
  belongs_to :fulfilled_by_payment, class_name: "Payment", optional: true

  enum :status, { pending: 0, completed: 1, refunded: 2, cancelled: 3, partially_refunded: 4, expired: 5 }
  enum :fee_policy_snapshot, { buyer_pays: 0, organizer_absorbs: 1, split_fees: 2 }, prefix: :fee

  # Production finance counts real money only: orders paid in Stripe test
  # mode (admin QA) are left out of revenue, analytics and exports. Free,
  # cash and box-office orders stay. Outside production nothing is excluded.
  scope :excluding_test_payments, -> {
    if Rails.env.production?
      live_capture = Payment.live_or_legacy_capture.select(:order_id)
      nonlive_stripe = Payment.nonlive_stripe.select(:order_id)
      where.not(id: nonlive_stripe).or(where(id: live_capture))
    else
      all
    end
  }

  def test_payment?
    payments.any? { |payment| payment.provider == "stripe" && payment.provider_environment == "test" }
  end

  validates :locale, inclusion: { in: AppLocale::SUPPORTED }
  validates :buyer_email, presence: true
  validates :marketing_opt_in, inclusion: { in: [true, false] }
  validates :buyer_name, presence: true
  validates :currency, presence: true, length: { is: 3 }
  validates :subtotal_cents, :service_fee_cents, :discount_cents, :total_cents, :refund_amount_cents,
    :organizer_fee_cents, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :buyer_fee_percent_snapshot, numericality: { only_integer: true, in: 0..100 }
  # NULL is a legacy order created before the bearer was snapshotted; it keeps
  # the legacy rule that actual processing is deducted from organizer proceeds.
  validates :processing_fee_bearer_snapshot, inclusion: { in: SiteSetting::PROCESSING_FEE_BEARERS }, allow_nil: true
  validates :sales_location, length: { maximum: Event::MAX_BOX_OFFICE_LOCATION_LENGTH }, allow_nil: true
  validates :age_acknowledgement_status, inclusion: { in: AGE_ACKNOWLEDGEMENT_STATUSES }, allow_nil: true
  validate :age_acknowledgement_consistency
  validate :financial_components_balance

  before_validation :assign_reference, on: :create
  after_update -> { Wallet::PassSync.tickets_changed(tickets.select(:id)) }, if: :saved_change_to_status?
  after_update_commit :restore_marketing_opt_in, if: -> { saved_change_to_status? && completed? && marketing_opt_in? }

  def restore_marketing_opt_in
    event.organization.with_lock do
      return unless MarketingConsent.latest_order(organization: event.organization, email: buyer_email)&.id == id

      MarketingUnsubscribe.where(organization_id: event.organization_id,
        email: buyer_email.to_s.strip.downcase).where("unsubscribed_at < ?", created_at).delete_all
    end
  end

  def guest_access_valid?(version:, at: Time.current)
    user_id.nil? && guest_access_revoked_at.nil? && guest_access_expires_at.present? &&
      guest_access_expires_at > at &&
      ActiveSupport::SecurityUtils.secure_compare(guest_access_version.to_s, version.to_s)
  end

  # A dispute on the payment that fulfilled the order blocks admission. One on
  # any other payment (a payment-scope never-fulfilled capture, or a second
  # payment not classified yet) never touches the sale: ownership is
  # positive (A1-R1 review finding 1). A legacy order with no fulfilling
  # payment keeps the conservative order-wide rule.
  def ticket_access_blocked?
    candidates = disputes.loaded? ? disputes.select { |dispute| dispute.open? || dispute.lost? } :
      disputes.where(status: [:open, :lost]).to_a
    return false if candidates.empty?
    return true if fulfilled_by_payment_id.nil?

    candidates.any? { |dispute| dispute.payment_id.nil? || dispute.payment_id == fulfilled_by_payment_id }
  end

  # Payment-scope never-fulfilled captures on this order. Their refunds and
  # disputes are kept out of the sale's balances, limits and admission.
  def isolated_payment_ids
    return [] if fulfilled_by_payment_id.nil?

    UnfulfilledCapture.payment_scope.where(order_id: id).pluck(:payment_id)
  end

  def buyer_status
    return "disputed" if ticket_access_blocked?
    return "refunded" if refunded?
    return "partially_refunded" if partially_refunded?
    return "cancelled_event" if event.cancelled?
    return "cancelled" if cancelled?

    "paid"
  end

  def full_refund_pending?
    return false unless total_cents.positive?

    reserved = sale_refunds(%w[pending succeeded])
    reserved.any? { |refund| refund.pending? && !refund.organizer_ticket_selection? && !refund.preserves_tickets? } &&
      reserved.sum(&:amount_cents) >= total_cents
  end

  # payment_mode lets bulk callers (scanner manifests) read the setting once.
  def ticket_fulfilled?(payment_mode: nil)
    return false unless completed? || partially_refunded?
    # A never-fulfilled order can be partially refunded, but never admits.
    return false if never_fulfilled?
    return true unless Rails.env.production? && total_cents.positive?

    # A partially refunded order may have already returned the entire payment
    # while other tickets (for example free tickets in the same cart) still
    # belong to the buyer. Enforce the original capture requirements.
    capture_statuses = partially_refunded? ? %w[succeeded partially_refunded refunded] : %w[succeeded partially_refunded]
    captured = payments.loaded? ? payments.select { |payment| capture_statuses.include?(payment.status) } :
      payments.where(status: capture_statuses).to_a
    # Stripe test-mode tickets admit people only while the platform itself is
    # in test mode (production QA). Once payments are live they stop working.
    admissible_environments = (payment_mode || SiteSetting.instance.payment_mode) == "test" ? %w[live test] : %w[live]
    captured.any? do |payment|
      payment.amount_cents >= total_cents && payment.currency == currency && payment.provider_payment_id.present? &&
        (payment.provider != "stripe" || (admissible_environments.include?(payment.provider_environment) &&
          payment.provider_platform_account_id.present?)) &&
        !payment.provider_payment_id.start_with?("sim_") && payment.provider_payload.to_h["simulated"] != true
    end
  end

  # Derived by the database from the order's first order-scope
  # UnfulfilledCapture; no issued ticket can exist alongside it.
  def never_fulfilled?
    never_fulfilled_at.present?
  end

  def ticket_record_available?
    completed? || partially_refunded? || refunded? || cancelled?
  end

  def receipt_available?
    ticket_record_available? && (completed_at.present? ||
      payments.any? { |payment| payment.succeeded? || payment.partially_refunded? || payment.refunded? })
  end

  def payment_environment
    entries = payments.to_a
    payment = entries.select { |entry| entry.succeeded? || entry.partially_refunded? || entry.refunded? }.max_by(&:id) ||
      entries.max_by(&:id)
    return if payment.nil?

    return "simulated" if payment.provider_environment == "simulate" ||
      payment.provider_payload.to_h["simulated"] == true || payment.provider_payment_id.to_s.start_with?("sim_")
    return "test" if payment.provider_payload.to_h["livemode"] == false

    payment.provider_environment
  end

  def gross_cents
    subtotal_cents
  end

  def refunded_cents
    sale_refunds(%w[succeeded]).sum(&:amount_cents)
  end

  def net_cents
    total_cents - refunded_cents
  end

  def platform_bears_processing?
    processing_fee_bearer_snapshot == "platform"
  end

  def fee_cents
    fee_components.sum(:amount_cents)
  end

  def organizer_proceeds_cents
    order_items.sum(:organizer_proceeds_cents) - refunded_organizer_proceeds_cents
  end

  def refundable_cents
    committed_refunds = sale_refunds(%w[pending succeeded]).sum(&:amount_cents)
    [total_cents - committed_refunds, 0].max
  end

  # Refunds against the sale. With a recorded fulfilling payment, only its
  # refunds (and legacy rows with no payment): another payment's refund
  # returned that payment's money, never the sale's. Without one, every
  # refund counts, which keeps the sale's remaining balance conservative.
  def sale_refunds(statuses)
    list = refunds.loaded? ? refunds.select { |refund| statuses.include?(refund.status) } : refunds.where(status: statuses).to_a
    return list if fulfilled_by_payment_id.nil?

    list.select { |refund| refund.payment_id.nil? || refund.payment_id == fulfilled_by_payment_id }
  end

  private

  def assign_reference
    self.reference ||= loop do
      candidate = "HP-#{SecureRandom.alphanumeric(10).upcase}"
      break candidate unless Order.exists?(reference: candidate)
    end
  end

  def age_acknowledgement_consistency
    if age_acknowledgement_status == "acknowledged"
      errors.add(:age_acknowledged_at, "must be present when age acknowledgement is acknowledged") if age_acknowledged_at.nil?
    elsif age_acknowledged_at.present?
      errors.add(:age_acknowledged_at, "must be blank unless age acknowledgement is acknowledged")
    end

    errors.add(:age_acknowledgement_scope, "must be an array") unless age_acknowledgement_scope.is_a?(Array)
  end

  def financial_components_balance
    return if [subtotal_cents, service_fee_cents, discount_cents, total_cents, refund_amount_cents].any?(&:nil?)

    expected_total = [subtotal_cents + service_fee_cents - discount_cents, 0].max
    errors.add(:total_cents, "must equal subtotal plus fees minus discount") unless total_cents == expected_total
    errors.add(:refund_amount_cents, "cannot exceed total") if refund_amount_cents > total_cents
  end

  def refunded_organizer_proceeds_cents
    RefundItem.joins(:refund)
      .where(refunds: { order_id: id, status: Refund.statuses[:succeeded] })
      .sum(:organizer_proceeds_cents)
  end
end
