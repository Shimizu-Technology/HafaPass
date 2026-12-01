# frozen_string_literal: true

require "securerandom"

module ScannerInvites
  class Manager
    class Error < StandardError; end
    class ForbiddenError < Error; end
    class NotFoundError < Error; end
    class UnprocessableError < Error; end

    class << self
      # Returns true when an event and its organizer account are eligible to
      # accept or honor volunteer scanner invite link grants. Used by join!,
      # live authorization, device registration, and offline sync so suspending
      # an organizer or cancelling/archiving an event ends volunteer link access.
      def event_eligible_for_link?(event)
        return false unless event

        organization = event.organization
        profile = event.organizer_profile
        organization&.status_active? &&
          profile.present? &&
          !profile.verification_status_suspended? &&
          event.organizer_sales_verified? &&
          !event.cancelled? &&
          !event.archived?
      end

      def profile_eligible_for_link_status?(status)
        status_str = status.to_s
        status_str != "suspended" && (!OrganizerProfile.verification_gate_enabled? || status_str == "verified")
      end

      def profile_reinstated_for_links?(previous_status:, current_status:)
        !profile_eligible_for_link_status?(previous_status) && profile_eligible_for_link_status?(current_status)
      end

      # Restamps scan_access_started_at on active, non-expired volunteer link
      # redemptions when an organizer or event is reinstated from a suspension
      # or ineligible state so offline scans queued during the ineligible window
      # cannot pass live sync after reinstatement while volunteers keep working.
      #
      # Updates only scan_access_started_at (never updated_at) so legacy
      # snapshot-less HistoricalScanAuthority checks remain undisturbed.
      # Caller must hold the organization (and event when event-scoped) lock
      # per docs/LOCKING.md.
      def restamp_active_redemptions_for_reinstatement!(organization:, event: nil, actor: nil, at: Time.current, trigger:, request: nil)
        scope = event ? event.event_scanner_invite_redemptions : organization.event_scanner_invite_redemptions
        redemptions = scope.status_active
          .where("expires_at > ? AND (revoked_at IS NULL OR revoked_at > ?)", at, at)
          .order(:id)
          .lock
          .to_a
        return 0 if redemptions.empty?

        ids = redemptions.map(&:id)
        EventScannerInviteRedemption.where(id: ids).update_all(scan_access_started_at: at)

        events_by_id = if event
          { event.id => event }
        else
          organization.events.where(id: redemptions.map(&:event_id).uniq).index_by(&:id)
        end

        redemptions.group_by(&:event_id).sort.each do |event_id, event_redemptions|
          target_event = events_by_id[event_id]
          AuditLogger.record!(
            action: "scanner_invite_link.access_restamped",
            auditable: target_event || organization,
            actor: actor,
            organization: organization,
            event: target_event,
            before_data: { restamped_count: event_redemptions.size },
            after_data: {
              event_id: event_id,
              restamped_count: event_redemptions.size,
              scan_access_started_at: at
            },
            metadata: {
              trigger: trigger.to_s,
              redemption_ids: event_redemptions.map(&:id)
            },
            request: request
          )
        end

        ids.size
      end

      # Creates a single-event volunteer scanner invite link.
      # Lock order: actor (FOR NO KEY UPDATE) -> organization (FOR NO KEY UPDATE) -> event (FOR NO KEY UPDATE).
      # Returns [link, raw_token]. The raw token is never persisted.
      def create!(event:, actor:, label: nil, max_uses: nil, expires_at: nil, request: nil)
        link = nil
        raw_token = nil
        AuditContext.set(actor: actor) do
          ActiveRecord::Base.transaction(requires_new: true) do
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
        end
        [link, raw_token]
      rescue OrganizationTeam::TeamError => e
        raise UnprocessableError, e.message
      rescue ActiveRecord::RecordInvalid => e
        raise UnprocessableError, e.record.errors.full_messages.to_sentence
      end

      # Revokes an invite link so no new volunteers can join through it.
      # Lock order: actor (FOR NO KEY UPDATE) -> organization (FOR NO KEY UPDATE) -> event (FOR NO KEY UPDATE) -> link.
      def revoke_link!(link:, actor:, request: nil)
        AuditContext.set(actor: actor) do
          ActiveRecord::Base.transaction(requires_new: true) do
            actor.with_lock("FOR NO KEY UPDATE") do
              link.organization.with_lock("FOR NO KEY UPDATE") do
                link.event.lock!("FOR NO KEY UPDATE")
                link.lock!
                authorize_manage_scanner_invites!(actor: actor, event: link.event)
                next if link.status_revoked?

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
        end
        link
      end

      # Revokes one volunteer's link grant for this link only. Independent
      # organization memberships and event staff assignments are untouched;
      # active scanner devices are revoked only if the volunteer no longer
      # holds :scan authority on this event from any source.
      # Lock order: actor (FOR NO KEY UPDATE) -> organization (FOR NO KEY UPDATE) -> event (FOR UPDATE) -> link -> scanner devices -> redemption.
      def revoke_volunteer!(link:, redemption_id:, actor:, request: nil)
        redemption = nil
        revoked_devices_count = 0
        AuditContext.set(actor: actor) do
          ActiveRecord::Base.transaction(requires_new: true) do
            actor.with_lock("FOR NO KEY UPDATE") do
              link.organization.with_lock("FOR NO KEY UPDATE") do
                link.event.lock!
                link.lock!
                authorize_manage_scanner_invites!(actor: actor, event: link.event)

                redemption = link.redemptions.find_by(id: redemption_id)
                raise NotFoundError, "Volunteer grant not found for this invite link" unless redemption

                devices = link.event.scanner_devices.status_active.where(user_id: redemption.user_id).order(:id).lock.to_a
                redemption.lock!
                was_revoked = redemption.status_revoked?
                before_status = redemption.status
                unless was_revoked
                  redemption.update!(status: :revoked, revoked_at: Time.current, revoked_by_user: actor)
                end

                revoked_devices_count = revoke_scanner_devices_if_unauthorized!(
                  event: link.event,
                  user: redemption.user,
                  locked_devices: devices
                )

                unless was_revoked
                  AuditLogger.record!(
                    action: "scanner_invite_link.volunteer_revoked",
                    auditable: redemption,
                    actor: actor,
                    organization: link.organization,
                    event: link.event,
                    before_data: {
                      role: "scanner",
                      status: before_status,
                      expires_at: redemption.expires_at,
                      target_user_id: redemption.user_id
                    },
                    after_data: {
                      event_id: link.event_id,
                      label: link.label,
                      role: "scanner",
                      status: redemption.status,
                      expires_at: redemption.expires_at,
                      revoked_at: redemption.revoked_at,
                      target_user_id: redemption.user_id,
                      target_name: display_name(redemption.user)
                    },
                    metadata: {
                      event_scanner_invite_link_id: link.id,
                      event_scanner_invite_redemption_id: redemption.id,
                      revoked_devices_count: revoked_devices_count,
                      team_role: "scanner"
                    },
                    request: request
                  )
                end
              end
            end
          end
        end
        { link: link.reload, redemption: redemption, revoked_devices_count: revoked_devices_count }
      end

      # Revokes active scanner devices for (event, user) when the user no longer
      # holds :scan authority on that event from any source.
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

      # Redeems a scanner invite link for a signed-in volunteer, conferring an
      # event-scoped :scan grant via EventScannerInviteRedemption without
      # creating or modifying organization memberships or event assignments.
      # Idempotent for a volunteer who already joined and remains active.
      # Lock order: user (FOR NO KEY UPDATE) -> organization (FOR NO KEY UPDATE) -> event (FOR NO KEY UPDATE) -> link.
      def join!(token:, user:, request: nil)
        link = EventScannerInviteLink.find_by_raw_token(token)
        raise UnprocessableError, "This scanner invite link is invalid or has expired." unless link

        result = nil
        AuditContext.set(actor: user) do
          ActiveRecord::Base.transaction(requires_new: true) do
            user.with_lock("FOR NO KEY UPDATE") do
              link.organization.with_lock("FOR NO KEY UPDATE") do
                link.event.lock!("FOR NO KEY UPDATE")
                link.lock!
                ensure_eligible_event!(link.event)
                ensure_user_not_revoked_from_organization!(organization: link.organization, user: user)

                now = Time.current
                raise UnprocessableError, "This scanner invite link has expired." if link.expired?(at: now)

                existing_redemption = link.redemptions.lock.find_by(user_id: user.id)
                if existing_redemption
                  result = handle_existing_redemption!(link: link, redemption: existing_redemption, now: now)
                else
                  raise UnprocessableError, "This scanner invite link has been revoked." if link.status_revoked?
                  raise UnprocessableError, "This scanner invite link has reached its volunteer limit." if link.cap_reached?

                  result = redeem_new_volunteer!(link: link, user: user, now: now, request: request)
                end
              end
            end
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

      def ensure_user_not_revoked_from_organization!(organization:, user:)
        return unless organization.organization_memberships.status_revoked.exists?(user_id: user.id)

        raise ForbiddenError, "Your access to this organization was removed. Ask the organization owner for help."
      end

      def parse_expires_at!(raw, event:)
        return EventScannerInviteLink.default_expires_at_for(event) if raw.blank?

        Time.iso8601(raw.to_s)
      rescue ArgumentError
        raise UnprocessableError, "Expires at must be a valid date and time"
      end

      def parse_max_uses!(raw)
        return nil if raw.nil? || raw.to_s.strip.empty?

        value = Integer(raw.to_s.strip, 10, exception: false)
        raise UnprocessableError, "Max uses must be a whole number between 1 and #{EventScannerInviteLink::MAX_USES_LIMIT}" unless value

        value
      end

      def handle_existing_redemption!(link:, redemption:, now:)
        if redemption.status_revoked?
          raise ForbiddenError, "Your scanner access for this event was revoked. Ask the event organizer for help."
        end
        unless redemption.effective?(at: now)
          raise UnprocessableError, "Your scanner access for this event has ended."
        end

        {
          link: link,
          redemption: redemption,
          organization: link.organization,
          event: link.event,
          already_joined: true
        }
      end

      def redeem_new_volunteer!(link:, user:, now:, request:)
        redemption = link.redemptions.create!(
          organization: link.organization,
          event: link.event,
          user: user,
          status: :active,
          expires_at: link.expires_at,
          joined_at: now
        )
        link.update!(uses_count: link.uses_count + 1)

        AuditLogger.record!(
          action: "scanner_invite_link.joined",
          auditable: redemption,
          actor: user,
          organization: link.organization,
          event: link.event,
          before_data: {},
          after_data: {
            event_id: link.event_id,
            label: link.label,
            role: "scanner",
            status: redemption.status,
            uses_count: link.uses_count,
            expires_at: redemption.expires_at,
            target_user_id: user.id,
            target_name: display_name(user)
          },
          metadata: {
            event_scanner_invite_link_id: link.id,
            event_scanner_invite_redemption_id: redemption.id,
            team_role: "scanner"
          },
          request: request
        )

        {
          link: link,
          redemption: redemption,
          organization: link.organization,
          event: link.event,
          already_joined: false
        }
      end

      def display_name(user)
        [user&.first_name, user&.last_name].compact_blank.join(" ")
      end
    end
  end
end
