# frozen_string_literal: true

# Admin view of payment disputes recorded from provider webhooks, plus
# audited one-click evidence packet exports for Stripe dispute responses.
class Api::V1::Admin::DisputesController < Api::V1::Admin::BaseController
  include AdminListing

  EVIDENCE_PACKET_FORMATS = %w[json pdf].freeze

  # GET /api/v1/admin/disputes
  def index
    scope = Dispute.joins(order: { event: :organization })
    scope = scope.where(events: { organization_id: params[:organization_id] }) if params[:organization_id].present?
    scope = scope.where(orders: { event_id: params[:event_id] }) if params[:event_id].present?
    if (term = search_term)
      pattern = like_pattern(term)
      scope = scope.where("disputes.provider_dispute_id ILIKE :q OR orders.buyer_email ILIKE :q OR orders.buyer_name ILIKE :q " \
        "OR events.title ILIKE :q OR organizations.name ILIKE :q OR CAST(orders.id AS text) = :id",
        q: pattern, id: term.delete_prefix("#"))
    end
    counts = scope.group(:status).count
    scope = scope.where(status: params[:status]) if Dispute.statuses.key?(params[:status].to_s)
    disputes, meta = admin_page(scope.includes(order: { event: :organization }).order("disputes.opened_at DESC, disputes.id DESC"))
    render json: {
      disputes: disputes.map { |dispute| dispute_json(dispute) },
      meta: meta,
      status_counts: Dispute.statuses.keys.index_with { |status| counts.fetch(status, 0) }
    }
  end

  # GET /api/v1/admin/disputes/:id/evidence_packet?format=pdf|json
  def evidence_packet
    export_format = resolve_export_format
    unless export_format
      return render json: { error: "Unsupported format. Supported formats are json and pdf." },
        status: :unprocessable_entity
    end

    dispute = Dispute.includes(:payment, order: { event: [:organization, :organizer_profile] }).find_by(id: params[:id])
    return render json: { error: "Dispute not found" }, status: :not_found unless dispute

    packet = DisputeEvidencePacket.new(dispute)
    payload = export_format == "pdf" ? packet.to_pdf : JSON.pretty_generate(packet.to_h)

    AuditLogger.record!(
      action: "dispute.evidence_packet_exported",
      auditable: dispute,
      actor: current_user,
      organization: dispute.order.event.organization,
      event: dispute.order.event,
      metadata: {
        dispute_id: dispute.id,
        order_id: dispute.order_id,
        format: export_format
      },
      request: request
    )

    response.headers["Cache-Control"] = "no-store"
    content_type = export_format == "pdf" ? "application/pdf" : "application/json"
    send_data payload,
      filename: evidence_packet_filename(dispute, export_format),
      type: content_type,
      disposition: "attachment"
  end

  private

  def resolve_export_format
    raw = params[:format].to_s.strip.downcase
    candidate = raw.empty? ? "json" : raw
    EVIDENCE_PACKET_FORMATS.include?(candidate) ? candidate : nil
  end

  def evidence_packet_filename(dispute, export_format)
    safe_ref = dispute.provider_dispute_id.to_s.gsub(/[^a-zA-Z0-9_-]/, "").presence || "dispute-#{dispute.id}"
    "hafapass-dispute-evidence-#{safe_ref}.#{export_format}"
  end

  def dispute_json(dispute)
    order = dispute.order
    event = order.event
    dispute.attributes.slice(
      "id", "provider", "provider_dispute_id", "amount_cents", "currency", "status", "reason", "opened_at", "closed_at"
    ).merge(
      order: { id: order.id, buyer_name: order.buyer_name, buyer_email: order.buyer_email, total_cents: order.total_cents,
        status: order.status },
      event: { id: event.id, title: event.title, slug: event.slug },
      organization: { id: event.organization_id, name: event.organization.name }
    )
  end
end
