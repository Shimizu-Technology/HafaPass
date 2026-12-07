# frozen_string_literal: true

class SponsorPackageLine < ApplicationRecord
  include OperationalAuditable

  belongs_to :sponsor_package, inverse_of: :lines
  belongs_to :event
  belongs_to :ticket_type
  belongs_to :inventory_allocation

  delegate :organization, to: :sponsor_package

  validates :per_type_cap, numericality: { only_integer: true, in: 1..2_147_483_647 }, allow_nil: true

  audits_operations :sponsor_package_line, fields: %w[sponsor_package_id event_id ticket_type_id inventory_allocation_id per_type_cap]
end
