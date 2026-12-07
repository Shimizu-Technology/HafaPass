# frozen_string_literal: true

class MarketplaceFunnelEvent < ApplicationRecord
  belongs_to :event
  belongs_to :distribution_link, optional: true
  belongs_to :event_referral, optional: true
  belongs_to :promoter, optional: true
  belongs_to :order, optional: true
  enum :stage, { landing: 0, event_view: 1, checkout_started: 2, purchase: 3 }
  validates :visitor_hash, :occurred_at, presence: true
  validates :event_local_date, presence: true, if: -> { promoter_id.present? && landing? }
  validates :source, :medium, :campaign, length: { maximum: 255 }, allow_blank: true
  validates :source, :medium, :campaign, format: { with: /\A[a-zA-Z0-9._-]+\z/ }, allow_blank: true
  validate :promoter_attribution_consistent, if: -> { promoter_id.present? }

  private

  def promoter_attribution_consistent
    if distribution_link_id.present? || event_referral_id.present?
      errors.add(:base, "Promoter landing cannot combine distribution or fan referral attribution")
    end
    if promoter && event_id.present? && promoter.event_id != event_id
      errors.add(:promoter, "must belong to the same event")
    end
  end
end
