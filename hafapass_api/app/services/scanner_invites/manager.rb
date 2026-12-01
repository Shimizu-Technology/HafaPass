# frozen_string_literal: true

require "securerandom"

module ScannerInvites
  class Manager
    class Error < StandardError; end
    class ForbiddenError < Error; end
    class NotFoundError < Error; end
    class UnprocessableError < Error; end

    class << self
      # Creates a single-event volunteer scanner invite link.
      # Lock order: actor (FOR NO KEY UPDATE) -> organization (FOR UPDATE) -> event (FOR NO KEY UPDATE).
      # Returns [link, raw_token]. The raw token is never persisted.
      def create!(event:, actor:, label: nil, max_uses: nil, expires_at: nil, request: nil)
        link = nil
        raw_token = nil
        AuditContext.set(actor: actor) do
          OrganizationInvitationQuota.within!(
            organization: event.organization,
            actor: actor,
            email: "scanner-invite-link:#{event.id}:#{SecureRandom.hex(6)}",
            skip_recipient_cooldown: true
          ) do
            event.lock!("FOR NO KEY UPDATE")
            authorize_manage_scanner_invites!(actor: actor, event: event)
            ensure_eligible_event!(event)

            active_count = event.event_scanner_invite_links.currently_active.count
            if active_count >= EventScannerInviteLink::MAX_ACTIVE_LINKS_PER_EVENT
              raise UnprocessableError, "This event already has #{EventScannerInviteLink::MAX_ACTIVE_LINKS_PER_EVENT} active volunteer scanner links. Revoke an unused link first."
            end

            parsed_expires_at = parse_expires_at!(expires_at, event: event)
            parsed_max_uses = parse_max_uses!(max_uses)
            raw_token = EventScannerInviteLink.generate_raw_token

            link = event.event_scanner_invite_links.create!(
              organization: event.organization,
              created_by_user: actor,
              token_digest: EventScannerInviteLink.digest_token(raw_token),
              label: label.to_s.strip.presence,
              max_uses: parsed_max_uses,
              expires_at: parsed_expires_at,
              status: :active
            )

            AuditLogger.record!(
              action: "scanner_invite_link.created",
              auditable: link,
              actor: actor,
              organization: event.organization,
              event: event,
              after_data: {
                event_id: event.id,
                label: link.label,
                status: link.status,
                max_uses: link.max_uses,
                uses_count: link.uses_count,
                expires_at: link.expires_at
              },
              request: request
            )
          end
        end
        [link, raw_token]
      rescue OrganizationTeam::TeamError => e
        raise UnprocessableError, e.message
      rescue ActiveRecord::RecordInvalid => e
        raise UnprocessableError, e.record.errors.full_messages.to_sentence
      end

      # Revokes an invite link so no new volunteers can join through it.
      # Lock order: actor (FOR NO KEY UPDATE) -> organization (FOR UPDATE) -> event (FOR NO KEY UPDATE) -> link.
      def revoke_link!(link:, actor:, request: nil)
        AuditContext.set(actor: actor) do
          actor.with_lock("FOR NO KEY UPDATE") do
            link.organization.with_lock do
              link.event.lock!("FOR NO KEY UPDATE")
              link.lock!
              authorize_manage_scanner_invites!(actor: actor, event: link.event)
              return link if link.status_revoked?

              before_status = link.status
              link.update!(status: :revoked, revoked_at: Time.current, revoked_by_user: actor)
              AuditLogger.record!(
                action: "scanner_invite_link.revoked",
                auditable: link,
                actor: actor,
                organization: link.organization,
                event: link.event,
                before_data: { status: before_status },
                after_data: {
                  event_id: link.event_id,
                  label: link.label,
                  status: link.status,
                  uses_count: link.uses_count,
                  revoked_at: link.revoked_at
                },
                request: request
              )
            end
          end
        end
        link
      end

      # Revokes one volunteer who joined through this link, ending their event
      # assignment and any active scanner devices for this event.
      # Lock order: actor (FOR NO KEY UPDATE) -> organization (FOR UPDATE) -> event (FOR UPDATE) -> link -> scanner devices -> assignment.
      def revoke_volunteer!(link:, assignment_id:, actor:, request: nil)
        assignment = nil
        revoked_devices_count = 0
        AuditContext.set(actor: actor) do
          actor.with_lock("FOR NO KEY UPDATE") do
            link.organization.with_lock do
              link.event.lock!
              link.lock!
              authorize_manage_scanner_invites!(actor: actor, event: link.event)

              redemption = link.redemptions.find_by(event_staff_assignment_id: assignment_id)
              raise NotFoundError, "Volunteer assignment not found for this invite link" unless redemption

              devices = link.event.scanner_devices.status_active.where(user_id: redemption.user_id).order(:id).lock.to_a
              assignment = redemption.event_staff_assignment.lock!
              assignment.update!(status: :revoked) unless assignment.status_revoked?

              revoked_devices_count = revoke_scanner_devices_if_unauthorized!(
                event: link.event,
                user: assignment.user,
                locked_devices: devices
              )

              AuditLogger.record!(
                action: "scanner_invite_link.volunteer_revoked",
                auditable: link,
                actor: actor,
                organization: link.organization,
                event: link.event,
                after_data: {
                  event_id: link.event_id,
                  label: link.label,
                  target_user_id: assignment.user_id,
                  target_name: display_name(assignment.user)
                },
                metadata: {
                  event_staff_assignment_id: assignment.id,
                  revoked_devices_count: revoked_devices_count,
                  team_role: assignment.role
                },
                request: request
              )
            end
          end
        end
        { link: link.reload, assignment: assignment, revoked_devices_count: revoked_devices_count }
      end

      # Revokes active scanner devices for (event, user) when the user no longer
      # holds :scan authority on that event. Caller must hold actor -> org -> event locks.
      def revoke_scanner_devices_if_unauthorized!(event:, user:, locked_devices: nil)
        return 0 if OrganizationAuthorization.allowed?(user: user, organization: event.organization, permission: :scan, event: event)

        devices = locked_devices || event.scanner_devices.status_active.where(user_id: user.id).order(:id).lock.to_a
        revoked = 0
        devices.each do |device|
          next unless device.status_active?

          device.revoke!
          revoked += 1
        end
        revoked
      end

      # Redeems a scanner invite link for a signed-in volunteer.
      # Idempotent for a volunteer who already joined and remains active.
      # Lock order: user (FOR NO KEY UPDATE) -> organization (FOR UPDATE) -> event (FOR NO KEY UPDATE) -> link -> membership -> assignment.
      def join!(token:, user:, request: nil)
        link = EventScannerInviteLink.find_by_raw_token(token)
        raise UnprocessableError, "This scanner invite link is invalid or has expired." unless link

        result = nil
        AuditContext.set(actor: user) do
          user.with_lock("FOR NO KEY UPDATE") do
            link.organization.with_lock do
              link.event.lock!("FOR NO KEY UPDATE")
              link.lock!
              ensure_eligible_event!(link.event)

              now = Time.current
              raise UnprocessableError, "This scanner invite link has expired." if link.expired?(at: now)

              existing_redemption = link.redemptions.find_by(user_id: user.id)
              if existing_redemption
                result = handle_existing_redemption!(link: link, redemption: existing_redemption, user: user, now: now)
              else
                raise UnprocessableError, "This scanner invite link has been revoked." if link.status_revoked?
                raise UnprocessableError, "This scanner invite link has reached its volunteer limit." if link.cap_reached?

                result = redeem_new_volunteer!(link: link, user: user, now: now, request: request)
              end
            end
            user.sync_member_label!
          end
        end
        result
      rescue ActiveRecord::RecordInvalid => e
        raise UnprocessableError, e.record.errors.full_messages.to_sentence
      end

      private

      def authorize_manage_scanner_invites!(actor:, event:)
        return if actor && OrganizationAuthorization.allowed?(
          user: actor,
          organization: event.organization,
          permission: :manage_scanner_invites,
          event: event
        )

        raise ForbiddenError, "You do not have permission to manage volunteer scanner links for this event."
      end

      def ensure_eligible_event!(event)
        organization = event.organization
        profile = event.organizer_profile
        unless organization&.status_active? && profile.present? && !profile.verification_status_suspended?
          raise ForbiddenError, "This organizer account is not active."
        end
        unless event.organizer_sales_verified?
          raise ForbiddenError, "Organizer verification is required before using volunteer scanner links."
        end
        if event.cancelled? || event.archived?
          raise UnprocessableError, "Volunteer scanner links are not available for cancelled or archived events."
        end
      end

      def parse_expires_at!(raw, event:)
        return EventScannerInviteLink.default_expires_at_for(event) if raw.blank?

        parsed = Time.iso8601(raw.to_s)
        parsed
      rescue ArgumentError
        raise UnprocessableError, "Expires at must be a valid date and time"
      end

      def parse_max_uses!(raw)
        return nil if raw.nil? || raw.to_s.strip.empty?

        value = Integer(raw.to_s.strip, 10, exception: false)
        raise UnprocessableError, "Max uses must be a whole number between 1 and #{EventScannerInviteLink::MAX_USES_LIMIT}" unless value

        value
      end

      def handle_existing_redemption!(link:, redemption:, user:, now:)
        membership = link.organization.organization_memberships.find_by(user_id: user.id)
        assignment = redemption.event_staff_assignment.reload

        if membership&.status_revoked? || assignment.status_revoked?
          raise ForbiddenError, "Your scanner access for this event was revoked. Ask the event organizer for help."
        end
        unless membership&.effective?(at: now) && assignment.effective?(at: now)
          raise UnprocessableError, "Your scanner access for this event has ended."
        end

        {
          link: link,
          assignment: assignment,
          organization: link.organization,
          event: link.event,
          already_joined: true
        }
      end

      def redeem_new_volunteer!(link:, user:, now:, request:)
        membership = ensure_volunteer_membership!(link: link, user: user, now: now, request: request)
        assignment = ensure_volunteer_assignment!(link: link, user: user)

        link.redemptions.create!(
          organization: link.organization,
          event: link.event,
          user: user,
          event_staff_assignment: assignment,
          joined_at: now
        )
        link.update!(uses_count: link.uses_count + 1)

        AuditLogger.record!(
          action: "scanner_invite_link.joined",
          auditable: link,
          actor: user,
          organization: link.organization,
          event: link.event,
          after_data: {
            event_id: link.event_id,
            label: link.label,
            uses_count: link.uses_count,
            expires_at: assignment.expires_at,
            target_user_id: user.id,
            target_name: display_name(user)
          },
          metadata: {
            event_staff_assignment_id: assignment.id,
            team_role: assignment.role
          },
          request: request
        )

        {
          link: link,
          membership: membership,
          assignment: assignment,
          organization: link.organization,
          event: link.event,
          already_joined: false
        }
      end

      def ensure_volunteer_membership!(link:, user:, now:, request:)
        membership = link.organization.organization_memberships.lock.find_by(user_id: user.id)
        if membership&.status_revoked?
          raise ForbiddenError, "Your access to this organization was removed. Ask the organization owner for help."
        end

        if membership.nil?
          return link.organization.organization_memberships.create!(
            user: user,
            role: :scanner,
            status: :active,
            accepted_at: now,
            expires_at: link.expires_at,
            invited_by_user: link.created_by_user
          )
        end

        if membership.scanner? && membership.expires_at.present? && membership.expires_at < link.expires_at
          before_snapshot = membership.attributes.slice("role", "status", "expires_at").merge("target_user_id" => user.id)
          membership.update!(expires_at: link.expires_at)
          AuditLogger.record!(
            action: "organization.membership_updated",
            auditable: membership,
            actor: user,
            organization: link.organization,
            before_data: before_snapshot,
            after_data: membership.attributes.slice("role", "status", "expires_at").merge(
              "target_user_id" => user.id,
              "target_name" => display_name(user)
            ),
            request: request
          )
        elsif !membership.effective?(at: now)
          raise ForbiddenError, "Your organization access has ended. Ask the organization owner for help."
        end

        membership
      end

      def ensure_volunteer_assignment!(link:, user:)
        assignment = link.event.event_staff_assignments.lock.find_by(user_id: user.id, role: :scanner)
        if assignment&.status_revoked?
          raise ForbiddenError, "Your scanner access for this event was revoked. Ask the event organizer for help."
        end

        if assignment.nil?
          return link.event.event_staff_assignments.create!(
            organization: link.organization,
            user: user,
            role: :scanner,
            status: :active,
            expires_at: link.expires_at,
            assigned_by_user: link.created_by_user
          )
        end

        if assignment.expires_at.present? && assignment.expires_at < link.expires_at
          assignment.update!(expires_at: link.expires_at)
        end
        assignment
      end

      def display_name(user)
        [user&.first_name, user&.last_name].compact_blank.join(" ")
      end
    end
  end
end
