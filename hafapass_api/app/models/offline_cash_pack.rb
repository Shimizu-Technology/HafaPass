# frozen_string_literal: true

class OfflineCashPack < ApplicationRecord
  belongs_to :event
  belongs_to :seller, class_name: "User"

  scope :open, -> { where(closed_at: nil) }

  # Expiry constrains when cash can be taken. The same signed pack remains
  # usable as evidence for a later upload or authenticated shift close.
  def signed_token
    self.class.verifier.generate(signed_snapshot, purpose: "offline_cash_pack")
  end

  def signed_snapshot
    attributes.slice("id", "event_id", "seller_id", "device_id", "sales_location")
      .merge("opens_at" => opens_at.iso8601(6), "expires_at" => expires_at.iso8601(6),
        "lines" => lines.map { |line| line.except("remaining") })
  end

  def self.verifier
    Rails.application.message_verifier("box_office_offline_cash")
  end

  def as_door_pack
    {
      id: id, token: signed_token, event_id: event_id, event_title: event.title,
      seller_id: seller_id, device_id: device_id, sales_location: sales_location,
      opens_at: opens_at, expires_at: expires_at, server_now: Time.current,
      items: lines.group_by { |line| line.fetch("ticket_type_id") }.map do |type_id, draws|
        {
          ticket_type_id: type_id, name: draws.first.fetch("name"),
          unit_price_cents: draws.first.fetch("unit_price_cents"),
          max_per_order: draws.first["max_per_order"],
          remaining: draws.sum { |line| line.fetch("remaining") }
        }
      end
    }
  end
end
