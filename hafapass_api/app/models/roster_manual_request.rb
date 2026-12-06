# frozen_string_literal: true

class RosterManualRequest < ApplicationRecord
  CHANNELS = %w[pre_event door].freeze
  STATUSES = %w[pending issued already_issued failed erased].freeze

  belongs_to :organization
  belongs_to :event
  belongs_to :roster_event_configuration
  belongs_to :inventory_allocation
  belongs_to :requested_by, class_name: "User"
  belongs_to :roster_participant, optional: true
  belongs_to :order, optional: true
  belongs_to :ticket, optional: true

  validates :channel, inclusion: { in: CHANNELS }
  validates :status, inclusion: { in: STATUSES }
  validates :idempotency_key_digest, :request_digest, presence: true, length: { is: 64 }

  def terminal?
    %w[issued already_issued failed erased].include?(status)
  end

  def erased?
    status == "erased" || erased_at.present?
  end
end
