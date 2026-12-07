require "prawn"
require "rqrcode"

class TicketPdfGenerator
  UnsupportedCharacterError = PdfFonts::UnsupportedCharacterError

  BRAND_TEAL = "0D9488"
  BRAND_CORAL = "F97316"
  DARK_TEXT = "1A1A1A"
  MUTED_TEXT = "6B7280"
  LIGHT_BG = "F9FAFB"
  FONT_DIRECTORY = PdfFonts::DIRECTORY
  QR_BLOCK_HEIGHT = 220

  def initialize(ticket)
    @ticket = ticket
    @event = ticket.event
    @ticket_type = ticket.ticket_type
    @scan_credential = ticket.scan_credential
    @seller = SellerIdentity.for_event(@event)
    @locale = AppLocale.enabled_i18n_locale(ticket.order&.locale)
    @labels = resolved_labels
    @seller_line = resolved_seller_line
    @age_lines = AgeRestrictions::Presenter.plain_lines_for_ticket(
      AgeRestrictions::Presenter.for_ticket(ticket, locale: @locale),
      locale: @locale,
      pdf: true
    )
  end

  def generate
    Prawn::Document.new(page_size: "A5", margin: [110, 30, 30, 30]) do |pdf|
      # Picks fonts for every character before the QR is made; text no bundled
      # font can draw raises instead of printing missing-glyph boxes.
      public_location = VenueDirections.public_location(@event)
      @unsupported = PdfFonts.configure(pdf, texts: [@event.title, @event.venue_name, @event.venue_address, public_location&.getting_there_notes,
        @ticket_type.name, @ticket.seat_label, @seller_line, *@age_lines, *@labels.values], locale: @ticket.order&.locale, strict: false)
      # Reserve the header in the page margin so flowing text cannot overlap
      # repeated branding or rehearsal labels on continuation pages.
      pdf.repeat(:all, dynamic: true) do
        pdf.bounding_box([0, pdf.bounds.top + 80], width: pdf.bounds.width, height: 80) do
          render_header(pdf)
        end
      end
      render_event_details(pdf)
      render_divider(pdf)
      render_ticket_details(pdf)
      admissible = @ticket.admission_allowed?
      render_qr_code(pdf) if admissible
      render_footer(pdf, admissible: admissible)
    end.render
  end

  private

  def render_header(pdf)
    # Brand bar
    pdf.fill_color BRAND_TEAL
    pdf.fill_rectangle [0, pdf.cursor], pdf.bounds.width, 4
    pdf.move_down 12

    # Title
    pdf.fill_color DARK_TEXT
    pdf.font "TicketSans", style: :bold, size: 20
    pdf.text "HåfaPass", color: BRAND_TEAL
    pdf.move_down 4

    # The header box has a fixed height, so a long translated label shrinks to
    # one line instead of overflowing into a new page from the repeater.
    pdf.fill_color MUTED_TEXT
    pdf.font "TicketSans", size: 8
    pdf.text_box safe_text(@labels.fetch(Rails.env.production? ? :production_title : :rehearsal_title)),
      at: [0, pdf.cursor], width: pdf.bounds.width, height: 12, overflow: :shrink_to_fit, min_font_size: 5
    pdf.move_down 28
  end

  def render_event_details(pdf)
    pdf.fill_color DARK_TEXT
    pdf.font "TicketSans", style: :bold, size: 16
    pdf.text safe_text(@event.title)
    pdf.move_down 8

    if @event.cancelled? || @event.postponed?
      pdf.fill_color BRAND_CORAL
      pdf.font "TicketSans", style: :bold, size: 10
      pdf.text safe_text(@labels.fetch(@event.status.to_sym))
      pdf.move_down 8
    end

    pdf.fill_color MUTED_TEXT
    pdf.font "TicketSans", size: 10

    starts = event_time(@event.starts_at)
    if starts
      pdf.text safe_text(format_date(starts))
      time_str = format_time(starts)
      time_str += " – #{format_time(event_time(@event.ends_at))}" if @event.ends_at
      pdf.text safe_text(time_str)
    end

    pdf.text safe_text(@event.venue_name) if @event.venue_name.present?
    pdf.text safe_text(@event.venue_address) if @event.venue_address.present?
    if (public_loc = VenueDirections.public_location(@event))
      if public_loc.getting_there_notes.present?
        pdf.move_down 3
        pdf.font "TicketSans", size: 9
        pdf.text safe_text(public_loc.getting_there_notes)
        pdf.font "TicketSans", size: 10
      end
      if (directions_url = VenueDirections.google_maps_url(@event, locale: @locale))
        pdf.move_down 4
        pdf.formatted_text([
          { text: safe_text(@labels.fetch(:get_directions)), link: directions_url, color: BRAND_TEAL, styles: [:underline] }
        ])
      end
    end
    pdf.move_down 12
  end

  def render_divider(pdf)
    pdf.stroke_color "D1D5DB"
    pdf.dash(3, space: 3)
    pdf.stroke_horizontal_line 0, pdf.bounds.width
    pdf.undash
    pdf.move_down 12
  end

  def render_ticket_details(pdf)
    pdf.fill_color DARK_TEXT
    pdf.font "TicketSans", style: :bold, size: 11
    pdf.text safe_text(@ticket_type.name)
    pdf.text safe_text(@ticket.seat_label) if @ticket.seat_label.present?
    if @age_lines.any?
      pdf.move_down 4
      pdf.fill_color BRAND_CORAL
      pdf.font "TicketSans", style: :bold, size: 10
      @age_lines.each { |line| pdf.text safe_text(line) }
    end

    pdf.move_down 4
    pdf.fill_color MUTED_TEXT
    pdf.font "TicketSans", size: 9
    pdf.text safe_text(@labels.fetch(:ticket_number))
    pdf.fill_color DARK_TEXT
    pdf.font "Courier", size: 8
    pdf.text "HP-T#{@ticket.id}"
    pdf.move_down 16
  end

  def render_qr_code(pdf)
    # Positioned images do not flow onto the next page with text. Keep the
    # admission code, its identifier, and instructions inside one page.
    if pdf.cursor < QR_BLOCK_HEIGHT
      pdf.start_new_page
    end

    qr = RQRCode::QRCode.new(@scan_credential, level: :m)
    png = qr.as_png(size: 600, border_modules: 2)

    # Write to tempfile and embed
    tempfile = Tempfile.new(["qr", ".png"])
    tempfile.binmode
    tempfile.write(png.to_s)
    tempfile.rewind

    qr_size = 160
    x_offset = (pdf.bounds.width - qr_size) / 2
    pdf.image tempfile.path, at: [x_offset, pdf.cursor], width: qr_size
    pdf.move_down qr_size + 8

    # Barcode text
    pdf.fill_color MUTED_TEXT
    pdf.font "Courier", size: 7
    pdf.text "HP-T#{@ticket.id}", align: :center
    pdf.move_down 12
  ensure
    tempfile&.close
    tempfile&.unlink
  end

  def render_footer(pdf, admissible:)
    pdf.fill_color MUTED_TEXT
    pdf.font "TicketSans", size: 9
    pdf.text safe_text(@labels.fetch(Rails.env.production? ? :door_hint : :rehearsal_hint)), align: :center if admissible
    pdf.move_down 4
    pdf.font "TicketSans", size: 7
    pdf.text safe_text(@seller_line), align: :center, color: "6B7280"
  end

  def safe_text(text)
    PdfFonts.replace_unsupported(text, @unsupported)
  end

  def format_date(datetime)
    datetime.strftime(@labels.fetch(:date_format))
  end

  def event_time(datetime)
    datetime&.in_time_zone(@event.timezone.presence || "Pacific/Guam")
  end

  def format_time(datetime)
    datetime.strftime(@labels.fetch(:time_format))
  end

  def resolved_labels
    english = I18n.t("ticket_documents.pdf", locale: :en)
    return english if @locale == :en

    localized = I18n.t("ticket_documents.pdf", locale: @locale, default: {})
    return english unless localized.is_a?(Hash)

    # Blank (including Unicode whitespace) or placeholder-mismatched target
    # labels keep the English source.
    valid_localized = localized.select { |key, value| I18nTargetFallback.compatible_string?(english[key], value) }
    english.merge(valid_localized)
  end

  def resolved_seller_line
    I18nTargetFallback.translate("ticket_documents.pdf.seller_line", locale: @locale,
      seller: @seller.seller_name, service: @seller.ticketing_service)
  end
end
