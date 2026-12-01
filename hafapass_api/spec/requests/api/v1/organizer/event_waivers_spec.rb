# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Organizer::EventWaivers", type: :request do
  let(:profile) { create(:organizer_profile) }
  let(:organization) { profile.organization }
  let(:owner) { profile.user }
  let(:event) { create(:event, :published, organizer_profile: profile) }
  let(:base) { "/api/v1/organizer/events/#{event.id}/event_waivers" }
  let(:owner_headers) { auth_headers(owner) }

  def headers_for_role(role)
    user = create(:user)
    if role == :event_manager
      create(:organization_membership, organization: organization, user: user, role: :scanner)
      create(:event_staff_assignment, organization: organization, event: event, user: user, role: :manager)
    elsif role == :box_office || role == :scanner
      create(:organization_membership, organization: organization, user: user, role: role)
      create(:event_staff_assignment, organization: organization, event: event, user: user, role: role)
    elsif role == :admin
      user.update!(role: :admin)
      return auth_headers(user).merge("X-Organization-Id" => organization.id.to_s)
    else
      create(:organization_membership, organization: organization, user: user, role: role)
    end
    auth_headers(user).merge("X-Organization-Id" => organization.id.to_s)
  end

  def with_launch_env(scope:, capabilities: nil)
    original_scope = ENV["HAFAPASS_LAUNCH_SCOPE"]
    original_caps = ENV["HAFAPASS_LAUNCH_CAPABILITIES"]
    ENV["HAFAPASS_LAUNCH_SCOPE"] = scope
    capabilities.nil? ? ENV.delete("HAFAPASS_LAUNCH_CAPABILITIES") : ENV["HAFAPASS_LAUNCH_CAPABILITIES"] = capabilities
    yield
  ensure
    original_scope.nil? ? ENV.delete("HAFAPASS_LAUNCH_SCOPE") : ENV["HAFAPASS_LAUNCH_SCOPE"] = original_scope
    original_caps.nil? ? ENV.delete("HAFAPASS_LAUNCH_CAPABILITIES") : ENV["HAFAPASS_LAUNCH_CAPABILITIES"] = original_caps
  end

  describe "authentication and tenant isolation" do
    it "returns 401 when unauthenticated" do
      get base
      expect(response).to have_http_status(:unauthorized)

      post base, params: { title: "Waiver", version: "1", body: "Terms" }, as: :json
      expect(response).to have_http_status(:unauthorized)
    end

    it "isolates events belonging to another organization" do
      other_event = create(:event, :published)
      get "/api/v1/organizer/events/#{other_event.id}/event_waivers", headers: owner_headers
      expect(response).to have_http_status(:not_found)

      post "/api/v1/organizer/events/#{other_event.id}/event_waivers",
        params: { title: "Waiver", version: "1", body: "Terms" }, headers: owner_headers, as: :json
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "role authorization per docs/ROLE_MATRIX.md (:manage_events)" do
    let!(:existing) { create(:event_waiver, event: event, title: "Liability Waiver", version: "1.0") }

    %i[owner manager event_manager admin].each do |role|
      it "allows #{role} to list, create, update, and delete event waivers" do
        headers = role == :owner ? owner_headers : headers_for_role(role)

        get base, headers: headers
        expect(response).to have_http_status(:ok)

        post base, params: { title: "Waiver (#{role})", version: "2-#{role}", body: "Accepted terms", required: true },
          headers: headers, as: :json
        expect(response).to have_http_status(:created), response.body
        created_id = response.parsed_body.fetch("id")

        patch "#{base}/#{created_id}", params: { title: "Updated Waiver" }, headers: headers, as: :json
        expect(response).to have_http_status(:ok)

        delete "#{base}/#{created_id}", headers: headers
        expect(response).to have_http_status(:no_content)
      end
    end

    %i[finance marketer box_office scanner].each do |role|
      it "forbids #{role} from reading or mutating event waivers" do
        headers = headers_for_role(role)

        get base, headers: headers
        expect(response).to have_http_status(:forbidden)

        post base, params: { title: "Blocked", version: "9", body: "Terms" }, headers: headers, as: :json
        expect(response).to have_http_status(:forbidden)

        patch "#{base}/#{existing.id}", params: { title: "Blocked" }, headers: headers, as: :json
        expect(response).to have_http_status(:forbidden)

        delete "#{base}/#{existing.id}", headers: headers
        expect(response).to have_http_status(:forbidden)
      end
    end
  end

  describe "CRUD and immutability after acceptance" do
    it "lists, creates, updates, and deletes unaccepted waivers" do
      post base, params: {
        title: "Participant Release",
        version: "2026.1",
        body: "I agree to follow all event safety guidelines.",
        required: true
      }, headers: owner_headers, as: :json
      expect(response).to have_http_status(:created)
      waiver_id = response.parsed_body.fetch("id")
      expect(response.parsed_body).to include(
        "title" => "Participant Release",
        "version" => "2026.1",
        "required" => true,
        "active" => true
      )
      expect(response.parsed_body.fetch("content_digest")).to be_present

      get base, headers: owner_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("event_waivers").map { |w| w["id"] }).to include(waiver_id)

      patch "#{base}/#{waiver_id}", params: { title: "Updated Release", required: false }, headers: owner_headers, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("title" => "Updated Release", "required" => false)

      delete "#{base}/#{waiver_id}", headers: owner_headers
      expect(response).to have_http_status(:no_content)
      expect(EventWaiver.exists?(waiver_id)).to be(false)
    end

    it "prevents editing content or deleting a waiver after buyer acceptance, while allowing pause" do
      waiver = create(:event_waiver, event: event, title: "Signed Waiver", version: "1.0", body: "Original text")
      ticket_type = create(:ticket_type, event: event, price_cents: 0)
      Commerce::OrderCreator.call(
        event: event,
        line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
        waiver_acceptances: [{
          event_waiver_id: waiver.id,
          version: waiver.version,
          ticket_type_id: ticket_type.id,
          index: 0,
          mode: "sign_now",
          participant_name: "Buyer",
          signed_name: "Buyer"
        }],
        buyer_email: "buyer@example.com",
        buyer_name: "Buyer",
        payment_required: false
      )

      patch "#{base}/#{waiver.id}", params: { body: "Mutated text" }, headers: owner_headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("errors").join).to include("create a new version")

      patch "#{base}/#{waiver.id}", params: { active: false }, headers: owner_headers, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.fetch("active")).to be(false)

      delete "#{base}/#{waiver.id}", headers: owner_headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(EventWaiver.exists?(waiver.id)).to be(true)
    end
  end

  describe "capability gating" do
    it "remains available in general_admission when advanced_sales_tools is off" do
      with_launch_env(scope: "general_admission") do
        post base, params: { title: "GA Waiver", version: "1", body: "Terms for general admission." },
          headers: owner_headers, as: :json
        expect(response).to have_http_status(:created)
        waiver_id = response.parsed_body.fetch("id")

        patch "#{base}/#{waiver_id}", params: { active: false }, headers: owner_headers, as: :json
        expect(response).to have_http_status(:ok)

        delete "#{base}/#{waiver_id}", headers: owner_headers
        expect(response).to have_http_status(:no_content)
      end
    end
  end

  describe "validation errors" do
    it "rejects missing title, body, version, and duplicate versions on the same event" do
      post base, params: { title: "", body: "", version: "" }, headers: owner_headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      errors = response.parsed_body.fetch("errors")
      expect(errors).to include(
        a_string_matching(/Title can't be blank/),
        a_string_matching(/Body can't be blank/),
        a_string_matching(/Version can't be blank/)
      )

      create(:event_waiver, event: event, version: "1.0")
      post base, params: { title: "Duplicate", body: "Terms", version: "1.0" }, headers: owner_headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("errors").join).to include("already been taken")
    end
  end
end
