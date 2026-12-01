# frozen_string_literal: true

class Api::V1::ScannerInvitesController < ApplicationController
  around_action :with_audit_transaction, only: :join

  def join
    outcome = ScannerInvites::Manager.join!(
      token: params[:token],
      user: current_user,
      request: request
    )
    event = outcome.fetch(:event)
    organization = outcome.fetch(:organization)
    redemption = outcome.fetch(:redemption)

    render json: {
      already_joined: outcome.fetch(:already_joined),
      redemption_id: redemption.id,
      organization_id: organization.id,
      organization_name: organization.name,
      role: "scanner",
      role_label: OrganizationRoles.label("scanner"),
      role_description: OrganizationRoles.description("scanner"),
      expires_at: redemption.expires_at,
      event: {
        id: event.id,
        title: event.title,
        starts_at: event.starts_at,
        ends_at: event.ends_at,
        timezone: event.timezone
      },
      scanner_path: "/dashboard/scanner?event=#{event.id}"
    }
  rescue ScannerInvites::Manager::ForbiddenError => e
    render json: { error: e.message }, status: :forbidden
  rescue ScannerInvites::Manager::UnprocessableError => e
    render json: { error: e.message }, status: :unprocessable_entity
  end
end
