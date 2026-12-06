# frozen_string_literal: true

class RosterParticipant < ApplicationRecord
  EMAIL_DELIVERY_INTENTS = %w[held no_email erased].freeze
  ISSUANCE_STATUSES = %w[issued voided erased].freeze
  SOURCE_CHANNELS = %w[bulk_import manual_pre_event manual_door].freeze
  CONTACT_HOLD_STATES = RosterImportRow::CONTACT_HOLD_STATES

  belongs_to :organization
  belongs_to :event
  belongs_to :active_order, class_name: "Order", optional: true
  belongs_to :active_ticket, class_name: "Ticket", optional: true
  belongs_to :erased_by_privacy_request, class_name: "PrivacyRequest", optional: true

  has_many :aliases, class_name: "RosterParticipantAlias", dependent: :restrict_with_error
  has_many :participant_tickets, class_name: "RosterParticipantTicket", dependent: :nullify
  has_many :commit_run_items, class_name: "RosterCommitRunItem", dependent: :nullify
  has_many :manual_requests, class_name: "RosterManualRequest", dependent: :nullify

  encrypts :display_name
  encrypts :academy
  encrypts :division
  encrypts :asjjf_member_id
  encrypts :asjjf_gi_registration_number
  encrypts :asjjf_no_gi_registration_number
  encrypts :contact_email

  validates :email_delivery_intent, inclusion: { in: EMAIL_DELIVERY_INTENTS }
  validates :issuance_status, inclusion: { in: ISSUANCE_STATUSES }
  validates :source_channel, inclusion: { in: SOURCE_CHANNELS }
  validates :contact_hold_state, inclusion: { in: CONTACT_HOLD_STATES }
  validates :contact_hold_digest, length: { is: 64 }, allow_nil: true

  scope :unarchived, -> { where(retention_anonymized_at: nil) }
  scope :active_issued, -> { where(issuance_status: "issued") }

  def issued?
    issuance_status == "issued"
  end

  def voided?
    issuance_status == "voided"
  end

  def erased?
    issuance_status == "erased" || erased_at.present?
  end

  def effective_admitted_at
    admitted_at || active_ticket&.first_admitted_at || active_ticket&.checked_in_at
  end

  def admitted?
    effective_admitted_at.present?
  end
end
