# frozen_string_literal: true

module MappableCoordinates
  extend ActiveSupport::Concern

  included do
    before_validation :normalize_coordinates

    validates :latitude, numericality: {
      greater_than_or_equal_to: -90,
      less_than_or_equal_to: 90
    }, allow_nil: true
    validates :longitude, numericality: {
      greater_than_or_equal_to: -180,
      less_than_or_equal_to: 180
    }, allow_nil: true
    validate :coordinates_pair_complete
  end

  def has_coordinates?
    latitude.present? && longitude.present?
  end

  private

  def normalize_coordinates
    self.latitude = nil if latitude.is_a?(String) && latitude.strip.empty?
    self.longitude = nil if longitude.is_a?(String) && longitude.strip.empty?
  end

  def coordinates_pair_complete
    return if latitude.present? == longitude.present?

    errors.add(:base, "Both latitude and longitude are required when setting map coordinates")
  end
end
