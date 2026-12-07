# frozen_string_literal: true

class Sponsor < ApplicationRecord
  include OperationalAuditable

  belongs_to :organization
  has_many :sponsor_packages, dependent: :restrict_with_error

  normalizes :name, with: ->(value) { value.strip }
  normalizes :contact_email, with: ->(value) { value.strip.presence }
  validates :name, presence: true, length: { maximum: 160 }
  validates :contact_name, :agreement_reference, length: { maximum: 160 }
  validates :contact_email, length: { maximum: 255 }, format: { with: URI::MailTo::EMAIL_REGEXP }, allow_nil: true
  validates :contact_phone, length: { maximum: 40 }
  validates :tier, length: { maximum: 80 }

  audits_operations :sponsor, fields: %w[organization_id archived_at],
    observe: %w[name contact_name contact_email contact_phone tier agreement_reference]
end
