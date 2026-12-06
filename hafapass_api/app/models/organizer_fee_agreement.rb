# frozen_string_literal: true

# An event's organizer-paid fee terms: the cash box-office ticket fee and any
# agreed assisted event days. Off by default. A draft charges nothing; only an
# active agreement does, and activation needs written organizer assent, the
# approved terms revision, the covered sales period and a separate activation
# approval (OrganizerFees::AgreementManager). Once active it is frozen, here
# and in the database (OrganizerFeeIntegrity), so a later settings change can
# never restate covered sales or finalized statements; corrections are audited
# organizer fee entries.
class OrganizerFeeAgreement < ApplicationRecord
  LINES = %w[cash_ticket_fee assisted_day].freeze
  # The terms an organizer assents to; changing one on a draft clears the
  # recorded assent (OrganizerFees::AgreementManager).
  TERMS = %w[cash_ticket_fee_cents assisted_day_rate_cents assisted_days invoice_due_days terms_revision
    covered_sales_starts_at covered_sales_ends_at].freeze

  belongs_to :organization
  belongs_to :event
  belongs_to :created_by_user, class_name: "User", optional: true
  belongs_to :assent_recorded_by_user, class_name: "User", optional: true
  belongs_to :activation_approved_by_user, class_name: "User", optional: true
  has_many :organizer_fee_entries, dependent: :restrict_with_error
  has_many :organizer_fee_unit_reconciliations, dependent: :restrict_with_error

  enum :status, { draft: 0, active: 1 }, prefix: true

  validates :cash_ticket_fee_cents, numericality: { only_integer: true, in: 0..10_000 }
  validates :assisted_day_rate_cents, numericality: { only_integer: true, in: 0..1_000_000 }
  validates :invoice_due_days, numericality: { only_integer: true, in: 1..90 }
  validate :event_matches_organization
  validate :covered_period_order

  before_update :prevent_active_mutation
  before_destroy :prevent_active_destruction

  # Agreed event days, unique and in date order.
  def assisted_dates
    Array(assisted_days).compact.uniq.sort
  end

  # Fingerprint of the terms and the assent on record. Activation names the
  # revision the approver reviewed, so a draft changed since is not activated.
  def revision
    values = TERMS.map { |name| name == "assisted_days" ? assisted_dates.map(&:iso8601) : public_send(name)&.as_json } +
      [organizer_assent_at&.as_json, organizer_assent_reference]
    Digest::SHA256.hexdigest(values.to_json).first(16)
  end

  def covers?(time)
    time.present? && covered_sales_starts_at.present? && covered_sales_ends_at.present? &&
      time >= covered_sales_starts_at && time < covered_sales_ends_at
  end

  # Charging is allowed only for an active agreement on an event of the same
  # organization. Everything else charges nothing.
  def chargeable_for?(target_event)
    status_active? && target_event.present? && event_id == target_event.id &&
      organization_id == target_event.organization_id
  end

  private

  def event_matches_organization
    return if event.nil? || event.organization_id == organization_id

    errors.add(:event, "must belong to the same organization")
  end

  def covered_period_order
    return unless covered_sales_starts_at && covered_sales_ends_at
    return if covered_sales_starts_at < covered_sales_ends_at

    errors.add(:covered_sales_ends_at, "must be after the start of the covered sales period")
  end

  def prevent_active_mutation
    return unless status_was == "active"

    errors.add(:base, "An active organizer fee agreement cannot be changed; record an audited correction")
    throw(:abort)
  end

  def prevent_active_destruction
    return unless status_active?

    errors.add(:base, "An active organizer fee agreement cannot be deleted")
    throw(:abort)
  end
end
