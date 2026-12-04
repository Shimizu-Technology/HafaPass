# frozen_string_literal: true

require "rails_helper"
require "tempfile"

RSpec.describe "Api::V1::Organizer::RosterImportPreviews", type: :request do
  let(:organization) { create(:organization) }
  let(:other_organization) { create(:organization) }
  let(:owner) { create(:user) }
  let(:scanner_user) { create(:user) }
  let(:other_owner) { create(:user) }
  let(:admin_user) { create(:user, role: :admin) }

  let!(:owner_membership) { create(:organization_membership, organization: organization, user: owner, role: :owner, status: :active) }
  let!(:scanner_membership) { create(:organization_membership, organization: organization, user: scanner_user, role: :scanner, status: :active) }
  let!(:other_membership) { create(:organization_membership, organization: other_organization, user: other_owner, role: :owner, status: :active) }

  let(:event) { create(:event, organization: organization, starts_at: 10.days.from_now, ends_at: 10.days.from_now + 6.hours) }
  let!(:scanner_assignment) { create(:event_staff_assignment, event: event, user: scanner_user, role: :scanner) }

  def auth_headers_for(user, org: organization)
    allow(ClerkAuthenticator).to receive(:verify).with("token-#{user.id}").and_return({ "sub" => user.clerk_id, "email" => user.email })
    {
      "Authorization" => "Bearer token-#{user.id}",
      "X-Organization-Id" => org.id.to_s
    }
  end

  def csv_upload(body)
    tf = Tempfile.new(["req-roster", ".csv"])
    tf.write(body)
    tf.rewind
    Rack::Test::UploadedFile.new(tf.path, "text/csv")
  end

  it "allows authorized organizer preview with no-store headers, resolves no-email, and blocks inline email editing" do
    csv = "Full Name,Email,Member ID\nRen Takahashi,ren@example.test,00042\nNo Email Athlete,,00043\n"

    post "/api/v1/organizer/events/#{event.id}/roster_import_previews",
      params: {
        csv_file: csv_upload(csv),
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

    no_email_row_id = body["rows"].find { |r| r["reason_code"] == "missing_email" }["id"]

    # Inline email editing is explicitly refused
    patch "/api/v1/organizer/events/#{event.id}/roster_import_previews/#{preview_id}/resolve_no_email",
      params: { row_ids: [no_email_row_id], email: "edited@example.test" },
      headers: auth_headers_for(owner)

    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["code"]).to eq("inline_email_editing_disallowed")
    expect(response.headers["Cache-Control"]).to include("no-store")

    # Explicit issue_without_email succeeds
    patch "/api/v1/organizer/events/#{event.id}/roster_import_previews/#{preview_id}/resolve_no_email",
      params: { row_ids: [no_email_row_id], choice: "issue_without_email" },
      headers: auth_headers_for(owner)

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("preview", "counts", "ready")).to eq(2)
    expect(response.parsed_body.dig("preview", "counts", "no_email")).to eq(1)

    # Admin exact individual staged erasure endpoint
    post "/api/v1/admin/events/#{event.id}/roster_import_erasures",
      params: { row_ids: [no_email_row_id] },
      headers: auth_headers_for(admin_user)

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["erased_row_count"]).to eq(1)
    expect(response.headers["Cache-Control"]).to include("no-store")

    # Invalidated preview refuses further mutations
    patch "/api/v1/organizer/events/#{event.id}/roster_import_previews/#{preview_id}/resolve_no_email",
      params: { row_ids: [no_email_row_id], choice: "issue_without_email" },
      headers: auth_headers_for(owner)

    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body["code"]).to eq("preview_not_active")
  end

  it "refuses scan-only staff and cross-organization access" do
    get "/api/v1/organizer/events/#{event.id}/roster_import_previews",
      headers: auth_headers_for(scanner_user)
    expect(response).to have_http_status(:forbidden)
    expect(response.headers["Cache-Control"]).to include("no-store")

    get "/api/v1/organizer/events/#{event.id}/roster_import_previews",
      headers: auth_headers_for(other_owner, org: other_organization)
    expect(response).to have_http_status(:not_found)
    expect(response.headers["Cache-Control"]).to include("no-store")
  end

  it "rejects oversized payloads in RosterImportBodyLimit middleware before multipart parsing" do
    post "/api/v1/organizer/events/#{event.id}/roster_import_previews",
      params: "",
      headers: auth_headers_for(owner).merge("CONTENT_LENGTH" => (RosterImportBodyLimit::MAX_BODY_BYTES + 1).to_s)

    expect(response).to have_http_status(:payload_too_large)
    expect(response.parsed_body["code"]).to eq("file_too_large")
    expect(response.headers["Cache-Control"]).to include("no-store")
  end
end
