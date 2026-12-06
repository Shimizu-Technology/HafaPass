# frozen_string_literal: true

class Api::V1::Organizer::RosterCommitRunsController < Api::V1::Organizer::BaseController
  prepend_before_action :set_no_store_headers
  before_action :set_event
  before_action :authorize_roster_issuance!
  before_action :set_run, only: %i[show pause resume cancel]

  def index
    runs = @event.roster_commit_runs
      .where(organization_id: current_organization.id)
      .order(created_at: :desc, id: :desc)
      .limit(20)
    render json: {
      issuance_enabled: RosterImports::Config.issuance_enabled?,
      commit_runs: runs.map { |run| serialize_run(run) }
    }
  end

  def show
    render json: { commit_run: serialize_run(@run) }
  end

  def create
    preview = @event.roster_import_previews
      .where(organization_id: current_organization.id)
      .find(params[:id] || params[:preview_id])

    idempotency_key = request.headers["Idempotency-Key"].to_s.strip.presence || params[:idempotency_key].to_s.strip.presence
    if idempotency_key.blank?
      return render json: {
        error: "An Idempotency-Key header is required to commit roster issuance.",
        code: "idempotency_key_required"
      }, status: :unprocessable_entity
    end

    result = RosterImports::CommitStarter.call(
      organization: current_organization,
      event: @event,
      preview: preview,
      actor: current_user,
      idempotency_key: idempotency_key,
      expected_revision: params[:expected_revision] || params[:preview_revision],
      request: request
    )

    render json: {
      commit_run: serialize_run(result.run),
      replayed: result.replayed
    }, status: result.replayed ? :ok : :created
  rescue ActiveRecord::RecordNotFound
    render json: { error: "Roster preview not found", code: "not_found" }, status: :not_found
  rescue RosterImports::Config::FeatureDisabledError => e
    render json: { error: e.message, code: "roster_issuance_disabled" }, status: :unprocessable_entity
  rescue RosterImports::Config::MissingSecretError => e
    render json: { error: e.message, code: "roster_import_unconfigured" }, status: :service_unavailable
  rescue RosterImports::CommitStarter::Error => e
    render json: { error: e.message, code: e.code }, status: e.status
  end

  def pause
    paused = RosterImports::RunControl.pause!(
      organization: current_organization,
      event: @event,
      run: @run,
      actor: current_user,
      reason: params[:reason],
      request: request
    )
    render json: { commit_run: serialize_run(paused) }
  rescue RosterImports::Config::FeatureDisabledError => e
    render json: { error: e.message, code: "roster_issuance_disabled" }, status: :unprocessable_entity
  rescue RosterImports::RunControl::Error => e
    render json: { error: e.message, code: e.code }, status: e.status
  end

  def resume
    resumed = RosterImports::RunControl.resume!(
      organization: current_organization,
      event: @event,
      run: @run,
      actor: current_user,
      request: request
    )
    render json: { commit_run: serialize_run(resumed) }
  rescue RosterImports::Config::FeatureDisabledError => e
    render json: { error: e.message, code: "roster_issuance_disabled" }, status: :unprocessable_entity
  rescue RosterImports::RunControl::Error => e
    render json: { error: e.message, code: e.code }, status: e.status
  end

  def cancel
    cancelled = RosterImports::RunControl.cancel!(
      organization: current_organization,
      event: @event,
      run: @run,
      actor: current_user,
      reason: params[:reason],
      request: request
    )
    render json: { commit_run: serialize_run(cancelled) }
  rescue RosterImports::Config::FeatureDisabledError => e
    render json: { error: e.message, code: "roster_issuance_disabled" }, status: :unprocessable_entity
  rescue RosterImports::RunControl::Error => e
    render json: { error: e.message, code: e.code }, status: e.status
  end

  private

  def set_no_store_headers
    response.headers["Cache-Control"] = "no-store, private"
    response.headers["Pragma"] = "no-cache"
  end

  def set_event
    @event = find_organization_event(params[:event_id])
  end

  def authorize_roster_issuance!
    return unless @event
    return if RosterImports::Authorization.can_issue?(user: current_user, organization: current_organization, event: @event)

    render json: {
      error: "Only the organization owner or an event-authorized manager can manage roster issuance runs.",
      code: "forbidden"
    }, status: :forbidden
  end

  def set_run
    return unless @event

    @run = @event.roster_commit_runs
      .where(organization_id: current_organization.id)
      .find(params[:id])
  rescue ActiveRecord::RecordNotFound
    render json: { error: "Roster commit run not found", code: "not_found" }, status: :not_found
  end

  def serialize_run(run)
    {
      id: run.id,
      event_id: run.event_id,
      roster_import_preview_id: run.roster_import_preview_id,
      preview_revision: run.preview_revision,
      status: run.status,
      total_eligible_rows: run.total_eligible_rows,
      processed_count: run.processed_count,
      issued_count: run.issued_count,
      already_issued_count: run.already_issued_count,
      skipped_count: run.skipped_count,
      failed_count: run.failed_count,
      held_confirmation_count: run.held_confirmation_count,
      no_email_count: run.no_email_count,
      last_processed_row_number: run.last_processed_row_number,
      pause_reason: run.pause_reason,
      failure_code: run.failure_code,
      failure_message: run.failure_message,
      started_at: run.started_at,
      paused_at: run.paused_at,
      completed_at: run.completed_at,
      metrics: run.metrics,
      created_at: run.created_at,
      updated_at: run.updated_at
    }
  end
end
