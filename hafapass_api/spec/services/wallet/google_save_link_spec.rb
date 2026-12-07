require "rails_helper"

RSpec.describe Wallet::GoogleSaveLink do
  it "does not issue a configured save link before provider evidence is approved" do
    allow(described_class).to receive(:configured?).and_return(true)
    allow(PlatformCapabilities).to receive(:enabled?).with("google_wallet").and_return(false)

    expect { described_class.call(instance_double(Ticket)) }
      .to raise_error(described_class::ConfigurationError, /disabled pending provider approval/)
  end

  it "creates a signed Save to Google Wallet URL with an event class and rotated ticket object" do
    allow(PlatformCapabilities).to receive(:enabled?).with("google_wallet").and_return(true)
    key = OpenSSL::PKey::RSA.new(2048)
    stub_const("ENV", ENV.to_h.merge(
      "GOOGLE_WALLET_ISSUER_ID" => "3388000000000000000",
      "GOOGLE_WALLET_SERVICE_ACCOUNT_EMAIL" => "wallet@example.iam.gserviceaccount.com",
      "GOOGLE_WALLET_PRIVATE_KEY" => key.to_pem,
      "GOOGLE_WALLET_CLASS_REVIEW_STATUS" => "APPROVED",
      "FRONTEND_URL" => "https://hafapass.com"
    ))
    event = create(:event, :published)
    type = create(:ticket_type, event: event)
    order = create(:order, event: event)
    item = create(:order_item, order: order, ticket_type: type)
    ticket = create(:ticket, order: order, event: event, ticket_type: type, order_item: item)

    url = described_class.call(ticket)
    token = url.delete_prefix("https://pay.google.com/gp/v/save/")
    payload, = JWT.decode(token, key.public_key, true, algorithm: "RS256")

    expect(payload).to include("iss" => "wallet@example.iam.gserviceaccount.com", "aud" => "google")
    expect(payload.dig("payload", "eventTicketClasses", 0, "reviewStatus")).to eq("APPROVED")
    expect(payload.dig("payload", "eventTicketClasses", 0, "eventName", "defaultValue", "value")).to eq(event.title)
    expect(payload.dig("payload", "eventTicketObjects", 0, "barcode", "value")).to eq(ticket.scan_credential)
  end

  it "records the saved object so later ticket changes can update it" do
    configure_google_wallet
    ticket = wallet_ticket

    described_class.call(ticket)

    wallet_pass = WalletPass.google.sole
    expect(wallet_pass).to have_attributes(ticket: ticket, scan_credential_version: ticket.scan_credential_version,
      serial_number: "3388000000000000000.hafapass_ticket_#{ticket.id}_v#{ticket.scan_credential_version}")
    expect(wallet_pass.content_digest).to eq(Wallet::GoogleTicketObject.new(wallet_pass).content_digest)
    expect { described_class.call(ticket) }.not_to change(WalletPass, :count)
  end

  it "does not show the new holder's name or ticket type on the previous holder's object" do
    configure_google_wallet
    ticket = wallet_ticket
    described_class.call(ticket)
    ticket.update!(attendee_name: "Recipient Private Name", scan_credential_version: ticket.scan_credential_version + 1)

    object = Wallet::GoogleTicketObject.new(WalletPass.google.sole).ticket_object

    expect(object).not_to include(:ticketHolderName, :ticketType, :barcode)
    expect(object.to_json).not_to include("Recipient Private Name")
    expect(object[:state]).to eq("INACTIVE")
  end

  it "embeds buyer-localized fields and translated event names in the signed save link while omitting a missing notice and preserving the QR payload" do
    key = configure_google_wallet
    with_locales_enabled(%w[en ja])
    ticket = wallet_ticket(locale: "ja")
    ticket.event.update!(
      title: "Sunset Fiesta",
      supported_locales: %w[en ja],
      localized_content: { "ja" => { "title" => "[JA_EVENT_TITLE]" } }
    )

    url = described_class.call(ticket)
    token = url.delete_prefix("https://pay.google.com/gp/v/save/")
    payload, = JWT.decode(token, key.public_key, true, algorithm: "RS256")
    event_class = payload.dig("payload", "eventTicketClasses", 0)
    ticket_object = payload.dig("payload", "eventTicketObjects", 0)

    expect(event_class.dig("eventName", "defaultValue")).to eq("language" => "en-US", "value" => "Sunset Fiesta")
    expect(event_class.dig("eventName", "translatedValues")).to eq([{ "language" => "ja", "value" => "[JA_EVENT_TITLE]" }])
    expect(ticket_object.dig("ticketType", "defaultValue")).to eq("language" => "en-US", "value" => ticket.ticket_type.name)
    expect(ticket_object.dig("textModulesData", 0, "localizedHeader", "defaultValue")).to eq(
      "language" => "ja",
      "value" => I18n.t("ticket_documents.wallet.status_header", locale: :ja)
    )
    expect(ticket_object.dig("textModulesData", 0, "localizedBody", "defaultValue")).to eq(
      "language" => "ja",
      "value" => I18n.t("ticket_documents.wallet.valid", locale: :ja)
    )
    expect(ticket_object.fetch("textModulesData").map { |entry| entry["id"] }).to eq(["status"])
    expect(ticket_object.dig("barcode", "value")).to eq(ticket.scan_credential)
  end

  it "includes Google Wallet locations when event or venue coordinates exist" do
    configure_google_wallet
    venue = create(:venue, latitude: 13.514321, longitude: 144.806543)
    event = create(:event, :published, venue: venue, latitude: nil, longitude: nil)
    event_class = Wallet::GoogleTicketObject.event_class(event)
    expect(event_class[:locations]).to eq([{ latitude: 13.514321, longitude: 144.806543 }])

    event.update!(latitude: 13.4765, longitude: 144.7501)
    expect(Wallet::GoogleTicketObject.event_class(event)[:locations]).to eq([{ latitude: 13.4765, longitude: 144.7501 }])

    unpinned = create(:event, :published, venue: nil, latitude: nil, longitude: nil)
    expect(Wallet::GoogleTicketObject.event_class(unpinned)).not_to have_key(:locations)

    tba_event = create(:event, :published, venue: venue, latitude: 13.514321, longitude: 144.806543)
    tba_event.update!(venue_name: "TBA")
    expect(Wallet::GoogleTicketObject.event_class(tba_event)).not_to have_key(:locations)
  end
end
