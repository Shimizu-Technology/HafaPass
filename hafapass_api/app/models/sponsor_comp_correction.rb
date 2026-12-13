# frozen_string_literal: true

class SponsorCompCorrection < ApplicationRecord
  belongs_to :sponsor_package
  belongs_to :inventory_allocation
  belongs_to :old_ticket, class_name: "Ticket"
  belongs_to :replacement_ticket, class_name: "Ticket"
  belongs_to :actor, class_name: "User"

  validates :request_key_digest, presence: true, length: { maximum: 64 }
  validates :request_digest, presence: true, length: { maximum: 64 }
end
