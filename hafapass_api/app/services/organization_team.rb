# frozen_string_literal: true

# Team changes for one organization, shared by the organizer Settings page,
# the event Team page and the admin organization console. Callers authorize
# first; this service rechecks authority under the organization lock. Owners
# are only created by an admin or an ownership transfer, revoked people lose
# event access, and every change is audited.
class OrganizationTeam
  class TeamError < StandardError; end
  class NotFoundError < TeamError; end
  class ConflictError < TeamError; end

  INVITABLE_ROLES = (OrganizationMembership.roles.keys - ["owner"]).freeze

  class << self
    # Creates or refreshes an email invitation and emails it (pass
    # deliver: false inside a wider transaction and send after commit).
    # Returns [membership, token]; the token backs the copy-link fallback.
    #
    # event_assignment: { event:, role: } adds that event to what the person
    # can do as soon as they accept. An existing open invitation keeps its
    # organization role and gains the event.
    def invite!(organization:, email:, role:, actor:, request: nil, allow_owner: false, event_assignment: nil,
      deliver: true)
      email = email.to_s.strip.downcase
      role = role.to_s
      allowed_roles = allow_owner ? OrganizationMembership.roles.keys : INVITABLE_ROLES
      raise TeamError, "Enter a valid email address" unless email.match?(URI::MailTo::EMAIL_REGEXP)
      raise TeamError, "Choose one of: #{allowed_roles.map { |item| OrganizationRoles.label(item) }.join(', ')}" unless allowed_roles.include?(role)
      # Effective members are a subset of active ones.
      if active_member_for(organization, email)
        raise TeamError, "That person is already on this team"
      end

      membership = nil
      token = nil
      OrganizationInvitationQuota.within!(organization: organization, actor: actor, email: email) do
        authorize_mutation!(actor, organization, event: event_assignment&.fetch(:event))
        raise TeamError, "That person is already on this team" if active_member_for(organization, email)

        reusable = find_reusable(organization, email)
        if reusable&.owner? && !allow_owner
          raise TeamError, "That email has an Owner invitation. Only a HåfaPass admin can change it."
        end
        if event_assignment && reusable && !reusable.invitation_open?
          raise TeamError, "This person's earlier access was removed or their invitation expired. " \
            "Ask the organization owner to re-invite them."
        end
        ensure_single_owner!(organization, except: reusable) if role == "owner"

        membership = reusable || organization.organization_memberships.build
        reopening = membership.new_record? || !membership.invitation_open?
        before_snapshot = membership.persisted? && membership.user_id.present? ? snapshot(membership) : nil
        entries = reopening ? [] : Array(membership.pending_event_assignments)
        if event_assignment
          entries = entries.reject { |entry| entry["event_id"].to_i == event_assignment.fetch(:event).id }
          entries << { "event_id" => event_assignment.fetch(:event).id, "role" => event_assignment.fetch(:role).to_s,
                       "assigned_by_user_id" => actor&.id }
        end
        membership.assign_attributes(
          invited_email: email,
          invited_by_user: actor,
          role: event_assignment && !reopening ? membership.role : role,
          status: :invited,
          accepted_at: nil,
          expires_at: nil,
          pending_event_assignments: entries,
          invitation_version: membership.new_record? ? 1 : membership.invitation_version + 1
        )
        membership.save!
        token = OrganizationInvitation.issue!(membership)
        invitation_after = {
          invited_email: email,
          role: membership.role,
          status: membership.status,
          expires_at: membership.expires_at,
          invitation_expires_at: membership.invitation_expires_at,
          event_ids: membership.pending_event_ids
        }
        invitation_after[:target_user_id] = membership.user_id if membership.user_id.present?
        AuditLogger.record!(
          action: "organization.invitation_created",
          auditable: membership,
          actor: actor,
          organization: organization,
          before_data: before_snapshot ? before_snapshot.merge(target_user_id: membership.user_id) : {},
          after_data: invitation_after,
          request: request
        )
      end
      EmailService.send_organization_invitation_async(membership, requested_by: actor) if deliver
      [membership, token]
    rescue ActiveRecord::RecordNotUnique
      raise TeamError, "An invitation for that email is already pending"
    rescue ActiveRecord::RecordInvalid => e
      raise TeamError, e.record.errors.full_messages.to_sentence
    end

    def resend!(membership:, actor:, request: nil, event: nil)
      token = nil
      OrganizationInvitationQuota.within!(organization: membership.organization, actor: actor, email: membership.invited_email) do
        membership.lock!
        authorize_mutation!(actor, membership.organization,
          event: event && OrganizationRoles::EVENT_STAFF_INVITE_ROLES.include?(membership.role) ? event : nil)
        raise TeamError, "Only pending or expired invitations can be resent" unless membership.status_invited?
        if membership.owner?
          raise TeamError, "Only a HåfaPass admin can resend an Owner invitation" unless actor&.admin?

          ensure_single_owner!(membership.organization, except: membership)
        end

        membership.update!(invitation_version: membership.invitation_version + 1, invited_by_user: actor)
        token = OrganizationInvitation.issue!(membership)
        AuditLogger.record!(action: "organization.invitation_resent", auditable: membership, actor: actor,
          organization: membership.organization,
          after_data: { invited_email: membership.invited_email, invitation_expires_at: membership.invitation_expires_at },
          request: request)
      end
      EmailService.send_organization_invitation_async(membership, requested_by: actor)
      token
    end

    # Token plus the same accept URL the email uses (FRONTEND_URL), so a
    # copied link and an emailed link always match.
    def link_json(token)
      { invitation_token: token,
        invitation_url: "#{PublicSiteUrl.frontend}/organization-invitations/accept?token=#{ERB::Util.url_encode(token)}" }
    end

    # The current link for an open invitation, without changing it.
    def invitation_token(membership)
      raise TeamError, "This invitation is no longer open. Resend it to create a new link." unless membership.invitation_open?

      OrganizationInvitation.token_for(membership)
    end

    def revoke!(membership:, actor:, request: nil)
      membership.organization.with_lock do
        membership.lock!
        authorize_mutation!(actor, membership.organization)
        raise TeamError, "Transfer ownership before removing the owner" if membership.owner? && membership.status_active?
        raise TeamError, "This person's access is already removed" if membership.status_revoked?
        raise TeamError, "Only a HåfaPass admin can cancel an Owner invitation" if membership.owner? && !actor&.admin?

        OrganizationInvitation.revoke!(membership)
        revoke_member_grants!(membership: membership, actor: actor, request: request) if membership.user_id
        AuditLogger.record!(action: "organization.membership_revoked", auditable: membership, actor: actor,
          organization: membership.organization,
          before_data: { role: membership.role, status: membership.status_before_last_save,
            target_user_id: membership.user_id, invited_email: membership.invited_email,
            target_name: [membership.user&.first_name, membership.user&.last_name].compact.join(" ") },
          after_data: { role: membership.role, status: membership.status, target_user_id: membership.user_id }, request: request)
      end
      membership
    end

    # Takes one event off a pending invitation under the actor -> organization
    # -> membership locks. Refuses when acceptance already won the race so
    # invitation cancellation can never revoke an active member or bypass the
    # assignment/volunteer-redemption cascade in OrganizationTeam.revoke!.
    def revoke_event_invitation!(organization:, event:, membership_id:, actor:, request: nil)
      membership = nil
      actor.with_lock("FOR NO KEY UPDATE") do
        organization.with_lock("FOR NO KEY UPDATE") do
          authorize_mutation!(actor, organization, event: event)
          membership = organization.organization_memberships.lock.find_by(id: membership_id)
          raise NotFoundError, "Invitation not found for this event" unless membership

          if membership.status_active? || rejoined_active_member?(organization, membership)
            raise ConflictError, "This invitation was already accepted — remove the member instead"
          end
          raise NotFoundError, "Invitation not found for this event" unless membership.status_invited?

          entries = Array(membership.pending_event_assignments)
          matching_entry = entries.find { |entry| entry["event_id"].to_i == event.id }
          raise NotFoundError, "Invitation not found for this event" unless matching_entry

          invited_role = matching_entry["role"]
          remaining = entries.reject { |entry| entry["event_id"].to_i == event.id }
          if remaining.empty? && OrganizationRoles::EVENT_STAFF_INVITE_ROLES.include?(membership.role)
            OrganizationInvitation.revoke!(membership)
            revoke_member_grants!(membership: membership, actor: actor, request: request) if membership.user_id
          else
            membership.update!(pending_event_assignments: remaining)
          end

          AuditLogger.record!(
            action: "event_staff.invitation_revoked",
            auditable: membership,
            actor: actor,
            organization: organization,
            event: event,
            after_data: { event_id: event.id, status: membership.status },
            metadata: { team_role: invited_role || membership.role },
            request: request
          )
        end
      end
      membership
    end

    def change_role!(membership:, role:, actor:, request: nil, expires_at: :unchanged)
      role = role.to_s
      before_data = nil
      membership.organization.with_lock do
        membership.lock!
        authorize_mutation!(actor, membership.organization)
        if membership.owner? || role == "owner"
          raise TeamError, "Ownership changes use Transfer ownership"
        end
        raise TeamError, "Choose a valid team role" unless INVITABLE_ROLES.include?(role)
        raise TeamError, "This person's access was removed. Invite them again instead." if membership.status_revoked?

        before_data = snapshot(membership)
        attributes = { role: role }
        attributes[:expires_at] = expires_at unless expires_at == :unchanged
        membership.update!(attributes)
        AuditLogger.record!(action: "organization.membership_updated", auditable: membership, actor: actor,
          organization: membership.organization,
          before_data: before_data.merge(target_user_id: membership.user_id, invited_email: membership.invited_email),
          after_data: snapshot(membership).merge(target_user_id: membership.user_id),
          request: request)
      end
      membership
    rescue ActiveRecord::RecordInvalid => e
      raise TeamError, e.record.errors.full_messages.to_sentence
    end

    # Hands the Owner role to another active member. The previous owner (or
    # every owner, when an admin performs the transfer for them) becomes a
    # Manager so nobody silently keeps payout control.
    def transfer_ownership!(organization:, to_membership:, actor:, request: nil)
      organization.with_lock do
        to_membership.reload
        unless to_membership.organization_id == organization.id && to_membership.effective? && to_membership.user_id
          raise TeamError, "Choose an active team member who has accepted their invitation"
        end
        raise TeamError, "That person is already the owner" if to_membership.owner?
        if organization.organization_memberships.where(role: :owner).any?(&:invitation_open?)
          raise TeamError, "Cancel the open Owner invitation before transferring ownership"
        end

        owners = organization.organization_memberships.where(role: :owner).where.not(id: to_membership.id)
        actor_owner = owners.effective.find_by(user_id: actor.id)
        raise TeamError, "Only the owner or a HåfaPass admin can transfer ownership" unless actor_owner || actor.admin?

        previous = (actor_owner ? [actor_owner] : owners.to_a)
        before_data = { owners: previous.map { |item| owner_snapshot(item) }, new_owner: owner_snapshot(to_membership) }
        previous.each { |item| item.update!(role: :manager) }
        to_membership.update!(role: :owner, expires_at: nil)
        move_organizer_profile!(organization, previous, to_membership)
        AuditLogger.record!(action: "organization.ownership_transferred", auditable: organization, actor: actor,
          organization: organization, before_data: before_data,
          after_data: {
            owner: owner_snapshot(to_membership),
            previous_owners: previous.map { |item| owner_snapshot(item) },
            previous_owners_now: "manager"
          },
          metadata: { team_member_label: [to_membership.user.first_name, to_membership.user.last_name].compact_blank.join(" ").presence || "team member ##{to_membership.user_id}" },
          request: request)
      end
      to_membership
    rescue ActiveRecord::RecordInvalid => e
      raise TeamError, e.record.errors.full_messages.to_sentence
    end

    def membership_json(membership, at: Time.current)
      delivery = membership.message_deliveries.order(:id).last
      events = membership.pending_event_ids.any? ? membership.organization.events.where(id: membership.pending_event_ids).pluck(:id, :title).to_h : {}
      {
        id: membership.id,
        user_id: membership.user_id,
        email: membership.user&.email || membership.invited_email,
        name: membership.user ? [membership.user.first_name, membership.user.last_name].compact.join(" ").presence : nil,
        role: membership.role,
        status: membership.status,
        invitation_status: membership.invitation_status(at: at),
        accepted_at: membership.accepted_at,
        expires_at: membership.expires_at,
        invited_at: membership.invited_at,
        invitation_expires_at: membership.status_invited? ? membership.invitation_expires_at : nil,
        pending_events: Array(membership.pending_event_assignments).filter_map do |entry|
          title = events[entry["event_id"].to_i]
          title && { event_id: entry["event_id"].to_i, title: title, role: entry["role"] }
        end,
        email_delivery: membership.status_invited? ? PlatformInvitations.delivery_json(delivery) : nil
      }
    end

    # The effective member who owns this email: the address they accepted
    # an invitation with, or one Clerk has verified for their account.
    # Editable contact details (users.email) are never identity evidence.
    def effective_member_for(organization, email)
      member_matching(organization.organization_memberships.effective.includes(:user), email)
    end

    private

    def authorize_mutation!(actor, organization, event: nil)
      permission = event ? :manage_staff : :manage_members
      return if actor && OrganizationAuthorization.allowed?(user: actor, organization: organization,
        permission: permission, event: event)

      raise TeamError, "Your permission to manage this team has changed. Refresh the team before trying again."
    end

    def rejoined_active_member?(organization, membership)
      return false unless membership.status_revoked? && membership.invited_email.present?

      organization.organization_memberships.status_active
        .where("LOWER(invited_email) = ?", membership.invited_email.downcase)
        .exists?
    end

    def revoke_member_grants!(membership:, actor:, request: nil)
      assignments = membership.organization.event_staff_assignments.status_active
        .where(user_id: membership.user_id).includes(:event).order(:id).lock.to_a
      assignments.each do |assignment|
        AuditLogger.record!(action: "event_staff.revoked", auditable: assignment, actor: actor,
          organization: membership.organization, event: assignment.event,
          before_data: { status: assignment.status, role: assignment.role, target_user_id: assignment.user_id },
          after_data: { status: "revoked", role: assignment.role, target_user_id: assignment.user_id },
          metadata: { cause: "organization_membership_revoked" }, request: request)
      end
      if assignments.any?
        membership.organization.event_staff_assignments.where(id: assignments.map(&:id))
          .update_all(status: EventStaffAssignment.statuses[:revoked], scan_access_started_at: nil, updated_at: Time.current)
      end

      redemptions = membership.organization.event_scanner_invite_redemptions.status_active
        .where(user_id: membership.user_id).includes(:event, :event_scanner_invite_link).order(:id).lock.to_a
      return if redemptions.empty?

      revoked_at = Time.current
      target_name = [membership.user&.first_name, membership.user&.last_name].compact_blank.join(" ")
      redemptions.each do |redemption|
        before_status = redemption.status
        redemption.update!(status: :revoked, revoked_at: revoked_at, revoked_by_user: actor)
        AuditLogger.record!(
          action: "scanner_invite_link.volunteer_revoked",
          auditable: redemption,
          actor: actor,
          organization: membership.organization,
          event: redemption.event,
          before_data: {
            role: "scanner",
            status: before_status,
            expires_at: redemption.expires_at,
            target_user_id: redemption.user_id
          },
          after_data: {
            event_id: redemption.event_id,
            label: redemption.event_scanner_invite_link&.label,
            role: "scanner",
            status: redemption.status,
            expires_at: redemption.expires_at,
            revoked_at: redemption.revoked_at,
            target_user_id: redemption.user_id,
            target_name: target_name
          },
          metadata: {
            cause: "organization_membership_revoked",
            event_scanner_invite_link_id: redemption.event_scanner_invite_link_id,
            event_scanner_invite_redemption_id: redemption.id,
            team_role: "scanner"
          },
          request: request
        )
      end
    end

    # Active rows whose owner-chosen access end date has passed still belong
    # to that person; they are never reopened as invitations.
    def active_member_for(organization, email)
      member_matching(organization.organization_memberships.status_active.includes(:user), email)
    end

    def member_matching(scope, email)
      members = scope.to_a
      members.find { |membership| membership.invited_email.to_s.downcase == email } ||
        members.find { |membership| membership.user && ClerkIdentity.email_matches?(user: membership.user, email: email) }
    end

    # Only an open invitation or a removed row can become a new invitation.
    # A cancelled Owner invitation is history: a fresh row is created instead,
    # so cancelling one never blocks that email.
    def find_reusable(organization, email)
      organization.organization_memberships.where(status: [:invited, :revoked])
        .where.not(status: :revoked, role: :owner)
        .where("LOWER(invited_email) = ?", email).order(:id).last
    end

    def ensure_single_owner!(organization, except: nil)
      others = organization.organization_memberships.where(role: :owner)
      others = others.where.not(id: except.id) if except&.persisted?
      return unless others.any? { |membership| membership.effective? || membership.invitation_open? }

      raise TeamError, "This organization already has an owner or an open Owner invitation. Use Transfer ownership instead."
    end

    def move_organizer_profile!(organization, previous, to_membership)
      profile = organization.organizer_profile
      return unless profile
      return unless profile.user_id.nil? || previous.any? { |item| item.user_id == profile.user_id }
      return if OrganizerProfile.where.not(id: profile.id).exists?(user_id: to_membership.user_id)

      profile.update!(user_id: to_membership.user_id)
    end

    def snapshot(membership)
      membership.attributes.slice("role", "status", "expires_at")
    end

    def owner_snapshot(membership)
      {
        membership_id: membership.id,
        user_id: membership.user_id,
        email: membership.user&.email,
        role: membership.role,
        status: membership.status,
        expires_at: membership.expires_at
      }
    end
  end
end
