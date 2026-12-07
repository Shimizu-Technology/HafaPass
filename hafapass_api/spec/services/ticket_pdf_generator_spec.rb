require "rails_helper"
require "pdf/reader"

RSpec.describe TicketPdfGenerator do
  let(:event) do
    create(:event, :published, venue: create(:venue, name: "Hågatña 日本会館", address: "123 Nåna Street 東京"), title: "Music & Food <show> 🎟️ — 日本語とÅmot",
      venue_name: "Hågatña 日本会館", venue_address: "123 Nåna Street 東京",
      starts_at: Time.utc(2026, 10, 12, 8), ends_at: Time.utc(2026, 10, 12, 10))
  end
  let(:ticket_type) { create(:ticket_type, event: event, name: "大人 Åmot 🎟️") }
  let(:order) { create(:order, event: event) }
  let(:ticket) do
    create(:ticket, event: event, order: order, ticket_type: ticket_type,
      attendee_name: "PRIVATE 日本語 attendee", attendee_email: "private@synthetic.invalid")
  end

  def read_pdf
    PDF::Reader.new(StringIO.new(described_class.new(ticket).generate))
  end

  it "embeds fonts that preserve multilingual event, venue, type and seat text" do
    configuration = create(:event_seating_configuration, event: event)
    seat = create(:event_seat, event_seating_configuration: configuration, ticket_type: ticket_type)
    seat.venue_seat.seating_row.seating_section.update!(name: "日本 Åmot")
    seat.venue_seat.seating_row.update!(label: "列あ")
    seat.venue_seat.update!(label: "席一")
    ticket.update!(event_seat: seat)

    allow_any_instance_of(Prawn::Document).to receive(:text).and_call_original
    expect_any_instance_of(Prawn::Document).to receive(:text).with(event.title).and_call_original
    text = read_pdf.pages.map(&:text).join("\n")
    [event.title, event.venue_name, event.venue_address, ticket_type.name, ticket.seat_label].each do |value|
      # PDF::Reader omits the invisible emoji variation selector; the original
      # string is still passed intact to Prawn and the emoji font supports it.
      expect(text).to include(value.delete("\uFE0F"))
    end
    expect(text).to include("6:00 PM", "8:00 PM", "TEST TICKET - REHEARSAL ONLY", "HP-T#{ticket.id}")
    expect(text).not_to include(ticket.attendee_name, ticket.attendee_email, ticket.scan_credential, ticket.display_credential)
  end

  it "replaces unsupported glyphs and still creates the admission QR" do
    event.update!(title: "Unsupported \u{10FFFF}")
    expect(RQRCode::QRCode).to receive(:new).and_call_original
    expect(read_pdf.pages.map(&:text).join("\n")).to include("Unsupported ?")
  end

  {
    "Korean" => ["서울 재즈 페스티벌 괌", "일반 입장", "ko", "TicketKorean"],
    "Japanese" => ["グアム花火大会", "大人", "ja", "TicketJapanese"],
    "Traditional Chinese" => ["關島夏日音樂會", "一般入場", "zh-Hant", "TicketChineseTraditional"],
    "Simplified Chinese" => ["关岛夏日音乐会", "普通门票", "zh", "TicketChineseSimplified"]
  }.each do |language, (title, type_name, locale, font)|
    it "renders a #{language} event title with the #{language} font first" do
      event.update!(title: title, venue_name: "Tumon Bay", venue_address: "Tumon")
      ticket_type.update!(name: type_name)
      order.update!(locale: locale)
      fallbacks = nil
      allow(PdfFonts).to receive(:configure).and_wrap_original do |original, pdf, **options|
        original.call(pdf, **options).tap { fallbacks = pdf.fallback_fonts }
      end

      text = read_pdf.pages.map(&:text).join("\n")

      expect(text).to include(title, type_name)
      expect(fallbacks.first).to eq(font)
    end
  end

  %w[ja ko pt].each do |locale|
    it "renders the #{locale} rehearsal and admission labels" do
      with_locales_enabled(%w[en ja ko pt])
      order.update!(locale: locale)
      text = read_pdf.pages.map(&:text).join("\n")
      expect(text).to include(I18n.t("ticket_documents.pdf.rehearsal_title", locale: locale),
        I18n.t("ticket_documents.pdf.rehearsal_hint", locale: locale))
      expect(text).not_to include("TEST TICKET - REHEARSAL ONLY")
    end
  end

  it "loads no CJK font for Latin-only tickets" do
    event.update!(title: "Hafa Adai Night", venue_name: "Hagåtña", venue_address: "Hagåtña")
    ticket_type.update!(name: "General")
    pdf = Prawn::Document.new

    expect(PdfFonts.configure(pdf, texts: [event.title, ticket_type.name])).to be_empty
    expect(pdf.fallback_fonts).to be_empty
  end

  it "uses the current admission credential for the QR, never the public display link" do
    expect(RQRCode::QRCode).to receive(:new).with(ticket.scan_credential, level: :m).and_call_original
    expect(read_pdf.pages).not_to be_empty
  end

  it "retains a postponed event notice" do
    event.update!(status: :postponed)
    expect(RQRCode::QRCode).not_to receive(:new)
    text = read_pdf.pages.map(&:text).join("\n")
    expect(text).to include("EVENT POSTPONED — check your email for updates")
    expect(text).not_to include("For testing only - no real event admission")
  end

  it "keeps the full long text and the QR instructions on a continuation page" do
    event.update!(title: "日本語Åmot🎟️ " * 35, venue_address: "Hågatña 東京 " * 80)
    reader = read_pdf
    text = reader.pages.map { |page| page.text(skip_overlapping: false) }.join("\n").gsub("HåfaPass", "").gsub("TEST TICKET - REHEARSAL ONLY", "").gsub(/\s+/, "")
    expect(reader.page_count).to be > 1
    expect(text).to include(event.title.delete("\uFE0F").gsub(/\s+/, ""))
    expect(text.scan("Hågatña").size).to eq(81)
    expect(text.scan("東京").size).to eq(80)
    last = reader.pages.last
    expect(last.text).to include("HåfaPass", "TEST TICKET - REHEARSAL ONLY", "HP-T#{ticket.id}",
      "For testing only - no real event admission", "Sold by #{event.organizer_profile.business_name} · Tickets by HåfaPass")
    expect(last.xobjects.values.any? { |object| object.hash[:Subtype] == :Image }).to be(true)
  end

  it "includes a clickable Google Maps directions link and getting-there notes" do
    event.update!(latitude: 13.514321, longitude: 144.806543,
      getting_there_notes: "Park behind the north lot; enter at Gate B.")
    reader = read_pdf
    text = reader.pages.map(&:text).join("\n")
    uris = reader.pages.flat_map do |page|
      Array(reader.objects.deref(page.attributes[:Annots])).filter_map do |annot_ref|
        annot = reader.objects.deref(annot_ref)
        action = reader.objects.deref(annot[:A])
        action[:URI] if action.is_a?(Hash)
      end
    end

    expect(text).to include("Get directions", "Park behind the north lot; enter at Gate B.")
    expect(uris).to include("https://www.google.com/maps/dir/?api=1&destination=13.514321,144.806543&hl=en")
  end

  it "omits the directions link, coordinates, and notes for online-only or TBA events even with a linked pinned venue" do
    pinned_venue = create(:venue, latitude: 13.514321, longitude: 144.806543)
    event.update!(venue: pinned_venue, latitude: 13.514321, longitude: 144.806543,
      getting_there_notes: "Secret lot behind building")
    event.update!(venue_name: "TBA")
    text = read_pdf.pages.map(&:text).join("\n")
    expect(text).not_to include("Get directions", "Secret lot behind building", "13.514321")
  end

  describe "Japanese buyer tickets" do
    let(:ja_labels) do
      { ticket_documents: { pdf: {
        rehearsal_title: "テストチケット（#{PdfCjkHelpers::HIRAGANA}）",
        rehearsal_hint: "#{PdfCjkHelpers::KATAKANA}テスト専用です",
        ticket_number: "チケット番号",
        date_format: "%Y年%-m月%-d日",
        time_format: "%H:%M",
        seller_line: "販売元：%{seller} · チケットサービス：%{service}",
        get_directions: "道順を見る",
        age_badge: "%{age}歳以上 · 写真付き身分証明書が必要"
      } } }
    end

    def annotation_uris(reader)
      reader.pages.flat_map do |page|
        Array(reader.objects.deref(page.attributes[:Annots])).filter_map do |annot_ref|
          annot = reader.objects.deref(annot_ref)
          action = reader.objects.deref(annot[:A])
          action[:URI] if action.is_a?(Hash)
        end
      end
    end

    before do
      event.update!(title: PdfCjkHelpers::MIXED, venue_name: "グアム日本会館", venue_address: "タモン 東京通り 1-2",
        latitude: 13.514321, longitude: 144.806543, getting_there_notes: "#{PdfCjkHelpers::HIRAGANA}の駐車場をご利用ください",
        age_restriction: "twenty_one_plus")
      ticket_type.update!(name: "#{PdfCjkHelpers::HIRAGANA} #{PdfCjkHelpers::KATAKANA} #{PdfCjkHelpers::KANJI}")
      ticket.update!(attendee_name: "山田 #{PdfCjkHelpers::LONG_CJK}")
      order.update!(locale: "ja")
    end

    it "renders runtime Japanese labels and CJK organizer text with embedded Japanese fonts and an untouched QR" do
      with_locales_enabled(%w[en ja])
      expect(RQRCode::QRCode).to receive(:new).with(ticket.scan_credential, level: :m).and_call_original

      with_runtime_translations(:ja, ja_labels) do
        reader = read_pdf
        text = expect_clean_cjk_pdf(reader)
        expect(text).to include(PdfCjkHelpers::MIXED, ticket_type.name, "グアム日本会館", "タモン 東京通り 1-2",
          "テストチケット（ひらがな）", "カタカナテスト専用です", "チケット番号", "道順を見る", "2026年10月12日", "18:00 – 20:00",
          "21歳以上 · 写真付き身分証明書が必要",
          "販売元：#{event.organizer_profile.business_name} · チケットサービス：HåfaPass", "HP-T#{ticket.id}")
        expect(text).not_to include("TEST TICKET - REHEARSAL ONLY", "Get directions", ticket.attendee_name, ticket.scan_credential)
        expect(annotation_uris(reader)).to include("https://www.google.com/maps/dir/?api=1&destination=13.514321,144.806543&hl=ja")
        expect(embedded_font_names(reader)).to include(a_string_matching(/NotoSansJP/), a_string_matching(/NotoSans-Bold/))
      end
    end

    it "wraps a long Japanese event title onto continuation pages without dropping or clipping text" do
      with_locales_enabled(%w[en ja])
      event.update!(title: "#{PdfCjkHelpers::MIXED} #{PdfCjkHelpers::LONG_CJK * 3}")

      with_runtime_translations(:ja, ja_labels) do
        reader = read_pdf
        expect_clean_cjk_pdf(reader)
        header = ["HåfaPass", "テストチケット（ひらがな）"]
        body = reader.pages.map { |page| header.reduce(page.text(skip_overlapping: false)) { |text, line| text.gsub(line, "") } }.join
        expect(squish_cjk(body)).to include(squish_cjk(event.title))
        expect(reader.page_count).to be > 1
        expect(reader.pages.last.text).to include("HP-T#{ticket.id}", "カタカナテスト専用です")
      end
    end

    it "shrinks a long translated header label to stay inside the fixed header" do
      with_locales_enabled(%w[en ja])
      header = "テストチケット・リハーサル専用・#{PdfCjkHelpers::LONG_CJK}"

      with_runtime_translations(:ja, ticket_documents: { pdf: { rehearsal_title: header } }) do
        reader = read_pdf
        text = expect_clean_cjk_pdf(reader)
        expect(text).to include("テストチケット・リハーサル専用")
        expect(reader.page_count).to eq(1)
      end
    end

    it "renders English labels for a persisted Japanese order while Japanese is disabled" do
      with_runtime_translations(:ja, ja_labels) do
        reader = read_pdf
        text = expect_clean_cjk_pdf(reader)
        expect(text).to include("TEST TICKET - REHEARSAL ONLY", "TICKET #", "Get directions", "Monday, October 12, 2026",
          "6:00 PM – 8:00 PM", "21+ · photo ID required", PdfCjkHelpers::MIXED, ticket_type.name)
        expect(text).not_to include("テストチケット", "チケット番号", "道順を見る", "21歳以上")
        expect(annotation_uris(reader)).to include("https://www.google.com/maps/dir/?api=1&destination=13.514321,144.806543&hl=en")
      end
    end

    it "falls back to English for missing, blank, Unicode-whitespace and placeholder-mismatched labels" do
      with_locales_enabled(%w[en ja])
      # Drop the committed Japanese labels so every other key is missing.
      I18n.backend.eager_load!
      I18n.backend.translations[:ja]&.delete(:ticket_documents)

      with_runtime_translations(:ja, ticket_documents: { pdf: {
        rehearsal_title: "\u3000",
        rehearsal_hint: " \u00A0 ",
        ticket_number: "チケット番号",
        seller_line: "販売元：%{merchant}"
      } }) do
        text = expect_clean_cjk_pdf(read_pdf)
        expect(text).to include("TEST TICKET - REHEARSAL ONLY", "For testing only - no real event admission", "チケット番号",
          "Get directions", "Sold by #{event.organizer_profile.business_name} · Tickets by HåfaPass")
      end
    ensure
      I18n.reload!
    end
  end
end
