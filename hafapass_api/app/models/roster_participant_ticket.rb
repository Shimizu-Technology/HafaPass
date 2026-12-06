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
end
