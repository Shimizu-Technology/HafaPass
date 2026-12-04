# frozen_string_literal: true

class GuestOrderAccess
  PURPOSE = "guest_order_access"
  LIFETIME = 30.days
  AFTER_EVENT = 7.days
  INITIAL_VERSION = 1

  ChallengeCredential = Data.define(:order_id, :version, :expires_at) do
    def valid_for?(order)
      order && order.id == order_id && order.retention_anonymized_at.nil? && expires_at.future? &&
        order.guest_access_valid?(version: version)
    end
  end

  class << self
    # Links from confirmation and event emails must still open on event day,
    # even for an event months away: at least 30 days, and until a week after
    # the event ends.
    def default_expires_at(order, from: Time.current)
      event_end = order.event&.ends_at || order.event&.starts_at
      [from + LIFETIME, event_end && (event_end + AFTER_EVENT)].compact.max
    end

    # A new link never shortens the order's access window, so issuing one
    # cannot expire links the buyer already holds.
    def issue!(order, expires_at: nil, rotate: false)
      expires_at ||= default_expires_at(order)
      order.with_lock do
        order.increment!(:guest_access_version) if rotate
        attributes = { guest_access_expires_at: [order.guest_access_expires_at, expires_at].compact.max }
        attributes[:guest_access_revoked_at] = nil if rotate
        order.update!(attributes)
      end

      SignedCredential.issue(
        namespace: PURPOSE,
        payload: { order_id: order.id, version: order.guest_access_version },
        expires_at: expires_at
      )
    end

    # Read-only credential builder for render paths that must not lock or update
    # the order row (e.g., MessageDeliveryJob rendering a recovery email after
    # OrderRecoveryRequestJob already issued/extended guest access under the
    # order lock). A concurrent revocation or anonymization simply makes the
    # emailed link invalid when opened (fails closed).
    def credential_for(order)
      return nil unless order.user_id.nil? && order.guest_access_revoked_at.nil? && order.guest_access_expires_at.present?

      SignedCredential.issue(
        namespace: PURPOSE,
        payload: { order_id: order.id, version: order.guest_access_version },
        expires_at: order.guest_access_expires_at
      )
    end

    def find(token, lock: nil)
      payload = SignedCredential.verify(namespace: PURPOSE, token: token)
      return if payload.blank?

      scope = lock ? Order.lock(lock) : Order
      order = scope.find_by(id: payload["order_id"] || payload[:order_id])
      version = payload["version"] || payload[:version]
      return unless order&.guest_access_valid?(version: version)

      order
    end

    def challenge_credential(token)
      payload, expires_at = SignedCredential.verify_with_expiry(namespace: PURPOSE, token: token)
      return unless payload.is_a?(Hash) && payload["order_id"].is_a?(Integer) && payload["version"].is_a?(Integer)

      ChallengeCredential.new(order_id: payload.fetch("order_id"), version: payload.fetch("version"), expires_at: expires_at)
    end

    def revoke!(order)
      order.with_lock do
        order.update!(
          guest_access_version: order.guest_access_version + 1,
          guest_access_revoked_at: Time.current
        )
      end
    end
  end
end
