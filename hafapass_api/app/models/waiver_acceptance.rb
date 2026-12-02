# frozen_string_literal: true

class WaiverAcceptance < ApplicationRecord
  include AppendOnlyRecord

  SIGNING_METHODS = %w[checkout sign_later_link legacy_order].freeze

  belongs_to :order
  belongs_to :ticket, optional: true
  belongs_to :event_waiver
  belongs_to :waiver_signing_link, optional: true

  before_validation :normalize_fields

  validates :version, :content_digest, :accepted_at, presence: true
  validates :signing_method, inclusion: { in: SIGNING_METHODS }
  validates :holder_generation, numericality: { only_integer: true, greater_than_or_equal_to: 0 }
  validates :pass_admission_number, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validates :event_waiver_id, uniqueness: { scope: :order_id, conditions: -> { where(ticket_id: nil) } }, if: -> { ticket_id.nil? }
  validates :event_waiver_id, uniqueness: { scope: [:ticket_id, :holder_generation, :pass_admission_number] }, if: -> { ticket_id.present? }

  validates :participant_name, presence: true, length: { maximum: 120 }, if: -> { ticket_id.present? }
  validates :signed_name, presence: true, length: { maximum: 120 }, if: -> { ticket_id.present? }
  validates :guardian_name, presence: true, length: { maximum: 120 }, if: -> { ticket_id.present? && is_minor? }
  validates :guardian_signed_name, presence: true, length: { maximum: 120 }, if: -> { ticket_id.present? && is_minor? }
  validates :guardian_relationship, presence: true, length: { maximum: 80 }, if: -> { ticket_id.present? && is_minor? }
  validates :minor_age, numericality: { only_integer: true, greater_than_or_equal_to: 0, less_than_or_equal_to: 17 }, allow_nil: true
  validates :ip_address, length: { maximum: 128 }, allow_blank: true
  validates :user_agent, length: { maximum: 500 }, allow_blank: true
  validates :signing_link_recipient_email, length: { maximum: 254 }, allow_blank: true
  validate :ticket_belongs_to_order
  validate :signing_link_matches_ticket
  validate :minor_dob_is_under_18

  after_create :audit_acceptance

  def guardian_signed?
    is_minor? && guardian_signed_name.present?
  end

  def legacy_order_level?
    ticket_id.nil?
  end

  private

  def normalize_fields
    self.participant_name = participant_name.to_s.squish.presence if participant_name.present?
    self.signed_name = signed_name.to_s.squish.presence if signed_name.present?
    self.guardian_name = guardian_name.to_s.squish.presence if guardian_name.present?
    self.guardian_signed_name = guardian_signed_name.to_s.squish.presence if guardian_signed_name.present?
    self.guardian_relationship = guardian_relationship.to_s.squish.presence if guardian_relationship.present?
    self.signed_name = guardian_signed_name if is_minor? && signed_name.blank? && guardian_signed_name.present?
    self.ip_address = ip_address.to_s.strip.first(128).presence if ip_address.present?
    self.user_agent = user_agent.to_s.strip.first(500).presence if user_agent.present?
    self.signing_link_recipient_email = signing_link_recipient_email.to_s.strip.downcase.presence if signing_link_recipient_email.present?
    unless is_minor?
      self.minor_age = nil
      self.minor_date_of_birth = nil
      self.guardian_name = nil
      self.guardian_signed_name = nil
      self.guardian_relationship = nil
    end
  end

  def ticket_belongs_to_order
    return if ticket.nil? || order.nil? || ticket.order_id == order_id

    errors.add(:ticket, "must belong to the same order")
  end

  def signing_link_matches_ticket
    return if waiver_signing_link.nil?

    if ticket_id.present? && waiver_signing_link.ticket_id != ticket_id
      errors.add(:waiver_signing_link, "must belong to the same ticket")
    end
    if order_id.present? && waiver_signing_link.order_id != order_id
      errors.add(:waiver_signing_link, "must belong to the same order")
    end
    if waiver_signing_link.pass_admission_number != pass_admission_number
      errors.add(:waiver_signing_link, "must match the pass admission number")
    end
  end

  def minor_dob_is_under_18
    return if minor_date_of_birth.nil?

    ref_date = (accepted_at || Time.current).in_time_zone(order&.event&.timezone.presence || "Pacific/Guam").to_date
    if minor_date_of_birth > ref_date
      errors.add(:minor_date_of_birth, "cannot be in the future")
      return
    end
    eighteenth = minor_date_of_birth.advance(years: 18)
    errors.add(:minor_date_of_birth, "must be under 18 years old") if eighteenth <= ref_date
  end

  def audit_acceptance
    AuditLogger.record!(
      action: "waiver.accepted",
      auditable: self,
      event: order.event,
      source: "system",
      after_data: {
        event_waiver_id: event_waiver_id,
        ticket_id: ticket_id,
        waiver_signing_link_id: waiver_signing_link_id,
        version: version,
        content_digest: content_digest,
        accepted_at: accepted_at,
        signing_method: signing_method,
        is_minor: is_minor
      }.compact,
      deduplication_key: "waiver-acceptance/#{id}"
    )
  end
end
