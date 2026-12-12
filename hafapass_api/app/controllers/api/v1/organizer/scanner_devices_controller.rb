# frozen_string_literal: true

class Api::V1::Organizer::ScannerDevicesController < Api::V1::Organizer::BaseController
  before_action :set_event
  before_action :set_device, only: [:update, :destroy, :manifest, :scan, :sync, :recover]

  def index
    return unless authorize_organization!(:scan, event: @event)

    devices = @event.scanner_devices.includes(:user).order(created_at: :desc)
    unless OrganizationAuthorization.allowed?(
      user: current_user, organization: current_organization, permission: :manage_staff, event: @event
    )
      devices = devices.where(user: current_user)
    end
    render json: devices.map { |device| device_json(device) }
  end

  def create
    device = Admissions::DeviceRegistrar.call(
      event: @event,
      user: current_user,
      identifier: params[:identifier],
      name: params[:name],
      request: request
    )
    render json: device_json(device), status: :created
  rescue Admissions::DeviceRegistrar::RegistrationError => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  def update
    return unless authorize_device_update!

    updated = false
    @device.with_manifest_lock do
      next unless authorize_device_update!

      @device.update!(name: params[:name].presence || @device.name, last_seen_at: Time.current)
      updated = true
    end
    render json: device_json(@device) if updated
  rescue ActiveRecord::RecordInvalid => e
    render json: { errors: e.record.errors.full_messages }, status: :unprocessable_entity
  end

  def destroy
    return unless authorize_organization!(:manage_staff, event: @event)

    @device.revoke!
    head :no_content
  end

  # Door phones poll in the background with `background=1` and the digest of
  # the list they hold. Within MANIFEST_REUSE_WINDOW of a full build, a phone
  # that already holds the newest stored list is told "unchanged" without any
  # lock or write, and a phone missing it is handed that stored list without a
  # rebuild. Setup, Sync now and unknown-code checks omit `background` and
  # always rebuild under the event lock.
  MANIFEST_REUSE_WINDOW = 60.seconds

  def manifest
    return unless require_device_owner!
    return unless authorize_organization!(:scan, event: @event)
    return render_device_expired unless @device.effective?

    known_digest = params[:known_digest].presence&.to_s
    force_age_refresh = age_refresh_required?
    reusable = reusable_manifest if !force_age_refresh && ActiveModel::Type::Boolean.new.cast(params[:background])
    if reusable && reusable.digest == known_digest && @device.last_manifest_digest == known_digest
      return render json: unchanged_manifest_json(reusable)
    end

    manifest = nil
    manifest_generation = nil
    rebuilt = false
    @device.with_manifest_lock do
      return unless require_device_owner!
      return unless authorize_organization!(:scan, event: @event)
      return render_device_expired unless @device.effective?

      manifest_generation = @device.event.admission_manifest_generation
      manifest = reusable if reusable && still_reusable?(reusable, manifest_generation)
      unless manifest
        manifest = Admissions::ManifestBuilder.call(event: @device.event, actor: current_user)
        rebuilt = true
      end
      @device.update!(
        last_manifest_version: manifest.version,
        last_manifest_digest: manifest.digest,
        manifest_downloaded_at: Time.current,
        last_seen_at: Time.current
      )
    end
    record_manifest_confirmation(manifest, manifest_generation) if rebuilt
    return render json: unchanged_manifest_json(manifest) if !force_age_refresh && manifest.digest == known_digest

    # A reused list was read without its payload; load it only to hand it out.
    manifest = AdmissionManifest.find(manifest.id) unless rebuilt
    render json: manifest_json(manifest)
  rescue Admissions::ManifestBuilder::ManifestError, Admissions::ManifestSigner::ConfigurationError => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  def scan
    return unless require_device_owner!
    return unless authorize_organization!(:scan, event: @event)
    return render_device_expired unless @device.effective?
    if params.key?(:id_check_capable) && ![true, false].include?(params[:id_check_capable])
      return render json: { error: "id_check_capable must be a boolean" }, status: :unprocessable_content
    end

    result = Admissions::Reconciler.new(device: @device, actor: current_user, actions: []).preview(
      ticket_id: params[:ticket_id], credential_hash: params[:credential_hash],
      manifest_version: params[:manifest_version], kind: params[:kind], id_check_capable: params[:id_check_capable] == true
    )
    render json: result.merge(age_markers(@device.event))
  rescue Admissions::Reconciler::SyncError => e
    render json: { error: e.message }, status: :forbidden
  end

  def sync
    return unless require_device_owner!

    results = Admissions::Reconciler.call(
      device: @device,
      actor: current_user,
      actions: params[:actions]&.map { |action| action.respond_to?(:to_unsafe_h) ? action.to_unsafe_h : action },
      request: request
    )
    render json: {
      results: results.map { |result| sync_result_json(result) },
      device: device_json(@device.reload),
      summary: admission_summary,
      server_now: Time.current.iso8601(3),
      **age_markers(@device.event)
    }
  rescue Admissions::Reconciler::SyncError => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  # Separate authority from normal scanning: this never renews the device.
  def recover
    return unless authorize_organization!(:manage_staff, event: @event)
    return unless authorize_organization!(:manage_attendees, event: @event)

    results = Admissions::JournalRecovery.call(device: @device, actor: current_user,
      actions: params[:actions]&.map { |action| action.respond_to?(:to_unsafe_h) ? action.to_unsafe_h : action },
      reason: params[:reason], window_start: params[:window_start], window_end: params[:window_end],
      request: request)
    render json: { results: results.map { |result| action_json(result.action) },
      device: device_json(@device.reload), summary: admission_summary }
  rescue Admissions::Reconciler::SyncError => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  private

  def allow_scanner_link_context?
    true
  end

  def set_event
    @event = find_organization_event(params[:event_id])
  end

  def set_device
    @device = @event&.scanner_devices&.find(params[:id])
  rescue ActiveRecord::RecordNotFound
    render json: { error: "Scanner device not found" }, status: :not_found
  end

  def authorize_device_update!
    manager = OrganizationAuthorization.allowed?(
      user: current_user, organization: current_organization, permission: :manage_staff, event: @event
    )
    unless manager
      unless @device.user_id == current_user.id
        render json: { error: "You do not have permission to perform this action" }, status: :forbidden
        return false
      end

      return false unless authorize_organization!(:scan, event: @event)
    end

    if @device.status_revoked? || @device.revoked_at.present?
      render_device_expired
      return false
    end

    true
  end

  def require_device_owner!
    return true if @device.user_id == current_user.id || current_user.admin?

    render json: { error: "Scanner device belongs to another staff member" }, status: :forbidden
    false
  end

  def render_device_expired
    render json: { error: "Scanner device authorization has expired or was revoked" }, status: :forbidden
  end

  def device_json(device)
    {
      id: device.id,
      identifier: device.identifier,
      name: device.name,
      status: device.status,
      effective: device.effective?,
      authorization_expires_at: device.authorization_expires_at,
      last_manifest_version: device.last_manifest_version,
      last_manifest_digest: device.last_manifest_digest,
      manifest_downloaded_at: device.manifest_downloaded_at,
      last_synced_at: device.last_synced_at,
      last_seen_at: device.last_seen_at,
      last_sequence: device.last_sequence,
      user: { id: device.user_id, name: [device.user.first_name, device.user.last_name].compact.join(" ").presence }
    }
  end

  def age_markers(event)
    { age_rule_format: Admissions::IdEvidence::FORMAT, age_rule_revision: event.age_rule_version }
  end

  def age_refresh_required?
    return false unless ActiveModel::Type::Boolean.new.cast(params[:id_check_capable])

    age_markers(@event).any? { |key, value| params[key].to_s != value.to_s }
  end

  def manifest_confirmation_key(event_id, generation, revision)
    "admissions/manifest_confirmed/#{event_id}/#{generation}/age-#{Admissions::IdEvidence::FORMAT}-#{revision}/sponsor-#{Admissions::ManifestBuilder::SPONSOR_MARKER_FORMAT}"
  end

  # Only a full build confirms that the newest stored list still matches the
  # tickets. Reusing a list never extends its confirmation.
  def record_manifest_confirmation(manifest, generation)
    markers = manifest.payload.slice("age_rule_format", "age_rule_revision")
    Rails.cache.write(manifest_confirmation_key(manifest.event_id, generation, markers.fetch("age_rule_revision")),
      markers.merge("digest" => manifest.digest, "version" => manifest.version,
        "sponsor_marker_format" => Admissions::ManifestBuilder::SPONSOR_MARKER_FORMAT,
        "service_day_ends_at" => manifest.payload.dig("event", "service_day_ends_at")),
      expires_in: MANIFEST_REUSE_WINDOW)
  end

  # Metadata only: an unchanged poll never reads the (large) signed payload.
  REUSABLE_MANIFEST_COLUMNS = %i[id event_id version digest key_id expires_at].freeze

  def reusable_manifest
    return unless @event.published?

    confirmed = confirmed_manifest_metadata(@event)
    return unless confirmed

    latest = @event.admission_manifests.select(*REUSABLE_MANIFEST_COLUMNS).order(version: :desc).first
    latest if latest && latest.digest == confirmed["digest"] && latest.version == confirmed["version"] && reusable_stored_manifest?(latest)
  end

  # Under the event lock: still the newest list and still safe to hand out.
  def still_reusable?(manifest, generation)
    event = @device.event
    return false unless generation == @event.admission_manifest_generation && event.published? && reusable_stored_manifest?(manifest)

    confirmed = confirmed_manifest_metadata(event)
    confirmed && confirmed["digest"] == manifest.digest && event.admission_manifests.maximum(:version) == manifest.version
  end

  def confirmed_manifest_metadata(event)
    confirmed = Rails.cache.read(manifest_confirmation_key(event.id, event.admission_manifest_generation, event.age_rule_version))
    return unless confirmed.is_a?(Hash) && age_markers(event).all? { |key, value| confirmed[key.to_s] == value }
    return unless confirmed["sponsor_marker_format"] == Admissions::ManifestBuilder::SPONSOR_MARKER_FORMAT
    return unless confirmed["service_day_ends_at"].present? && Time.iso8601(confirmed["service_day_ends_at"]) > Time.current

    confirmed
  end

  def reusable_stored_manifest?(manifest)
    manifest.key_id == Admissions::ManifestSigner.key_id && manifest.expires_at > MANIFEST_REUSE_WINDOW.from_now
  end

  def unchanged_manifest_json(manifest)
    { unchanged: true, digest: manifest.digest, version: manifest.version, server_now: Time.current.iso8601(3) }
  end

  def manifest_json(manifest)
    {
      payload: manifest.payload,
      server_now: Time.current.iso8601(3),
      digest: manifest.digest,
      signature: manifest.signature,
      algorithm: manifest.algorithm,
      key_id: manifest.key_id,
      public_key_spki: Admissions::ManifestSigner.public_key_spki
    }
  end

  def action_json(action)
    details = action.metadata.slice(
      "prior_entry_at", "prior_gate_name", "elapsed_minutes", "remaining_minutes",
      "cooldown_minutes", "retry_after_at", "re_entry", "re_entry_number",
      "re_entry_count", "re_entry_max_count", "cutoff_at", "gate_name",
      "offline_conflict", "winner_by_occurred_at", "override_action",
      "waiver_unverified", "waiver_verified_at_door", "id_check_scope"
    )
    json = {
      action_uuid: action.action_uuid,
      ticket_id: action.ticket_id,
      kind: action.submitted_kind,
      source: action.source,
      result: action.result,
      reason_code: action.reason_code,
      sequence: action.sequence,
      occurred_at: action.occurred_at,
      received_at: action.received_at,
      attendee: action.attendee_snapshot
    }
    json[:details] = details if details.any?
    json[:id_check_outcome] = action.id_check_outcome if action.id_check_outcome
    if action.result_accepted? && Admissions::IdEvidence::CHECKED_OUTCOMES.include?(action.id_check_outcome)
      json[:id_check_coverage] = Admissions::IdEvidence.coverage_json(action)
    end
    json[:last_id_denial] = Admissions::IdEvidence.denial_json(action) if action.kind_id_denied?
    json
  end

  def sync_result_json(result)
    action = result.action
    json = action_json(action)
    if action.source_online? && (action.kind_admit? || action.kind_exit?) && action.result_accepted? && result.ticket
      ticket_payload = Admissions::DoorPayload.call(result.ticket).merge(ticket_id: result.ticket.id)
      if @event.re_entry_enabled?
        ticket_payload.merge!(
          occupancy_state: result.ticket.occupancy_state,
          occupancy_day: result.ticket.occupancy_day&.iso8601,
          re_entry_count: result.ticket.re_entry_count
        )
      end
      json[:ticket] = ticket_payload
    end
    json
  end

  def admission_summary
    Admissions::Counts.call(event: @event)
  end
end
