require "rails_helper"

RSpec.describe Wallet::ApplePassGenerator do
  it "does not sign a configured pass before provider evidence is approved" do
    allow(described_class).to receive(:configured?).and_return(true)
    allow(PlatformCapabilities).to receive(:enabled?).with("apple_wallet").and_return(false)

    expect { described_class.call(instance_double(Ticket)) }
      .to raise_error(described_class::ConfigurationError, /disabled pending provider approval/)
  end

  it "packages a signed pass with a manifest and the current scan credential" do
    configure_apple_wallet
    ticket = wallet_ticket

    archive = Zip::File.open_buffer(described_class.call(ticket))
    pass = JSON.parse(archive.read("pass.json"))

    expect(archive.map(&:name)).to include("manifest.json", "signature", "icon.png")
    expect(pass.dig("barcode", "message")).to eq(ticket.scan_credential)
    expect(pass["voided"]).to be(false)
    expect(pass.dig("eventTicket", "headerFields", 0, "value")).to eq("Valid")
  end

  it "writes localized wallet labels, event title, and valid signature while omitting a missing notice without changing admission data" do
    configure_apple_wallet
    ticket = wallet_ticket(locale: "ja")
    ticket.event.update!(
      title: "Sunset Fiesta",
      supported_locales: %w[en ja],
      localized_content: { "ja" => { "title" => "[JA_EVENT_TITLE]" } }
    )
    ticket.ticket_type.update!(name: "General Admission")
    with_locales_enabled(%w[en ja])

    pkpass = described_class.call(ticket)
    archive = Zip::File.open_buffer(pkpass)
    pass_bytes = archive.read("pass.json")
    manifest = JSON.parse(archive.read("manifest.json"))
    pass = JSON.parse(pass_bytes)

    expect(manifest.fetch("pass.json")).to eq(Digest::SHA1.hexdigest(pass_bytes))
    expect(archive.read("signature")).not_to be_empty
    expect(pass["description"]).to eq(I18n.t("ticket_documents.wallet.description", locale: :ja, event: "[JA_EVENT_TITLE]"))
    expect(pass.dig("eventTicket", "headerFields", 0)).to include(
      "label" => I18n.t("ticket_documents.wallet.status", locale: :ja),
      "value" => I18n.t("ticket_documents.wallet.valid", locale: :ja),
      "changeMessage" => I18n.t("ticket_documents.wallet.status_change", locale: :ja)
    )
    expect(pass.dig("eventTicket", "primaryFields", 0)).to include(
      "label" => I18n.t("ticket_documents.wallet.event", locale: :ja),
      "value" => "[JA_EVENT_TITLE]"
    )
    expect(pass.dig("eventTicket", "secondaryFields", 0)).to include(
      "label" => I18n.t("ticket_documents.wallet.date", locale: :ja),
      "changeMessage" => I18n.t("ticket_documents.wallet.date_change", locale: :ja)
    )
    expect(pass.dig("eventTicket", "auxiliaryFields", 0)).to include(
      "label" => I18n.t("ticket_documents.wallet.ticket", locale: :ja),
      "value" => "General Admission"
    )
    expect(pass.dig("eventTicket", "backFields").map { |field| field["key"] }).not_to include("language_notice")
    expect(pass.dig("barcode", "message")).to eq(ticket.scan_credential)
    expect(pass.dig("barcodes", 0, "message")).to eq(ticket.scan_credential)
  end

  it "includes a localized language notice in backFields only when both target notice keys exist" do
    configure_apple_wallet
    with_locales_enabled(%w[en ja])
    ticket = wallet_ticket(locale: "ja")

    allow(I18n).to receive(:exists?).and_call_original
    allow(I18n).to receive(:t).and_call_original
    allow(I18n).to receive(:exists?).with("ticket_documents.wallet.english_details_notice_header", :ja, fallback: false).and_return(true)
    allow(I18n).to receive(:t).with("ticket_documents.wallet.english_details_notice_header", locale: :ja).and_return("[JA_NOTICE_HEADER]")

    partial_pass = pass_json(described_class.call(ticket))
    expect(partial_pass.dig("eventTicket", "backFields").map { |field| field["key"] }).not_to include("language_notice")

    allow(I18n).to receive(:exists?).with("ticket_documents.wallet.english_details_notice_body", :ja, fallback: false).and_return(true)
    allow(I18n).to receive(:t).with("ticket_documents.wallet.english_details_notice_body", locale: :ja).and_return("[JA_NOTICE_BODY]")

    complete_pass = pass_json(described_class.call(ticket))
    notice_field = complete_pass.dig("eventTicket", "backFields").find { |field| field["key"] == "language_notice" }
    expect(notice_field).to include(
      "label" => "[JA_NOTICE_HEADER]",
      "value" => "[JA_NOTICE_BODY]"
    )
    expect(complete_pass.dig("barcode", "message")).to eq(ticket.scan_credential)
  end

  it "falls back to English labels without a language notice when the buyer locale is disabled or lacks document copy" do
    configure_apple_wallet
    ja_ticket = wallet_ticket(locale: "ja")
    ja_ticket.event.update!(
      title: "Sunset Fiesta",
      supported_locales: %w[en ja],
      localized_content: { "ja" => { "title" => "[JA_EVENT_TITLE]" } }
    )

    disabled_pass = pass_json(described_class.call(ja_ticket))
    expect(disabled_pass["description"]).to eq("Ticket for Sunset Fiesta")
    expect(disabled_pass.dig("eventTicket", "primaryFields", 0, "value")).to eq("Sunset Fiesta")
    expect(disabled_pass.dig("eventTicket", "headerFields", 0)).to include("label" => "STATUS", "value" => "Valid")
    expect(disabled_pass.dig("eventTicket", "backFields").map { |field| field["key"] }).not_to include("language_notice")
    expect(disabled_pass.dig("barcode", "message")).to eq(ja_ticket.scan_credential)

    with_locales_enabled(%w[en zh])
    zh_ticket = wallet_ticket(locale: "zh")
    zh_pass = pass_json(described_class.call(zh_ticket))
    expect(zh_pass.dig("eventTicket", "headerFields", 0)).to include("label" => "STATUS", "value" => "Valid")
    expect(zh_pass.dig("eventTicket", "backFields").map { |field| field["key"] }).not_to include("language_notice")
    expect(zh_pass.dig("barcode", "message")).to eq(zh_ticket.scan_credential)
  end

  it "keeps localized Japanese status and hides new holder details when a Japanese pass is refreshed after rotation" do
    configure_apple_wallet
    with_locales_enabled(%w[en ja])
    ticket = wallet_ticket(locale: "ja")
    token = pass_json(described_class.call(ticket))["authenticationToken"]
    wallet_pass = WalletPass.apple.sole
    before_digest = wallet_pass.content_digest

    ticket.update!(attendee_name: "New Holder", scan_credential_version: ticket.scan_credential_version + 1)
    refreshed = pass_json(described_class.latest(wallet_pass.reload, authentication_token: token))

    expect(described_class.content_digest(wallet_pass)).not_to eq(before_digest)
    expect(refreshed["voided"]).to be(true)
    expect(refreshed).not_to include("barcode", "barcodes")
    expect(refreshed.to_json).not_to include("New Holder")
    expect(refreshed.dig("eventTicket", "headerFields", 0)).to include(
      "label" => I18n.t("ticket_documents.wallet.status", locale: :ja),
      "value" => I18n.t("ticket_documents.wallet.replaced", locale: :ja)
    )
    expect(refreshed.dig("eventTicket", "backFields").map { |field| field["key"] }).to eq(["address"])
    expect(refreshed["authenticationToken"]).to eq(token)
  end

  it "uses the bundled icon and its retina variants from a path relative to the app root" do
    configure_apple_wallet
    stub_const("ENV", ENV.to_h.merge("APPLE_PASS_ICON_PATH" => "app/assets/wallet/icon.png"))
    ticket = wallet_ticket

    archive = Zip::File.open_buffer(described_class.call(ticket))
    bundled = Rails.root.join("app/assets/wallet")

    expect(archive.read("icon.png")).to eq(File.binread(bundled.join("icon.png")))
    expect(archive.read("icon@2x.png")).to eq(File.binread(bundled.join("icon@2x.png")))
    expect(archive.read("icon@3x.png")).to eq(File.binread(bundled.join("icon@3x.png")))
    expect(JSON.parse(archive.read("manifest.json")).keys).to include("icon@3x.png")
  end

  it "registers the pass for updates with a per-copy token that is stored only as a digest" do
    configure_apple_wallet
    ticket = wallet_ticket

    pass = pass_json(described_class.call(ticket))
    wallet_pass = WalletPass.find_by!(provider: "apple", serial_number: pass["serialNumber"])

    expect(pass["webServiceURL"]).to eq("https://api.hafapass.test/api/v1/wallet/apple")
    expect(pass["authenticationToken"].length).to be >= 16
    expect(wallet_pass.authentication_token_digests).to eq([WalletPass.digest_token(pass["authenticationToken"])])
    expect(wallet_pass.authentication_token_digests).not_to include(pass["authenticationToken"])
    expect(wallet_pass).to have_attributes(ticket: ticket, scan_credential_version: ticket.scan_credential_version)
    expect(wallet_pass.content_updated_at).to be_present
  end

  it "keeps earlier copies authenticated when the holder downloads the pass again" do
    configure_apple_wallet
    ticket = wallet_ticket

    first = pass_json(described_class.call(ticket))["authenticationToken"]
    second = pass_json(described_class.call(ticket))["authenticationToken"]
    wallet_pass = WalletPass.apple.sole

    expect(first).not_to eq(second)
    expect(wallet_pass.authenticates?(first)).to be(true)
    expect(wallet_pass.authenticates?(second)).to be(true)
    expect(wallet_pass.authenticates?("not-a-token")).to be(false)
  end

  it "omits the update service without an HTTPS public API origin" do
    configure_apple_wallet(public_api_url: "http://localhost:3000")

    pass = pass_json(described_class.call(wallet_ticket))

    expect(pass).not_to include("webServiceURL", "authenticationToken")
  end

  it "voids the latest pass and removes its barcode once the scan credential rotates" do
    configure_apple_wallet
    ticket = wallet_ticket
    token = pass_json(described_class.call(ticket))["authenticationToken"]
    wallet_pass = WalletPass.apple.sole
    ticket.rotate_scan_credential!

    pass = pass_json(described_class.latest(wallet_pass.reload, authentication_token: token))

    expect(pass["voided"]).to be(true)
    expect(pass).not_to include("barcode", "barcodes")
    expect(pass.dig("eventTicket", "headerFields", 0, "value")).to start_with("Replaced")
    expect(pass["authenticationToken"]).to eq(token)
  end

  it "pauses without voiding while a dispute is open, then restores the barcode" do
    configure_apple_wallet
    ticket = wallet_ticket
    described_class.call(ticket)
    wallet_pass = WalletPass.apple.sole
    dispute = Dispute.create!(order: ticket.order, provider: "stripe", provider_dispute_id: "dp_wallet", currency: "usd",
      opened_at: Time.current, amount_cents: 100, status: :open)

    paused = pass_json(described_class.latest(wallet_pass, authentication_token: nil))
    expect(paused["voided"]).to be(false)
    expect(paused).not_to include("barcode")
    expect(paused.dig("eventTicket", "headerFields", 0, "value")).to include("dispute")

    dispute.update!(status: :won)
    restored = pass_json(described_class.latest(wallet_pass, authentication_token: nil))
    expect(restored.dig("barcode", "message")).to eq(ticket.reload.scan_credential)
  end

  it "does not show the new holder's name, seat or ticket type on the sender's voided pass" do
    configure_apple_wallet
    ticket = wallet_ticket
    token = pass_json(described_class.call(ticket))["authenticationToken"]
    ticket.update!(attendee_name: "Recipient Private Name", holder_email: "recipient@example.com",
      scan_credential_version: ticket.scan_credential_version + 1)

    pass = pass_json(described_class.latest(WalletPass.apple.sole, authentication_token: token))

    expect(pass["voided"]).to be(true)
    expect(pass.to_json).not_to include("Recipient Private Name")
    expect(pass.dig("eventTicket", "auxiliaryFields")).to eq([])
    expect(pass.dig("eventTicket", "backFields").map { |field| field["key"] }).to eq(["address"])
  end

  it "includes Apple Wallet locations when coordinates exist and omits them otherwise" do
    configure_apple_wallet
    ticket = wallet_ticket
    without_coords = pass_json(described_class.call(ticket))
    expect(without_coords).not_to have_key("locations")

    ticket.event.update!(latitude: 13.514321, longitude: 144.806543,
      getting_there_notes: "Park near Gate B.")
    with_coords = pass_json(described_class.latest(WalletPass.apple.sole, authentication_token: nil))
    expect(with_coords["locations"]).to eq([{
      "latitude" => 13.514321,
      "longitude" => 144.806543,
      "relevantText" => "#{ticket.event.venue_name} — #{ticket.event.title}"
    }])
    expect(with_coords.dig("eventTicket", "backFields")).to include(
      include("key" => "getting_there", "value" => "Park near Gate B.")
    )

    pinned_venue = create(:venue, latitude: 13.514321, longitude: 144.806543)
    ticket.event.update!(venue: pinned_venue, latitude: 13.514321, longitude: 144.806543,
      getting_there_notes: "Secret gate")
    ticket.event.update!(venue_name: "TBA")
    tba_pass = pass_json(described_class.latest(WalletPass.apple.sole, authentication_token: nil))
    expect(tba_pass).not_to have_key("locations")
    expect(tba_pass.dig("eventTicket", "backFields").map { |field| field["key"] }).not_to include("getting_there")
  end

  it "preserves venue directions and getting_there backField alongside localized titles and language notice" do
    configure_apple_wallet
    with_locales_enabled(%w[en ja])
    ticket = wallet_ticket(locale: "ja")
    ticket.event.update!(
      title: "Sunset Fiesta",
      venue_name: "Tumon Bay",
      latitude: 13.514321,
      longitude: 144.806543,
      getting_there_notes: "Park near Gate B.",
      supported_locales: %w[en ja],
      localized_content: { "ja" => { "title" => "[JA_EVENT_TITLE]" } }
    )
    allow(I18n).to receive(:exists?).and_call_original
    allow(I18n).to receive(:t).and_call_original
    allow(I18n).to receive(:exists?).with("ticket_documents.wallet.english_details_notice_header", :ja, fallback: false).and_return(true)
    allow(I18n).to receive(:exists?).with("ticket_documents.wallet.english_details_notice_body", :ja, fallback: false).and_return(true)
    allow(I18n).to receive(:t).with("ticket_documents.wallet.english_details_notice_header", locale: :ja).and_return("[JA_NOTICE_HEADER]")
    allow(I18n).to receive(:t).with("ticket_documents.wallet.english_details_notice_body", locale: :ja).and_return("[JA_NOTICE_BODY]")

    pass = pass_json(described_class.call(ticket))

    expect(pass["locations"]).to eq([{
      "latitude" => 13.514321,
      "longitude" => 144.806543,
      "relevantText" => "Tumon Bay — [JA_EVENT_TITLE]"
    }])
    expect(pass.dig("eventTicket", "backFields")).to include(
      include("key" => "getting_there", "value" => "Park near Gate B."),
      include("key" => "language_notice", "label" => "[JA_NOTICE_HEADER]", "value" => "[JA_NOTICE_BODY]")
    )
    expect(pass.dig("barcode", "message")).to eq(ticket.scan_credential)
  end
end
