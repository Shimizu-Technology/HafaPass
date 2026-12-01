# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Organizer::Events clone & bulk_clone", type: :request do
  let(:user) { create(:user, :organizer) }
  let!(:organizer_profile) { create(:organizer_profile, user: user) }
  let(:organization) { organizer_profile.organization }
  let(:headers) { auth_headers(user).merge("X-Organization-Id" => organization.id.to_s) }
  let!(:venue) { create(:venue, name: "FD Phoenix Center", address: "100 Mangilao Rd", village: "Mangilao") }
  let!(:source_event) do
    create(:event,
      organizer_profile: organizer_profile,
      organization: organization,
      title: "FD Tourney Template",
      venue: venue,
      fee_policy: :split_fees,
      buyer_fee_percent: 50,
      transfers_enabled: true,
      timezone: "Pacific/Guam")
  end
  let!(:ticket_type) { create(:ticket_type, event: source_event, name: "General Admission", price_cents: 1000) }

  describe "POST /api/v1/organizer/events/:id/clone" do
    it "preserves venue_id, fee_policy, buyer_fee_percent, and transfers_enabled when transfers capability is enabled" do
      allow(LaunchCapabilities).to receive(:enabled?).and_call_original
      allow(LaunchCapabilities).to receive(:enabled?).with(:ticket_transfers).and_return(true)

      post "/api/v1/organizer/events/#{source_event.id}/clone", headers: headers

      expect(response).to have_http_status(:created)
      cloned = Event.find(response.parsed_body.fetch("id"))
      expect(cloned.venue_id).to eq(venue.id)
      expect(cloned.fee_policy).to eq("split_fees")
      expect(cloned.buyer_fee_percent).to eq(50)
      expect(cloned.transfers_enabled).to be(true)
    end

    it "copies registration configuration and remaps targeted ticket types" do
      ticket_type.update!(attendee_info_mode: "name_and_email", door_check_mode: "verify",
        door_alert_label: "Check alumni ID", door_instructions: "Ask for class year", scanner_show_buyer: true)
      question = create(:registration_question, event: source_event, scope: :ticket,
        kind: :selection, options: %w[Blue Gold], help_text: "Select your team",
        position: 2, active: false, ticket_type_ids: [ticket_type.id], show_on_scanner: true)

      post "/api/v1/organizer/events/#{source_event.id}/clone", headers: headers

      expect(response).to have_http_status(:created)
      cloned = Event.find(response.parsed_body.fetch("id"))
      clone_type = cloned.ticket_types.sole
      fields = %w[attendee_info_mode door_check_mode door_alert_label door_instructions scanner_show_buyer]
      expect(clone_type.attributes.slice(*fields)).to eq(ticket_type.attributes.slice(*fields))
      fields = %w[prompt kind options help_text scope required active position show_on_scanner]
      clone_question = cloned.registration_questions.sole
      expect(clone_question.attributes.slice(*fields)).to eq(question.attributes.slice(*fields))
      expect(clone_question.ticket_type_ids).to eq([clone_type.id])
    end

    it "copies current waiver text without its acceptance history or retired versions" do
      create(:event_waiver, event: source_event, active: false)
      waiver = create(:event_waiver, event: source_event)
      waiver.waiver_acceptances.create!(order: create(:order, event: source_event),
        version: waiver.version, content_digest: waiver.content_digest, accepted_at: Time.current)

      post "/api/v1/organizer/events/#{source_event.id}/clone", headers: headers

      expect(response).to have_http_status(:created)
      copy = Event.find(response.parsed_body.fetch("id")).event_waivers.sole
      expect(copy.id).not_to eq(waiver.id)
      expect(copy.attributes.slice("title", "body", "version", "required", "active"))
        .to eq(waiver.attributes.slice("title", "body", "version", "required", "active"))
      expect(copy.waiver_acceptances).to be_empty
      expect(waiver.waiver_acceptances.count).to eq(1)
    end

    it "copies catalog settings with fresh inventory and retains inactive items" do
      item = create(:catalog_item, event: source_event, kind: :merchandise, quantity_sold: 4, active: false)
      donation = create(:catalog_item, :donation, event: source_event, maximum_price_cents: 5000)

      post "/api/v1/organizer/events/#{source_event.id}/clone", headers: headers

      expect(response).to have_http_status(:created)
      items = Event.find(response.parsed_body.fetch("id")).catalog_items
      expect(items.find_by!(name: item.name)).to have_attributes(
        kind: "merchandise", inventory_quantity: item.inventory_quantity, quantity_sold: 0, active: false
      )
      expect(items.find_by!(name: donation.name)).to have_attributes(
        kind: "donation", minimum_price_cents: 500, maximum_price_cents: 5000, inventory_quantity: nil, active: true
      )
    end

    it "skips catalog items when advanced sales tools are unavailable" do
      create(:catalog_item, event: source_event)
      allow(LaunchCapabilities).to receive(:enabled?).and_call_original
      allow(LaunchCapabilities).to receive(:enabled?).with(:advanced_sales_tools).and_return(false)

      post "/api/v1/organizer/events/#{source_event.id}/clone", headers: headers

      expect(response).to have_http_status(:created)
      expect(Event.find(response.parsed_body.fetch("id")).catalog_items).to be_empty
      expect(response.parsed_body.fetch("warnings")).to include("catalog_unavailable")
    end

    it "keeps page customization, sponsor sections, and re-entry settings" do
      logo = "https://storage.invalid/uploads/ambros.webp"
      ImageUploadReceipt.create!(user: user, organization: organization, event: source_event,
        source_key: "pending/test/logo", final_key: "uploads/ambros.webp", public_url: logo, completed_at: Time.current)
      fields = {
        page_customization: { "accent" => "#234567", "sections" => [
          { "type" => "sponsors", "enabled" => true, "items" => [{ "name" => "Ambros", "logo_url" => logo }] }
        ] },
        re_entry_mode: "cooldown", re_entry_max_count: 2,
        re_entry_cutoff_time: "22:00", re_entry_cooldown_minutes: 10
      }
      source_event.update!(fields)

      post "/api/v1/organizer/events/#{source_event.id}/clone", headers: headers

      expect(response).to have_http_status(:created)
      expect(Event.find(response.parsed_body.fetch("id"))).to have_attributes(fields)
    end

    it "preserves translated content and its source digests but requires fresh door card approval" do
      title_digest = Translatable.digest(source_event.title)
      source_event.update!(supported_locales: %w[en ja],
        localized_content: { ja: { title: "大会" } },
        translations: { title: { _digest: title_digest, ja: "大会" } },
        online_door_card_enabled: true)
      ticket_type.update!(translations: { name: { _digest: Translatable.digest(ticket_type.name), ja: "一般入場" } })

      post "/api/v1/organizer/events/#{source_event.id}/clone", headers: headers

      expect(response).to have_http_status(:created)
      expect(response.parsed_body.fetch("warnings")).to include("online_door_card_approval_required")
      cloned = Event.find(response.parsed_body.fetch("id"))
      fields = %w[supported_locales translations localized_content localized_content_sources]
      expect(cloned.attributes.slice(*fields)).to eq(source_event.attributes.slice(*fields))
      expect(cloned.stale_localized_content).to eq("ja" => ["title"])
      expect(cloned.ticket_types.sole.translations).to eq(ticket_type.translations)
      expect(cloned).not_to be_online_door_card_enabled
    end

    it "copies a pass as an unlinked pass and warns the organizer" do
      night = create(:event, organizer_profile: organizer_profile, organization: organization)
      ticket_type.ticket_type_included_events.create!(included_event: night, position: 0)
      ticket_type.update!(price_cents: 0)
      policy = PolicyRegistry.organizer_agreement
      organizer_profile.update!(verification_status: :verified, verified_at: Time.current,
        policy_accepted_at: Time.current, policy_version: policy[:version], policy_digest: policy[:digest])

      post "/api/v1/organizer/events/#{source_event.id}/clone", headers: headers

      expect(response).to have_http_status(:created)
      json = response.parsed_body
      expect(json.fetch("warnings")).to eq(["pass_nights_unlinked"])
      expect(json.fetch("ticket_types").sole).to include("is_pass" => true, "included_event_ids" => [])
      cloned = Event.find(json.fetch("id"))
      cloned.update!(starts_at: 2.days.from_now, ends_at: 3.days.from_now)
      # A regular ticket must not mask an unconfigured pass in the same event.
      create(:ticket_type, :free, event: cloned)

      blocker = include("code" => "pass_included_nights", "complete" => false, "required_to_publish" => true)
      get "/api/v1/organizer/events/#{cloned.id}", headers: headers
      expect(response.parsed_body.fetch("publish_checklist")).to include(blocker)

      post "/api/v1/organizer/events/#{cloned.id}/publish", headers: headers
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body.fetch("publish_checklist").reject { |item| item.fetch("complete") }).to contain_exactly(blocker)

      cloned.ticket_types.find_by!(is_pass: true).ticket_type_included_events.create!(included_event: night, position: 0)
      post "/api/v1/organizer/events/#{cloned.id}/publish", headers: headers
      expect(response).to have_http_status(:ok)
    end

    it "forces transfers_enabled to false when ticket_transfers capability is disabled" do
      allow(LaunchCapabilities).to receive(:enabled?).and_call_original
      allow(LaunchCapabilities).to receive(:enabled?).with(:ticket_transfers).and_return(false)

      post "/api/v1/organizer/events/#{source_event.id}/clone", headers: headers

      expect(response).to have_http_status(:created)
      cloned = Event.find(response.parsed_body.fetch("id"))
      expect(cloned.venue_id).to eq(venue.id)
      expect(cloned.fee_policy).to eq("split_fees")
      expect(cloned.buyer_fee_percent).to eq(50)
      expect(cloned.transfers_enabled).to be(false)
    end
  end

  describe "POST /api/v1/organizer/events/:id/bulk_clone" do
    let!(:series) { create(:event_series, organization: organization, name: "FD Tourney 2026") }

    it "clones multiple occurrences atomically and attaches them to a series with ascending positions" do
      existing = create(:event, organizer_profile: organizer_profile, organization: organization, title: "Opening Night")
      series.event_series_memberships.create!(event: existing, role: :regular_night, position: 2)

      post "/api/v1/organizer/events/#{source_event.id}/bulk_clone", params: {
        event_series_id: series.id,
        series_role: "regular_night",
        occurrences: [
          {
            title: "Night 2 - Pool Play",
            starts_at: "2026-12-01T18:00",
            ends_at: "2026-12-01T22:00",
            doors_open_at: "2026-12-01T17:00"
          },
          {
            title: "Night 3 - Pool Play",
            starts_at: "2026-12-02T18:00",
            ends_at: "2026-12-02T22:00"
          }
        ]
      }, headers: headers, as: :json

      expect(response).to have_http_status(:created)
      body = response.parsed_body
      expect(body.fetch("created_count")).to eq(2)
      expect(body.fetch("events").map { |e| e["title"] }).to eq(["Night 2 - Pool Play", "Night 3 - Pool Play"])

      created_events = Event.where(id: body.fetch("events").map { |e| e["id"] }).order(:id)
      expect(created_events.map(&:venue_id)).to eq([venue.id, venue.id])
      expect(created_events.map(&:fee_policy)).to eq(%w[split_fees split_fees])
      expect(created_events.map(&:buyer_fee_percent)).to eq([50, 50])
      expect(created_events.first.ticket_types.count).to eq(1)

      memberships = series.event_series_memberships.reload.order(:position)
      expect(memberships.map(&:position)).to eq([2, 3, 4])
      expect(memberships.last(2).map(&:role)).to eq(%w[regular_night regular_night])
    end

    it "links pass nights in template order and sorts repeated copies by start time" do
      first_night, last_night = create_list(:event, 2, organizer_profile: organizer_profile, organization: organization)
      ticket_type.ticket_type_included_events.create!(included_event: first_night, position: 0)
      ticket_type.ticket_type_included_events.create!(included_event: last_night, position: 1)

      post "/api/v1/organizer/events/#{source_event.id}/bulk_clone", params: {
        event_series_id: series.id,
        occurrences: [
          { title: "Season passes", series_role: "pass_sale", starts_at: "2027-06-01T08:00", ends_at: "2027-06-02T18:00" },
          { title: "Final night", source_event_id: last_night.id, starts_at: "2027-07-01T18:00", ends_at: "2027-07-01T22:00" },
          { title: "Second night", source_event_id: first_night.id, starts_at: "2027-06-04T18:00", ends_at: "2027-06-04T22:00" },
          { title: "First night", source_event_id: first_night.id, starts_at: "2027-06-03T18:00", ends_at: "2027-06-03T22:00" }
        ]
      }, headers: headers, as: :json

      expect(response).to have_http_status(:created)
      json = response.parsed_body
      passes, final, second, first = json.fetch("events")
      expect(json.fetch("warnings")).to be_empty
      expect(passes.fetch("ticket_types").sole).to include(
        "is_pass" => true, "included_event_ids" => [first.fetch("id"), second.fetch("id"), final.fetch("id")]
      )
      expect(series.event_series_memberships.find_by!(event_id: passes.fetch("id"))).to be_pass_sale
    end

    it "blocks a bulk-copied pass when none of its included nights are in the batch" do
      night = create(:event, organizer_profile: organizer_profile, organization: organization)
      ticket_type.ticket_type_included_events.create!(included_event: night, position: 0)

      post "/api/v1/organizer/events/#{source_event.id}/bulk_clone", params: {
        event_series_id: series.id,
        occurrences: [
          { title: "Season passes", series_role: "pass_sale", starts_at: "2027-06-01T08:00", ends_at: "2027-06-02T18:00" }
        ]
      }, headers: headers, as: :json

      expect(response).to have_http_status(:created)
      json = response.parsed_body
      expect(json.fetch("warnings")).to include("pass_nights_unlinked")
      expect(json.fetch("events").sole.fetch("publish_checklist")).to include(
        include("code" => "pass_included_nights", "complete" => false, "required_to_publish" => true)
      )
    end

    it "rejects an occurrence template from another organization" do
      other = create(:event)

      expect {
        post "/api/v1/organizer/events/#{source_event.id}/bulk_clone", params: {
          occurrences: [{ source_event_id: other.id, title: "Night", starts_at: "2027-06-03T18:00", ends_at: "2027-06-03T22:00" }]
        }, headers: headers, as: :json
      }.not_to change(Event, :count)

      expect(response).to have_http_status(:not_found)
    end

    it "rolls back all occurrences when any occurrence fails validation" do
      expect {
        post "/api/v1/organizer/events/#{source_event.id}/bulk_clone", params: {
          event_series_id: series.id,
          occurrences: [
            { title: "Valid Night", starts_at: "2026-12-01T18:00", ends_at: "2026-12-01T22:00" },
            { title: "Bad Night", starts_at: "2026-12-02T22:00", ends_at: "2026-12-02T18:00" }
          ]
        }, headers: headers, as: :json
      }.not_to change(Event, :count)

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("errors").first).to include("Occurrence 2")
      expect(series.event_series_memberships.count).to eq(0)
    end

    it "rejects more than 25 occurrences" do
      occurrences = Array.new(26) do |i|
        { title: "Night #{i + 1}", starts_at: "2026-12-01T18:00", ends_at: "2026-12-01T22:00" }
      end

      post "/api/v1/organizer/events/#{source_event.id}/bulk_clone", params: { occurrences: occurrences },
        headers: headers, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("25")
    end

    it "refuses events on policy hold" do
      source_event.update_columns(policy_hold_at: Time.current, policy_hold_scope: "sales", policy_hold_reason: "Review")

      post "/api/v1/organizer/events/#{source_event.id}/bulk_clone", params: {
        occurrences: [{ title: "Night 1", starts_at: "2026-12-01T18:00", ends_at: "2026-12-01T22:00" }]
      }, headers: headers, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("policy hold")
    end

    it "rejects cross-organization event_series_id and unauthorized callers" do
      other_series = create(:event_series, organization: create(:organization))

      post "/api/v1/organizer/events/#{source_event.id}/bulk_clone", params: {
        event_series_id: other_series.id,
        occurrences: [{ title: "Night 1", starts_at: "2026-12-01T18:00", ends_at: "2026-12-01T22:00" }]
      }, headers: headers, as: :json
      expect(response).to have_http_status(:not_found)

      finance_user = create(:user)
      create(:organization_membership, organization: organization, user: finance_user, role: :finance)
      finance_headers = auth_headers(finance_user).merge("X-Organization-Id" => organization.id.to_s)

      post "/api/v1/organizer/events/#{source_event.id}/bulk_clone", params: {
        occurrences: [{ title: "Night 1", starts_at: "2026-12-01T18:00", ends_at: "2026-12-01T22:00" }]
      }, headers: finance_headers, as: :json
      expect(response).to have_http_status(:forbidden)
    end

    it "returns 422 for invalid series_role and non-array occurrences" do
      post "/api/v1/organizer/events/#{source_event.id}/bulk_clone", params: {
        event_series_id: series.id,
        series_role: "invalid_role",
        occurrences: [{ title: "Night 1", starts_at: "2026-12-01T18:00", ends_at: "2026-12-01T22:00" }]
      }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("Invalid series_role")

      post "/api/v1/organizer/events/#{source_event.id}/bulk_clone", params: {
        occurrences: "not-an-array"
      }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("error")).to include("non-empty array")
    end

    it "returns 422 instead of 500 on RecordNotUnique and RecordInvalid during bulk_clone" do
      allow_any_instance_of(EventSeriesMembership).to receive(:save).and_raise(ActiveRecord::RecordNotUnique.new("duplicate membership"))

      post "/api/v1/organizer/events/#{source_event.id}/bulk_clone", params: {
        event_series_id: series.id,
        occurrences: [{ title: "Night 1", starts_at: "2026-12-01T18:00", ends_at: "2026-12-01T22:00" }]
      }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)

      invalid_ticket = TicketType.new
      invalid_ticket.errors.add(:name, "can't be blank")
      allow_any_instance_of(EventSeriesMembership).to receive(:save).and_call_original
      allow_any_instance_of(ActiveRecord::Associations::CollectionProxy).to receive(:create!).and_raise(ActiveRecord::RecordInvalid.new(invalid_ticket))

      post "/api/v1/organizer/events/#{source_event.id}/bulk_clone", params: {
        occurrences: [{ title: "Night 2", starts_at: "2026-12-02T18:00", ends_at: "2026-12-02T22:00" }]
      }, headers: headers, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body.fetch("errors")).to include("Name can't be blank")
    end
  end
end
