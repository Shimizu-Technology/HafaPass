# frozen_string_literal: true

class Api::V1::Organizer::CardPresentAccountsController < Api::V1::Organizer::BaseController
  def show
    return unless authorize_card_present_status!

    account = current_organization.card_present_account
    payload = if account
      {
        provider: account.provider,
        status: account.status,
        payment_ready: account.payment_ready? && CardPresentGateway.configured_for?(account),
        connection_mode: account.connection_mode,
        last_seen_at: account.last_seen_at
      }
    else
      { provider: "boh_clover", status: "not_configured", payment_ready: false }
    end
    render json: payload
  end

  private

  def authorize_card_present_status!
    return true if current_user.admin?

    membership = current_organization.organization_memberships.effective.find_by(user: current_user)
    if membership
      if !OrganizationAuthorization::ASSIGNMENT_REQUIRED_ROLES.include?(membership.role) &&
          OrganizationAuthorization.allowed?(user: current_user, organization: current_organization, permission: :box_office)
        return true
      end
      if current_organization.event_staff_assignments.effective.where(user: current_user, role: [:manager, :box_office]).exists?
        return true
      end
    end

    render json: { error: "You do not have permission to perform this action" }, status: :forbidden
    false
  end
end
