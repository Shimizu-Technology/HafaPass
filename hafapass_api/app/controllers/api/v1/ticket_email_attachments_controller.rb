# frozen_string_literal: true

require "prawn"

# Serves the PDF attached to a ticket email. The email provider fetches it at
# send time. A ticket that stopped admitting (transfer, refund, dispute,
# cancellation) gets a short notice instead, so the email still delivers
# without carrying a working QR code.
class Api::V1::TicketEmailAttachmentsController < ApplicationController
  skip_before_action :authenticate_user!

  def show
    ticket, current = TicketEmailAttachments.resolve(params[:token])
    return head :not_found unless ticket
    # A HEAD probe learns the link is live without rendering a PDF.
    return head :ok, content_type: "application/pdf" if request.head?

    pdf = current ? ticket_pdf(ticket) : notice_pdf(ticket, :invalid)
    response.headers["Cache-Control"] = "no-store"
    send_data pdf, filename: "hafapass-ticket-#{ticket.id}.pdf", type: "application/pdf", disposition: "attachment"
  end

  private

  def ticket_pdf(ticket)
    TicketPdfGenerator.new(ticket).generate
  rescue TicketPdfGenerator::UnsupportedCharacterError
    notice_pdf(ticket, :unprintable)
  end

  # Worded in the buyer's saved language when that language is enabled, with
  # English for anything missing or unusable, and drawn with the same fonts as
  # the ticket so Japanese, Korean and Chinese text never prints as boxes.
  def notice_pdf(ticket, kind)
    persisted_locale = ticket.order&.locale
    locale = AppLocale.enabled_i18n_locale(persisted_locale)
    title = I18nTargetFallback.translate("ticket_documents.notice.#{kind}_title", locale: locale)
    body = I18nTargetFallback.translate("ticket_documents.notice.#{kind}_body", locale: locale)
    Prawn::Document.new(page_size: "A5", margin: 40) do |pdf|
      unsupported = PdfFonts.configure(pdf, texts: ["HåfaPass", title, body], locale: persisted_locale, strict: false)
      pdf.text "HåfaPass", size: 20, style: :bold
      pdf.move_down 24
      pdf.text PdfFonts.replace_unsupported(title, unsupported), size: 16, style: :bold
      pdf.move_down 8
      pdf.text PdfFonts.replace_unsupported(body, unsupported), size: 11
    end.render
  end
end
