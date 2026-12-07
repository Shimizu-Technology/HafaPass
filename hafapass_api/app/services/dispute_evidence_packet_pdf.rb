# frozen_string_literal: true

require "prawn"
require "prawn/table"

class DisputeEvidencePacketPdf
  ACCENT_COLOR = "0D9488"
  DARK_TEXT = "111827"
  MUTED_TEXT = "6B7280"
  HEADER_BG = "E5E7EB"
  BORDER_COLOR = "D1D5DB"

  def initialize(packet)
    @packet = packet.is_a?(DisputeEvidencePacket) ? packet.to_h : packet
  end

  def generate
    all_texts = collect_strings(packet) + static_labels

    Prawn::Document.new(page_size: "LETTER", margin: 40) do |pdf|
      unsupported = PdfFonts.configure(pdf, texts: all_texts, strict: false)
      @clean = ->(value) { PdfFonts.replace_unsupported(value.to_s, unsupported) }

      render_header(pdf)
      render_dispute_section(pdf)
      render_order_section(pdf)
      render_buyer_terms_section(pdf)
      render_age_acknowledgement_section(pdf)
      render_refund_policy_section(pdf)
      render_message_deliveries_section(pdf)
      render_admission_actions_section(pdf)
      render_waiver_acceptances_section(pdf)

      dispute_ref = clean(packet.dig("dispute", "provider_dispute_id") || "Dispute ##{packet.dig('dispute', 'id')}")
      order_ref = clean(packet.dig("order", "reference") || "Order ##{packet.dig('order', 'id')}")
      pdf.number_pages "#{dispute_ref} · #{order_ref} · Page <page> of <total>",
        at: [pdf.bounds.left, 0], align: :center, size: 7.5, color: MUTED_TEXT
    end.render
  end

  private

  attr_reader :packet

  def clean(value)
    @clean.call(value)
  end

  def render_header(pdf)
    platform_name = packet.dig("platform", "name").presence || "HåfaPass"
    operator_name = packet.dig("platform", "operator_name").presence || SellerIdentity::OPERATOR_NAME
    dispute = packet.fetch("dispute")
    order = packet.fetch("order")

    pdf.text clean("#{platform_name} Dispute Evidence Packet"), size: 17, style: :bold, color: ACCENT_COLOR
    pdf.move_down 3
    pdf.text clean("Dispute #{dispute['provider_dispute_id']} · Order #{order['reference']} · Generated #{format_time(packet['generated_at'])}"),
      size: 8.5, color: MUTED_TEXT
    pdf.text clean("Compiled by #{operator_name} from authoritative platform records. No raw credentials, QR secrets, or guest tokens included."),
      size: 7.5, color: MUTED_TEXT
    pdf.move_down 8
    pdf.stroke_color BORDER_COLOR
    pdf.stroke_horizontal_rule
    pdf.move_down 10
  end

  def render_dispute_section(pdf)
    d = packet.fetch("dispute")
    section_heading(pdf, "1. Dispute Summary")
    render_key_values(pdf, [
      ["Provider", d["provider"]&.upcase],
      ["Provider Dispute ID", d["provider_dispute_id"]],
      ["Status", format_status(d["status"], d["provider_status"])],
      ["Reason", humanize(d["reason"])],
      ["Disputed Amount", format_money(d["amount_cents"], d["currency"])],
      ["Opened At", format_time(d["opened_at"])],
      ["Closed At", format_time(d["closed_at"])],
      ["Evidence Due At", format_time(d["evidence_due_at"])],
      ["Provider Payment ID", d["provider_payment_id"]]
    ])
  end

  def render_order_section(pdf)
    o = packet.fetch("order")
    buyer = o.fetch("buyer")
    totals = o.fetch("totals")
    timestamps = o.fetch("timestamps")
    event = o.fetch("event")
    org = o.fetch("organization")

    section_heading(pdf, "2. Order, Event & Fulfillment Summary")
    render_key_values(pdf, [
      ["Order Reference", "#{o['reference']} (ID ##{o['id']})"],
      ["Order Status", "#{humanize(o['status'])} (Buyer status: #{humanize(o['buyer_status'])})"],
      ["Checkout Source", [humanize(o["source"]), humanize(o["payment_method"]), o["guest_checkout"] ? "Guest checkout" : "Account checkout"].compact.reject { |v| v == "—" }.join(" · ")],
      ["Buyer", [buyer["name"], buyer["email"], buyer["phone"]].compact_blank.join(" · ")],
      ["Checkout IP Digest (SHA-256)", packet["checkout_ip_digest"]],
      ["Created / Completed", "Created #{format_time(timestamps['created_at'])} · Completed #{format_time(timestamps['completed_at'])}"],
      ["Event", "#{event['title']} (#{humanize(event['status'])})"],
      ["Event Date / Venue", [format_time(event["starts_at"]), event["venue_name"], event["venue_city"]].compact_blank.reject { |v| v == "—" }.join(" · ")],
      ["Organizer / Seller", org["seller_disclosure_line"] || org["name"]],
      ["Order Totals", "Subtotal #{format_money(totals['subtotal_cents'], totals['currency'])} · Fees #{format_money(totals['service_fee_cents'], totals['currency'])} · Discount #{format_money(totals['discount_cents'], totals['currency'])} · Total #{format_money(totals['total_cents'], totals['currency'])} · Refunded #{format_money(totals['refunded_cents'], totals['currency'])}"]
    ])

    line_items = Array(o["line_items"])
    if line_items.any?
      subsection_heading(pdf, "Line Items")
      rows = [["Item", "Kind", "Qty", "Unit Price", "Subtotal", "Fees"]] + line_items.map do |item|
        [
          [item["name"], item["tier_name"]].compact_blank.join(" — "),
          humanize(item["item_kind"]),
          item["quantity"].to_s,
          format_money(item["unit_price_cents"], item["currency"]),
          format_money(item["subtotal_cents"], item["currency"]),
          format_money(item["fee_cents"], item["currency"])
        ]
      end
      render_table(pdf, rows)
    end

    payments = Array(o["payments"])
    if payments.any?
      subsection_heading(pdf, "Recorded Payments")
      rows = [["Provider ID", "Status", "Amount", "Card", "Captured At"]] + payments.map do |p|
        card = [p["card_brand"], p["card_last4"] ? "•••• #{p['card_last4']}" : nil].compact_blank.join(" ")
        [
          p["provider_payment_id"] || "Payment ##{p['id']}",
          humanize(p["status"]),
          format_money(p["amount_cents"], p["currency"]),
          card.presence || "—",
          format_time(p["succeeded_at"] || p["capture_recorded_at"])
        ]
      end
      render_table(pdf, rows)
    end

    refunds = Array(o["refunds"])
    if refunds.any?
      subsection_heading(pdf, "Recorded Refunds")
      rows = [["Provider ID", "Status", "Amount", "Reason", "Succeeded At"]] + refunds.map do |r|
        [
          r["provider_refund_id"] || "Refund ##{r['id']}",
          humanize(r["status"]),
          format_money(r["amount_cents"], r["currency"]),
          r["reason"].presence || "—",
          format_time(r["succeeded_at"] || r["created_at"])
        ]
      end
      render_table(pdf, rows)
    end

    tickets = Array(o["tickets"])
    if tickets.any?
      subsection_heading(pdf, "Issued Tickets (Credentials Omitted)")
      rows = [["Ticket", "Type", "Status", "Attendee", "First Admitted", "Transferred"]] + tickets.map do |t|
        [
          t["reference"],
          [t["ticket_type_name"], t["seat_label"]].compact_blank.join(" · "),
          humanize(t["status"]),
          t["attendee_name"].presence || (t["transferred"] ? "Transferred" : "—"),
          format_time(t["first_admitted_at"] || t["checked_in_at"]),
          t["transferred"] ? "Yes" : "No"
        ]
      end
      render_table(pdf, rows)
    end
  end

  def render_buyer_terms_section(pdf)
    bt = packet.fetch("buyer_terms")
    section_heading(pdf, "3. Buyer Terms Acceptance")
    render_key_values(pdf, [
      ["Accepted", bt["accepted"] ? "Yes" : "Not recorded"],
      ["Terms Version", bt["version"]],
      ["Terms SHA-256 Digest", bt["digest"]],
      ["Accepted At", format_time(bt["accepted_at"])],
      ["Checkout IP Digest", bt["checkout_ip_digest"]]
    ])
  end

  def render_age_acknowledgement_section(pdf)
    age = packet.fetch("age_acknowledgement")
    section_heading(pdf, "4. Age & No-Refund Disclosure Acknowledgements")
    render_key_values(pdf, [
      ["Acknowledgement Status", humanize(age["status"])],
      ["Acknowledged At", format_time(age["acknowledged_at"])],
      ["Event Age Restriction", "#{humanize(age['event_age_restriction'])} (Rule version #{age['event_age_rule_version'] || '—'})"],
      ["No-Refund Age Disclosure Recorded", age["no_refund_disclosed"] ? "Yes" : "No"]
    ])

    scope = Array(age["scope"])
    if scope.any?
      rows = [["Ticket Type", "Admission Event", "Min Age", "Rule Ver.", "Disclosure Ver.", "No-Refund"]] + scope.map do |entry|
        [
          entry["selling_ticket_type_name"].presence || "TicketType ##{entry['selling_ticket_type_id']}",
          entry["admission_event_title"].presence || "Event ##{entry['admission_event_id']}",
          entry["min_age"] ? "#{entry['min_age']}+" : "—",
          entry["rule_version"]&.to_s || "—",
          entry["disclosure_version"].presence || "—",
          entry["no_refund_disclosed"] == true ? "Yes" : (entry["no_refund_disclosed"] == false ? "No" : "—")
        ]
      end
      render_table(pdf, rows)
    end
  end

  def render_refund_policy_section(pdf)
    rp = packet.fetch("refund_policy")
    available = rp["accepted_document_available"] == true
    section_heading(pdf, "5. Refund & Cancellation Policy Snapshot")
    render_key_values(pdf, [
      ["Order Terms Version", rp["policy_version"]],
      ["Registry Version", rp["current_registry_version"]],
      ["Accepted Version Matches Registry", rp["matches_current_registry"] ? "Yes" : "No"],
      ["Accepted Policy Document", available ? rp["title"] : "Unavailable for the accepted version"],
      ["Event Status", humanize(rp["event_status"])],
      ["Fee Policy Snapshot", "#{humanize(rp['fee_policy_snapshot'])} (Buyer fee share: #{rp['buyer_fee_percent_snapshot']}%)"]
    ])
    unless available
      pdf.text clean(rp["accepted_document_note"].to_s), size: 8.5, leading: 2, color: DARK_TEXT
      pdf.move_down 6
      return
    end

    if rp["default_rule"].present?
      pdf.text clean(rp["default_rule"]), size: 8.5, leading: 2, color: DARK_TEXT
      pdf.move_down 4
    end
    if rp["chargeback_clause"].present?
      pdf.text clean("Chargebacks: #{rp['chargeback_clause']}"), size: 8.5, leading: 2, color: MUTED_TEXT
      pdf.move_down 6
    end
  end

  def render_message_deliveries_section(pdf)
    deliveries = Array(packet["message_deliveries"])
    section_heading(pdf, "6. Email Delivery Proof (Wire Bodies & Guest Links Omitted)")
    if deliveries.empty?
      pdf.text clean("No email deliveries recorded for this order."), size: 8.5, color: MUTED_TEXT
      pdf.move_down 8
      return
    end

    rows = [["Template", "Provider / Message ID", "Status", "Recipient (Masked)", "Sent At", "Delivered At"]] + deliveries.map do |d|
      provider_ref = [d["provider"], d["provider_message_id"]].compact_blank.join(": ")
      recipient_note = d["recipient_masked"].presence || "—"
      recipient_note = "#{recipient_note} (buyer)" if d["recipient_matches_buyer"]
      [
        humanize(d["template"]),
        provider_ref.presence || "—",
        humanize(d["status"]),
        recipient_note,
        format_time(d["sent_at"]),
        format_time(d["delivered_at"])
      ]
    end
    render_table(pdf, rows)

    deliveries.each do |d|
      next if d["wire_body_digest"].blank? && Array(d["provider_events"]).empty?

      events_summary = Array(d["provider_events"]).map { |ev| "#{ev['event_type']} @ #{format_time(ev['occurred_at'])}" }.join("; ")
      parts = ["Delivery ##{d['id']} (#{d['template']})"]
      parts << "Wire SHA-256: #{d['wire_body_digest']}" if d["wire_body_digest"].present?
      parts << "Provider events: #{events_summary}" if events_summary.present?
      pdf.text clean(parts.join(" · ")), size: 7.5, color: MUTED_TEXT
      pdf.move_down 2
    end
    pdf.move_down 6
  end

  def render_admission_actions_section(pdf)
    actions = Array(packet["admission_actions"])
    section_heading(pdf, "7. Admission, Scan & Door Action Log")
    if actions.empty?
      pdf.text clean("No door scan, check-in, or denial actions recorded for this order."), size: 8.5, color: MUTED_TEXT
      pdf.move_down 8
      return
    end

    rows = [["Occurred At", "Ticket", "Action", "Result", "Reason", "Gate / Device", "Staff"]] + actions.map do |a|
      staff = [a["staff_name"], a["staff_user_id"] ? "##{a['staff_user_id']}" : nil].compact_blank.join(" ")
      [
        format_time(a["occurred_at"]),
        a["ticket_reference"].presence || "—",
        "#{humanize(a['kind'])} (#{a['source']})",
        humanize(a["result"]),
        humanize(a["reason_code"]),
        a["gate_label"].presence || "—",
        staff.presence || "—"
      ]
    end
    render_table(pdf, rows)
  end

  def render_waiver_acceptances_section(pdf)
    waivers = Array(packet["waiver_acceptances"])
    section_heading(pdf, "8. Signed Event Waivers")
    if waivers.empty?
      pdf.text clean("No signed event waivers recorded for this order."), size: 8.5, color: MUTED_TEXT
      pdf.move_down 8
      return
    end

    rows = [["Waiver & Version", "Ticket", "Signed At", "Method", "Participant / Signer", "Content SHA-256"]] + waivers.map do |w|
      signer_parts = [w["participant_name"], w["signed_name"] ? "Signed: #{w['signed_name']}" : nil]
      if w["is_minor"]
        guardian = [w["guardian_name"], w["guardian_relationship"]].compact_blank.join(" — ")
        signer_parts << "Minor (Guardian: #{guardian.presence || 'Recorded'})"
      end
      [
        "#{w['waiver_title'] || 'Event Waiver'} (v#{w['version']})",
        w["ticket_reference"].presence || "Order-level",
        format_time(w["accepted_at"]),
        humanize(w["signing_method"]),
        signer_parts.compact_blank.join(" / ").presence || "—",
        w["content_digest"].to_s.first(16) + (w["content_digest"].to_s.length > 16 ? "…" : "")
      ]
    end
    render_table(pdf, rows)
  end

  def section_heading(pdf, title)
    pdf.move_down 4
    pdf.text clean(title), size: 11, style: :bold, color: ACCENT_COLOR
    pdf.move_down 4
  end

  def subsection_heading(pdf, title)
    pdf.move_down 3
    pdf.text clean(title), size: 9, style: :bold, color: DARK_TEXT
    pdf.move_down 3
  end

  def render_key_values(pdf, pairs)
    pairs.each do |label, value|
      display = value.nil? || value.to_s.strip.empty? ? "—" : value.to_s
      pdf.text clean("#{label}: #{display}"), size: 8.5, leading: 2, color: DARK_TEXT
      pdf.move_down 2
    end
    pdf.move_down 5
  end

  def render_table(pdf, rows)
    cleaned_rows = rows.map { |row| row.map { |cell| clean(cell.nil? || cell.to_s.strip.empty? ? "—" : cell.to_s) } }
    pdf.table(
      cleaned_rows,
      header: true,
      width: pdf.bounds.width,
      cell_style: { size: 7.5, padding: [4, 4, 4, 4], border_color: BORDER_COLOR, text_color: DARK_TEXT }
    ) do |table|
      table.row(0).font_style = :bold
      table.row(0).background_color = HEADER_BG
    end
    pdf.move_down 8
  end

  def format_money(cents, currency = "usd")
    return "—" if cents.nil?

    code = currency.to_s.upcase.presence || "USD"
    return UsdMoney.format_cents(cents.to_i) if code == "USD"

    format("%.2f %s", cents.to_i / 100.0, code)
  end

  def format_time(iso)
    return "—" if iso.blank?

    tz = packet.dig("order", "event", "timezone").presence || "Pacific/Guam"
    parsed = Time.iso8601(iso.to_s)
    local = parsed.in_time_zone(tz)
    "#{local.strftime('%Y-%m-%d %-I:%M %p %Z')} (#{parsed.utc.strftime('%Y-%m-%dT%H:%M:%SZ')})"
  rescue ArgumentError
    iso.to_s
  end

  def format_status(status, provider_status)
    base = humanize(status)
    return base if provider_status.blank? || provider_status.to_s == status.to_s

    "#{base} (Provider: #{humanize(provider_status)})"
  end

  def humanize(value)
    return "—" if value.blank?

    value.to_s.tr("_", " ").capitalize
  end

  def collect_strings(value, out = [])
    case value
    when Hash
      value.each_value { |v| collect_strings(v, out) }
    when Array
      value.each { |v| collect_strings(v, out) }
    when String
      out << value
    end
    out
  end

  def static_labels
    [
      "HåfaPass Dispute Evidence Packet",
      "Compiled by #{SellerIdentity::OPERATOR_NAME}",
      "Dispute Summary",
      "Order, Event & Fulfillment Summary",
      "Buyer Terms Acceptance",
      "Age & No-Refund Disclosure Acknowledgements",
      "Refund & Cancellation Policy Snapshot",
      "Email Delivery Proof (Wire Bodies & Guest Links Omitted)",
      "Admission, Scan & Door Action Log",
      "Signed Event Waivers",
      "—",
      "·",
      "••••",
      "…"
    ]
  end
end
