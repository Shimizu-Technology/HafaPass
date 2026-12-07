# frozen_string_literal: true

class SponsorPackage < ApplicationRecord
  include OperationalAuditable

  belongs_to :organization
  belongs_to :sponsor
  belongs_to :event, optional: true
  belongs_to :event_series, optional: true
  has_many :lines, class_name: "SponsorPackageLine", dependent: :restrict_with_error, inverse_of: :sponsor_package
  has_many :message_deliveries, dependent: :restrict_with_error
  has_many :sponsor_claim_links, dependent: :restrict_with_error
  has_many :sponsor_claims, dependent: :restrict_with_error

  enum :state, { draft: 0, open: 1, closed: 2 }, validate: true

  normalizes :name, with: ->(value) { value.strip }
  validates :name, presence: true, length: { maximum: 160 }
  validates :claim_deadline_at, presence: true
  validates :per_claim_cap, numericality: { only_integer: true, in: 1..2_147_483_647 }, allow_nil: true
  validate :validate_scope

  audits_operations :sponsor_package, fields: %w[sponsor_id organization_id event_id event_series_id state claim_deadline_at per_claim_cap closed_at],
    observe: %w[name]

  def accepts_assignments?(at: Time.current)
    open? && claim_deadline_at > at
  end

  def cutoff?(at: Time.current)
    closed? || claim_deadline_at <= at
  end

  def selling_events
    event_id ? organization.events.where(id: event_id) : event_series.events.where(organization_id: organization_id)
  end

  private

  def validate_scope
    if event_id.present? == event_series_id.present?
      errors.add(:base, "Select one event or one series.")
    end
    unless [sponsor, event, event_series].compact.all? { |record| record.organization_id == organization_id }
      errors.add(:base, "The sponsor and selling scope must belong to this organization.")
    end
  end
end
