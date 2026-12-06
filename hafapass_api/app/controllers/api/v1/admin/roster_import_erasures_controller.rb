# frozen_string_literal: true

class Api::V1::Admin::RosterImportErasuresController < Api::V1::Admin::BaseController
  prepend_before_action :set_no_store_headers

  # Exact verified individual staged erasure bound to a real verified deletion
  # PrivacyRequest and an exact official reference (Member ID or source-scoped
  # Registration Number). Rejects naked row IDs, email/name-only selectors, and
  # request-supplied self-verification flags; makes zero commerce writes.
  def create
    if params.key?(:row_ids)
      return render json: {
        error: "Naked row_ids are not accepted for individual erasure. Provide a verified privacy_request_id and exact official reference.",
        code: "naked_row_ids_disallowed"
      }, status: :unprocessable_entity
    end

    if (params.key?(:email) || params.key?(:display_name)) &&
        (params[:reference_type].blank? || params[:reference_value].blank?)
      return render json: {
        error: "Cannot erase by email or name alone. Provide a verified privacy_request_id and exact official reference.",
        code: "email_or_name_only_disallowed"
      }, status: :unprocessable_entity
    end

    event = Event.find(params[:event_id])
    result = RosterImports::IndividualEraser.call(
      event: event,
      privacy_request_id: params[:privacy_request_id],
      reference_type: params[:reference_type],
      reference_value: params[:reference_value],
      source_scope: params[:source_scope],
      manual_verification: params[:manual_verification],
      verification_basis: params[:verification_basis],
      actor: current_user,
      request: request
    )

    render json: {
      event_id: event.id,
      erasure_operation_id: result.erasure_operation_id,
      privacy_request_id: result.privacy_request_id,
      reference_type: result.reference_type,
      source_scope: result.source_scope,
      binding_mode: result.binding_mode,
      verification_basis: result.verification_basis,
      erased_row_count: result.erased_row_count,
      erased_participant_count: result.erased_participant_count,
      erased_manual_request_count: result.erased_manual_request_count,
      invalidated_preview_ids: result.invalidated_preview_ids,
      evidence_chunk_count: result.evidence_chunk_count
    }, status: :ok
  rescue ActiveRecord::RecordNotFound
    render json: { error: "Event not found" }, status: :not_found
  rescue RosterImports::Config::MissingSecretError => e
    render json: { error: e.message, code: "roster_import_unconfigured" }, status: :service_unavailable
  rescue RosterImports::IndividualEraser::Error => e
    render json: { error: e.message, code: e.code }, status: e.status
  end

  private

  def set_no_store_headers
    response.headers["Cache-Control"] = "no-store, private"
    response.headers["Pragma"] = "no-cache"
  end
end
