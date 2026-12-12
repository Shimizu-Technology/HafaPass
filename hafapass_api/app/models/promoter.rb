# frozen_string_literal: true

class Promoter < ApplicationRecord
  include OperationalAuditable

  CATEGORIES = %w[bar gym business promoter other].freeze

  audits_operations :promoter,
    fields: %w[event_id category commission_bps active],
    observe: %w[name code email]

  belongs_to :event
  has_many :referral_attributions, dependent: :restrict_with_error
  has_many :promoter_commission_entries, dependent: :restrict_with_error
  has_many :marketplace_funnel_events, dependent: :nullify
  has_many :partner_stats_links, dependent: :restrict_with_error

  validates :name, :code, presence: true
  validates :code, uniqueness: { scope: :event_id }, format: { with: /\A[A-Z0-9_-]+\z/ }
  validates :email, format: { with: URI::MailTo::EMAIL_REGEXP }, allow_blank: true
  validates :category, inclusion: { in: CATEGORIES }, allow_nil: true
  validates :commission_bps, numericality: { only_integer: true, in: 0..10_000 }

  before_validation :normalize_fields

  def commission_for(cents)
    (cents.to_i * commission_bps / 10_000.0).round
  end

  private

  def normalize_fields
    self.code = code.to_s.strip.upcase
    self.email = email.to_s.strip.downcase.presence
    self.category = category.to_s.strip.downcase.presence
  end
end
