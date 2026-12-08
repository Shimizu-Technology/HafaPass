# frozen_string_literal: true

require "rails_helper"
require "digest"

RSpec.describe "p1.07 offline cash pack handoff and age-rule fence", type: :request do
  let(:organizer) { create(:organizer_profile) }
  let(:organization) { organizer.organization }
  let(:actor) { organizer.user }
  let(:headers) { auth_headers(actor).merge("X-Organization-Id" => organization.id.to_s) }

  def restricted_event(min_age: :all_ages)
    create(:event, :published, organizer_profile: organizer,
      age_restriction: min_age, starts_at: 30.minutes.from_now,
      ends_at: 5.hours.from_now,
      box_office_locations: [{ "name" => "Door", "admits_at_door" => true }])
  end

  def door_hold(event, ticket_type, quantity)
    hold = ticket_type.inventory_allocations.build
    InventoryAllocationManager.new(hold).save!(name: "Door", purpose: "box_office",
      sales_location: "Door", quantity: quantity)
    hold
  end

  describe "PUT /api/v1/organizer/events/:id — age-restriction tightening fence" do
    it "refuses with 422 and lists blocking pack IDs when a pack is open" do
      event = restricted_event(min_age: :all_ages)
      type = create(:ticket_type, event: event, quantity_available: 5)
      door_hold(event, type, 5)
      pack = Commerce::OfflineCash::PackManager.issue!(event: event, seller: actor,
        device_id: SecureRandom.uuid, location: "Door",
        line_items: [{ ticket_type_id: type.id, quantity: 2 }])

      put "/api/v1/organizer/events/#{event.id}",
        params: { age_restriction: "eighteen_plus" }, headers: headers, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      body = response.parsed_body
      expect(body["code"]).to eq("offline_cash_pack_blocking")
      expect(body["blocking_pack_ids"]).to include(pack.id)
    end

    it "still refuses tightening when a legacy close has run but handoff has not been confirmed" do
      event = restricted_event(min_age: :all_ages)
      type = create(:ticket_type, event: event, quantity_available: 5)
      door_hold(event, type, 5)
      pack = Commerce::OfflineCash::PackManager.issue!(event: event, seller: actor,
        device_id: SecureRandom.uuid, location: "Door",
        line_items: [{ ticket_type_id: type.id, quantity: 1 }])
      # The legacy `close_offline_pack` endpoint sets `closed_at` only — it
      # is NOT a cashier handoff, so the fence must still block.
      Commerce::OfflineCash::PackManager.close!(pack)

      put "/api/v1/organizer/events/#{event.id}",
        params: { age_restriction: "eighteen_plus" }, headers: headers, as: :json

      expect(response).to have_http_status(:unprocessable_entity)
      body = response.parsed_body
      expect(body["blocking_pack_ids"]).to include(pack.id)
    end

    it "allows the tightening after the device handoff and writes cutoff rows for every affected pair" do
      event = restricted_event(min_age: :all_ages)
      type = create(:ticket_type, event: event, quantity_available: 5)
      door_hold(event, type, 5)
      pack = Commerce::OfflineCash::PackManager.issue!(event: event, seller: actor,
        device_id: SecureRandom.uuid, location: "Door",
        line_items: [{ ticket_type_id: type.id, quantity: 1 }])
      Commerce::OfflineCash::Handoff.call(pack: pack, actor: actor, device_id: pack.device_id,
        journal_digest: Digest::SHA256.hexdigest(""), journal_entries: [])
      previous_revision = event.age_rule_version

      put "/api/v1/organizer/events/#{event.id}",
        params: { age_restriction: "eighteen_plus" }, headers: headers, as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(event.reload.age_restriction).to eq("eighteen_plus")
      expect(event.age_rule_version).to be > previous_revision
      row = AgeRuleCutoff.find_by!(admission_event_id: event.id, selling_ticket_type_id: type.id)
      expect(row.previous_min_age).to eq(0)
      expect(row.current_min_age).to eq(18)
      expect(row.provenance).to eq("locked_edit")
      expect(row.effective_at).to be_present
    end

    it "writes cutoff rows for direct and referencing pass ticket types" do
      event = restricted_event(min_age: :all_ages)
      direct_type = create(:ticket_type, event: event, quantity_available: 3)
      selling_event = restricted_event(min_age: :all_ages)
      pass_type = create(:ticket_type, event: selling_event, is_pass: true)
      TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: event)

      put "/api/v1/organizer/events/#{event.id}",
        params: { age_restriction: "twenty_one_plus" }, headers: headers, as: :json

      expect(response).to have_http_status(:ok), response.body
      pairs = AgeRuleCutoff.where(admission_event_id: event.id).pluck(:selling_ticket_type_id)
      expect(pairs).to contain_exactly(direct_type.id, pass_type.id)
    end
  end

  describe "POST /box_office/issue_offline_pack on a restricted event" do
    it "refuses issuing an offline pack when the event is already restricted" do
      event = restricted_event(min_age: :eighteen_plus)
      type = create(:ticket_type, event: event, quantity_available: 3)
      door_hold(event, type, 3)

      post "/api/v1/organizer/events/#{event.id}/box_office/issue_offline_pack",
        params: { device_id: SecureRandom.uuid, sales_location: "Door",
          line_items: [{ ticket_type_id: type.id, quantity: 1 }] },
        headers: auth_headers(actor), as: :json

      expect(response).to have_http_status(:unprocessable_entity)
    end
  end

  describe "age_restriction value normalization at the fence" do
    def open_pack_on_all_ages_event
      event = restricted_event(min_age: :all_ages)
      type = create(:ticket_type, event: event, quantity_available: 5)
      door_hold(event, type, 5)
      pack = Commerce::OfflineCash::PackManager.issue!(event: event, seller: actor,
        device_id: SecureRandom.uuid, location: "Door",
        line_items: [{ ticket_type_id: type.id, quantity: 1 }])
      [event, pack]
    end

    [["1.0", 1.0], ["2.0", 2.0], ["integer 1", 1], ["digit string \"1\"", "1"], ["enum key", "eighteen_plus"],
      ["integer 2", 2], ["enum key 21+", "twenty_one_plus"]].each do |label, value|
      it "refuses a tightening sent as #{label} while a pack is open (no float bypass)" do
        event, pack = open_pack_on_all_ages_event

        put "/api/v1/organizer/events/#{event.id}", params: { age_restriction: value }, headers: headers, as: :json

        expect(response).to have_http_status(:unprocessable_entity), response.body
        expect(response.parsed_body["code"]).to eq("offline_cash_pack_blocking")
        expect(response.parsed_body["blocking_pack_ids"]).to include(pack.id)
        expect(event.reload.age_restriction).to eq("all_ages")
      end
    end

    it "applies a float 1.0 tightening once the pack is handed off, with a cutoff row" do
      event, pack = open_pack_on_all_ages_event
      Commerce::OfflineCash::Handoff.call(pack: pack, actor: actor, device_id: pack.device_id,
        journal_digest: Digest::SHA256.hexdigest(""), journal_entries: [])

      put "/api/v1/organizer/events/#{event.id}", params: { age_restriction: 1.0 }, headers: headers, as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(event.reload.age_restriction).to eq("eighteen_plus")
      expect(AgeRuleCutoff.where(admission_event_id: event.id).pluck(:current_min_age)).to all(eq(18))
    end

    [1.5, "abc", 7, true].each do |value|
      it "rejects the uncastable value #{value.inspect} with 422 and changes nothing" do
        event, = open_pack_on_all_ages_event

        put "/api/v1/organizer/events/#{event.id}", params: { age_restriction: value }, headers: headers, as: :json

        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body["code"]).to eq("age_restriction_invalid")
        expect(event.reload.age_restriction).to eq("all_ages")
      end
    end
  end

  describe "POST /box_office/handoff_offline_pack" do
    let(:empty_digest) { Digest::SHA256.hexdigest("") }

    it "returns the pack's handoff state" do
      event = restricted_event
      type = create(:ticket_type, event: event, quantity_available: 3)
      door_hold(event, type, 3)
      pack = Commerce::OfflineCash::PackManager.issue!(event: event, seller: actor,
        device_id: SecureRandom.uuid, location: "Door",
        line_items: [{ ticket_type_id: type.id, quantity: 1 }])

      post "/api/v1/organizer/events/#{event.id}/box_office/handoff_offline_pack",
        params: { pack_token: pack.signed_token, device_id: pack.device_id,
          journal_digest: empty_digest, journal_entries: [] },
        headers: auth_headers(actor), as: :json

      expect(response).to have_http_status(:created), response.body
      body = response.parsed_body
      expect(body["handoff_confirmed_at"]).to be_present
      expect(body["handoff_journal_digest"]).to eq(empty_digest)
      expect(body["after_void"]).to be(false)
    end

    it "accepts a structured {uuid,digest} journal and verifies the canonical digest" do
      event = restricted_event
      type = create(:ticket_type, event: event, quantity_available: 3)
      door_hold(event, type, 3)
      pack = Commerce::OfflineCash::PackManager.issue!(event: event, seller: actor,
        device_id: SecureRandom.uuid, location: "Door",
        line_items: [{ ticket_type_id: type.id, quantity: 1 }])
      uuid = "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa"
      digest = "f" * 64
      entries = [{ "uuid" => uuid, "digest" => digest }]
      canonical = Digest::SHA256.hexdigest(entries.map { |e| "#{e['uuid']}|#{e['digest']}" }.sort.join("\n"))

      post "/api/v1/organizer/events/#{event.id}/box_office/handoff_offline_pack",
        params: { pack_token: pack.signed_token, device_id: pack.device_id,
          journal_digest: canonical, journal_entries: entries },
        headers: auth_headers(actor), as: :json

      expect(response).to have_http_status(:created), response.body
      expect(pack.reload.handoff_journal_entries.first["uuid"]).to eq(uuid)
    end

    it "replays idempotently with the same digest (200 OK) without re-releasing stock" do
      event = restricted_event
      type = create(:ticket_type, event: event, quantity_available: 3)
      hold = door_hold(event, type, 3)
      pack = Commerce::OfflineCash::PackManager.issue!(event: event, seller: actor,
        device_id: SecureRandom.uuid, location: "Door",
        line_items: [{ ticket_type_id: type.id, quantity: 2 }])

      post "/api/v1/organizer/events/#{event.id}/box_office/handoff_offline_pack",
        params: { pack_token: pack.signed_token, device_id: pack.device_id,
          journal_digest: empty_digest, journal_entries: [] },
        headers: auth_headers(actor), as: :json
      reserved_after_first = hold.reload.offline_reserved_quantity

      post "/api/v1/organizer/events/#{event.id}/box_office/handoff_offline_pack",
        params: { pack_token: pack.reload.signed_token, device_id: pack.device_id,
          journal_digest: empty_digest, journal_entries: [] },
        headers: auth_headers(actor), as: :json

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["replayed"]).to be(true)
      expect(hold.reload.offline_reserved_quantity).to eq(reserved_after_first)
    end
  end

  describe "GET /box_office/offline_packs/blocking" do
    it "requires manage_inventory and lists blocking pack IDs" do
      event = restricted_event
      type = create(:ticket_type, event: event, quantity_available: 3)
      door_hold(event, type, 3)
      pack = Commerce::OfflineCash::PackManager.issue!(event: event, seller: actor,
        device_id: SecureRandom.uuid, location: "Door",
        line_items: [{ ticket_type_id: type.id, quantity: 1 }])

      get "/api/v1/organizer/events/#{event.id}/box_office/offline_packs/blocking",
        headers: headers

      expect(response).to have_http_status(:ok), response.body
      ids = response.parsed_body["packs"].map { |p| p["id"] }
      expect(ids).to include(pack.id)
    end

    it "returns 403 for a user without manage_inventory in the organization" do
      event = restricted_event
      stranger = create(:user)
      get "/api/v1/organizer/events/#{event.id}/box_office/offline_packs/blocking",
        headers: auth_headers(stranger).merge("X-Organization-Id" => organization.id.to_s)

      expect(response).to have_http_status(:forbidden)
    end

    it "isolates cross-org visibility (other org's packs return 404)" do
      event = restricted_event
      type = create(:ticket_type, event: event, quantity_available: 3)
      door_hold(event, type, 3)
      Commerce::OfflineCash::PackManager.issue!(event: event, seller: actor,
        device_id: SecureRandom.uuid, location: "Door",
        line_items: [{ ticket_type_id: type.id, quantity: 1 }])

      other_profile = create(:organizer_profile)
      other_org = other_profile.organization
      intruder = other_profile.user

      # Event belongs to the first org; the intruder's selected org is a
      # different one and cannot see it — find_organization_event returns 404.
      get "/api/v1/organizer/events/#{event.id}/box_office/offline_packs/blocking",
        headers: auth_headers(intruder).merge("X-Organization-Id" => other_org.id.to_s)

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "GET /box_office/offline_cash/manager_review keyset pagination" do
    it "walks past the first page with next_cursor and has no page ceiling" do
      event = restricted_event
      total = Api::V1::Organizer::BoxOfficeController::MANAGER_REVIEW_PAGE_SIZE + 3
      created = Array.new(total) do |index|
        create(:order, event: event, status: :completed, created_at: Time.utc(2026, 12, 1, 0, 0, index),
          offline_cash_details: { "manager_review" => true, "pack_id" => 1, "per_line_decisions" => [] })
      end
      path = "/api/v1/organizer/events/#{event.id}/box_office/offline_cash/manager_review"

      get path, headers: headers
      first = response.parsed_body
      expect(first["orders"].size).to eq(Api::V1::Organizer::BoxOfficeController::MANAGER_REVIEW_PAGE_SIZE)
      expect(first["next_cursor"]).to be_present
      expect(first["page"]).to eq(1)

      get path, params: { cursor: first["next_cursor"] }, headers: headers
      second = response.parsed_body
      expect(second["orders"].map { |row| row["id"] }).to eq(created.last(3).map(&:id))
      expect(second["next_cursor"]).to be_nil
      expect((first["orders"] + second["orders"]).map { |row| row["id"] }).to eq(created.map(&:id))
    end

    it "rejects a malformed cursor" do
      event = restricted_event
      get "/api/v1/organizer/events/#{event.id}/box_office/offline_cash/manager_review",
        params: { cursor: "not-a-cursor" }, headers: headers
      expect(response).to have_http_status(:unprocessable_entity)
    end
  end

  describe "GET /box_office/recover for an uppercase-synced offline order" do
    it "finds the order by the same box-office-<UUID> key the device used, whatever its case" do
      event = restricted_event
      type = create(:ticket_type, event: event, quantity_available: 3, price_cents: 1700)
      door_hold(event, type, 3)
      pack = Commerce::OfflineCash::PackManager.issue!(event: event, seller: actor,
        device_id: SecureRandom.uuid, location: "Door",
        line_items: [{ ticket_type_id: type.id, quantity: 1 }])
      device_uuid = SecureRandom.uuid
      synced = Commerce::OfflineCash::SyncSale.call(pack: pack, key: "box-office-#{device_uuid.upcase}",
        parameters: { device_id: pack.device_id, line_items: [{ ticket_type_id: type.id, quantity: 1 }],
          occurred_at: Time.current.iso8601(6), tendered_cents: 1700, change_cents: 0 })

      path = "/api/v1/organizer/events/#{event.id}/box_office/recover"
      [device_uuid.upcase, device_uuid.downcase].each do |spelling|
        get path, headers: headers.merge("Idempotency-Key" => "box-office-#{spelling}")

        expect(response).to have_http_status(:ok), response.body
        expect(response.parsed_body["found"]).to be(true)
        expect(response.parsed_body["order_id"]).to eq(synced.order.id)
      end

      get path, headers: headers.merge("Idempotency-Key" => "box-office-#{SecureRandom.uuid}")
      expect(response.parsed_body["found"]).to be(false)
    end
  end

  describe "DELETE a draft event after an age edit" do
    # Confirms the `restrict_with_error` on `Event#has_many :age_rule_cutoffs`
    # and `TicketType#has_many :age_rule_cutoffs` does NOT block destroy of a
    # never-published draft: `Recorder.record_locked_edit!` is only called on
    # events that `ever_published?`, so a draft edit writes no cutoff rows.
    it "deletes a draft event cleanly after an age_restriction edit (no cutoff rows written)" do
      draft = create(:event, organizer_profile: organizer, age_restriction: :all_ages, status: :draft)
      create(:ticket_type, event: draft)

      put "/api/v1/organizer/events/#{draft.id}",
        params: { age_restriction: "eighteen_plus" }, headers: headers, as: :json

      expect(response).to have_http_status(:ok), response.body
      expect(AgeRuleCutoff.where(admission_event_id: draft.id)).to be_empty

      delete "/api/v1/organizer/events/#{draft.id}", headers: headers
      expect(response).to have_http_status(:no_content)
      expect(Event.find_by(id: draft.id)).to be_nil
    end
  end

  describe "GET /box_office/offline_cash/manager_review" do
    it "allows a :view_finance user (finance role) to list review-flagged orders" do
      event = restricted_event
      finance_user = create(:user)
      create(:organization_membership, user: finance_user, organization: organization, role: :finance)

      get "/api/v1/organizer/events/#{event.id}/box_office/offline_cash/manager_review",
        headers: auth_headers(finance_user).merge("X-Organization-Id" => organization.id.to_s)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["orders"]).to eq([])
      expect(response.parsed_body["page"]).to eq(1)
      expect(response.parsed_body["page_size"]).to be > 0
    end

    it "returns the review payload (id, reference, decisions, pack_id, total_cents) for a flagged order" do
      event = restricted_event
      type = create(:ticket_type, event: event, quantity_available: 3)
      door_hold(event, type, 3)
      pack = Commerce::OfflineCash::PackManager.issue!(event: event, seller: actor,
        device_id: SecureRandom.uuid, location: "Door",
        line_items: [{ ticket_type_id: type.id, quantity: 1 }])
      flagged = create(:order, event: event, status: :completed,
        offline_cash_details: {
          "manager_review" => true, "cart_decision" => "post_cutoff",
          "pack_id" => pack.id, "occurred_at" => "2026-12-07T01:00:00Z",
          "per_line_decisions" => [{ "ticket_type_id" => type.id, "result" => "post_cutoff", "reason" => "age_rule_cutoff_post" }]
        })

      get "/api/v1/organizer/events/#{event.id}/box_office/offline_cash/manager_review",
        headers: headers

      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body["orders"].size).to eq(1)
      row = body["orders"].first
      expect(row["id"]).to eq(flagged.id)
      expect(row["pack_id"]).to eq(pack.id)
      expect(row["occurred_at"]).to eq("2026-12-07T01:00:00Z")
      expect(row["decisions"]).to be_an(Array)
      expect(row["decisions"].first["result"]).to eq("post_cutoff")
      expect(row["total_cents"]).to eq(flagged.total_cents)
    end

    it "denies access to a user without :view_finance in the org" do
      event = restricted_event
      scanner = create(:user)
      create(:organization_membership, user: scanner, organization: organization, role: :scanner)

      get "/api/v1/organizer/events/#{event.id}/box_office/offline_cash/manager_review",
        headers: auth_headers(scanner).merge("X-Organization-Id" => organization.id.to_s)

      expect(response).to have_http_status(:forbidden)
    end

    it "returns 404 for an event in a different organization" do
      event = restricted_event
      other_profile = create(:organizer_profile)
      other_org = other_profile.organization
      intruder = other_profile.user

      get "/api/v1/organizer/events/#{event.id}/box_office/offline_cash/manager_review",
        headers: auth_headers(intruder).merge("X-Organization-Id" => other_org.id.to_s)

      expect(response).to have_http_status(:not_found)
    end
  end
end
