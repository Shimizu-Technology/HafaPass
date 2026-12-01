# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Organizer::CatalogItems", type: :request do
  let(:profile) { create(:organizer_profile) }
  let(:organization) { profile.organization }
  let(:owner) { profile.user }
  let(:event) { create(:event, :published, organizer_profile: profile) }
  let(:base) { "/api/v1/organizer/events/#{event.id}/catalog_items" }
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

      post base, params: { name: "Shirt", kind: "merchandise", price_cents: 2500 }, as: :json
      expect(response).to have_http_status(:unauthorized)
    end

    it "isolates events belonging to another organization" do
      other_event = create(:event, :published)
      get "/api/v1/organizer/events/#{other_event.id}/catalog_items", headers: owner_headers
      expect(response).to have_http_status(:not_found)

      post "/api/v1/organizer/events/#{other_event.id}/catalog_items",
        params: { name: "Shirt", kind: "merchandise", price_cents: 2500 }, headers: owner_headers, as: :json
      expect(response).to have_http_status(:not_found)
    end
  end

  describe "role authorization per docs/ROLE_MATRIX.md (:manage_inventory)" do
    let!(:existing) { create(:catalog_item, event: event, name: "Event Tote", kind: :merchandise, price_cents: 1500) }

    %i[owner manager event_manager admin].each do |role|
      it "allows #{role} to list, create, update, and delete catalog items" do
        headers = role == :owner ? owner_headers : headers_for_role(role)

        get base, headers: headers
        expect(response).to have_http_status(:ok)

        post base, params: { name: "Cap (#{role})", kind: "merchandise", price_cents: 2000, inventory_quantity: 10 },
          headers: headers, as: :json
        expect(response).to have_http_status(:created), response.body
        created_id = response.parsed_body.fetch("id")

        patch "#{base}/#{created_id}", params: { name: "Updated Cap" }, headers: headers, as: :json
        expect(response).to have_http_status(:ok)

        delete "#{base}/#{created_id}", headers: headers
        expect(response).to have_http_status(:no_content)
      end
    end

    %i[finance marketer box_office scanner].each do |role|
      it "forbids #{role} from reading or mutating catalog items" do
        headers = headers_for_role(role)

        get base, headers: headers
        expect(response).to have_http_status(:forbidden)

        post base, params: { name: "Blocked", kind: "merchandise", price_cents: 1000 }, headers: headers, as: :json
        expect(response).to have_http_status(:forbidden)

        patch "#{base}/#{existing.id}", params: { name: "Blocked" }, headers: headers, as: :json
        expect(response).to have_http_status(:forbidden)

        delete "#{base}/#{existing.id}", headers: headers
        expect(response).to have_http_status(:forbidden)
      end
    end
  end

  describe "CRUD behavior" do
    it "lists items ordered by position then id with remaining inventory" do
      second = create(:catalog_item, event: event, name: "Sticker", kind: :merchandise, price_cents: 500, position: 2, inventory_quantity: 10, quantity_sold: 3)
      first = create(:catalog_item, :donation, event: event, name: "Alumni Fund", description: "Tax-deductible under 501(c)(3).", position: 1)

      get base, headers: owner_headers
      expect(response).to have_http_status(:ok)
      body = response.parsed_body.fetch("catalog_items")
      expect(body.map { |row| row["id"] }).to eq([first.id, second.id])
      expect(body.first).to include(
        "name" => "Alumni Fund",
        "kind" => "donation",
        "description" => "Tax-deductible under 501(c)(3).",
        "quantity_remaining" => nil
      )
      expect(body.last).to include("name" => "Sticker", "quantity_remaining" => 7)
    end

    it "creates merchandise, add-ons, concessions, and donations with descriptions and bounds" do
      post base, params: {
        name: "Scholarship Donation",
        description: "Contributions are tax-deductible to the extent allowed by law.",
        kind: "donation",
        price_cents: 2500,
        minimum_price_cents: 500,
        maximum_price_cents: 50_000
      }, headers: owner_headers, as: :json

      expect(response).to have_http_status(:created)
      expect(response.parsed_body).to include(
        "name" => "Scholarship Donation",
        "description" => "Contributions are tax-deductible to the extent allowed by law.",
        "kind" => "donation",
        "price_cents" => 2500,
        "minimum_price_cents" => 500,
        "maximum_price_cents" => 50_000,
        "active" => true
      )

      post base, params: {
        name: "Alumni Polo",
        description: "Blue cotton polo — pickup at check-in.",
        kind: "merchandise",
        price_cents: 3500,
        inventory_quantity: 25
      }, headers: owner_headers, as: :json

      expect(response).to have_http_status(:created)
      expect(response.parsed_body).to include("kind" => "merchandise", "inventory_quantity" => 25, "quantity_remaining" => 25)
    end

    it "updates item fields and active status" do
      item = create(:catalog_item, event: event, name: "Original", kind: :merchandise, price_cents: 2000, inventory_quantity: 10)

      patch "#{base}/#{item.id}", params: {
        name: "Limited Tee",
        description: "Pickup at the alumni tent",
        price_cents: 2500,
        inventory_quantity: 15,
        active: false
      }, headers: owner_headers, as: :json

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "name" => "Limited Tee",
        "description" => "Pickup at the alumni tent",
        "price_cents" => 2500,
        "inventory_quantity" => 15,
        "active" => false
      )
    end

    it "deletes an unused item and refuses deleting an item referenced by an order" do
      unused = create(:catalog_item, event: event, name: "Unused")
      delete "#{base}/#{unused.id}", headers: owner_headers
      expect(response).to have_http_status(:no_content)
      expect(CatalogItem.exists?(unused.id)).to be(false)

      used = create(:catalog_item, event: event, name: "Purchased Shirt", kind: :merchandise, price_cents: 2500)
      Commerce::OrderCreator.call(
        event: event,
        line_items: [],
        catalog_items: [{ catalog_item_id: used.id, quantity: 1 }],
        buyer_email: "buyer@example.com",
        buyer_name: "Buyer",
        payment_required: false
      )

      delete "#{base}/#{used.id}", headers: owner_headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("errors")).not_to be_empty
      expect(CatalogItem.exists?(used.id)).to be(true)
    end
  end

  describe "capability gating (advanced_sales_tools)" do
    let!(:item) { create(:catalog_item, event: event, name: "Tee", kind: :merchandise, price_cents: 2000) }

    it "blocks create, update, and delete when advanced_sales_tools is off while allowing index" do
      with_launch_env(scope: "general_admission") do
        get base, headers: owner_headers
        expect(response).to have_http_status(:ok)

        post base, params: { name: "New", kind: "merchandise", price_cents: 1000 }, headers: owner_headers, as: :json
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.fetch("code")).to eq("launch_capability_disabled")

        patch "#{base}/#{item.id}", params: { name: "Edited" }, headers: owner_headers, as: :json
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.fetch("code")).to eq("launch_capability_disabled")

        delete "#{base}/#{item.id}", headers: owner_headers
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body.fetch("code")).to eq("launch_capability_disabled")
      end
    end

    it "allows full CRUD when advanced_sales_tools is enabled on general_admission" do
      with_launch_env(scope: "general_admission", capabilities: "advanced_sales_tools") do
        post base, params: { name: "Fundraiser Donation", kind: "donation", price_cents: 1000, minimum_price_cents: 100 },
          headers: owner_headers, as: :json
        expect(response).to have_http_status(:created)
        id = response.parsed_body.fetch("id")

        patch "#{base}/#{id}", params: { price_cents: 2000 }, headers: owner_headers, as: :json
        expect(response).to have_http_status(:ok)

        delete "#{base}/#{id}", headers: owner_headers
        expect(response).to have_http_status(:no_content)
      end
    end
  end

  describe "validation errors" do
    it "rejects missing name, negative price, non-positive inventory, and invalid donation bounds" do
      post base, params: { name: "", kind: "merchandise", price_cents: -100, inventory_quantity: 0 },
        headers: owner_headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("errors")).to include(
        a_string_matching(/Name can't be blank/),
        a_string_matching(/Price cents/),
        a_string_matching(/Inventory quantity/)
      )

      post base, params: {
        name: "Bad Range Donation",
        kind: "donation",
        price_cents: 500,
        minimum_price_cents: 5000,
        maximum_price_cents: 1000
      }, headers: owner_headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("errors").join).to match(/maximum/i)

      post base, params: {
        name: "Merch With Donation Bounds",
        kind: "merchandise",
        price_cents: 1000,
        minimum_price_cents: 500
      }, headers: owner_headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("errors").join).to include("Only donations can define a custom price range")
    end

    it "rejects reducing inventory below sold plus held quantity" do
      item = create(:catalog_item, event: event, name: "Jacket", kind: :merchandise, price_cents: 5000,
        inventory_quantity: 5, quantity_sold: 3)

      patch "#{base}/#{item.id}", params: { inventory_quantity: 2 }, headers: owner_headers, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("errors").join).to include("cannot be less than sold and actively held")
    end
  end
end
