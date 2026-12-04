# frozen_string_literal: true

class Api::V1::Organizer::RosterImportPreviewsController < Api::V1::Organizer::BaseController
  DEFAULT_PER_PAGE = 50
  MAX_PER_PAGE = 200

  before_action :set_no_store_headers
  before_action :set_event
  before_action :authorize_roster_access!
  before_action :set_preview, only: %i[show resolve_no_email destroy]

  def index
    previews = @event.roster_import_previews
      .where(organization_id: current_organization.id)
      .order(created_at: :desc)
      .limit(10)

    render json: {
      intake_enabled: RosterImports::Config.intake_enabled?,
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
      previews: previews.map { |preview| serialize_preview(preview) }
    }
  end

  def show
    outcome_filter = params[:outcome].to_s.presence
    page = [params[:page].to_i, 1].max
    per_page = params[:per_page].to_i
    per_page = DEFAULT_PER_PAGE if per_page <= 0
    per_page = [per_page, MAX_PER_PAGE].min

    rows_scope = @preview.rows.order(:row_number)
    if outcome_filter && RosterImportRow::OUTCOMES.include?(outcome_filter)
      rows_scope = rows_scope.where(outcome: outcome_filter)
    end

    total_filtered = rows_scope.count
    rows = rows_scope.offset((page - 1) * per_page).limit(per_page)

    render json: {
      preview: serialize_preview(@preview),
      rows: rows.map { |row| serialize_row(row) },
      pagination: {
        page: page,
        per_page: per_page,
        total_count: total_filtered,
        total_pages: (total_filtered.to_f / per_page).ceil
      }
    }
  end

  def create
    unless RosterImports::Config.intake_enabled?
      return render json: {
        error: "Roster import intake is currently disabled for this environment.",
        code: "roster_import_disabled"
      }, status: :unprocessable_entity
    end

    parsed_mapping = parse_json_param(params[:mapping])
    parsed_statuses = parse_statuses_param(params[:accepted_statuses])

    preview = RosterImports::PreviewBuilder.call(
      organization: current_organization,
      event: @event,
      actor: current_user,
      uploaded_file: params[:csv_file],
      source_scope: params[:source_scope],
      mapping: parsed_mapping,
      accepted_statuses: parsed_statuses,
      eligible_only_confirmed: params[:eligible_only_confirmed],
      request: request
    )

    first_rows = preview.rows.order(:row_number).limit(DEFAULT_PER_PAGE)
    render json: {
      preview: serialize_preview(preview),
      rows: first_rows.map { |row| serialize_row(row) },
      pagination: {
        page: 1,
        per_page: DEFAULT_PER_PAGE,
        total_count: preview.total_rows,
        total_pages: (preview.total_rows.to_f / DEFAULT_PER_PAGE).ceil
      }
    }, status: :created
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
    unless RosterImports::Config.intake_enabled?
      return render json: {
        error: "Roster import intake is currently disabled for this environment.",
        code: "roster_import_disabled"
      }, status: :unprocessable_entity
    end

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
      choice: params[:choice].presence || "issue_without_email",
      request: request
    )

    render json: {
      preview: serialize_preview(updated_preview)
    }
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
    render json: { preview: serialize_preview(discarded) }
  end

  private

  def set_no_store_headers
    response.headers["Cache-Control"] = "no-store, private"
    response.headers["Pragma"] = "no-cache"
  end

  def set_event
    @event = find_organization_event(params[:event_id])
  end

  def authorize_roster_access!
    return unless @event

    authorize_organization!(:manage_attendees, event: @event)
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

  def serialize_preview(preview)
    {
      id: preview.id,
      event_id: preview.event_id,
      source_scope: preview.source_scope,
      status: preview.status,
      active: preview.active?,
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
        excluded: preview.excluded_count,
        review: preview.review_count,
        invalid: preview.invalid_count,
        no_email: preview.no_email_count
      },
      expires_at: preview.expires_at,
      roster_deadline_at: preview.roster_deadline_at,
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
      email_choice: row.email_choice,
      source_scope: row.source_scope,
      has_member_id: row.member_id_digest.present?,
      has_registration_number: row.registration_number_digest.present?,
      duplicate_of_row_number: row.duplicate_of_row_number,
      resolvable_for_no_email: row.resolvable_for_no_email?
    }
  end
end
