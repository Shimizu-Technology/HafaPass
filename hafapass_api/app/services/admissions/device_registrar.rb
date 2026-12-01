# frozen_string_literal: true

module Admissions
  class DeviceRegistrar
    class RegistrationError < StandardError; end

    MAX_AUTHORIZATION = 24.hours
    EVENT_GRACE = 12.hours

    def self.call(**)
      new(**).call
    end

    def initialize(event:, user:, identifier:, name:, request: nil)
      @event = event
      @user = user
      @identifier = identifier.to_s.strip
      @name = name.to_s.strip
      @request = request
    end

    def call
      raise RegistrationError, "Device identifier is required" if identifier.blank?
      raise RegistrationError, "Device name is required" if name.blank?
      unless OrganizationAuthorization.allowed?(user: user, organization: event.organization, permission: :scan, event: event)
        raise RegistrationError, "You are not assigned to scan this event"
      end

      expires_at = authorization_expiration
      raise RegistrationError, "Scanner authorization has expired" unless expires_at > Time.current

      device = nil
      AuditContext.set(actor: user) do
        ScannerDevice.transaction do
          event.organization.lock!("FOR NO KEY UPDATE")
          event.lock!
          unless OrganizationAuthorization.allowed?(user: user, organization: event.organization, permission: :scan, event: event)
            raise RegistrationError, "You are not assigned to scan this event"
          end
          expires_at = authorization_expiration
          raise RegistrationError, "Scanner authorization has expired" unless expires_at > Time.current

          device = event.scanner_devices.lock.find_or_initialize_by(identifier: identifier)
          if device.persisted? && device.user_id != user.id
            raise RegistrationError, "This browser identifier is already registered to another staff member"
          end
          if device.persisted? && (device.status_revoked? || device.revoked_at.present?)
            raise RegistrationError, "This scanner device was revoked; ask the event manager for access"
          end
          now = Time.current
          lapsed = device.persisted? && (device.authorization_expires_at.nil? || device.authorization_expires_at <= now)
          started_at = if device.new_record? || lapsed
            now
          else
            device.authorization_started_at || device.created_at || now
          end
          device.assign_attributes(
            organization: event.organization,
            user: user,
            name: name,
            status: :active,
            authorization_started_at: started_at,
            authorization_expires_at: expires_at,
            revoked_at: nil,
            last_seen_at: now
          )
          device.save!
          AuditLogger.record!(
            action: "scanner_device.authorized",
            auditable: device,
            actor: user,
            organization: event.organization,
            after_data: {
              event_id: event.id,
              name: device.name,
              authorization_started_at: device.authorization_started_at,
              authorization_expires_at: device.authorization_expires_at
            }.compact,
            request: request
          )
        end
      end
      device
    rescue ActiveRecord::RecordInvalid => e
      raise RegistrationError, e.record.errors.full_messages.to_sentence
    end

    private

    attr_reader :event, :user, :identifier, :name, :request

    def authorization_expiration
      now = Time.current
      event_limit = (event.ends_at || event.starts_at || now) + EVENT_GRACE
      hard_limit = [event_limit, now + MAX_AUTHORIZATION].min
      return hard_limit if user.admin?

      membership = event.organization.organization_memberships.find_by(user: user)
      return now if membership&.status_revoked?

      path_expirations = []
      if membership&.effective?(at: now)
        membership_permissions = OrganizationAuthorization::PERMISSIONS.fetch(membership.role.to_sym, [])
        unless OrganizationAuthorization::ASSIGNMENT_REQUIRED_ROLES.include?(membership.role)
          path_expirations << [hard_limit, membership.expires_at].compact.min if membership_permissions.include?(:scan)
        end

        event.event_staff_assignments.effective(now).where(user: user).find_each do |assignment|
          permissions = OrganizationAuthorization::EVENT_ASSIGNMENT_PERMISSIONS.fetch(assignment.role.to_sym, [])
          next unless permissions.include?(:scan)

          path_expirations << [hard_limit, membership.expires_at, assignment.expires_at].compact.min
        end
      end

      if ScannerInvites::Manager.event_eligible_for_link?(event)
        event.event_scanner_invite_redemptions.effective(now).where(user: user).find_each do |redemption|
          path_expirations << [hard_limit, redemption.expires_at].compact.min
        end
      end

      path_expirations.max || now
    end
  end
end
