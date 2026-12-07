# frozen_string_literal: true

class VenueMapPreview < ApplicationRecord
  ALLOWED_CONTENT_TYPES = %w[image/jpeg image/png].freeze

  validates :lookup_key, presence: true, uniqueness: true
  validates :content_type, presence: true, inclusion: { in: ALLOWED_CONTENT_TYPES }
  validates :image_data, presence: true
  validates :byte_size, numericality: { only_integer: true, greater_than: 0 }
  validates :width, numericality: { only_integer: true, greater_than: 0 }
  validates :height, numericality: { only_integer: true, greater_than: 0 }
  validates :fetched_at, presence: true
  validates :expires_at, presence: true

  def fresh?(at = Time.current)
    expires_at.present? && expires_at > at
  end
end
