# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe "Buyer and attendee age disclosure (p1.05)", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:organizer_profile) { create(:organizer_profile, organization: organization) }
  let(:pass_event) do
    create(:event, :published, organization: organization, organizer_profile: organizer_profile,
      title: "Guam Music Weekend", age_restriction: :all_ages, timezone: "Pacific/Guam")
  end
  let(:night_one) do
    create(:event, :published, organization: organization, organizer_profile: organizer_profile,
      title: "Night 1: Community Concert", age_restriction: :all_ages, timezone: "Pacific/Guam",
      starts_at: 3.days.from_now, ends_at: 3.days.from_now + 3.hours)
  end
  let(:night_two) do
    create(:event, :published, organization: organization, organizer_profile: organizer_profile,
      title: "Night 2: Late Lounge", age_restriction: :twenty_one_plus, timezone: "Pacific/Guam",
      starts_at: 4.days.from_now, ends_at: 4.days.from_now + 3.hours)
  end
  let!(:pass_type) do
    create(:ticket_type, event: pass_event, name: "2-Night Mixed Pass", price_cents: 0, is_pass: true, quantity_available: 50).tap do |tt|
      TicketTypeIncludedEvent.create!(ticket_type: tt, included_event: night_one, position: 0)
      TicketTypeIncludedEvent.create!(ticket_type: tt, included_event: night_two, position: 1)
    end
  end
  let(:buyer_terms_version) { PolicyRegistry.buyer_terms[:version] }

  around do |example|
    keys = %w[
      HAFAPASS_ALLOWLIST_AGE_NO_REFUND_DISCLOSURE
      HAFAPASS_POLICY_REVISION_AGE_NO_REFUND_DISCLOSURE
      HAFAPASS_ENFORCE_AGE_ACKNOWLEDGEMENT
    ]
    original = ENV.to_h.slice(*keys)
    keys.each { |key| ENV.delete(key) }
    example.run
  ensure
    keys.each { |key| ENV[key] = original[key] }
  end

  before do
    allow(EmailService).to receive(:send_order_confirmation_async)
  end

  it "exposes server-derived age_disclosure for mixed-night pass on public event JSON and updates immediately on rule or allowlist change" do
    get "/api/v1/events/#{pass_event.slug}"
    expect(response).to have_http_status(:ok)

    body = response.parsed_body
    expect(body.dig("age_disclosure", "disclosure_version")).to eq("age-photo-id-v1")
    expect(body.dig("age_disclosure", "no_refund_disclosed")).to be(false)
    expect(body.dig("age_disclosure", "copy", "no_refund_notice")).to be_nil
    expect(body.dig("age_disclosure", "entries")).to contain_exactly(
      include(
        "selling_ticket_type_id" => pass_type.id,
        "selling_ticket_type_name" => "2-Night Mixed Pass",
        "admission_event_id" => night_two.id,
        "admission_event_title" => "Night 2: Late Lounge",
        "is_pass_night" => true,
        "min_age" => 21,
        "rule_version" => 1,
        "timezone" => "Pacific/Guam",
        "disclosure_version" => "age-photo-id-v1",
        "no_refund_disclosed" => false,
        "badge" => "21+ · photo ID required"
      )
    )

    tt_json = body.fetch("ticket_types").sole
    expect(tt_json.dig("age_disclosure", "summary_badge")).to be_nil
    expect(tt_json.dig("age_disclosure", "restricted_nights_count")).to eq(1)
    expect(tt_json.dig("age_disclosure", "total_nights_count")).to eq(2)
    included = tt_json.fetch("included_events")
    expect(included.first["age_disclosure"]).to be_nil
    expect(included.second["age_disclosure"]).to include(
      "min_age" => 21,
      "badge" => "21+ · photo ID required",
      "rule_version" => 1,
      "disclosure_version" => "age-photo-id-v1"
    )

    # Enabling the org allowlist switches server disclosure immediately.
    ENV["HAFAPASS_ALLOWLIST_AGE_NO_REFUND_DISCLOSURE"] = organization.id.to_s
    get "/api/v1/events/#{pass_event.slug}"
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("age_disclosure", "disclosure_version")).to eq("age-no-refund-v1")
    expect(response.parsed_body.dig("age_disclosure", "no_refund_disclosed")).to be(true)
    expect(response.parsed_body.dig("age_disclosure", "copy", "no_refund_notice")).to include("non-refundable")
  end

  it "records exact checked mixed-night scope through direct and waiting-room checkout and rejects spoofed or stale disclosure versions" do
    # 1. Direct checkout with baseline disclosure.
    get "/api/v1/events/#{pass_event.slug}"
    entry = response.parsed_body.dig("age_disclosure", "entries").sole

    post "/api/v1/orders", params: {
      event_id: pass_event.id,
      checkout_key: "a" * 64,
      buyer_email: "direct@example.invalid",
      buyer_name: "Direct Buyer",
      line_items: [{ ticket_type_id: pass_type.id, quantity: 1 }],
      terms_accepted: true,
      terms_version: buyer_terms_version,
      age_acknowledgement: {
        confirmed: true,
        scope: [entry.slice("selling_ticket_type_id", "admission_event_id", "min_age", "rule_version", "disclosure_version")]
      }
    }, as: :json
    expect(response).to have_http_status(:created)

    order_payload = response.parsed_body
    order = Order.find(order_payload.fetch("id"))
    expect(order.age_acknowledgement_status).to eq("acknowledged")
    expect(order.age_acknowledged_at).to be_present
    expect(order.age_acknowledgement_scope.size).to eq(1)
    expect(order.age_acknowledgement_scope.first).to include(
      "selling_ticket_type_id" => pass_type.id,
      "admission_event_id" => night_two.id,
      "min_age" => 21,
      "rule_version" => 1,
      "disclosure_version" => "age-photo-id-v1",
      "no_refund_disclosed" => false
    )

    # Order confirmation payload includes truthful mixed-night disclosure and per-child disclosure.
    guest_token = order_payload.fetch("guest_access_token")
    get "/api/v1/orders/#{order.id}", headers: { "X-Guest-Order-Token" => guest_token }
    expect(response).to have_http_status(:ok)
    confirm_json = response.parsed_body
    expect(confirm_json.dig("age_disclosure", "no_refund_disclosed")).to be(false)
    expect(confirm_json.dig("age_disclosure", "no_refund_notice")).to be_nil
    expect(confirm_json.dig("age_disclosure", "entries").size).to eq(1)
    parent_ticket_json = confirm_json.fetch("tickets").sole
    expect(parent_ticket_json.dig("age_disclosure", "summary_badge")).to be_nil
    child_one = parent_ticket_json.fetch("child_tickets").find { |c| c.dig("event", "id") == night_one.id }
    child_two = parent_ticket_json.fetch("child_tickets").find { |c| c.dig("event", "id") == night_two.id }
    expect(child_one["age_disclosure"]).to be_nil
    expect(child_two["age_disclosure"]).to include("min_age" => 21, "badge" => "21+ · photo ID required")

    # Individual ticket endpoints + PDFs reflect exact per-night rules.
    get "/api/v1/tickets/#{child_one.fetch('display_credential')}", headers: { "X-Guest-Order-Token" => guest_token }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["age_disclosure"]).to be_nil

    get "/api/v1/tickets/#{child_two.fetch('display_credential')}", headers: { "X-Guest-Order-Token" => guest_token }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["age_disclosure"]).to include("min_age" => 21, "badge" => "21+ · photo ID required")

    get "/api/v1/tickets/#{child_one.fetch('display_credential')}/download", headers: { "X-Guest-Order-Token" => guest_token }
    expect(response).to have_http_status(:ok)
    night_one_pdf = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
    expect(night_one_pdf).not_to include("photo ID required")

    get "/api/v1/tickets/#{child_two.fetch('display_credential')}/download", headers: { "X-Guest-Order-Token" => guest_token }
    expect(response).to have_http_status(:ok)
    night_two_pdf = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
    expect(night_two_pdf).to include("21+ · photo ID required")

    # Receipt PDF includes restricted night without no-refund wording for baseline order.
    get "/api/v1/orders/#{order.id}/receipt", headers: { "X-Guest-Order-Token" => guest_token }
    expect(response).to have_http_status(:ok)
    baseline_receipt = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
    expect(baseline_receipt).to include("2-Night Mixed Pass — Night 2: Late Lounge (21+ · photo ID required)")
    expect(baseline_receipt).not_to include("non-refundable")

    # Confirmation email renders restricted night truthfully without no-refund wording.
    delivery = create(:message_delivery, order: order, event: pass_event, template: "order_confirmation", recipient: order.buyer_email)
    email_html = EmailService.prepare_delivery_payload(delivery).fetch("html")
    expect(email_html).to include("2-Night Mixed Pass — Night 2: Late Lounge (21+ · photo ID required)")
    expect(email_html).not_to include("non-refundable")

    # 2. Switch org to allowlisted no-refund policy and enable waiting room.
    ENV["HAFAPASS_ALLOWLIST_AGE_NO_REFUND_DISCLOSURE"] = organization.id.to_s
    admin = create(:user, :admin)
    patch "/api/v1/admin/events/#{pass_event.id}/waiting_room",
      params: { enabled: true, admissions_per_second: 5 },
      headers: auth_headers(admin),
      as: :json
    expect(response).to have_http_status(:ok)

    post "/api/v1/events/#{pass_event.slug}/waiting_room",
      headers: { "X-Waiting-Room-Id" => "2".rjust(64, "0") }
    expect(response).to have_http_status(:ok)
    wr_token = response.parsed_body.fetch("admission_token")

    # Trying to submit the stale baseline disclosure_version fails with 422 refresh required.
    expect {
      post "/api/v1/orders", params: {
        event_id: pass_event.id,
        checkout_key: "b" * 64,
        waiting_room_token: wr_token,
        buyer_email: "wr@example.invalid",
        buyer_name: "Waiting Room Buyer",
        line_items: [{ ticket_type_id: pass_type.id, quantity: 1 }],
        terms_accepted: true,
        terms_version: buyer_terms_version,
        age_acknowledgement: {
          confirmed: true,
          scope: [entry.slice("selling_ticket_type_id", "admission_event_id", "min_age", "rule_version", "disclosure_version")]
        }
      }, as: :json
    }.not_to change(Order, :count)
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body).to include("code" => "age_confirmation_refresh_required", "error" => "Please refresh to confirm age")

    # Refreshing event JSON provides the updated no-refund disclosure_version and succeeds through waiting room.
    get "/api/v1/events/#{pass_event.slug}"
    fresh_entry = response.parsed_body.dig("age_disclosure", "entries").sole
    expect(fresh_entry["disclosure_version"]).to eq("age-no-refund-v1")

    post "/api/v1/orders", params: {
      event_id: pass_event.id,
      checkout_key: "c" * 64,
      waiting_room_token: wr_token,
      buyer_email: "wr@example.invalid",
      buyer_name: "Waiting Room Buyer",
      line_items: [{ ticket_type_id: pass_type.id, quantity: 1 }],
      terms_accepted: true,
      terms_version: buyer_terms_version,
      age_acknowledgement: {
        confirmed: true,
        scope: [fresh_entry.slice("selling_ticket_type_id", "admission_event_id", "min_age", "rule_version", "disclosure_version")]
      }
    }, as: :json
    expect(response).to have_http_status(:created)

    nr_order = Order.find(response.parsed_body.fetch("id"))
    nr_token = response.parsed_body.fetch("guest_access_token")
    expect(nr_order.age_acknowledgement_scope.first).to include(
      "disclosure_version" => "age-no-refund-v1",
      "no_refund_disclosed" => true
    )

    get "/api/v1/orders/#{nr_order.id}/receipt", headers: { "X-Guest-Order-Token" => nr_token }
    expect(response).to have_http_status(:ok)
    nr_receipt = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
    expect(nr_receipt).to include("non-refundable")

    nr_delivery = create(:message_delivery, order: nr_order, event: pass_event, template: "order_confirmation", recipient: nr_order.buyer_email)
    nr_email_html = EmailService.prepare_delivery_payload(nr_delivery).fetch("html")
    expect(nr_email_html).to include("non-refundable")
  end

  it "renders age and photo ID disclosure in guest-list notification, redeemed comp confirmation, ticket, and PDF without buyer no-refund copy" do
    ENV["HAFAPASS_ALLOWLIST_AGE_NO_REFUND_DISCLOSURE"] = organization.id.to_s
    owner = create(:user)
    create(:organization_membership, organization: organization, user: owner, role: :owner)

    entry = GuestListEntry.create!(
      event: pass_event,
      ticket_type: pass_type,
      guest_name: "Comp Guest",
      guest_email: "comp@example.invalid",
      quantity: 1,
      added_by: owner.email
    )
    guest_delivery = create(:message_delivery, event: pass_event, template: "guest_list", recipient: entry.guest_email, metadata: { "guest_list_entry_id" => entry.id })
    guest_html = EmailService.prepare_delivery_payload(guest_delivery).fetch("html")
    expect(guest_html).to include("2-Night Mixed Pass — Night 2: Late Lounge (21+ · photo ID required)")
    expect(guest_html).not_to include("non-refundable")

    post "/api/v1/organizer/events/#{pass_event.id}/guest_list/#{entry.id}/redeem",
      headers: auth_headers(owner).merge("X-Organization-Id" => organization.id.to_s),
      as: :json
    expect(response).to have_http_status(:ok)

    redeemed_order = entry.reload.order
    expect(redeemed_order.age_acknowledgement_status).to eq("exempt")

    conf_delivery = create(:message_delivery, order: redeemed_order, event: pass_event, template: "order_confirmation", recipient: redeemed_order.buyer_email)
    conf_html = EmailService.prepare_delivery_payload(conf_delivery).fetch("html")
    expect(conf_html).to include("21+ · photo ID required")
    expect(conf_html).not_to include("non-refundable")

    restricted_child = redeemed_order.tickets.find_by!(event: night_two)
    all_ages_child = redeemed_order.tickets.find_by!(event: night_one)

    ticket_delivery_21 = create(:message_delivery, order: redeemed_order, ticket: restricted_child, event: night_two, template: "ticket_delivery", recipient: restricted_child.attendee_email)
    expect(EmailService.prepare_delivery_payload(ticket_delivery_21).fetch("html")).to include("21+ · photo ID required")

    ticket_delivery_all = create(:message_delivery, order: redeemed_order, ticket: all_ages_child, event: night_one, template: "ticket_delivery", recipient: all_ages_child.attendee_email)
    expect(EmailService.prepare_delivery_payload(ticket_delivery_all).fetch("html")).not_to include("photo ID required")

    pdf_text = PDF::Reader.new(StringIO.new(TicketPdfGenerator.new(restricted_child).generate)).pages.map(&:text).join("\n")
    expect(pdf_text).to include("21+ · photo ID required")
  end

  it "includes age_disclosure in /api/v1/me/tickets for pass parents and children" do
    buyer = create(:user)
    get "/api/v1/events/#{pass_event.slug}"
    entry = response.parsed_body.dig("age_disclosure", "entries").sole

    post "/api/v1/orders", params: {
      event_id: pass_event.id,
      checkout_key: "d" * 64,
      buyer_email: buyer.email,
      buyer_name: "Account Buyer",
      line_items: [{ ticket_type_id: pass_type.id, quantity: 1 }],
      terms_accepted: true,
      terms_version: buyer_terms_version,
      age_acknowledgement: {
        confirmed: true,
        scope: [entry.slice("selling_ticket_type_id", "admission_event_id", "min_age", "rule_version", "disclosure_version")]
      }
    }, headers: auth_headers(buyer), as: :json
    expect(response).to have_http_status(:created)

    get "/api/v1/me/tickets", headers: auth_headers(buyer)
    expect(response).to have_http_status(:ok)
    parent = response.parsed_body.fetch("tickets").sole
    expect(parent.dig("age_disclosure", "restricted_nights_count")).to eq(1)
    expect(parent.dig("age_disclosure", "summary_badge")).to be_nil
    children = parent.fetch("child_tickets")
    expect(children.find { |c| c.dig("event", "id") == night_one.id }["age_disclosure"]).to be_nil
    expect(children.find { |c| c.dig("event", "id") == night_two.id }["age_disclosure"]).to include("badge" => "21+ · photo ID required")
  end

  it "keeps /api/v1/config allowlists private for anonymous and non-member callers" do
    ENV["HAFAPASS_ALLOWLIST_AGE_NO_REFUND_DISCLOSURE"] = organization.id.to_s
    outsider = create(:user)
    member = create(:user)
    create(:organization_membership, organization: organization, user: member, role: :owner)

    get "/api/v1/config", headers: { "X-Organization-Id" => organization.id.to_s }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("launch_capabilities", "age_no_refund_disclosure")).to be(false)
    expect(response.parsed_body).not_to have_key("organization_capabilities")

    get "/api/v1/config", headers: auth_headers(outsider).merge("X-Organization-Id" => organization.id.to_s)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).not_to have_key("organization_capabilities")

    get "/api/v1/config", headers: auth_headers(member).merge("X-Organization-Id" => organization.id.to_s)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("organization_capabilities", "capabilities", "age_no_refund_disclosure")).to be(true)
  end

  describe "warm public cache invalidation, approval expiry/revocation, and query bounds" do
    let(:memory_cache) { ActiveSupport::Cache::MemoryStore.new }
    let(:baseline_register) { YAML.safe_load_file(PolicyRegistry::DOCUMENT_PATH) }

    before do
      allow(Rails).to receive(:cache).and_return(memory_cache)
    end

    around do |example|
      original_cache_flag = ENV["HAFAPASS_PUBLIC_EVENT_CACHE"]
      ENV["HAFAPASS_PUBLIC_EVENT_CACHE"] = "on"
      memory_cache.clear
      example.run
    ensure
      memory_cache.clear
      ENV["HAFAPASS_PUBLIC_EVENT_CACHE"] = original_cache_flag
    end

    def count_sql_queries
      queries = []
      callback = lambda do |_name, _started, _finished, _unique_id, payload|
        next if payload[:name] == "SCHEMA" || payload[:cached]
        next if payload[:sql].start_with?("BEGIN", "COMMIT", "ROLLBACK", "SAVEPOINT", "RELEASE SAVEPOINT")

        queries << payload[:sql]
      end
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
      queries
    end

    it "busts the warm parent-pass public cache immediately after editing an included night's age rule" do
      SiteSetting.instance
      # Warm parent pass show and index cache.
      get "/api/v1/events/#{pass_event.slug}"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("age_disclosure", "entries").map { |e| e["admission_event_id"] }).to eq([night_two.id])

      get "/api/v1/events"
      expect(response).to have_http_status(:ok)
      cached_pass = response.parsed_body.fetch("events").find { |e| e["id"] == pass_event.id }
      expect(cached_pass.dig("age_disclosure", "entries").map { |e| e["admission_event_id"] }).to eq([night_two.id])

      # Edit included night_one from all_ages -> eighteen_plus -> must bust warm parent-pass cache immediately.
      night_one.update!(age_restriction: :eighteen_plus)

      get "/api/v1/events/#{pass_event.slug}"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("age_disclosure", "entries").map { |e| [e["admission_event_id"], e["min_age"], e["rule_version"]] }).to eq([
        [night_one.id, 18, 2],
        [night_two.id, 21, 1]
      ])

      get "/api/v1/events"
      expect(response).to have_http_status(:ok)
      refreshed_pass = response.parsed_body.fetch("events").find { |e| e["id"] == pass_event.id }
      expect(refreshed_pass.dig("age_disclosure", "entries").map { |e| e["admission_event_id"] }).to contain_exactly(night_one.id, night_two.id)
    end

    it "bounds approval queries in allowlist and global modes and drops warm cache immediately on approval expiry and revocation" do
      SiteSetting.instance

      # Allowlist mode (revision unset): 0 platform_capability_reviews queries on miss and hit.
      ENV["HAFAPASS_ALLOWLIST_AGE_NO_REFUND_DISCLOSURE"] = organization.id.to_s
      allowlist_miss_queries = count_sql_queries { get "/api/v1/events/#{pass_event.slug}" }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("age_disclosure", "no_refund_disclosed")).to be(true)
      expect(allowlist_miss_queries.grep(/platform_capability_reviews/)).to be_empty

      allowlist_hit_queries = count_sql_queries { get "/api/v1/events/#{pass_event.slug}" }
      expect(response).to have_http_status(:ok)
      expect(allowlist_hit_queries.grep(/platform_capability_reviews/)).to be_empty
      expect(allowlist_hit_queries.grep(/FROM "events"/)).to be_empty

      # Global policy mode: at most 1 platform_capability_reviews query per request, no fee activation, immediate expiry & revocation invalidation.
      ENV.delete("HAFAPASS_ALLOWLIST_AGE_NO_REFUND_DISCLOSURE")
      promoted = baseline_register.merge(
        "version" => "2026-12-batch2",
        "policy_switch_revisions" => { "age_no_refund_disclosure" => "batch2-r1" }
      )
      allow(PolicyRegistry).to receive(:registry).and_return(promoted)
      ENV["HAFAPASS_POLICY_REVISION_AGE_NO_REFUND_DISCLOSURE"] = "batch2-r1"
      approval = PlatformCapabilityReviews::Manager.quick_approve!(capability: "policy_register", actor: create(:user, :admin))

      memory_cache.clear
      global_miss_queries = count_sql_queries { get "/api/v1/events/#{pass_event.slug}" }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("age_disclosure", "disclosure_version")).to eq("age-no-refund-batch2-r1")
      expect(response.parsed_body.dig("age_disclosure", "no_refund_disclosed")).to be(true)
      expect(global_miss_queries.grep(/platform_capability_reviews/).size).to be <= 1

      # Warm hit serves cached payload with bounded read-only approval lookup, no fee activation, and no event queries.
      allow(FeeChange).to receive(:activate_due!).and_call_original
      global_hit_queries = count_sql_queries { get "/api/v1/events/#{pass_event.slug}" }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("age_disclosure", "no_refund_disclosed")).to be(true)
      expect(global_hit_queries.grep(/platform_capability_reviews/).size).to be <= 1
      expect(global_hit_queries.grep(/FROM "events"/)).to be_empty
      expect(FeeChange).not_to have_received(:activate_due!)

      # Approval expiry immediately drops warm cache entry and serves baseline.
      travel_to(approval.expires_at, with_usec: true) do
        get "/api/v1/events/#{pass_event.slug}"
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body.dig("age_disclosure", "disclosure_version")).to eq("age-photo-id-v1")
        expect(response.parsed_body.dig("age_disclosure", "no_refund_disclosed")).to be(false)
      end

      # Re-warm before expiry, then revoke -> immediately misses warm cache and serves baseline.
      get "/api/v1/events/#{pass_event.slug}"
      expect(response.parsed_body.dig("age_disclosure", "no_refund_disclosed")).to be(true)

      PlatformCapabilityReviews::Manager.revoke!(approval: approval, actor: approval.actor_user, reason: "Immediate revoke")
      get "/api/v1/events/#{pass_event.slug}"
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body.dig("age_disclosure", "disclosure_version")).to eq("age-photo-id-v1")
      expect(response.parsed_body.dig("age_disclosure", "no_refund_disclosed")).to be(false)
    end

    it "shares one memoized read-only approval across organizer pass-night serializers" do
      SiteSetting.instance
      owner = create(:user)
      create(:organization_membership, organization: organization, user: owner, role: :owner)
      night_three = create(:event, :published, organization: organization, organizer_profile: organizer_profile,
        title: "Night 3: VIP Finale", age_restriction: :eighteen_plus, starts_at: 5.days.from_now)
      night_four = create(:event, :published, organization: organization, organizer_profile: organizer_profile,
        title: "Night 4: Closing Party", age_restriction: :twenty_one_plus, starts_at: 6.days.from_now)
      TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night_three, position: 2)
      TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night_four, position: 3)

      promoted = baseline_register.merge(
        "version" => "2026-12-batch2",
        "policy_switch_revisions" => { "age_no_refund_disclosure" => "batch2-r1" }
      )
      allow(PolicyRegistry).to receive(:registry).and_return(promoted)
      ENV["HAFAPASS_POLICY_REVISION_AGE_NO_REFUND_DISCLOSURE"] = "batch2-r1"
      PlatformCapabilityReviews::Manager.quick_approve!(capability: "policy_register", actor: create(:user, :admin))

      org_event_queries = count_sql_queries do
        get "/api/v1/organizer/events/#{pass_event.id}",
          headers: auth_headers(owner).merge("X-Organization-Id" => organization.id.to_s)
      end
      expect(response).to have_http_status(:ok)
      expect(org_event_queries.grep(/platform_capability_reviews/).size).to be <= 1

      expect(FeeChange).not_to receive(:activate_due!)
      org_tt_queries = count_sql_queries do
        get "/api/v1/organizer/events/#{pass_event.id}/ticket_types",
          headers: auth_headers(owner).merge("X-Organization-Id" => organization.id.to_s)
      end
      expect(response).to have_http_status(:ok)
      expect(org_tt_queries.grep(/platform_capability_reviews/).size).to be <= 1
    end
  end

  it "never leaks hidden included pass night metadata on public endpoints while checkout keeps complete pair scope" do
    hidden_night = create(
      :event,
      :published,
      organization: organization,
      organizer_profile: organizer_profile,
      title: "Secret Held Afterparty",
      age_restriction: :twenty_one_plus,
      policy_hold_at: Time.current,
      policy_hold_scope: "hidden",
      policy_hold_reason: "Synthetic hidden hold test",
      starts_at: 5.days.from_now,
      ends_at: 5.days.from_now + 3.hours
    )
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: hidden_night, position: 2)

    get "/api/v1/events/#{pass_event.slug}"
    expect(response).to have_http_status(:ok)
    show_body = response.body
    expect(show_body).not_to include("Secret Held Afterparty")
    expect(response.parsed_body.dig("age_disclosure", "entries").map { |e| e["admission_event_id"] }).to eq([night_two.id])
    expect(response.parsed_body.fetch("ticket_types").sole.fetch("included_events").map { |e| e["id"] }).to contain_exactly(night_one.id, night_two.id)

    get "/api/v1/events"
    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include("Secret Held Afterparty")

    # Submitting only the visible pair fails closed because checkout preserves the complete pair scope.
    visible_entry = response.parsed_body.fetch("events").find { |e| e["id"] == pass_event.id }.dig("age_disclosure", "entries").sole
    post "/api/v1/orders", params: {
      event_id: pass_event.id,
      checkout_key: "e" * 64,
      buyer_email: "partial@example.invalid",
      buyer_name: "Partial Scope Buyer",
      line_items: [{ ticket_type_id: pass_type.id, quantity: 1 }],
      terms_accepted: true,
      terms_version: buyer_terms_version,
      age_acknowledgement: {
        confirmed: true,
        scope: [visible_entry.slice("selling_ticket_type_id", "admission_event_id", "min_age", "rule_version", "disclosure_version")]
      }
    }, as: :json
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body).to include("code" => "age_confirmation_refresh_required")
  end

  it "renders truthful changed-rule, relaxed historical, and localized mail/PDF outputs without blanket no-refund claims" do
    ENV["HAFAPASS_ALLOWLIST_AGE_NO_REFUND_DISCLOSURE"] = organization.id.to_s
    get "/api/v1/events/#{pass_event.slug}"
    entry = response.parsed_body.dig("age_disclosure", "entries").sole

    post "/api/v1/orders", params: {
      event_id: pass_event.id,
      checkout_key: "f" * 64,
      buyer_email: "history@example.invalid",
      buyer_name: "History Buyer",
      line_items: [{ ticket_type_id: pass_type.id, quantity: 1 }],
      terms_accepted: true,
      terms_version: buyer_terms_version,
      age_acknowledgement: {
        confirmed: true,
        scope: [entry.slice("selling_ticket_type_id", "admission_event_id", "min_age", "rule_version", "disclosure_version")]
      }
    }, as: :json
    expect(response).to have_http_status(:created)
    order = Order.find(response.parsed_body.fetch("id"))
    guest_token = response.parsed_body.fetch("guest_access_token")
    order.update!(locale: "ko")

    # 1. Night 1 becomes newly restricted -> confirmation JSON, receipt PDF, and mail must NOT assert blanket no-refund.
    night_one.update!(age_restriction: :eighteen_plus)

    get "/api/v1/orders/#{order.id}", headers: { "X-Guest-Order-Token" => guest_token }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("age_disclosure", "no_refund_disclosed")).to be(false)
    expect(response.parsed_body.dig("age_disclosure", "no_refund_notice")).to be_nil
    expect(response.parsed_body.dig("age_disclosure", "disclosure_version")).to eq("age-photo-id-v1")

    get "/api/v1/orders/#{order.id}/receipt", headers: { "X-Guest-Order-Token" => guest_token }
    expect(response).to have_http_status(:ok)
    changed_receipt = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
    expect(changed_receipt).to include("18+ · photo ID required")
    expect(changed_receipt).to include("21+ · photo ID required")
    expect(changed_receipt).not_to include("non-refundable")

    changed_delivery = create(:message_delivery, order: order, event: pass_event, template: "order_confirmation", recipient: order.buyer_email)
    changed_html = EmailService.prepare_delivery_payload(changed_delivery).fetch("html")
    expect(changed_html).to include("21+ · photo ID required")
    expect(changed_html).not_to include("non-refundable")

    # Localized TicketPdfGenerator uses ticket_documents.pdf.age_badge with clean fallback.
    restricted_child = order.tickets.find_by!(event: night_two)
    ko_ticket_pdf = PDF::Reader.new(StringIO.new(TicketPdfGenerator.new(restricted_child).generate)).pages.map(&:text).join("\n")
    expect(ko_ticket_pdf).to include("21+ · photo ID required")

    # 2. All nights relax to all_ages -> explicitly historical evidence preserved in JSON, receipt PDF, and mail.
    night_one.update!(age_restriction: :all_ages)
    night_two.update!(age_restriction: :all_ages)

    get "/api/v1/orders/#{order.id}", headers: { "X-Guest-Order-Token" => guest_token }
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.dig("age_disclosure", "entries")).to eq([])
    expect(response.parsed_body.dig("age_disclosure", "no_refund_disclosed")).to be(false)
    expect(response.parsed_body.dig("age_disclosure", "no_refund_notice")).to be_nil
    expect(response.parsed_body.dig("age_disclosure", "historical_acknowledgement", "no_refund_disclosed")).to be(true)

    get "/api/v1/orders/#{order.id}/receipt", headers: { "X-Guest-Order-Token" => guest_token }
    expect(response).to have_http_status(:ok)
    relaxed_receipt = PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")
    expect(relaxed_receipt).to include("Age disclosure recorded at purchase:")
    expect(relaxed_receipt).to include("Recorded at purchase for the listed item(s):")

    relaxed_delivery = create(:message_delivery, order: order, event: pass_event, template: "order_confirmation", recipient: order.buyer_email)
    relaxed_html = EmailService.prepare_delivery_payload(relaxed_delivery).fetch("html")
    expect(relaxed_html).to include("Age disclosure recorded at purchase")
    expect(relaxed_html).to include("Recorded at purchase for the listed item(s):")
  end

  it "replays an existing reserved order by exact original checkout_key after rule changes and keeps offline cash sync read-only on policy evaluation" do
    # 1. Original checkout_key replay after lost response across rule change (checked and unchecked).
    key = "9" * 64
    payload = {
      event_id: pass_event.id,
      checkout_key: key,
      buyer_email: "replay@example.invalid",
      buyer_name: "Replay Buyer",
      line_items: [{ ticket_type_id: pass_type.id, quantity: 1 }],
      terms_accepted: true,
      terms_version: buyer_terms_version
    }
    post "/api/v1/orders", params: payload, as: :json
    expect(response).to have_http_status(:created)
    original_id = response.parsed_body.fetch("id")
    expect(Order.find(original_id).age_acknowledgement_status).to eq("not_collected")

    # Tighten rules and enable enforcement; exact original key replay still returns the reserved order.
    night_one.update!(age_restriction: :twenty_one_plus)
    ENV["HAFAPASS_ENFORCE_AGE_ACKNOWLEDGEMENT"] = "true"
    expect {
      post "/api/v1/orders", params: payload, as: :json
    }.not_to change(Order, :count)
    expect(response).to have_http_status(:created)
    expect(response.parsed_body.fetch("id")).to eq(original_id)

    # 2. Offline cash sync in global policy mode never invokes FeeChange.activate_due! through Resolver.
    SiteSetting.instance
    promoted = YAML.safe_load_file(PolicyRegistry::DOCUMENT_PATH).merge(
      "version" => "2026-12-batch2",
      "policy_switch_revisions" => { "age_no_refund_disclosure" => "batch2-r1" }
    )
    allow(PolicyRegistry).to receive(:registry).and_return(promoted)
    ENV["HAFAPASS_POLICY_REVISION_AGE_NO_REFUND_DISCLOSURE"] = "batch2-r1"
    PlatformCapabilityReviews::Manager.quick_approve!(capability: "policy_register", actor: create(:user, :admin))

    cash_event = create(:event, :published, organization: organization, organizer_profile: organizer_profile,
      title: "Cash Night", age_restriction: :twenty_one_plus, starts_at: 1.hour.ago, ends_at: 4.hours.from_now)
    cash_tt = create(:ticket_type, event: cash_event, name: "Door Entry", price_cents: 1000, quantity_available: 20)
    seller = organizer_profile.user
    hold = cash_tt.inventory_allocations.build
    InventoryAllocationManager.new(hold).save!(name: "Door", purpose: "box_office", sales_location: "Door", quantity: 5)
    pack = Commerce::OfflineCash::PackManager.issue!(
      event: cash_event,
      seller: seller,
      device_id: SecureRandom.uuid,
      location: "Door",
      line_items: [{ ticket_type_id: cash_tt.id, quantity: 1 }]
    )

    expect(FeeChange).not_to receive(:activate_due!)
    result = Commerce::OfflineCash::SyncSale.call(
      pack: pack,
      key: "box-office-#{SecureRandom.uuid}",
      parameters: {
        device_id: pack.device_id,
        line_items: [{ ticket_type_id: cash_tt.id, quantity: 1 }],
        occurred_at: Time.current.iso8601(6),
        tendered_cents: 1000,
        change_cents: 0
      }
    )
    expect(result.order.age_acknowledgement_status).to eq("exempt")
    expect(result.order.age_acknowledgement_scope.sole).to include(
      "admission_event_id" => cash_event.id,
      "disclosure_version" => "age-no-refund-batch2-r1",
      "no_refund_disclosed" => true
    )
  end
end
