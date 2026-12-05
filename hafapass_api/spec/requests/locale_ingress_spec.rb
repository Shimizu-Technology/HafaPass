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
