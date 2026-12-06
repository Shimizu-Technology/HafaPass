# frozen_string_literal: true

# Admin → Payouts → Due → Organizer fees. The finance view of one event's
# organizer-paid fees (cash ticket fee and assisted event days): the agreement,
# the current count, what was charged, deducted, invoiced and collected, and
# the actions that move it. Nothing here moves money; settling posts the
# deduction that the next finalized statement and payout use.
class Api::V1::Admin::OrganizerFeesController < Api::V1::Admin::BaseController
  before_action :set_event

  def show
    render json: account_json(OrganizerFees::Account.for(@event))
  end

  def save_agreement
    OrganizerFees::AgreementManager.save_draft!(event: @event, actor: current_user,
      attributes: params.fetch(:agreement, {}).permit(*agreement_params).to_h, request: request)
    render json: account_json(OrganizerFees::Account.for(@event.reload))
  rescue OrganizerFees::AgreementManager::AgreementError => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  # Names the draft revision the approver reviewed, so a draft another
  # administrator changed meanwhile is not activated.
  def activate
    if params[:reviewed_revision].blank?
      return render json: { error: "Reload the agreement and review it before activating" }, status: :unprocessable_entity
    end

    OrganizerFees::AgreementManager.activate!(event: @event, actor: current_user,
      approval_reference: params[:approval_reference], reviewed_revision: params[:reviewed_revision], request: request)
    render json: account_json(OrganizerFees::Account.for(@event.reload))
  rescue OrganizerFees::AgreementManager::AgreementError => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  def settle
    run { OrganizerFees::Settler.settle!(event: @event, actor: current_user, request: request) }
  end

  def invoice
    run do
      OrganizerFees::Settler.invoice!(event: @event, actor: current_user, request: request,
        invoice_reference: params[:invoice_reference], amount_cents: params[:amount_cents])
    end
  end

  def void_invoice
    run do
      OrganizerFees::Settler.void_invoice!(event: @event, actor: current_user, request: request,
        amount_cents: params[:amount_cents], reason: params[:reason], invoice_reference: params[:invoice_reference],
        idempotency_key: idempotency_key)
    end
  end

  def record_collection
    run do
      OrganizerFees::Settler.record_collection!(event: @event, actor: current_user, request: request,
        amount_cents: params[:amount_cents], reference: params[:reference], note: params[:note],
        received_on: params[:received_on], balance_adjustment_id: params[:balance_adjustment_id],
        invoice_reference: params[:invoice_reference], idempotency_key: idempotency_key)
    end
  end

  def correct
    run do
      OrganizerFees::Settler.correct!(event: @event, actor: current_user, request: request,
        kind: params[:kind], line: params[:line], amount_cents: params[:amount_cents], reason: params[:reason],
        idempotency_key: idempotency_key)
    end
  end

  def reconcile_return
    run do
      OrganizerFees::Settler.reconcile_return!(event: @event, actor: current_user, request: request,
        refund_id: params[:refund_id], excluded_units: params[:excluded_units], reason: params[:reason],
        replaces_reconciliation_id: params[:replaces_reconciliation_id])
    end
  end

  private

  def set_event
    @event = Event.find_by(id: params[:event_id])
    render json: { error: "Event not found" }, status: :not_found unless @event
  end

  def agreement_params
    [:cash_ticket_fee_cents, :assisted_day_rate_cents, :invoice_due_days, :terms_revision, :covered_sales_starts_at,
      :covered_sales_ends_at, :organizer_assent_at, :organizer_assent_reference, { assisted_days: [] }]
  end

  def idempotency_key
    request.headers["Idempotency-Key"].presence || params[:idempotency_key]
  end

  def run
    account = yield
    render json: account_json(account), status: :created
  rescue OrganizerFees::Settler::ConflictError => e
    render json: { error: e.message }, status: :conflict
  rescue OrganizerFees::Settler::SettlementError => e
    render json: { error: e.message }, status: :unprocessable_entity
  end

  def account_json(account)
    agreement = account.agreement
    count = account.count
    zone = PayoutCalendar.timezone_for(@event)
    {
      event: { id: @event.id, title: @event.title, status: @event.status, organization_id: @event.organization_id,
        organization_name: @event.organization.name, timezone: zone.tzinfo.name,
        starts_on: @event.starts_at&.in_time_zone(zone)&.to_date,
        ends_on: (@event.effective_ends_at || @event.starts_at)&.in_time_zone(zone)&.to_date },
      agreement: agreement && agreement_json(agreement),
      chargeable: account.chargeable?,
      count: count && {
        units: count.units,
        orders: count.orders.map(&:to_h),
        amount_only_returns: count.amount_only_returns,
        reconciled_returns: count.reconciled_returns,
        unit_reconciliations: agreement.organizer_fee_unit_reconciliations.order(:id).map do |reconciliation|
          reconciliation.attributes.slice("id", "refund_id", "supersedes_id", "excluded_units", "reason", "created_at")
        end,
        open_pack_ids: count.open_pack_ids
      },
      blockers: account.blockers,
      targets: account.targets,
      assessment_current: account.assessment_current?,
      lines: account.lines,
      totals: account.totals,
      invoices: account.invoices,
      payout_blocker: account.payout_blocker,
      entries: account.entries.map { |entry| entry_json(entry) }
    }
  end

  def agreement_json(agreement)
    agreement.attributes.slice("id", "status", "cash_ticket_fee_cents", "assisted_day_rate_cents", "invoice_due_days",
      "terms_revision", "covered_sales_starts_at", "covered_sales_ends_at", "organizer_assent_at",
      "organizer_assent_reference", "activation_approved_at", "activation_approval_reference")
      .merge("assisted_days" => agreement.assisted_dates.map(&:iso8601), "revision" => agreement.revision,
        "assent_recorded_by" => agreement.assent_recorded_by_user&.email,
        "activation_approved_by" => agreement.activation_approved_by_user&.email)
  end

  def entry_json(entry)
    entry.attributes.slice("id", "sequence", "kind", "line", "source", "amount_cents", "due_delta_cents",
      "invoice_delta_cents", "units", "rate_cents", "balance_adjustment_id", "invoice_reference", "invoice_due_on",
      "reference", "reason", "created_at")
      .merge("assisted_days" => Array(entry.assisted_days).map(&:iso8601), "created_by" => entry.created_by_user&.email)
  end
end
