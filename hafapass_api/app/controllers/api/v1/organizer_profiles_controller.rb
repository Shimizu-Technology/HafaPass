module Api
  module V1
    class OrganizerProfilesController < ApplicationController
      before_action :require_requested_profile_context
      def show
        profile = current_profile
        if profile
          render json: profile_json(profile)
        else
          render json: { error: "Organizer profile not found" }, status: :not_found
        end
      end

      def create_or_update
        profile = current_profile
        created = profile.nil?
        if profile && !OrganizationAuthorization.allowed?(
          user: current_user, organization: profile.organization, permission: :manage_organization
        )
          return render json: { error: "Owner permission required" }, status: :forbidden
        end

        verification_updated = false
        ActiveRecord::Base.transaction do
          if created
            organization = Organization.create!(name: profile_params[:business_name])
            profile = current_user.build_organizer_profile(profile_params.to_h.merge(organization: organization))
            profile.save!
            organization.organization_memberships.create!(
              user: current_user, role: :owner, status: :active, accepted_at: Time.current
            )
          else
            profile.lock!
            before_profile = profile.attributes.slice(*profile_params.keys)
            before_details = profile.verification_details
            profile.assign_attributes(profile_params)
            if profile.verification_status_pending?
              verification_updated = profile.refresh_verification_request!(before_details: before_details, was_pending: true)
            end
            contact_changed = profile.will_save_change_to_verification_phone? || profile.will_save_change_to_verification_link?
            profile.save!(context: verification_updated && contact_changed ? :verification_request : nil)
            profile.organization.update!(name: profile.business_name)
          end
          current_user.update!(role: :organizer) if current_user.attendee?
          AuditLogger.record!(
            action: created ? "organization.created" : "organization.updated",
            auditable: profile.organization,
            actor: current_user,
            before_data: before_profile || {},
            after_data: profile_params.to_h,
            request: request
          )
          if verification_updated
            AuditLogger.record!(action: "organizer.verification_request_updated", auditable: profile,
              actor: current_user, organization: profile.organization, before_data: before_details,
              after_data: profile.verification_details, request: request)
          end
        end
        EmailService.send_verification_request_async(profile, updated: true) if verification_updated

        if profile.persisted?
          status = created ? :created : :ok
          render json: profile_json(profile), status: status
        end
      rescue ActiveRecord::RecordInvalid => e
        render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
      end

      def accept_policy
        profile = current_profile
        return render json: { error: "Organizer profile not found" }, status: :not_found unless profile
        return render json: { error: "Owner permission required" }, status: :forbidden unless owner?(profile)

        policy = PolicyRegistry.organizer_agreement
        profile.transaction do
          profile.update!(policy_accepted_at: Time.current, policy_version: policy[:version], policy_digest: policy[:digest])
          AuditLogger.record!(action: "organizer.policy_accepted", auditable: profile, actor: current_user,
            after_data: { policy_version: policy[:version], policy_digest: policy[:digest], accepted_at: profile.policy_accepted_at },
            request: request)
        end
        render json: profile_json(profile)
      end

      def submit_verification
        profile = current_profile
        return render json: { error: "Organizer profile not found" }, status: :not_found unless profile
        return render json: { error: "Owner permission required" }, status: :forbidden unless owner?(profile)

        if profile.verification_status_verified? || profile.verification_status_suspended?
          return render json: { error: "This organizer profile cannot be submitted for verification" },
            status: :unprocessable_entity
        end

        notify = false
        updated = false
        ActiveRecord::Base.transaction do
          profile.lock!
          was_pending = profile.verification_status_pending?
          before_details = profile.verification_details
          profile.assign_attributes(verification_request_params)
          profile.verification_status = :pending
          profile.verification_notes = nil
          notify = profile.refresh_verification_request!(before_details: before_details, was_pending: was_pending)
          updated = was_pending && notify
          profile.save!(context: :verification_request)
          profile.organization.update!(name: profile.business_name) if profile.saved_change_to_business_name?
          AuditLogger.record!(action: updated ? "organizer.verification_request_updated" : "organizer.verification_requested",
            auditable: profile, actor: current_user, organization: profile.organization,
            before_data: before_details, after_data: profile.verification_details, request: request)
        end
        EmailService.send_verification_request_async(profile, updated: updated) if notify
        render json: profile_json(profile)
      rescue ActiveRecord::RecordInvalid => e
        errors = (profile.errors.full_messages + profile.organization.errors.full_messages + e.record.errors.full_messages).uniq
        render json: { errors: errors }, status: :unprocessable_entity
      end

      private

      def profile_params
        params.permit(:business_name, :business_description, :logo_url)
      end

      def verification_request_params
        params.permit(:business_name, :business_description, :verification_phone,
          :verification_link, :verification_request_note)
          .to_h.transform_values { |value| value.is_a?(String) ? value.strip.presence : value }
      end

      def require_requested_profile_context
        requested_id = request.headers["X-Organization-Id"].presence
        return unless requested_id

        @requested_organization = OrganizationContext.resolve(user: current_user, requested_id: requested_id)
        unless @requested_organization
          return render json: { error: "Organization membership required" }, status: :forbidden
        end
        return if @requested_organization.organizer_profile

        render json: { error: "Organizer setup is unavailable for this organization. Select another organization or contact support." },
          status: :not_found
      end

      def current_profile
        return @requested_organization.organizer_profile if request.headers["X-Organization-Id"].present?

        organization = OrganizationContext.resolve(
          user: current_user,
          requested_id: request.headers["X-Organization-Id"].presence
        )
        organization&.organizer_profile || current_user.organizer_profile
      end

      def owner?(profile)
        OrganizationAuthorization.allowed?(
          user: current_user, organization: profile.organization, permission: :manage_organization
        )
      end

      def financial_access?(profile)
        OrganizationAuthorization.allowed?(
          user: current_user, organization: profile.organization, permission: :view_finance
        )
      end

      def payout_settings_access?(profile)
        financial_access?(profile) || OrganizationAuthorization.allowed?(
          user: current_user, organization: profile.organization, permission: :manage_payout_settings
        )
      end

      def event_management_access?(profile)
        OrganizationAuthorization.allowed?(
          user: current_user, organization: profile.organization, permission: :manage_events
        )
      end

      def profile_json(profile)
        can_view_readiness = owner?(profile) || event_management_access?(profile) || financial_access?(profile)
        can_view_payouts = payout_settings_access?(profile)
        accessible_events = OrganizationAuthorization.accessible_events(user: current_user, organization: profile.organization)
        {
          id: profile.id,
          organization: {
            id: profile.organization.id,
            name: profile.organization.name,
            slug: profile.organization.slug,
            status: profile.organization.status,
            role: profile.organization.organization_memberships.find_by(user: current_user)&.role
          },
          business_name: profile.business_name,
          business_description: profile.business_description,
          logo_url: profile.logo_url,
          image_asset_host: S3Service.public_asset_host,
          is_ambros_partner: profile.is_ambros_partner,
          verification_status: profile.verification_status,
          verification_requested_at: profile.verification_requested_at,
          verification_request_version: profile.verification_request_version,
          verified_at: profile.verified_at,
          verification_notes: owner?(profile) ? profile.verification_notes : nil,
          verification_phone: owner?(profile) ? profile.verification_phone : nil,
          verification_link: owner?(profile) ? profile.verification_link : nil,
          verification_request_note: owner?(profile) ? profile.verification_request_note : nil,
          policy_accepted_at: profile.policy_accepted_at,
          policy_version: profile.policy_version,
          current_policy_version: PolicyRegistry.organizer_agreement[:version],
          policy_accepted: profile.policy_accepted?,
          payout_ready: can_view_readiness ? profile.organization.payout_ready? : nil,
          connected_account: financial_access?(profile) ? connected_account_json(
            profile.organization.payout_account || profile.organization.connected_accounts.first
          ) : nil,
          ready_to_publish_free_events: can_view_readiness ? profile.ready_to_publish_free_events? : nil,
          ready_to_publish_paid_events: can_view_readiness ? profile.ready_to_publish_paid_events? : nil,
          setup_progress: {
            events_count: accessible_events.count,
            published_events_count: accessible_events.where.not(status: :draft).count,
            payout_method: can_view_payouts ? (profile.organization.payout_account || profile.organization.connected_accounts.order(:id).last)&.provider : nil
          },
          created_at: profile.created_at,
          updated_at: profile.updated_at
        }
      end
      def connected_account_json(account)
        return unless account

        {
          id: account.id,
          provider: account.provider,
          status: account.status,
          charges_enabled: account.charges_enabled,
          payouts_enabled: account.payouts_enabled,
          details_submitted: account.details_submitted,
          requirements_due: account.requirements_due,
          payout_ready: account.payout_ready?
        }
      end
    end
  end
end
