require "rails_helper"

RSpec.describe "Japanese rehearsal locale ingress", type: :request do
  let(:event) { create(:event, :published, starts_at: 5.days.from_now, title: "Sunset Fiesta") }
  let!(:ticket_type) { create(:ticket_type, event: event, price_cents: 0, name: "General Admission") }

  before do
    with_gt_credentials
    stub_const("ENV", ENV.to_h.merge(
      "HAFAPASS_ENABLED_LOCALES" => "en",
      "HAFAPASS_LOCALE_PREVIEW_LOCALES" => "ja",
      "HAFAPASS_MACHINE_TRANSLATION_EVENT_IDS" => event.id.to_s))
    event.update_column(:translations, { "title" => { "_digest" => Translatable.digest(event.title), "ja" => "夕日の祭り" } })
    ticket_type.update_column(:translations, { "name" => { "_digest" => Translatable.digest(ticket_type.name), "ja" => "一般入場" } })
  end

  it "lets a verified admin read Japanese while ordinary reads receive English" do
    path = "/api/v1/events/#{event.slug}"
    get path, params: { locale: "ja" }, headers: auth_headers(create(:user, :admin))

    expect(response.parsed_body).to include("content_locale" => "ja", "title" => "夕日の祭り")
    expect(response.parsed_body.fetch("ticket_types").first).to include("name" => "一般入場")
    expect(response.headers["Cache-Control"]).to include("private", "no-store")

    get path, headers: { "Accept-Language" => "ja" }
    expect(response.parsed_body).to include("content_locale" => "en", "title" => "Sunset Fiesta")
    get path, params: { locale: "ja" }, headers: auth_headers(create(:user))
    expect(response.parsed_body).to include("content_locale" => "en", "title" => "Sunset Fiesta")
  end

  it "falls back on allowlist removal and serves publicly enabled Japanese to the same admin" do
    path = "/api/v1/events/#{event.slug}"
    headers = auth_headers(create(:user, :admin))
    get path, params: { locale: "ja" }, headers: headers
    expect(response.parsed_body).to include("content_locale" => "ja", "title" => "夕日の祭り")

    stub_const("ENV", ENV.to_h.merge("HAFAPASS_MACHINE_TRANSLATION_EVENT_IDS" => (event.id + 1).to_s))
    get path, params: { locale: "ja" }, headers: headers
    expect(response.parsed_body).to include("content_locale" => "en", "title" => "Sunset Fiesta")
    expect(response.parsed_body.fetch("ticket_types").first).to include("name" => "General Admission")
    expect(response.headers["Cache-Control"]).to include("private", "no-store")
    expect(response.headers["Vary"].split(",").map(&:strip)).to include("Accept-Language", "Authorization")

    stub_const("ENV", ENV.to_h.merge("HAFAPASS_ENABLED_LOCALES" => "en,ja"))
    get path, params: { locale: "ja" }, headers: headers
    expect(response.parsed_body).to include("content_locale" => "ja", "title" => "夕日の祭り")
    expect(response.parsed_body.fetch("ticket_types").first).to include("name" => "一般入場")
    expect(response.headers["Cache-Control"]).to include("private", "no-store")
    expect(response.headers["Vary"].split(",").map(&:strip)).to include("Accept-Language", "Authorization")
  end

  context "with a MemoryStore cache" do
    let(:memory_cache) { ActiveSupport::Cache::MemoryStore.new(size: 32.megabytes) }

    around do |example|
      previous_cache = Rails.cache
      Rails.cache = memory_cache
      example.run
    ensure
      Rails.cache = previous_cache
    end

    it "does not read from or poison the shared public show cache during admin rehearsal" do
      SiteSetting.instance
      path = "/api/v1/events/#{event.slug}"
      admin_headers = auth_headers(create(:user, :admin))
      age_cache_key = AgeRestrictions::Resolver.public_cache_state(
        policy_approval: AgeRestrictions::Resolver.read_only_policy_approval
      )[:key]
      public_en_key = ["public_events/v5/show", event.slug, "en", "en", age_cache_key, VenueMapPreviewService.available?, {}]
      public_ja_key = ["public_events/v5/show", event.slug, "ja", "ja", age_cache_key, VenueMapPreviewService.available?, {}]

      allow(memory_cache).to receive(:read).and_call_original
      allow(memory_cache).to receive(:write).and_call_original

      # Admin rehearsal on a cold cache must not populate any public show cache entry.
      get path, params: { locale: "ja" }, headers: admin_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("content_locale" => "ja", "title" => "夕日の祭り")
      expect(memory_cache.exist?(public_en_key)).to be(false)
      expect(memory_cache.exist?(public_ja_key)).to be(false)
      expect(memory_cache).not_to have_received(:read).with(array_including("public_events/v5/show"))
      expect(memory_cache).not_to have_received(:write).with(array_including("public_events/v5/show"), any_args)

      # Ordinary public request warms the shared show cache with English.
      get path, params: { locale: "ja" }, headers: { "Accept-Language" => "ja" }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("content_locale" => "en", "title" => "Sunset Fiesta")
      expect(memory_cache).to have_received(:write).with(public_en_key, anything, hash_including(:expires_in)).once
      cached_entry = memory_cache.read(public_en_key)
      expect(cached_entry).to be_a(Hash)
      expect(cached_entry.dig(:payload, :title)).to eq("Sunset Fiesta")
      expect(cached_entry.dig(:payload, :content_locale)).to eq("en")

      # Admin rehearsal on a warm cache must bypass the cached English entry and leave it unpoisoned.
      RSpec::Mocks.space.proxy_for(memory_cache).reset
      allow(memory_cache).to receive(:read).and_call_original
      allow(memory_cache).to receive(:write).and_call_original

      get path, params: { locale: "ja" }, headers: admin_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("content_locale" => "ja", "title" => "夕日の祭り")
      expect(response.parsed_body.fetch("ticket_types").first).to include("name" => "一般入場")
      expect(memory_cache).not_to have_received(:read).with(array_including("public_events/v5/show"))
      expect(memory_cache).not_to have_received(:write).with(array_including("public_events/v5/show"), any_args)

      # Subsequent public read still hits the unpoisoned English cache entry.
      get path, params: { locale: "ja" }, headers: { "Accept-Language" => "ja" }
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("content_locale" => "en", "title" => "Sunset Fiesta")
      expect(response.parsed_body.fetch("ticket_types").first).to include("name" => "General Admission")
      expect(memory_cache).to have_received(:read).with(public_en_key).once
      expect(memory_cache).not_to have_received(:write).with(public_en_key, any_args)
      expect(memory_cache.exist?(public_ja_key)).to be(false)
    end
  end

  it "keeps a Japanese checkout and sign-later delivery request in English" do
    waiver = create(:event_waiver, event: event, version: "2.0", required: true, active: true, ticket_type_ids: [ticket_type.id])
    ticket_type.update!(attendee_info_mode: "name_only")
    post "/api/v1/orders?locale=ja", headers: { "Accept-Language" => "ja" }, params: {
      event_id: event.id, buyer_email: "buyer@example.test", buyer_name: "Buyer", terms_accepted: true,
      terms_version: PolicyRegistry.buyer_terms[:version],
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
      attendee_assignments: [{ ticket_type_id: ticket_type.id, index: 0, attendee_name: "Guest" }],
      waiver_acceptances: [{ event_waiver_id: waiver.id, version: waiver.version, ticket_type_id: ticket_type.id, index: 0,
        mode: "sign_later", participant_name: "Guest" }]
    }, as: :json

    expect(response).to have_http_status(:created)
    order = Order.find(response.parsed_body.fetch("id"))
    expect(order.locale).to eq("en")
    link = order.tickets.sole.waiver_signing_links.sole
    expect(link.locale).to eq("en")
    delivery = MessageDelivery.find_by!(ticket: link.ticket, template: "waiver_sign_link")
    expect(EmailService.prepare_delivery_payload(delivery)).to include(
      "subject" => "Sign your waiver for Sunset Fiesta",
      "html" => a_string_including(link.raw_token))
  end

  it "persists English for an ordinary waitlist entry and ticket transfer" do
    post "/api/v1/events/#{event.slug}/waitlist?locale=ja", headers: { "Accept-Language" => "ja" },
      params: { email: "fan@example.test", name: "Fan", quantity: 1, ticket_type_id: ticket_type.id }
    expect(WaitlistEntry.find_by!(email: "fan@example.test").locale).to eq("en")

    owner = create(:user)
    order = create(:order, event: event, user: owner, buyer_email: owner.email)
    ticket = create(:ticket, order: order, event: event, ticket_type: ticket_type,
      order_item: create(:order_item, order: order, ticket_type: ticket_type))
    allow(EmailService).to receive(:send_ticket_transfer_async)
    post "/api/v1/orders/#{order.id}/tickets/#{ticket.id}/transfer?locale=ja",
      params: { recipient_email: "friend@example.test" }, headers: auth_headers(owner).merge("Accept-Language" => "ja")
    expect(response).to have_http_status(:created)
    expect(TicketTransfer.find(response.parsed_body.fetch("id")).locale).to eq("en")
  end
end
