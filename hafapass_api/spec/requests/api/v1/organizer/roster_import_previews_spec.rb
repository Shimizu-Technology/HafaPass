# frozen_string_literal: true

require "rails_helper"
require "tempfile"

RSpec.describe "Api::V1::Organizer::RosterImportPreviews", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:other_organization) { create(:organization) }
  let(:owner) { create(:user) }
  let(:scanner_user) { create(:user) }
  let(:other_owner) { create(:user) }
  let(:no_org_user) { create(:user) }
  let(:admin_user) { create(:user, role: :admin) }

  let!(:owner_membership) { create(:organization_membership, organization: organization, user: owner, role: :owner, status: :active) }
  let!(:scanner_membership) { create(:organization_membership, organization: organization, user: scanner_user, role: :scanner, status: :active) }
  let!(:other_membership) { create(:organization_membership, organization: other_organization, user: other_owner, role: :owner, status: :active) }

  let(:event) { create(:event, organization: organization, title: "Secret Tournament Title 2027", starts_at: 10.days.from_now, ends_at: 10.days.from_now + 6.hours) }
  let!(:scanner_assignment) { create(:event_staff_assignment, event: event, user: scanner_user, role: :scanner) }

  def auth_headers_for(user, org: organization)
    allow(ClerkAuthenticator).to receive(:verify).with("token-#{user.id}").and_return({ "sub" => user.clerk_id, "email" => user.email })
    headers = { "Authorization" => "Bearer token-#{user.id}" }
    headers["X-Organization-Id"] = org.id.to_s if org
    headers
  end

  def csv_upload(body, filename: "synthetic_roster.csv")
    tf = Tempfile.new(["req-roster", ".csv"])
    tf.binmode
    tf.write(body)
    tf.rewind
    Rack::Test::UploadedFile.new(tf.path, "text/csv", original_filename: filename)
  end

  it "allows authorized organizer preview with no-store headers, requires explicit literal choices, strips event_title from roster audits, and blocks inline email editing" do
    csv = "Full Name,Email,Member ID\nRen Takahashi,ren@example.test,00042\nNo Email Athlete,,00043\n"

    # Non-literal eligible_only_confirmed ("1", "yes") is rejected
    post "/api/v1/organizer/events/#{event.id}/roster_import_previews",
      params: {
        csv_file: csv_upload(csv),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2" }.to_json,
        eligible_only_confirmed: "1"
      },
      headers: auth_headers_for(owner)

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("eligible_only_confirmation_required")
    expect(response.headers["Cache-Control"]).to include("no-store")

    post "/api/v1/organizer/events/#{event.id}/roster_import_previews",
      params: {
        csv_file: csv_upload(csv, filename: "PRIVATE_COPA_GI_2027.csv"),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2" }.to_json,
        eligible_only_confirmed: "true"
      },
      headers: auth_headers_for(owner)

    expect(response).to have_http_status(:created)
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(response.headers["Cache-Control"]).to include("private")

    body = response.parsed_body
    preview_id = body.dig("preview", "id")
    expect(body.dig("preview", "counts", "ready")).to eq(1)
    expect(body.dig("preview", "counts", "review")).to eq(1)
    expect(body["rows"].first["has_member_id"]).to be(true)
    expect(body.to_s).not_to include("00042")

    # Organizer display context must NOT snapshot free-text event_title for roster actions
    created_audit = AuditLog.where(action: "roster_import.preview_created").last
    expect(created_audit.metadata).not_to have_key("event_title")
    expect(created_audit.metadata.to_s).not_to include("Secret Tournament Title 2027")
    expect(created_audit.metadata.to_s).not_to include("PRIVATE_COPA_GI_2027")

    no_email_row_id = body["rows"].find { |r| r["reason_code"] == "missing_email" }["id"]

    # Omitted or non-literal choice is refused (never defaults to issue_without_email)
    patch "/api/v1/organizer/events/#{event.id}/roster_import_previews/#{preview_id}/resolve_no_email",
      params: { row_ids: [no_email_row_id] },
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("invalid_choice")
    expect(response.headers["Cache-Control"]).to include("no-store")

    # Inline email editing is explicitly refused
    patch "/api/v1/organizer/events/#{event.id}/roster_import_previews/#{preview_id}/resolve_no_email",
      params: { row_ids: [no_email_row_id], email: "edited@example.test" },
      headers: auth_headers_for(owner)

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("inline_email_editing_disallowed")
    expect(response.headers["Cache-Control"]).to include("no-store")

    # Explicit literal issue_without_email succeeds
    patch "/api/v1/organizer/events/#{event.id}/roster_import_previews/#{preview_id}/resolve_no_email",
      params: { row_ids: [no_email_row_id], choice: "issue_without_email" },
      headers: auth_headers_for(owner)

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("preview", "counts", "ready")).to eq(2)
    expect(response.parsed_body.dig("preview", "counts", "no_email")).to eq(1)
    resolved_audit = AuditLog.where(action: "roster_import.no_email_resolved").last
    expect(resolved_audit.metadata).not_to have_key("event_title")

    # Admin erasure rejects naked row_ids and unverified requests
    post "/api/v1/admin/events/#{event.id}/roster_import_erasures",
      params: { row_ids: [no_email_row_id] },
      headers: auth_headers_for(admin_user)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("naked_row_ids_disallowed")
    expect(response.headers["Cache-Control"]).to include("no-store")

    # Admin erasure rejects request-supplied manual_verification bypass and requires explicit case subject binding
    guardian = create(:user, email: "guardian@example.test")
    unbound_case = PrivacyRequest.create!(
      kind: "deletion",
      status: "verified",
      user: guardian,
      requester_email: guardian.email,
      verified_emails: [guardian.email],
      verified_at: Time.current,
      verified_by: admin_user
    )

    post "/api/v1/admin/events/#{event.id}/roster_import_erasures",
      params: {
        privacy_request_id: unbound_case.id,
        reference_type: "member_id",
        reference_value: "00043",
        manual_verification: "true",
        verification_basis: "guardian_authority_verified"
      },
      headers: auth_headers_for(admin_user)

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("request_self_verification_disallowed")
    expect(response.headers["Cache-Control"]).to include("no-store")

    # Admin erasure succeeds when the verified deletion PrivacyRequest carries an explicit digest subject binding
    verified_case = PrivacyRequest.create!(
      kind: "deletion",
      status: "verified",
      user: guardian,
      requester_email: guardian.email,
      verified_emails: [guardian.email],
      verified_at: Time.current,
      verified_by: admin_user,
      result: {
        RosterImports::IndividualEraser::SUBJECT_BINDING_KEY => RosterImports::IndividualEraser.build_subject_binding(
          event: event,
          reference_type: "member_id",
          reference_value: "00043",
          verification_basis: "guardian_authority_verified",
          verified_by: admin_user,
          verified_at: Time.current
        )
      }
    )

    post "/api/v1/admin/events/#{event.id}/roster_import_erasures",
      params: {
        privacy_request_id: verified_case.id,
        reference_type: "member_id",
        reference_value: "00043"
      },
      headers: auth_headers_for(admin_user)

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["erased_row_count"]).to eq(1)
    expect(response.parsed_body["privacy_request_id"]).to eq(verified_case.id)
    expect(response.parsed_body["binding_mode"]).to eq("case_subject_binding")
    expect(response.parsed_body["evidence_chunk_count"]).to eq(1)
    expect(response.parsed_body["erasure_operation_id"]).to be_present
    expect(response.headers["Cache-Control"]).to include("no-store")

    # Show returns zero rows (no names/emails) for invalidated preview
    get "/api/v1/organizer/events/#{event.id}/roster_import_previews/#{preview_id}",
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(response.parsed_body["rows"]).to eq([])
    expect(response.parsed_body.to_s).not_to include("Ren Takahashi")
    expect(response.parsed_body.to_s).not_to include("ren@example.test")

    # Invalidated preview refuses further mutations and organizer discard
    patch "/api/v1/organizer/events/#{event.id}/roster_import_previews/#{preview_id}/resolve_no_email",
      params: { row_ids: [no_email_row_id], choice: "issue_without_email" },
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("preview_not_active")

    delete "/api/v1/organizer/events/#{event.id}/roster_import_previews/#{preview_id}",
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("preview_not_active")
  end

  it "returns no names or emails on show/index for clock-expired previews even before purge runs" do
    csv = "Full Name,Email,Member ID\nClock Athlete,clock@example.test,00051\n"
    post "/api/v1/organizer/events/#{event.id}/roster_import_previews",
      params: {
        csv_file: csv_upload(csv),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2" }.to_json,
        eligible_only_confirmed: "true"
      },
      headers: auth_headers_for(owner)

    preview_id = response.parsed_body.dig("preview", "id")
    RosterImportPreview.where(id: preview_id).update_all(created_at: 80.hours.ago, expires_at: 1.minute.ago)

    get "/api/v1/organizer/events/#{event.id}/roster_import_previews/#{preview_id}",
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("preview", "active")).to be(false)
    expect(response.parsed_body.dig("preview", "status")).to eq("expired")
    expect(response.parsed_body["rows"]).to eq([])
    expect(response.parsed_body.to_s).not_to include("Clock Athlete", "clock@example.test")

    get "/api/v1/organizer/events/#{event.id}/roster_import_previews",
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["previews"].first["active"]).to be(false)
    expect(response.parsed_body.to_s).not_to include("Clock Athlete", "clock@example.test")
  end

  it "persists a shortened organizer cutoff and refuses to reopen the preview after rescheduling again" do
    path = "/api/v1/organizer/events/#{event.id}/roster_import_previews"
    post path, params: {
      csv_file: csv_upload("Name,Email\nPrivate Subject,subject@example.test\n"),
      source_scope: "gi", mapping: { full_name_column: 0, email_column: 1 }.to_json, eligible_only_confirmed: "true"
    }, headers: auth_headers_for(owner)
    expect(response).to have_http_status(:created)
    preview = RosterImportPreview.find(response.parsed_body.dig("preview", "id"))

    shorter_end = 1.hour.from_now.change(usec: 0)
    put "/api/v1/organizer/events/#{event.id}", as: :json,
      params: { starts_at: 30.minutes.from_now.iso8601, doors_open_at: Time.current.iso8601, ends_at: shorter_end.iso8601 },
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:ok)
    expect(preview.reload.expires_at).to eq(shorter_end)
    expect(preview.roster_deadline_at).to eq(shorter_end + 14.days)

    travel_to(shorter_end + 1.minute) do
      put "/api/v1/organizer/events/#{event.id}", as: :json,
        params: { starts_at: 5.days.from_now.iso8601, ends_at: (5.days.from_now + 4.hours).iso8601 }, headers: auth_headers_for(owner)
      expect(response).to have_http_status(:ok)
      get "#{path}/#{preview.id}", headers: auth_headers_for(owner)
      expect(response.parsed_body).to include("rows" => [], "preview" => include("active" => false))
      expect(response.headers["Cache-Control"]).to include("no-store")
      expect(RosterImports::Purger.call(event_id: event.id, dry_run: true).eligible_expired_previews).to eq(1)
    end
  end

  it "shortens pass-event preview deadlines when an included night changes dates, cancels, or is removed, and never reopens them" do
    now = Time.current.change(usec: 0)
    pass_event = create(:event, organization: organization,
      starts_at: now + 1.hour, doors_open_at: now, ends_at: now + 2.hours, status: :published)
    night_event = create(:event, organization: organization,
      starts_at: now + 10.days, doors_open_at: now + 10.days - 1.hour, ends_at: now + 10.days + 4.hours, status: :published)
    pass_tt = create(:ticket_type, event: pass_event, is_pass: true)
    TicketTypeIncludedEvent.create!(ticket_type: pass_tt, included_event: night_event, position: 0)

    path = "/api/v1/organizer/events/#{pass_event.id}/roster_import_previews"
    post path, params: {
      csv_file: csv_upload("Name,Email,Status\nPass Athlete,pass@example.test,Confirmed\nExcluded,hidden-suppressed@example.test,Cancelled\n"),
      source_scope: "gi",
      mapping: { full_name_column: 0, email_column: 1, status_column: 2 }.to_json,
      accepted_statuses: ["Confirmed"].to_json
    }, headers: auth_headers_for(owner)
    expect(response).to have_http_status(:created)
    expect(response.parsed_body.dig("preview", "server_time")).to be_present
    expect(response.body).not_to include("contact_hold_digest", "hidden-suppressed@example.test")

    preview = RosterImportPreview.find(response.parsed_body.dig("preview", "id"))
    expect(preview.expires_at).to be > (now + 70.hours)
    expect(preview.roster_deadline_at).to eq(night_event.ends_at + 14.days)

    # 1. Shortening the included night event's dates persists the shorter cutoff on pass_event's preview
    #    (pass_event is pass-only, so effective_ends_at drops to [pass_event.starts_at, night_event.ends_at].max == shorter_night_end)
    shorter_night_end = (now + 1.hour).change(usec: 0)
    put "/api/v1/organizer/events/#{night_event.id}", as: :json,
      params: {
        starts_at: (now + 30.minutes).iso8601,
        doors_open_at: now.iso8601,
        ends_at: shorter_night_end.iso8601,
        change_reason: "Moved night earlier"
      },
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:ok)
    expect(preview.reload.expires_at).to eq(shorter_night_end)
    expect(preview.roster_deadline_at).to eq(shorter_night_end + 14.days)

    # Extending the included night back out AFTER the shortened cutoff MUST NOT reopen the preview or retention window
    travel_to(shorter_night_end + 5.minutes) do
      put "/api/v1/organizer/events/#{night_event.id}", as: :json,
        params: {
          starts_at: (now + 12.days).iso8601,
          doors_open_at: (now + 12.days - 1.hour).iso8601,
          ends_at: (now + 12.days + 4.hours).iso8601,
          change_reason: "Moved night back out"
        },
        headers: auth_headers_for(owner)
      expect(response).to have_http_status(:ok)

      get "#{path}/#{preview.id}", headers: auth_headers_for(owner)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("rows" => [], "preview" => include("active" => false))
      expect(Time.iso8601(response.parsed_body.dig("preview", "expires_at"))).to eq(shorter_night_end)
      expect(Time.iso8601(response.parsed_body.dig("preview", "roster_deadline_at"))).to eq(shorter_night_end + 14.days)
      expect(RosterImports::Purger.call(event_id: pass_event.id, dry_run: true).eligible_expired_previews).to eq(1)
    end

    # 2. Removing an included night via TicketTypesController#update persists the shorter cutoff and never reopens
    pass_event_two = create(:event, organization: organization,
      starts_at: now + 1.hour, doors_open_at: now, ends_at: now + 3.hours, status: :published)
    night_two = create(:event, organization: organization,
      starts_at: now + 8.days, doors_open_at: now + 8.days - 1.hour, ends_at: now + 8.days + 4.hours, status: :published)
    create(:ticket_type, event: pass_event_two, is_pass: false)
    pass_tt_two = create(:ticket_type, event: pass_event_two, is_pass: true)
    TicketTypeIncludedEvent.create!(ticket_type: pass_tt_two, included_event: night_two, position: 0)

    post "/api/v1/organizer/events/#{pass_event_two.id}/roster_import_previews", params: {
      csv_file: csv_upload("Name,Email\nPass Two,pass2@example.test\n"),
      source_scope: "gi", mapping: { full_name_column: 0, email_column: 1 }.to_json, eligible_only_confirmed: "true"
    }, headers: auth_headers_for(owner)
    expect(response).to have_http_status(:created)
    preview_two = RosterImportPreview.find(response.parsed_body.dig("preview", "id"))
    expect(preview_two.roster_deadline_at).to eq(night_two.ends_at + 14.days)

    put "/api/v1/organizer/events/#{pass_event_two.id}/ticket_types/#{pass_tt_two.id}", as: :json,
      params: { included_event_ids: [] },
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:ok)
    expect(preview_two.reload.expires_at).to eq(pass_event_two.ends_at)
    expect(preview_two.roster_deadline_at).to eq(pass_event_two.ends_at + 14.days)

    put "/api/v1/organizer/events/#{pass_event_two.id}/ticket_types/#{pass_tt_two.id}", as: :json,
      params: { included_event_ids: [night_two.id] },
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:ok)
    expect(preview_two.reload.expires_at).to eq(pass_event_two.ends_at)
    expect(preview_two.roster_deadline_at).to eq(pass_event_two.ends_at + 14.days)

    # 3. Cancelling an included night via EventLifecycle persists the shorter cutoff on pass_event's preview
    pass_event_three = create(:event, organization: organization,
      starts_at: now + 1.hour, doors_open_at: now, ends_at: now + 4.hours, status: :published)
    night_three = create(:event, organization: organization,
      starts_at: now + 9.days, doors_open_at: now + 9.days - 1.hour, ends_at: now + 9.days + 4.hours, status: :published)
    create(:ticket_type, event: pass_event_three, is_pass: false)
    pass_tt_three = create(:ticket_type, event: pass_event_three, is_pass: true)
    TicketTypeIncludedEvent.create!(ticket_type: pass_tt_three, included_event: night_three, position: 0)

    post "/api/v1/organizer/events/#{pass_event_three.id}/roster_import_previews", params: {
      csv_file: csv_upload("Name,Email\nPass Three,pass3@example.test\n"),
      source_scope: "gi", mapping: { full_name_column: 0, email_column: 1 }.to_json, eligible_only_confirmed: "true"
    }, headers: auth_headers_for(owner)
    expect(response).to have_http_status(:created)
    preview_three = RosterImportPreview.find(response.parsed_body.dig("preview", "id"))
    expect(preview_three.roster_deadline_at).to eq(night_three.ends_at + 14.days)

    EventLifecycle.call(event: night_three, action: :cancel, actor: owner, reason: "Night cancelled")
    expect(preview_three.reload.expires_at).to eq(pass_event_three.ends_at)
    expect(preview_three.roster_deadline_at).to eq(pass_event_three.ends_at + 14.days)
  end

  it "does not return rows when a preview becomes inactive before the create response" do
    allow(RosterImports::PreviewBuilder).to receive(:call).and_wrap_original do |call, **args|
      call.call(**args).tap do |preview|
        preview.class.where(id: preview.id).update_all(status: "invalidated", invalidated_at: Time.current,
          invalidation_reason: "individual_erasure")
      end
    end

    post "/api/v1/organizer/events/#{event.id}/roster_import_previews", params: {
      csv_file: csv_upload("Name,Email\nPrivate Subject,subject@example.test\n"),
      source_scope: "gi", mapping: { full_name_column: 0, email_column: 1 }.to_json, eligible_only_confirmed: "true"
    }, headers: auth_headers_for(owner)
    expect(response).to have_http_status(:created)
    expect(response.parsed_body).to include("rows" => [], "preview" => include("active" => false),
      "pagination" => include("total_count" => 0))
    expect(response.body).not_to include("subject@example.test")
  end

  it "closes private mapped-data reads and organizer writes when intake is disabled (e.g. during restore)" do
    csv = "Full Name,Email,Member ID\nRestored Athlete,restored@example.test,00061\n"
    post "/api/v1/organizer/events/#{event.id}/roster_import_previews",
      params: {
        csv_file: csv_upload(csv),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2" }.to_json,
        eligible_only_confirmed: "true"
      },
      headers: auth_headers_for(owner)
    preview_id = response.parsed_body.dig("preview", "id")

    allow(RosterImports::Config).to receive(:intake_enabled?).and_return(false)

    get "/api/v1/organizer/events/#{event.id}/roster_import_previews",
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(response.parsed_body["intake_enabled"]).to be(false)
    expect(response.parsed_body["previews"]).to eq([])

    get "/api/v1/organizer/events/#{event.id}/roster_import_previews/#{preview_id}",
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("roster_import_disabled")
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(response.body).not_to include("Restored Athlete", "restored@example.test")

    delete "/api/v1/organizer/events/#{event.id}/roster_import_previews/#{preview_id}",
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("roster_import_disabled")
    expect(response.headers["Cache-Control"]).to include("no-store")
  end

  it "maintains no-store on every roster outcome including inherited auth/admin/org early returns" do
    # Unauthenticated organizer route -> 401 with no-store
    get "/api/v1/organizer/events/#{event.id}/roster_import_previews"
    expect(response).to have_http_status(:unauthorized)
    expect(response.headers["Cache-Control"]).to include("no-store")

    # Authenticated user with no organization membership -> 403 with no-store
    get "/api/v1/organizer/events/#{event.id}/roster_import_previews",
      headers: auth_headers_for(no_org_user, org: nil)
    expect(response).to have_http_status(:forbidden)
    expect(response.headers["Cache-Control"]).to include("no-store")

    # Scan-only staff -> 403 with no-store
    get "/api/v1/organizer/events/#{event.id}/roster_import_previews",
      headers: auth_headers_for(scanner_user)
    expect(response).to have_http_status(:forbidden)
    expect(response.headers["Cache-Control"]).to include("no-store")

    # Cross-org event -> 404 with no-store
    get "/api/v1/organizer/events/#{event.id}/roster_import_previews",
      headers: auth_headers_for(other_owner, org: other_organization)
    expect(response).to have_http_status(:not_found)
    expect(response.headers["Cache-Control"]).to include("no-store")

    # Unauthenticated admin erasure -> 401 with no-store
    post "/api/v1/admin/events/#{event.id}/roster_import_erasures"
    expect(response).to have_http_status(:unauthorized)
    expect(response.headers["Cache-Control"]).to include("no-store")

    # Non-admin on admin erasure -> 403 with no-store
    post "/api/v1/admin/events/#{event.id}/roster_import_erasures",
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:forbidden)
    expect(response.headers["Cache-Control"]).to include("no-store")
  end

  it "applies no-store to an exception rendered by Rails" do
    allow(RosterImports::PreviewBuilder).to receive(:call).and_raise(ActionController::UnknownFormat)
    post "/api/v1/organizer/events/#{event.id}/roster_import_previews",
      headers: auth_headers_for(owner)

    expect(response).to have_http_status(:not_acceptable)
    expect(response.headers["Cache-Control"]).to include("private", "no-store")
    expect(response.headers["Pragma"]).to eq("no-cache")
  end

  it "refuses draft event deletion when staged roster data exists while keeping empty draft deletion working" do
    empty_draft = create(:event, organization: organization, status: :draft, starts_at: 10.days.from_now, ends_at: 10.days.from_now + 4.hours)
    delete "/api/v1/organizer/events/#{empty_draft.id}", headers: auth_headers_for(owner)
    expect(response).to have_http_status(:no_content)
    expect(Event.exists?(empty_draft.id)).to be(false)

    staged_draft = create(:event, organization: organization, status: :draft, starts_at: 10.days.from_now, ends_at: 10.days.from_now + 4.hours)
    post "/api/v1/organizer/events/#{staged_draft.id}/roster_import_previews",
      params: {
        csv_file: csv_upload("Full Name,Email,Member ID\nHeld Athlete,held@example.test,00091\n"),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2" }.to_json,
        eligible_only_confirmed: "true"
      },
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:created)

    LegalHold.place!(scope_type: "event", scope_value: staged_draft.id.to_s, reason: "Synthetic hold protecting draft roster preview", actor: admin_user)

    delete "/api/v1/organizer/events/#{staged_draft.id}", headers: auth_headers_for(owner)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("roster_import_records_present")
    expect(Event.exists?(staged_draft.id)).to be(true)
    expect(staged_draft.roster_import_previews.count).to eq(1)
    expect(staged_draft.roster_import_rows.count).to eq(1)
  end

  it "bounds oversized uploads and malformed/interrupted multipart requests with no-store and cleans up Rack tempfiles" do
    # 1. Oversized CONTENT_LENGTH header rejected pre-parse
    post "/api/v1/organizer/events/#{event.id}/roster_import_previews",
      params: "",
      headers: auth_headers_for(owner).merge("CONTENT_LENGTH" => (RosterImportBodyLimit::MAX_BODY_BYTES + 1).to_s)
    expect(response).to have_http_status(:payload_too_large)
    expect(response.parsed_body["code"]).to eq("file_too_large")
    expect(response.headers["Cache-Control"]).to include("no-store")

    # 1b. Streamed overflow without oversized CONTENT_LENGTH exercises BoundedInput through the full request stack
    stream_boundary = "----HafaPassStreamOverflowBoundary"
    oversized_body = "--#{stream_boundary}\r\n" \
      "Content-Disposition: form-data; name=\"csv_file\"; filename=\"large.csv\"\r\n" \
      "Content-Type: text/csv\r\n\r\n" \
      "Full Name,Email\n" + ("A,a@example.test\n" * ((RosterImportBodyLimit::MAX_BODY_BYTES / 17) + 200)) +
      "\r\n--#{stream_boundary}--\r\n"
    expect(oversized_body.bytesize).to be > RosterImportBodyLimit::MAX_BODY_BYTES
    post "/api/v1/organizer/events/#{event.id}/roster_import_previews",
      params: oversized_body,
      headers: auth_headers_for(owner).merge(
        "CONTENT_TYPE" => "multipart/form-data; boundary=#{stream_boundary}",
        "CONTENT_LENGTH" => nil
      )
    expect(response).to have_http_status(:payload_too_large)
    expect(response.parsed_body["code"]).to eq("file_too_large")
    expect(response.headers["Cache-Control"]).to include("no-store")

    # 1c. Oversized trailing multipart epilogue after closing boundary returns 413 without persisting a preview
    epilogue_boundary = "----HafaPassEpilogueBoundary"
    valid_prefix = "--#{epilogue_boundary}\r\n" \
      "Content-Disposition: form-data; name=\"source_scope\"\r\n\r\ngi\r\n" \
      "--#{epilogue_boundary}\r\n" \
      "Content-Disposition: form-data; name=\"mapping\"\r\n\r\n" \
      "{\"name_mode\":\"full\",\"full_name_column\":\"0\",\"email_column\":\"1\"}\r\n" \
      "--#{epilogue_boundary}\r\n" \
      "Content-Disposition: form-data; name=\"eligible_only_confirmed\"\r\n\r\ntrue\r\n" \
      "--#{epilogue_boundary}\r\n" \
      "Content-Disposition: form-data; name=\"csv_file\"; filename=\"ok.csv\"\r\n" \
      "Content-Type: text/csv\r\n\r\n" \
      "Full Name,Email\nAna Cruz,ana@example.test\n\r\n" \
      "--#{epilogue_boundary}--\r\n"
    epilogue_body = valid_prefix + ("Z" * (RosterImportBodyLimit::MAX_BODY_BYTES - valid_prefix.bytesize + 256))
    previews_before = RosterImportPreview.count
    post "/api/v1/organizer/events/#{event.id}/roster_import_previews",
      params: epilogue_body,
      headers: auth_headers_for(owner).merge(
        "CONTENT_TYPE" => "multipart/form-data; boundary=#{epilogue_boundary}",
        "CONTENT_LENGTH" => nil
      )
    expect(response).to have_http_status(:payload_too_large)
    expect(response.parsed_body["code"]).to eq("file_too_large")
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(RosterImportPreview.count).to eq(previews_before)

    # 2. Malformed/truncated multipart body cleans up Rack tempfiles, leaks no filename, returns 400 no-store
    events = []
    subscriber = ActiveSupport::Notifications.subscribe("roster_import.upload_request") do |*, payload|
      events << payload
    end

    spool_root = RosterImports::TempSpool.root_dir
    before_entries = Dir.exist?(spool_root) ? Dir.children(spool_root) : []

    boundary = "----HafaPassBrokenBoundary"
    truncated_multipart = "--#{boundary}\r\n" \
      "Content-Disposition: form-data; name=\"csv_file\"; filename=\"SENSITIVE_ATHLETE_LIST.csv\"\r\n" \
      "Content-Type: text/csv\r\n\r\n" \
      "Full Name,Email\nPartial Row,partial@example.test\n" # intentionally missing closing boundary

    post "/api/v1/organizer/events/#{event.id}/roster_import_previews",
      params: truncated_multipart,
      headers: auth_headers_for(owner).merge(
        "CONTENT_TYPE" => "multipart/form-data; boundary=#{boundary}"
      )

    expect(response).to have_http_status(:bad_request)
    expect(response.parsed_body["code"]).to eq("malformed_upload")
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(response.body).not_to include("SENSITIVE_ATHLETE_LIST")
    expect(response.body).not_to include(boundary)

    after_entries = Dir.exist?(spool_root) ? Dir.children(spool_root) : []
    expect(after_entries - before_entries).to be_empty
    expect(events.last).to include(status: 400, outcome_code: "malformed_upload")
    expect(events.last.fetch(:tempfiles_created)).to be_positive
    expect(events.last).to include(tempfiles_cleaned: events.last.fetch(:tempfiles_created), request_dir_cleaned: true)
    expect(events.last.to_s).not_to include("SENSITIVE_ATHLETE_LIST")
  ensure
    ActiveSupport::Notifications.unsubscribe(subscriber) if subscriber
  end

  it "preserves event_title display context for non-roster organizer actions while omitting it for roster actions" do
    non_roster_ctx = AuditDisplayContext.call(action: "guest_list.created", record: double("GuestListEntry", class: double(name: "Other")), event: event)
    expect(non_roster_ctx[:event_title]).to eq("Secret Tournament Title 2027")

    roster_ctx = AuditDisplayContext.call(action: "roster_import.preview_created", record: double("Preview", class: double(name: "RosterImportPreview")), event: event)
    expect(roster_ctx).to eq({})
  end

  it "clamps page to total_pages on preview show when a later page becomes empty" do
    post "/api/v1/organizer/events/#{event.id}/roster_import_previews",
      params: {
        csv_file: csv_upload("Full Name,Email\nAna Cruz,\n"),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1" }.to_json,
        eligible_only_confirmed: "true"
      },
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:created)
    preview_id = response.parsed_body.dig("preview", "id")

    get "/api/v1/organizer/events/#{event.id}/roster_import_previews/#{preview_id}",
      params: { outcome: "review", page: 2, per_page: 50 },
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["pagination"]).to include("page" => 1, "total_pages" => 1, "total_count" => 1)
    expect(response.parsed_body["rows"].size).to eq(1)
  end

  it "shortens roster preview cutoffs when deleting the last regular ticket type on a mixed event" do
    now = Time.current.change(usec: 0)
    mixed_event = create(:event,
      organization: organization,
      status: :published,
      starts_at: now + 1.hour,
      ends_at: now + 60.hours)
    included_night = create(:event,
      organization: organization,
      status: :published,
      starts_at: now + 30.minutes,
      ends_at: now + 2.hours)
    regular_type = create(:ticket_type, event: mixed_event, name: "Single Entry", is_pass: false)
    pass_type = create(:ticket_type, event: mixed_event, name: "Festival Pass", is_pass: true)
    pass_type.ticket_type_included_events.create!(included_event: included_night)

    post "/api/v1/organizer/events/#{mixed_event.id}/roster_import_previews",
      params: {
        csv_file: csv_upload("Full Name,Email\nAna Cruz,ana@example.test\n"),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1" }.to_json,
        eligible_only_confirmed: "true"
      },
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:created)
    preview = RosterImportPreview.find(response.parsed_body.dig("preview", "id"))
    expect(preview.expires_at).to be_within(5.seconds).of(now + 60.hours)

    # Deleting the last regular ticket type makes the event pass-only; effective end drops to included_night.ends_at (+2h)
    delete "/api/v1/organizer/events/#{mixed_event.id}/ticket_types/#{regular_type.id}",
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:no_content)
    preview.reload
    expect(preview.expires_at).to be_within(5.seconds).of(included_night.ends_at)
    expect(preview.roster_deadline_at).to be_within(5.seconds).of(included_night.ends_at + 14.days)

    # After the shorter cutoff passes, restoring mixed mode must NOT revive the expired preview
    travel_to(included_night.ends_at + 10.minutes) do
      create(:ticket_type, event: mixed_event, name: "Restored Single Entry", is_pass: false)
      get "/api/v1/organizer/events/#{mixed_event.id}/roster_import_previews/#{preview.id}",
        headers: auth_headers_for(owner)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("preview", "active")).to be(false)
      expect(response.parsed_body["rows"]).to eq([])
      expect(preview.reload.roster_deadline_at).to be_within(5.seconds).of(included_night.ends_at + 14.days)
    end
  end

  it "parses offsetless event schedule times against the locked event timezone when timezone changes before lock acquisition" do
    travel_to(Time.utc(2027, 6, 1, 12, 0, 0)) do
      tz_event = create(:event,
        organization: organization,
        status: :draft,
        timezone: "Pacific/Guam",
        starts_at: 3.days.from_now.change(sec: 0),
        ends_at: 3.days.from_now.change(sec: 0) + 2.hours)

      # Simulate another committed request changing timezone from Pacific/Guam (+10) to Asia/Tokyo (+9)
      # after set_event loads the record and before the update transaction locks @event.
      allow_any_instance_of(Event).to receive(:lock!).and_wrap_original do |orig, *args|
        Event.where(id: tz_event.id).update_all(timezone: "Asia/Tokyo")
        orig.call(*args)
      end

      patch "/api/v1/organizer/events/#{tz_event.id}",
        params: {
          starts_at: "2027-06-15T18:00:00",
          ends_at: "2027-06-15T20:00:00"
        },
        headers: auth_headers_for(owner)
      expect(response).to have_http_status(:ok)

      tz_event.reload
      expect(tz_event.timezone).to eq("Asia/Tokyo")
      # 18:00 Asia/Tokyo (+09:00) == 09:00 UTC (NOT 08:00 UTC from stale Pacific/Guam +10:00)
      expect(tz_event.starts_at.utc).to eq(Time.utc(2027, 6, 15, 9, 0, 0))
      expect(tz_event.ends_at.utc).to eq(Time.utc(2027, 6, 15, 11, 0, 0))
    end
  end

  it "rechecks event-manager schedule edit permission after acquiring the event lock" do
    now = Time.current.change(usec: 0)
    managed_event = create(:event,
      organization: organization,
      status: :draft,
      doors_open_at: nil,
      starts_at: now + 5.days,
      ends_at: now + 5.days + 4.hours)
    post "/api/v1/organizer/events/#{managed_event.id}/roster_import_previews",
      params: {
        csv_file: csv_upload("Full Name,Email\nAna Cruz,ana@example.test\n"),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1" }.to_json,
        eligible_only_confirmed: "true"
      },
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:created)
    preview = RosterImportPreview.find(response.parsed_body.dig("preview", "id"))

    manager = create(:user, role: :organizer)
    create(:organization_membership, organization: organization, user: manager, role: :marketer)
    assignment = create(:event_staff_assignment,
      organization: organization,
      event: managed_event,
      user: manager,
      role: :manager)

    # Control: while assignment is active, schedule edit succeeds and shortens the preview deadline
    earlier_end = now + 2.days + 2.hours
    patch "/api/v1/organizer/events/#{managed_event.id}",
      params: {
        starts_at: (now + 2.days).iso8601,
        ends_at: earlier_end.iso8601
      },
      headers: auth_headers_for(manager)
    expect(response).to have_http_status(:ok)
    expect(managed_event.reload.ends_at).to be_within(2.seconds).of(earlier_end)
    expect(preview.reload.roster_deadline_at).to be_within(2.seconds).of(earlier_end + 14.days)

    # Race: assignment expires while the request waits to acquire the event lock
    allow_any_instance_of(Event).to receive(:lock!).and_wrap_original do |orig, *args|
      EventStaffAssignment.where(id: assignment.id).update_all(expires_at: 1.minute.ago)
      orig.call(*args)
    end

    attempted_end = now + 6.hours
    patch "/api/v1/organizer/events/#{managed_event.id}",
      params: {
        title: "Updated Title Only",
        starts_at: (now + 4.hours).iso8601,
        ends_at: attempted_end.iso8601
      },
      headers: auth_headers_for(manager)
    expect(response).to have_http_status(:ok)
    expect(managed_event.reload.title).to eq("Updated Title Only")
    expect(managed_event.ends_at).to be_within(2.seconds).of(earlier_end)
    expect(preview.reload.roster_deadline_at).to be_within(2.seconds).of(earlier_end + 14.days)
  end
end
