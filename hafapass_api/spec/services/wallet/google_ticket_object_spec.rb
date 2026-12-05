# frozen_string_literal: true

require "rails_helper"

RSpec.describe Wallet::GoogleTicketObject do
  before do
    stub_const("ENV", ENV.to_h.merge(
      "GOOGLE_WALLET_ISSUER_ID" => "3388000000000000000",
      "GOOGLE_WALLET_CLASS_REVIEW_STATUS" => "APPROVED"
    ))
  end

  def build_pass(ticket)
    WalletPass.create!(
      ticket: ticket,
      provider: "google",
      serial_number: Wallet::GoogleSaveLink.object_id_for(ticket),
      scan_credential_version: ticket.scan_credential_version
    )
  end

  describe ".language_tag" do
    it "maps supported app locales to valid BCP 47 language tags and falls back to en-US" do
      expect(described_class.language_tag("en")).to eq("en-US")
      expect(described_class.language_tag("ja")).to eq("ja")
      expect(described_class.language_tag("ja-JP")).to eq("ja")
      expect(described_class.language_tag("ko")).to eq("ko")
      expect(described_class.language_tag("pt")).to eq("pt-BR")
      expect(described_class.language_tag("zh-Hant")).to eq("zh-Hant")
      expect(described_class.language_tag("zh")).to eq("zh-Hans")
      expect(described_class.language_tag("tl")).to eq("fil")
      expect(described_class.language_tag("fr")).to eq("en-US")
      expect(described_class.language_tag(nil)).to eq("en-US")
    end
  end

  describe ".event_class" do
    it "keeps en-US defaultValue on shared fields and omits translatedValues while rollout flags are off" do
      event = create(:event, :published, title: "Sunset Fiesta", venue_name: "Tumon Bay", venue_address: "123 Pale San Vitores",
        supported_locales: %w[en ja], localized_content: { "ja" => { "title" => "サンセット・フィエスタ" } })

      event_class = described_class.event_class(event)

      expect(event_class[:eventName]).to eq(defaultValue: { language: "en-US", value: "Sunset Fiesta" })
      expect(event_class[:eventName]).not_to have_key(:translatedValues)
      expect(event_class.dig(:venue, :name)).to eq(defaultValue: { language: "en-US", value: "Tumon Bay" })
      expect(event_class.dig(:venue, :address)).to eq(defaultValue: { language: "en-US", value: "123 Pale San Vitores" })
    end

    it "attaches enabled non-English event titles via translatedValues while keeping venue fields in organizer text" do
      with_locales_enabled(%w[en ja ko])
      event = create(:event, :published, title: "Sunset Fiesta", venue_name: "Tumon Bay", venue_address: "123 Pale San Vitores",
        supported_locales: %w[en ja], localized_content: { "ja" => { "title" => "サンセット・フィエスタ" } })

      event_class = described_class.event_class(event)

      expect(event_class[:eventName]).to eq(
        defaultValue: { language: "en-US", value: "Sunset Fiesta" },
        translatedValues: [{ language: "ja", value: "サンセット・フィエスタ" }]
      )
      expect(event_class.dig(:venue, :name)).to eq(defaultValue: { language: "en-US", value: "Tumon Bay" })
      expect(event_class.dig(:venue, :address)).to eq(defaultValue: { language: "en-US", value: "123 Pale San Vitores" })
    end

    it "omits translatedValues when an event has no translated title for enabled locales" do
      with_locales_enabled(%w[en ja])
      event = create(:event, :published, title: "Sunset Fiesta")

      event_class = described_class.event_class(event)

      expect(event_class[:eventName]).to eq(defaultValue: { language: "en-US", value: "Sunset Fiesta" })
      expect(event_class[:eventName]).not_to have_key(:translatedValues)
    end
  end

  describe "#ticket_object" do
    it "localizes buyer-facing document labels and notice for enabled Japanese orders while tagging organizer ticket/seat as en-US and preserving QR" do
      with_locales_enabled(%w[en ja])
      ticket = wallet_ticket(locale: "ja")
      ticket.ticket_type.update!(name: "VIP Pass")
      allow(ticket).to receive(:seat_label).and_return("Main floor · Row A · Seat 1")
      wallet_pass = build_pass(ticket)

      object = described_class.new(wallet_pass).ticket_object

      expect(object[:ticketType]).to eq(defaultValue: { language: "en-US", value: "VIP Pass · Main floor · Row A · Seat 1" })
      expect(object[:barcode]).to eq(
        type: "QR_CODE",
        value: ticket.scan_credential,
        alternateText: "HåfaPass #{ticket.id}"
      )
      expect(object[:textModulesData]).to eq([
        {
          id: "status",
          header: "状態",
          body: "有効",
          localizedHeader: { defaultValue: { language: "ja", value: "状態" } },
          localizedBody: { defaultValue: { language: "ja", value: "有効" } }
        },
        {
          id: "language_notice",
          header: I18n.t("ticket_documents.wallet.english_details_notice_header", locale: :ja),
          body: I18n.t("ticket_documents.wallet.english_details_notice_body", locale: :ja),
          localizedHeader: {
            defaultValue: { language: "ja", value: I18n.t("ticket_documents.wallet.english_details_notice_header", locale: :ja) }
          },
          localizedBody: {
            defaultValue: { language: "ja", value: I18n.t("ticket_documents.wallet.english_details_notice_body", locale: :ja) }
          }
        }
      ])
    end

    it "falls back to English and en-US tags when the buyer locale is disabled by rollout flags" do
      ticket = wallet_ticket(locale: "ja")
      wallet_pass = build_pass(ticket)

      object = described_class.new(wallet_pass).ticket_object

      expect(object[:ticketType]).to eq(defaultValue: { language: "en-US", value: ticket.ticket_type.name })
      expect(object[:textModulesData]).to eq([
        {
          id: "status",
          header: "Status",
          body: "Valid",
          localizedHeader: { defaultValue: { language: "en-US", value: "Status" } },
          localizedBody: { defaultValue: { language: "en-US", value: "Valid" } }
        }
      ])
      expect(object.dig(:barcode, :value)).to eq(ticket.scan_credential)
    end

    it "tags fallback English status labels as en-US when an enabled locale lacks a ticket document catalog" do
      with_locales_enabled(%w[en zh])
      ticket = wallet_ticket(locale: "zh")
      wallet_pass = build_pass(ticket)

      object = described_class.new(wallet_pass).ticket_object

      expect(object[:ticketType]).to eq(defaultValue: { language: "en-US", value: ticket.ticket_type.name })
      expect(object[:textModulesData]).to eq([
        {
          id: "status",
          header: "Status",
          body: "Valid",
          localizedHeader: { defaultValue: { language: "en-US", value: "Status" } },
          localizedBody: { defaultValue: { language: "en-US", value: "Valid" } }
        }
      ])
      expect(object.dig(:barcode, :value)).to eq(ticket.scan_credential)
    end

    it "updates localized status, removes barcode and holder details, and changes content_digest on credential rotation" do
      with_locales_enabled(%w[en ja])
      ticket = wallet_ticket(locale: "ja")
      wallet_pass = build_pass(ticket)
      before_digest = described_class.new(wallet_pass).content_digest

      ticket.rotate_scan_credential!
      refreshed = described_class.new(wallet_pass.reload)
      object = refreshed.ticket_object

      expect(refreshed.content_digest).not_to eq(before_digest)
      expect(object[:state]).to eq("INACTIVE")
      expect(object).not_to include(:barcode, :ticketHolderName, :ticketType)
      status_module = object[:textModulesData].find { |entry| entry[:id] == "status" }
      expect(status_module).to include(
        header: "状態",
        body: I18n.t("ticket_documents.wallet.replaced", locale: :ja),
        localizedHeader: { defaultValue: { language: "ja", value: "状態" } },
        localizedBody: { defaultValue: { language: "ja", value: I18n.t("ticket_documents.wallet.replaced", locale: :ja) } }
      )
    end
    it "changes content_digest when an enabled localized event title override changes without altering QR data" do
      with_locales_enabled(%w[en ja])
      ticket = wallet_ticket(locale: "ja")
      wallet_pass = build_pass(ticket)
      before_digest = described_class.new(wallet_pass).content_digest

      ticket.event.update!(
        supported_locales: %w[en ja],
        localized_content: { "ja" => { "title" => "サンセット・フィエスタ" } }
      )
      refreshed = described_class.new(wallet_pass.reload)

      expect(refreshed.content_digest).not_to eq(before_digest)
      expect(refreshed.event_class.dig(:eventName, :translatedValues)).to eq([
        { language: "ja", value: "サンセット・フィエスタ" }
      ])
      expect(refreshed.ticket_object.dig(:barcode, :value)).to eq(ticket.scan_credential)
    end
  end
end
