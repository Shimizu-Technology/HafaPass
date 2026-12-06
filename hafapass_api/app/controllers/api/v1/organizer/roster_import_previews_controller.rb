# frozen_string_literal: true

class Api::V1::Organizer::RosterImportPreviewsController < Api::V1::Organizer::BaseController
  DEFAULT_PER_PAGE = 50
  MAX_PER_PAGE = 200

  rescue_from ActionController::BadRequest, ActionDispatch::Http::Parameters::ParseError, Rack::BadRequest, EOFError, IOError do
    set_no_store_headers
    render json: {
      error: "Upload was malformed or interrupted before parsing completed. Re-export as UTF-8 CSV and try again.",
      code: "malformed_upload"
    }, status: :bad_request
  end

  prepend_before_action :set_no_store_headers
  before_action :set_event
  before_action :authorize_roster_access!
  before_action :require_intake_enabled!, only: %i[show create resolve_no_email destroy]
  before_action :set_preview, only: %i[resolve_no_email destroy]

  def index
    intake_enabled = RosterImports::Config.intake_enabled?

    # Close private mapped-data reads when intake is disabled (e.g., before
    # activation or during restore-before-resume preflight).
    previews = if intake_enabled
      @event.roster_import_previews
        .where(organization_id: current_organization.id)
        .order(created_at: :desc)
        .limit(10).to_a
    else
      []
    end

    event_end = RosterImports::Config.event_end_anchor(@event) if intake_enabled
    now = Time.current
    render json: {
      intake_enabled: intake_enabled,
      issuance_enabled: RosterImports::Config.issuance_enabled?,
      mail_release_enabled: RosterImports::Config.mail_release_enabled?,
      can_issue: RosterImports::Authorization.can_issue?(user: current_user, organization: current_organization, event: @event),
      event: {
        id: @event.id,
        title: @event.title,
        starts_at: @event.starts_at,
        ends_at: @event.ends_at
      },
      limits: {
        max_file_bytes: RosterImports::Config::MAX_FILE_BYTES,
        max_data_rows: RosterImports::Config::MAX_DATA_ROWS,
        max_columns: RosterImports::Config::MAX_COLUMNS,
        max_name_length: RosterImports::Config::MAX_NAME_LENGTH,
        draft_ttl_hours: RosterImports::Config::DRAFT_TTL.in_hours.to_i
      },
      previews: previews.map { |preview| serialize_preview(preview, at: now, event_end: event_end) }
    }
  end

  def show
    outcome_filter = params[:outcome].to_s.presence
    page = [params[:page].to_i, 1].max
    per_page = params[:per_page].to_i
    per_page = DEFAULT_PER_PAGE if per_page <= 0
    per_page = [per_page, MAX_PER_PAGE].min

    render_preview_page(params[:id], page: page, per_page: per_page, outcome: outcome_filter)
  end

  def create
    parsed_mapping = parse_json_param(params[:mapping])
    parsed_statuses = parse_statuses_param(params[:accepted_statuses])
    RosterImportBodyLimit.drain_remaining!(request.env)

    preview = RosterImports::PreviewBuilder.call(
      organization: current_organization,
      event: @event,
      actor: current_user,
      uploaded_file: params[:csv_file],
      source_scope: params[:source_scope],
      mapping: parsed_mapping,
      accepted_statuses: parsed_statuses,
      eligible_only_confirmed: params[:eligible_only_confirmed],
      supersede_active_previews: true,
      request: request
    )

    render_preview_page(preview.id, status: :created)
  rescue RosterImports::Config::FeatureDisabledError => e
    render json: { error: e.message, code: "roster_import_disabled" }, status: :unprocessable_entity
  rescue RosterImports::Config::MissingSecretError => e
    render json: { error: e.message, code: "roster_import_unconfigured" }, status: :service_unavailable
  rescue RosterImports::PreviewBuilder::ValidationError => e
    status = case e.code
    when "forbidden" then :forbidden
    when "tenant_mismatch" then :not_found
    when "file_too_large" then :payload_too_large
    else :unprocessable_entity
    end
    render json: { error: e.message, code: e.code }, status: status
  end

  def resolve_no_email
    # Reject any attempt to supply an inline email address.
    if params.key?(:email) || params.key?(:emails)
      return render json: {
        error: "Inline email editing is not supported. Upload a fresh corrected CSV or choose Issue without email.",
        code: "inline_email_editing_disallowed"
      }, status: :unprocessable_entity
    end

    updated_preview = RosterImports::EmailChoiceUpdater.call(
      organization: current_organization,
      event: @event,
      preview: @preview,
      actor: current_user,
      row_ids: params[:row_ids],
      choice: params[:choice],
      request: request
    )

    render json: {
      preview: serialize_preview(updated_preview, at: Time.current)
    }
  rescue RosterImports::Config::FeatureDisabledError => e
    render json: { error: e.message, code: "roster_import_disabled" }, status: :unprocessable_entity
  rescue RosterImports::EmailChoiceUpdater::Error => e
    render json: { error: e.message, code: e.code }, status: e.status
  end

  def destroy
    discarded = RosterImports::PreviewDiscarder.call(
      organization: current_organization,
      event: @event,
      preview: @preview,
      actor: current_user,
      request: request
    )
    render json: { preview: serialize_preview(discarded, at: Time.current) }
  rescue RosterImports::Config::FeatureDisabledError => e
    render json: { error: e.message, code: "roster_import_disabled" }, status: :unprocessable_entity
  rescue RosterImports::PreviewDiscarder::Error => e
    render json: { error: e.message, code: e.code }, status: e.status
  end

  private

  def render_preview_page(preview_id, page: 1, per_page: DEFAULT_PER_PAGE, outcome: nil, status: :ok)
    # Share the writers' organization → event → preview order. Compute activity,
    # counts and the response from one locked view of the preview.
    ActiveRecord::Base.transaction do
      organization = Organization.lock("FOR SHARE").find(current_organization.id)
      event = organization.events.lock("FOR SHARE").find(@event.id)
      unless RosterImports::Authorization.can_preview?(user: current_user, organization: organization, event: event)
        render json: {
          error: "Only the organization owner or an event-authorized manager can access private roster previews.",
          code: "forbidden"
        }, status: :forbidden
        next
      end

      preview = event.roster_import_previews.where(organization_id: organization.id).lock("FOR SHARE").find(preview_id)
      event_end = RosterImports::Config.event_end_anchor(event)
      now = Time.current
      rows = []
      total = 0
      total_pages = 0
      effective_page = page
      if preview.active?(at: now, event_end: event_end)
        scope = preview.rows.order(:row_number)
        scope = scope.where(outcome: outcome) if RosterImportRow::OUTCOMES.include?(outcome)
        total = scope.count
        total_pages = (total.to_f / per_page).ceil
        effective_page = total_pages.positive? ? [page, total_pages].min : 1
        rows = scope.offset((effective_page - 1) * per_page).limit(per_page).map { |row| serialize_row(row) }
      end

      render json: {
        preview: serialize_preview(preview, at: now, event_end: event_end),
        rows: rows,
        pagination: { page: effective_page, per_page: per_page, total_count: total, total_pages: total_pages }
      }, status: status
    end
  rescue ActiveRecord::RecordNotFound
    render json: { error: "Roster preview not found" }, status: :not_found
  end

  def set_no_store_headers
    response.headers["Cache-Control"] = "no-store, private"
    response.headers["Pragma"] = "no-cache"
  end

  def require_intake_enabled!
    return if RosterImports::Config.intake_enabled?

    render json: {
      error: "Roster import intake is currently disabled for this environment.",
      code: "roster_import_disabled"
    }, status: :unprocessable_entity
  end

  def set_event
    @event = find_organization_event(params[:event_id])
  end

  def authorize_roster_access!
    return unless @event
    return if RosterImports::Authorization.can_preview?(user: current_user, organization: current_organization, event: @event)

    render json: {
      error: "Only the organization owner or an event-authorized manager can access private roster previews.",
      code: "forbidden"
    }, status: :forbidden
  end

  def set_preview
    return unless @event

    @preview = @event.roster_import_previews.where(organization_id: current_organization.id).find(params[:id])
  rescue ActiveRecord::RecordNotFound
    render json: { error: "Roster preview not found" }, status: :not_found
  end

  def parse_json_param(raw)
    return {} if raw.nil?
    return raw.to_unsafe_h if raw.is_a?(ActionController::Parameters)
    return raw if raw.is_a?(Hash)

    JSON.parse(raw.to_s)
  rescue JSON::ParserError
    raise RosterImports::PreviewBuilder::ValidationError.new("Column mapping payload is invalid JSON.", code: "invalid_mapping")
  end

  def parse_statuses_param(raw)
    return [] if raw.nil?
    return raw if raw.is_a?(Array)

    parsed = JSON.parse(raw.to_s)
    parsed.is_a?(Array) ? parsed : []
  rescue JSON::ParserError
    []
  end

  def serialize_preview(preview, at: Time.current, event_end: RosterImports::Config.event_end_anchor(preview.event))
    {
      id: preview.id,
      event_id: preview.event_id,
      source_scope: preview.source_scope,
      status: preview.effective_status(at: at, event_end: event_end),
      active: preview.active?(at: at, event_end: event_end),
      revision: preview.revision,
      eligible_only_confirmed: preview.eligible_only_confirmed,
      has_status_column: preview.has_status_column,
      name_mode: preview.name_mode,
      name_order: preview.name_order,
      accepted_status_count: preview.accepted_status_count,
      counts: {
        total: preview.total_rows,
        ready: preview.ready_count,
        repeated: preview.repeated_count,
        already_issued: preview.already_issued_count,
        excluded: preview.excluded_count,
        review: preview.review_count,
        invalid: preview.invalid_count,
        no_email: preview.no_email_count
      },
      expires_at: preview.effective_expires_at(event_end: event_end),
      roster_deadline_at: preview.effective_roster_deadline_at(event_end: event_end),
      server_time: at,
      staging_purged_at: preview.staging_purged_at,
      invalidated_at: preview.invalidated_at,
      invalidation_reason: preview.invalidation_reason,
      created_at: preview.created_at
    }
  end

  def serialize_row(row)
    {
      id: row.id,
      row_number: row.row_number,
      outcome: row.outcome,
      reason_code: row.reason_code,
      display_name: row.display_name,
      email: row.email,
      academy: row.academy,
      division: row.division,
      email_choice: row.email_choice,
      source_scope: row.source_scope,
      has_member_id: row.member_id_digest.present?,
      has_registration_number: row.registration_number_digest.present?,
      matched_participant_id: row.matched_participant_id,
      duplicate_of_row_number: row.duplicate_of_row_number,
      resolvable_for_no_email: row.resolvable_for_no_email?
    }
  end
end
