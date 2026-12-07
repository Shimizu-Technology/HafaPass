# frozen_string_literal: true

class OfflineCashPack < ApplicationRecord
  CURRENT_PACK_VERSION = 2
  MAX_HANDOFF_ENTRIES = 10_000
  HANDOFF_DIGEST_SHAPE = /\A[0-9a-f]{64}\z/

  belongs_to :event
  belongs_to :seller, class_name: "User"

  scope :open, -> { where(closed_at: nil) }

  validates :pack_version, numericality: { only_integer: true, greater_than_or_equal_to: 1 }

  def legacy_v1?
    pack_version.to_i <= 1
  end

  # v2 moves the mutable per-line `remaining` out of the signed envelope. v1
  # continues to validate exactly against its old snapshot so outstanding packs
  # keep working after rollout.
  def signed_token
    self.class.verifier.generate(signed_snapshot, purpose: "offline_cash_pack")
  end

  def signed_snapshot
    base = attributes.slice("id", "event_id", "seller_id", "device_id", "sales_location")
      .merge("opens_at" => opens_at.iso8601(6), "expires_at" => expires_at.iso8601(6))
    if legacy_v1?
      base.merge("lines" => lines.map { |line| line.except("remaining") })
    else
      base.merge(
        "pack_version" => pack_version,
        "lines" => lines.map { |line| line.slice("ticket_type_id", "allocation_id", "unit_price_cents", "quantity", "name", "max_per_order", "min_age", "rule_version") }
      )
    end
  end

  def self.verifier
    Rails.application.message_verifier("box_office_offline_cash")
  end

  def handoff_confirmed?
    handoff_confirmed_at.present?
  end

  # Returns true until the cashier handoff lands or the server-side expiry
  # passes. Legacy `close_offline_pack` and manager `void!` alone cannot clear
  # the fence (`design-p1.md:122` — "Legacy closes or manager voids alone
  # cannot assert this handshake"). Only the authenticated handoff writes
  # `handoff_confirmed_at`.
  def blocks_tightening?(now: Time.current)
    return false if handoff_confirmed?

    expires_at > now
  end

  def as_door_pack
    {
      id: id, token: signed_token, event_id: event_id, event_title: event.title,
      seller_id: seller_id, device_id: device_id, sales_location: sales_location,
      pack_version: pack_version,
      opens_at: opens_at, expires_at: expires_at, server_now: Time.current,
      handoff_confirmed_at: handoff_confirmed_at,
      items: lines.group_by { |line| line.fetch("ticket_type_id") }.map do |type_id, draws|
        {
          ticket_type_id: type_id, name: draws.first.fetch("name"),
          unit_price_cents: draws.first.fetch("unit_price_cents"),
          max_per_order: draws.first["max_per_order"],
          min_age: draws.first["min_age"],
          rule_version: draws.first["rule_version"],
          remaining: draws.sum { |line| line.fetch("remaining") }
        }
      end
    }
  end
end
