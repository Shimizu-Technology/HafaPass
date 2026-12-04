# frozen_string_literal: true

class DoorIdPrompt < ApplicationRecord
  belongs_to :event
  belongs_to :scanner_device
  belongs_to :ticket
  belongs_to :admission_action, optional: true

  scope :unconsumed, -> { where(consumed_at: nil) }
end
