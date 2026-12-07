# frozen_string_literal: true

class Api::V1::Organizer::PromotersController < Api::V1::Organizer::EventResourcesController
  def index
    items = event.promoters.order(:name, :id).to_a
    attributed = ReferralAttribution.where(promoter_id: items.map(&:id)).group(:promoter_id).count
    render json: { promoters: items.map { |item| serialize(item, attributed_orders: attributed.fetch(item.id, 0)) } }
  end

  def create
    render_record(event.promoters.build(record_params), status: :created)
  end

  def update
    item = event.promoters.find(params[:id])
    item.assign_attributes(record_params)
    render_record(item)
  end

  def destroy
    destroy_record(event.promoters.find(params[:id]))
  end

  private

  def resource_permission
    :manage_marketing
  end

  def record_params
    params.permit(:name, :email, :code, :category, :commission_bps, :active)
  end

  # Marketing-only staff keep partner setup; commission money needs
  # event-scoped :view_finance and uses the partner sales report's booked
  # summary, so the list, report and CSV agree.
  def serialize(item, attributed_orders: item.referral_attributions.count)
    json = item.as_json(only: [:id, :name, :email, :code, :category, :commission_bps, :active])
      .merge(attributed_orders: attributed_orders)
    return json unless view_finance?

    @commission ||= PartnerLinks::CommissionSummary.call(PartnerLinks::ReportService.sales(event))
    totals = @commission.fetch(item.id, PartnerLinks::CommissionSummary::EMPTY)
    json.merge(earned_cents: totals[:earned_cents],
      reversed_cents: totals[:refund_reversed_cents] + totals[:dispute_reversed_cents],
      refund_reversed_cents: totals[:refund_reversed_cents],
      dispute_reversed_cents: totals[:dispute_reversed_cents],
      credited_cents: totals[:credited_cents],
      net_reversed_cents: totals[:net_reversed_cents],
      net_commission_cents: totals[:booked_cents],
      open_review_cents: totals[:open_review_cents])
  end

  def view_finance?
    return @view_finance if defined?(@view_finance)

    @view_finance = OrganizationAuthorization.allowed?(user: current_user, organization: current_organization,
      permission: :view_finance, event: event)
  end
end
