# frozen_string_literal: true

class CheckoutWaitingRoomEntry < ApplicationRecord
  belongs_to :checkout_waiting_room, inverse_of: :entries
  belongs_to :order, optional: true

  scope :waiting, -> { where(admitted_at: nil, retired_at: nil) }

  def available_admission?(at = Time.current)
    expires_at && expires_at > at && consumed_at.nil? && retired_at.nil?
  end
end
