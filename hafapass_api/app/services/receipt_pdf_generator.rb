# frozen_string_literal: true

require "prawn"

class ReceiptPdfGenerator
  def initialize(order)
    @order = order
    @locale = AppLocale.enabled_i18n_locale(order.locale)
  end

  def generate
    I18n.with_locale(@locale) do
      lines = receipt_lines
      Prawn::Document.new(page_size: "A4", margin: 48) do |pdf|
        title = t("emails.receipt.title")
        unsupported = PdfFonts.configure(pdf, texts: lines + [title], locale: @order.locale, strict: false)
        pdf.font_size 10
        pdf.text PdfFonts.replace_unsupported(title, unsupported), size: 18, style: :bold
        pdf.move_down 12
        lines.each_with_index do |line, index|
          pdf.text PdfFonts.replace_unsupported(line, unsupported)
          pdf.move_down(index == 3 || index == lines.length - 1 ? 12 : 5)
        end
      end.render
    end
  end

  private

  def receipt_lines
    seller = SellerIdentity.for_event(@order.event)
    time_zone = @order.event.timezone.presence || "Pacific/Guam"
    capture_at = @order.payments.where(status: [:succeeded, :partially_refunded, :refunded])
      .where.not(succeeded_at: nil).order(id: :desc).pick(:succeeded_at) unless @order.completed_at
    purchased_at = (@order.completed_at || capture_at || @order.created_at).in_time_zone(time_zone)
    event_at = @order.event.starts_at&.in_time_zone(time_zone)
    lines = [
      t("emails.receipt.order_number", reference: @order.reference),
      t("emails.receipt.order_date", date: format_receipt_date(purchased_at)),
      t("emails.receipt.event", title: @order.event.title,
        date: event_at ? format_receipt_date(event_at) : ""),
      t("emails.receipt.seller_line", seller: seller.seller_name, service: seller.ticketing_service),
      t("emails.order_confirmation.seller_disclosure", seller: seller.seller_name,
        service: seller.ticketing_service, operator: seller.operator_name)
    ]
    lines.unshift(t("emails.receipt.test_notice")) if %w[test simulated].include?(@order.payment_environment)
    lines << if %w[test simulated].include?(@order.payment_environment)
      t("emails.receipt.test_total", amount: money(@order.total_cents))
    else
      t("emails.receipt.total_paid", amount: money(@order.total_cents))
    end
    @order.order_items.includes(:catalog_item).order(:id).each do |item|
      lines << t("emails.receipt.line_item", name: item.name, quantity: item.quantity,
        unit: money(item.unit_price_cents), amount: money(item.subtotal_cents))
      description = if item.metadata.is_a?(Hash) && item.metadata["description"].present?
        item.metadata["description"]
      elsif !item.item_ticket?
        item.catalog_item&.description.presence
      end
      lines << "  #{description}" if description.present?
    end
    lines << t("emails.receipt.subtotal", amount: money(@order.subtotal_cents))
    lines << t("emails.receipt.service_fee", amount: money(@order.service_fee_cents))
    lines << t("emails.receipt.discount", amount: money(@order.discount_cents)) if @order.discount_cents.positive?
    lines << t("emails.receipt.complimentary") if @order.total_cents.zero?
    lines << t("emails.receipt.refunded_amount", amount: money(@order.refunded_cents)) if @order.refunded_cents.positive?
    lines << payment_method_line
    age_lines = AgeRestrictions::Presenter.plain_lines_for_order(
      AgeRestrictions::Presenter.for_order(@order, locale: I18n.locale),
      locale: I18n.locale
    )
    lines.concat(age_lines) if age_lines.any?
    refunds = @order.refunds.order(created_at: :asc, id: :asc)
    if refunds.empty?
      lines << t("emails.receipt.no_refunds")
    else
      refunds.each do |refund|
        lines << t("emails.receipt.refund", amount: money(refund.amount_cents),
          status: t("emails.receipt.refund_status.#{refund.status}"),
          date: format_receipt_date(refund.created_at.in_time_zone(time_zone)))
      end
    end
    lines
  end

  def payment_method_line
    payment = @order.payments.where(status: [:succeeded, :partially_refunded, :refunded]).order(:id).last
    unless payment
      stored_method = @order.payment_method.presence
      method = stored_method ? payment_type(stored_method) : t("emails.receipt.not_recorded")
      return t("emails.receipt.payment_method", method: method)
    end

    brand, last4 = payment.card_summary.values_at(:brand, :last4)
    method = if brand && last4
      t("emails.receipt.card", brand: brand, last4: last4)
    else
      payment_type(payment.provider)
    end
    t("emails.receipt.payment_method", method: method)
  end

  def format_receipt_date(time)
    I18n.l(time, format: :receipt).presence || I18n.l(time, format: :receipt, locale: :en)
  end

  # Target strings that are missing, blank or drop a placeholder fall back to
  # the English source line by line.
  def t(key, **params)
    I18nTargetFallback.translate(key, locale: @locale, **params)
  end

  def payment_type(type)
    key = type.present? ? "emails.receipt.payment_type.#{type}" : nil
    t(key && I18n.t(key, locale: :en, default: nil).is_a?(String) ? key : "emails.receipt.payment_type.other")
  end

  def money(cents)
    UsdMoney.format_cents(cents)
  end
end
