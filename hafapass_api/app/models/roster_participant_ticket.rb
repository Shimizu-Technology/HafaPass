# frozen_string_literal: true

class RosterParticipantTicket < ApplicationRecord
  ISSUANCE_KINDS = %w[bulk_import manual_pre_event manual_door].freeze
  EMAIL_INTENTS = %w[held no_email].freeze
  CONFIRMATION_STATES = %w[held no_email released erased].freeze
  STATUSES = %w[active voided erased].freeze

  belongs_to :organization
  belongs_to :event
  belongs_to :roster_participant, optional: true
  belongs_to :order
  belongs_to :ticket
  belongs_to :inventory_allocation
  belongs_to :roster_commit_run, optional: true
  belongs_to :roster_manual_request, optional: true
  belongs_to :confirmation_released_by, class_name: "User", optional: true
  belongs_to :last_corrected_by, class_name: "User", optional: true
  belongs_to :active_message_delivery, class_name: "MessageDelivery", optional: true
  has_many :message_deliveries, dependent: :restrict_with_error

  validates :issuance_kind, inclusion: { in: ISSUANCE_KINDS }
  validates :email_intent, inclusion: { in: EMAIL_INTENTS }
  validates :confirmation_state, inclusion: { in: CONFIRMATION_STATES }
  validates :status, inclusion: { in: STATUSES }

  scope :active, -> { where(status: "active") }

  def confirmation_held?
    confirmation_state == "held"
  end

  def confirmation_released?
    confirmation_state == "released"
  end

  def no_email?
    email_intent == "no_email" || confirmation_state == "no_email"
  end

  def erased?
    status == "erased" || confirmation_state == "erased" || erased_at.present?
  end

  def voided?
    status == "voided" || voided_at.present?
  end

  def active_status?
    status == "active" && !erased? && !voided?
  end
end
