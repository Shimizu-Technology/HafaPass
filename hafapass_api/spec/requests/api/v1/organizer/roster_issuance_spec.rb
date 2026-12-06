# frozen_string_literal: true

require "rails_helper"
require "tempfile"

RSpec.describe "Api::V1::Organizer roster issuance endpoints", type: :request do
  let(:organization) { create(:organization) }
  let(:owner) { create(:user) }
  let(:manager) { create(:user) }
  let(:box_office_user) { create(:user) }
  let!(:owner_membership) { create(:organization_membership, organization: organization, user: owner, role: :owner, status: :active) }
  let!(:manager_membership) { create(:organization_membership, organization: organization, user: manager, role: :manager, status: :active) }
  let!(:box_office_membership) { create(:organization_membership, organization: organization, user: box_office_user, role: :box_office, status: :active) }

  let(:event) do
    create(
      :event,
      organization: organization,
      title: "Copa API 2027",
      status: :published,
      max_capacity: 1500,
      starts_at: 10.days.from_now,
      ends_at: 10.days.from_now + 10.hours
    )
  end
  let(:athlete_type) do
    create(
      :ticket_type,
      event: event,
      name: "Athlete Pass",
      price_cents: 0,
      quantity_available: 1100,
      visibility: :hidden,
      is_pass: false,
      max_per_buyer: nil
    )
  end
  let(:bulk_hold) do
    InventoryAllocation.create!(
      ticket_type: athlete_type,
      name: "Bulk Hold",
      purpose: "comps",
      quantity: 1000
    )
  end
  let(:late_hold) do
    InventoryAllocation.create!(
      ticket_type: athlete_type,
      name: "Late Hold",
      purpose: "comps",
      quantity: 100
    )
  end

  def auth_headers_for(user, extra = {})
    allow(ClerkAuthenticator).to receive(:verify).with("token-#{user.id}").and_return({
      "sub" => user.clerk_id,
      "email" => user.email
    })
    {
      "Authorization" => "Bearer token-#{user.id}",
      "X-Organization-Id" => organization.id.to_s
    }.merge(extra)
  end

  def upload_csv(content, filename: "roster.csv")
    tf = Tempfile.new(["req-roster", ".csv"])
    tf.binmode
    tf.write(content)
    tf.rewind
    Rack::Test::UploadedFile.new(tf.path, "text/csv", true, original_filename: filename)
  end

  it "configures issuance, supersedes older active previews on replacement upload (SF #1), commits idempotently, supports pause/resume, manual door add (G5), and participant lookup with no-store headers" do
    # 1. Configure roster issuance
    patch "/api/v1/organizer/events/#{event.id}/roster_configuration",
      params: {
        ticket_type_id: athlete_type.id,
        bulk_inventory_allocation_id: bulk_hold.id,
        late_inventory_allocation_id: late_hold.id
      },
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(response.parsed_body.dig("configuration", "ticket_type_id")).to eq(athlete_type.id)

    # 2. SF #1: Uploading a replacement CSV supersedes the older active preview so old PII never resurfaces
    csv1 = "Full Name,Email,Member ID\nOld Athlete,old@example.test,OLD-1\n"
    post "/api/v1/organizer/events/#{event.id}/roster_import_previews",
      params: {
        csv_file: upload_csv(csv1, filename: "first.csv"),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2" }.to_json,
        eligible_only_confirmed: "true"
      },
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:created)
    preview1_id = response.parsed_body.dig("preview", "id")

    csv2 = "Full Name,Email,Member ID\nFresh Athlete,fresh@example.test,FRESH-1\n"
    post "/api/v1/organizer/events/#{event.id}/roster_import_previews",
      params: {
        csv_file: upload_csv(csv2, filename: "second.csv"),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2" }.to_json,
        eligible_only_confirmed: "true"
      },
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:created)
    preview2_id = response.parsed_body.dig("preview", "id")

    preview1 = RosterImportPreview.find(preview1_id)
    expect(preview1.status).to eq("invalidated")
    expect(preview1.invalidation_reason).to eq("superseded_by_new_preview")
    expect(preview1.staging_purged_at).to be_present
    expect(preview1.rows.count).to eq(0)

    # 3. Commit preview2 with Idempotency-Key + exact replay + pause/resume
    post "/api/v1/organizer/events/#{event.id}/roster_import_previews/#{preview2_id}/commit",
      params: { expected_revision: 1 },
      headers: auth_headers_for(owner, "Idempotency-Key" => "api-commit-1")
    expect(response).to have_http_status(:created)
    expect(response.headers["Cache-Control"]).to include("no-store")
    run_id = response.parsed_body.dig("commit_run", "id")

    # Replay returns 200 with replayed: true
    post "/api/v1/organizer/events/#{event.id}/roster_import_previews/#{preview2_id}/commit",
      params: { expected_revision: 1 },
      headers: auth_headers_for(owner, "Idempotency-Key" => "api-commit-1")
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["replayed"]).to be(true)

    # Pause and resume commit run
    post "/api/v1/organizer/events/#{event.id}/roster_commit_runs/#{run_id}/pause",
      params: { reason: "Checking counts" },
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("commit_run", "status")).to eq("paused_operator")

    post "/api/v1/organizer/events/#{event.id}/roster_commit_runs/#{run_id}/resume",
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("commit_run", "status")).to eq("queued")

    # Run worker so participant appears in lookup
    RosterImports::CommitWorker.call(run_id: run_id)

    # 4. Manual door add (G5) as manager, including explicit issue_without_email
    post "/api/v1/organizer/events/#{event.id}/roster_manual_issues",
      params: {
        channel: "door",
        display_name: "Door Unlisted Athlete",
        issue_without_email: true,
        academy: "Guam BJJ",
        division: "Blue Belt"
      },
      headers: auth_headers_for(manager, "Idempotency-Key" => "api-door-1")
    expect(response).to have_http_status(:created)
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(response.parsed_body["outcome"]).to eq("issued")
    expect(response.parsed_body.dig("order", "buyer_email")).to be_nil
    expect(response.parsed_body.dig("ticket", "attendee_email")).to be_nil
    expect(response.body).not_to include("hafapass.invalid")

    # 5. Participant lookup
    get "/api/v1/organizer/events/#{event.id}/roster_participants",
      params: { q: "Door Unlisted" },
      headers: auth_headers_for(manager)
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(response.parsed_body["participants"].size).to eq(1)
    expect(response.parsed_body["participants"].first["display_name"]).to eq("Door Unlisted Athlete")

    # 6. Box-office-only staff is refused (403) on configuration, commit, manual issue, and participant lookup
    get "/api/v1/organizer/events/#{event.id}/roster_configuration", headers: auth_headers_for(box_office_user)
    expect(response).to have_http_status(:forbidden)

    post "/api/v1/organizer/events/#{event.id}/roster_manual_issues",
      params: { channel: "door", display_name: "Nope", issue_without_email: true },
      headers: auth_headers_for(box_office_user, "Idempotency-Key" => "box-office-denied")
    expect(response).to have_http_status(:forbidden)

    get "/api/v1/organizer/events/#{event.id}/roster_participants", headers: auth_headers_for(box_office_user)
    expect(response).to have_http_status(:forbidden)
  end

  it "SF1: allows owner/manager to cancel a paused commit run via POST /cancel and refuses cancelling non-paused runs" do
    patch "/api/v1/organizer/events/#{event.id}/roster_configuration",
      params: {
        ticket_type_id: athlete_type.id,
        bulk_inventory_allocation_id: bulk_hold.id,
        late_inventory_allocation_id: late_hold.id
      },
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:ok)

    csv = "Full Name,Email,Member ID\nCancel Target,cancel.target@example.test,CAN-API-1\n"
    post "/api/v1/organizer/events/#{event.id}/roster_import_previews",
      params: {
        csv_file: upload_csv(csv),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2" }.to_json,
        eligible_only_confirmed: "true"
      },
      headers: auth_headers_for(owner)
    preview_id = response.parsed_body.dig("preview", "id")

    post "/api/v1/organizer/events/#{event.id}/roster_import_previews/#{preview_id}/commit",
      params: { expected_revision: 1 },
      headers: auth_headers_for(owner, "Idempotency-Key" => "api-cancel-run-1")
    expect(response).to have_http_status(:created)
    run_id = response.parsed_body.dig("commit_run", "id")

    # Cannot cancel while still queued
    post "/api/v1/organizer/events/#{event.id}/roster_commit_runs/#{run_id}/cancel",
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("run_not_cancellable")

    # Pause then cancel
    post "/api/v1/organizer/events/#{event.id}/roster_commit_runs/#{run_id}/pause",
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:ok)

    post "/api/v1/organizer/events/#{event.id}/roster_commit_runs/#{run_id}/cancel",
      params: { reason: "Uploaded wrong CSV" },
      headers: auth_headers_for(manager)
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"]).to include("no-store")
    expect(response.parsed_body.dig("commit_run", "status")).to eq("cancelled")

    # New commit run on the same event is immediately unblocked
    post "/api/v1/organizer/events/#{event.id}/roster_import_previews/#{preview_id}/commit",
      params: { expected_revision: 1 },
      headers: auth_headers_for(owner, "Idempotency-Key" => "api-cancel-run-2")
    expect(response).to have_http_status(:created)
  end

  it "SF3: refuses platform admin without an explicit org owner or event-authorized manager role (403) across all roster endpoints" do
    platform_admin = create(:user, role: :admin)

    # Seed configuration, preview, commit run so member endpoints have real IDs
    patch "/api/v1/organizer/events/#{event.id}/roster_configuration",
      params: {
        ticket_type_id: athlete_type.id,
        bulk_inventory_allocation_id: bulk_hold.id,
        late_inventory_allocation_id: late_hold.id
      },
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:ok)

    csv = "Full Name,Email,Member ID\nPrivate Athlete,,ADM-CHECK-1\n"
    post "/api/v1/organizer/events/#{event.id}/roster_import_previews",
      params: {
        csv_file: upload_csv(csv),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2" }.to_json,
        eligible_only_confirmed: "true"
      },
      headers: auth_headers_for(owner)
    expect(response).to have_http_status(:created)
    preview_id = response.parsed_body.dig("preview", "id")
    row_id = RosterImportPreview.find(preview_id).rows.first.id

    post "/api/v1/organizer/events/#{event.id}/roster_import_previews/#{preview_id}/commit",
      params: { expected_revision: 1 },
      headers: auth_headers_for(owner, "Idempotency-Key" => "admin-deny-seed")
    run_id = response.parsed_body.dig("commit_run", "id")

    admin_headers = auth_headers_for(platform_admin)

    # 1. Roster preview endpoints -> all 403 with no-store
    get "/api/v1/organizer/events/#{event.id}/roster_import_previews", headers: admin_headers
    expect(response).to have_http_status(:forbidden)
    expect(response.headers["Cache-Control"]).to include("no-store")

    get "/api/v1/organizer/events/#{event.id}/roster_import_previews/#{preview_id}", headers: admin_headers
    expect(response).to have_http_status(:forbidden)

    post "/api/v1/organizer/events/#{event.id}/roster_import_previews",
      params: {
        csv_file: upload_csv(csv),
        source_scope: "gi",
        mapping: { name_mode: "full", full_name_column: "0", email_column: "1", member_id_column: "2" }.to_json,
        eligible_only_confirmed: "true"
      },
      headers: admin_headers
    expect(response).to have_http_status(:forbidden)

    patch "/api/v1/organizer/events/#{event.id}/roster_import_previews/#{preview_id}/resolve_no_email",
      params: { row_ids: [row_id], choice: "issue_without_email" },
      headers: admin_headers
    expect(response).to have_http_status(:forbidden)

    delete "/api/v1/organizer/events/#{event.id}/roster_import_previews/#{preview_id}", headers: admin_headers
    expect(response).to have_http_status(:forbidden)

    # 2. Roster configuration endpoints -> all 403
    get "/api/v1/organizer/events/#{event.id}/roster_configuration", headers: admin_headers
    expect(response).to have_http_status(:forbidden)

    patch "/api/v1/organizer/events/#{event.id}/roster_configuration",
      params: { ticket_type_id: athlete_type.id, bulk_inventory_allocation_id: bulk_hold.id, late_inventory_allocation_id: late_hold.id },
      headers: admin_headers
    expect(response).to have_http_status(:forbidden)

    post "/api/v1/organizer/events/#{event.id}/roster_configuration/pause", headers: admin_headers
    expect(response).to have_http_status(:forbidden)

    post "/api/v1/organizer/events/#{event.id}/roster_configuration/resume", headers: admin_headers
    expect(response).to have_http_status(:forbidden)

    # 3. Roster commit endpoints -> all 403
    get "/api/v1/organizer/events/#{event.id}/roster_commit_runs", headers: admin_headers
    expect(response).to have_http_status(:forbidden)

    get "/api/v1/organizer/events/#{event.id}/roster_commit_runs/#{run_id}", headers: admin_headers
    expect(response).to have_http_status(:forbidden)

    post "/api/v1/organizer/events/#{event.id}/roster_import_previews/#{preview_id}/commit",
      params: { expected_revision: 1 },
      headers: auth_headers_for(platform_admin, "Idempotency-Key" => "admin-commit-denied")
    expect(response).to have_http_status(:forbidden)

    post "/api/v1/organizer/events/#{event.id}/roster_commit_runs/#{run_id}/pause", headers: admin_headers
    expect(response).to have_http_status(:forbidden)

    post "/api/v1/organizer/events/#{event.id}/roster_commit_runs/#{run_id}/resume", headers: admin_headers
    expect(response).to have_http_status(:forbidden)

    post "/api/v1/organizer/events/#{event.id}/roster_commit_runs/#{run_id}/cancel", headers: admin_headers
    expect(response).to have_http_status(:forbidden)

    # 4. Manual issuance endpoint -> 403
    post "/api/v1/organizer/events/#{event.id}/roster_manual_issues",
      params: { channel: "door", display_name: "Admin Bypass", issue_without_email: true },
      headers: auth_headers_for(platform_admin, "Idempotency-Key" => "admin-manual-denied")
    expect(response).to have_http_status(:forbidden)

    # 5. Participant lookup endpoint -> 403
    get "/api/v1/organizer/events/#{event.id}/roster_participants", headers: admin_headers
    expect(response).to have_http_status(:forbidden)

    # Control: once granted an explicit event-authorized manager membership, the same user is allowed
    create(:organization_membership, organization: organization, user: platform_admin, role: :manager, status: :active)
    get "/api/v1/organizer/events/#{event.id}/roster_import_previews", headers: admin_headers
    expect(response).to have_http_status(:ok)
    get "/api/v1/organizer/events/#{event.id}/roster_configuration", headers: admin_headers
    expect(response).to have_http_status(:ok)
    get "/api/v1/organizer/events/#{event.id}/roster_participants", headers: admin_headers
    expect(response).to have_http_status(:ok)
  end
end
