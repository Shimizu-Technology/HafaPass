# frozen_string_literal: true

require "rails_helper"

# Round-2 review findings on pro-rated pass refunds (PR #276). Each example
# reproduces a finding against the first version.
RSpec.describe "Pro-rated pass refunds: review findings", type: :request do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  let(:owner) { create(:user) }
  let(:profile) { create(:organizer_profile, user: owner) }
  let(:org) { profile.organization }
  let(:pass_event) do
    create(:event, :published, organizer_profile: profile, organization: org,
      title: "FD Alumni Pass", max_capacity: 100, starts_at: 2.days.from_now, ends_at: 10.days.from_now)
  end
  let(:nights) do
    (1..3).map do |number|
      create(:event, :published, organizer_profile: profile, organization: org, title: "Night #{number}",
        max_capacity: 50, starts_at: (number + 1).days.from_now, ends_at: (number + 1).days.from_now + 3.hours)
    end
  end
  let(:pass_tt) { create(:ticket_type, event: pass_event, name: "Tourney Pass", price_cents: 6000, quantity_available: 50) }
  let(:stripe_refunds) { [] }

  before do
    allow(EmailService).to receive(:send_order_confirmation_async)
    allow(EmailService).to receive(:send_refund_notification_async)
    allow(StripeService).to receive(:payment_enabled?).and_return(true)
    allow(StripeService).to receive(:verify_payment_context!).and_return(true)
    allow(StripeService).to receive(:find_refund).and_return(nil)
    allow(StripeService).to receive(:create_payment_intent) do |order, **|
      OpenStruct.new(id: "pi_review_#{order.id}", client_secret: "cs_review_#{order.id}",
        allowed_payment_method_types: ["card"], payment_method_types: ["card"])
    end
    allow(StripeService).to receive(:refund_payment) do |_pi, amount_cents:, **|
      stripe_refunds << amount_cents
      OpenStruct.new(id: "re_review_#{SecureRandom.hex(6)}", status: "succeeded", amount: amount_cents, currency: "usd")
    end
    nights.each_with_index do |night, index|
      TicketTypeIncludedEvent.create!(ticket_type: pass_tt, included_event: night, position: index)
    end
  end

  def checkout(line_items, email: "fan@example.com", **options)
    Commerce::OrderCreator.call(event: pass_event, line_items: line_items, buyer_email: email, buyer_name: "Pass Fan",
      payment_required: true, **options)
  end

  def complete(checkout)
    Commerce::OrderLifecycle.complete!(checkout.order, payment: checkout.payment,
      provider_amount_cents: checkout.payment.amount_cents, provider_currency: checkout.payment.currency)
    checkout.order.reload
  end

  def buy_pass(**options)
    complete(checkout([{ ticket_type_id: pass_tt.id, quantity: 1 }], **options))
  end

  def cancel(night)
    perform_enqueued_jobs(only: EventCancellationRefundJob) do
      EventLifecycle.call(event: night, action: :cancel, actor: owner, reason: "Gym closed")
    end
  end

  def parent_of(order)
    order.tickets.find_by!(parent_ticket_id: nil)
  end

  def pass_item(night, order)
    night.reload.event_cancellation_refund_run.pass_items.find_by!(order: order)
  end

  def pass_refunds(order)
    order.reload.refunds.where(reason: Passes::NightRefunds::REASON).order(:id).to_a
  end

  it "caps a share at what is left on the pass line, so Stripe never gets more than the ledger records (H1)" do
    single = create(:ticket_type, event: pass_event, name: "Opening Night", price_cents: 6000, quantity_available: 50)
    order = complete(checkout([{ ticket_type_id: pass_tt.id, quantity: 1 }, { ticket_type_id: single.id, quantity: 1 }]))
    pass_line = order.order_items.find_by!(ticket_type: pass_tt)
    custom = Commerce::RefundCreator.call(order: order, amount_cents: 5000, reason: "goodwill", requested_by: owner,
      organizer_initiated: true, preserve_tickets: true, idempotency_key: "custom-50")
    expect(custom.refund_items.pluck(:order_item_id)).to eq([pass_line.id])
    left_on_line = Commerce::LineLedger.capacity(pass_line)
    expect(left_on_line).to be < parent_of(order).price_share_cents / 3

    cancel(nights.first)
    refund = pass_refunds(order).sole
    expect(refund).to be_succeeded
    expect(stripe_refunds.last).to eq(left_on_line)
    expect(refund.amount_cents).to eq(left_on_line)
    expect(refund.refund_items.sole).to have_attributes(order_item_id: pass_line.id, amount_cents: left_on_line)
    expect(pass_item(nights.first, order)).to have_attributes(status: "refunded", amount_cents: left_on_line)
    expect(Commerce::LineLedger.capacity(pass_line)).to eq(0)
  end

  it "refunds the share of a night cancelled while the pass checkout was in flight (H2)" do
    pending_checkout = checkout([{ ticket_type_id: pass_tt.id, quantity: 1 }])
    cancel(nights.first)
    order = nil
    perform_enqueued_jobs(only: EventCancellationRefundJob) { order = complete(pending_checkout) }

    parent = parent_of(order)
    expect(parent.pass_night_event_ids).to eq(nights.map(&:id).sort)
    expect(parent.child_tickets.pluck(:event_id)).to match_array(nights.drop(1).map(&:id))
    item = pass_item(nights.first, order)
    expect(item).to have_attributes(status: "refunded", amount_cents: parent.price_share_cents / 3)
    expect(pass_refunds(order).sole.amount_cents).to eq(parent.price_share_cents / 3)
    expect(nights.first.event_cancellation_refund_run.reload).to be_completed
  end

  it "keeps a buyer who started checkout after a night was cancelled on the remaining nights only (H2)" do
    cancel(nights.first)
    pass_tt.reload.update!(sales_paused_at: nil, sales_pause_reason: nil)
    order = buy_pass(email: "after@example.com")
    expect(parent_of(order).pass_night_event_ids).to eq(nights.drop(1).map(&:id).sort)
    expect(nights.first.event_cancellation_refund_run.pass_items.where(order: order)).to be_empty
  end

  context "with a whole-pass refund still pending when the night is cancelled (H3)" do
    let(:order) { buy_pass }
    let!(:whole) do
      allow(StripeService).to receive(:refund_payment).and_return(
        OpenStruct.new(id: "re_whole_pending", status: "pending", amount: parent_of(order).price_share_cents, currency: "usd"))
      Commerce::RefundCreator.call(order: order, tickets: [parent_of(order)], reason: "requested_by_customer",
        requested_by: owner, idempotency_key: "whole-pass")
    end

    before do
      allow(StripeService).to receive(:refund_payment) do |_pi, amount_cents:, **|
        stripe_refunds << amount_cents
        OpenStruct.new(id: "re_review_#{SecureRandom.hex(6)}", status: "succeeded", amount: amount_cents, currency: "usd")
      end
      expect(whole).to be_pending
      cancel(nights.first)
    end

    def settle(status)
      perform_enqueued_jobs(only: EventCancellationRefundJob) do
        Commerce::RefundCreator.reconcile_refund!(refund: whole.reload, identity_verified: true,
          provider_refund: OpenStruct.new(id: "re_whole_pending", status: status, amount: whole.amount_cents, currency: "usd"))
      end
    end

    it "keeps the night's item waiting and pays the share when that refund fails" do
      item = pass_item(nights.first, order)
      expect(item).to have_attributes(status: "waiting_on_pending_refund", amount_cents: 0)
      expect(item.pass_ticket_shares).to eq(parent_of(order).id.to_s => parent_of(order).price_share_cents / 3)

      settle("failed")
      expect(item.reload).to have_attributes(status: "refunded", amount_cents: parent_of(order).price_share_cents / 3)
      expect(stripe_refunds).to eq([parent_of(order).price_share_cents / 3])
    end

    it "closes the item as covered when that refund succeeds" do
      settle("succeeded")
      expect(pass_item(nights.first, order)).to have_attributes(status: "skipped",
        last_error: Passes::NightRefunds::COVERED_MESSAGE)
      expect(pass_refunds(order)).to be_empty
      expect(order.reload.refunds.succeeded.sum(:amount_cents)).to eq(parent_of(order).price_share_cents)
    end
  end

  describe "disputes (H4)" do
    def open_dispute(order)
      Dispute.create!(order: order, payment: order.payments.first, provider: "stripe", status: :open,
        provider_dispute_id: "dp_#{SecureRandom.hex(4)}", amount_cents: 500, currency: "usd", opened_at: Time.current)
    end

    it "wakes the cancelled night's run when the pass order's dispute is won" do
      order = buy_pass
      dispute = open_dispute(order)
      cancel(nights.first)
      item = pass_item(nights.first, order)
      expect(item).to be_waiting_on_dispute

      expect { dispute.update!(status: :won, closed_at: Time.current) }
        .to have_enqueued_job(EventCancellationRefundJob).with(nights.first.event_cancellation_refund_run.id)
      perform_enqueued_jobs(only: EventCancellationRefundJob)
      expect(item.reload).to be_refunded
    end

    it "does not send a share when a dispute opens between planning and reservation" do
      order = buy_pass
      allow(Commerce::RefundCreator).to receive(:call).and_wrap_original do |method, **options|
        open_dispute(options[:order]) if options[:pass_night] && options[:order].disputes.none?
        method.call(**options)
      end
      cancel(nights.first)
      expect(stripe_refunds).to be_empty
      expect(pass_item(nights.first, order)).to have_attributes(status: "waiting_on_dispute",
        last_error: "Waiting for dispute resolution")
    end

    it "closes the share as covered when the buyer's whole-pass refund wins that gap" do
      order = buy_pass
      allow(Commerce::RefundCreator).to receive(:call).and_wrap_original do |method, **options|
        if options[:pass_night] && !order.refunds.exists?(idempotency_key: "gap-refund")
          method.call(order: order.reload, tickets: [parent_of(order)], reason: "requested_by_customer",
            requested_by: owner, idempotency_key: "gap-refund")
        end
        method.call(**options)
      end
      cancel(nights.first)
      expect(pass_item(nights.first, order)).to have_attributes(status: "skipped",
        last_error: Passes::NightRefunds::COVERED_MESSAGE)
      expect(order.reload.refunds.succeeded.sum(:amount_cents)).to eq(parent_of(order).price_share_cents)
      expect(pass_refunds(order)).to be_empty
    end
  end

  describe "ledger allocation (H5)" do
    it "books a 100% promo pass's share as buyer fee only, never as unfunded organizer fee or proceeds" do
      pass_event.update!(fee_policy: :split_fees, buyer_fee_percent: 50)
      create(:promo_code, event: pass_event, code: "FREEPASS", discount_type: "percentage", discount_value: 100)
      order = complete(checkout([{ ticket_type_id: pass_tt.id, quantity: 1 }], promo_code: "FREEPASS"))
      line = order.order_items.sole
      expect(line).to have_attributes(discount_cents: line.subtotal_cents)
      expect(line.fee_cents).to be_positive
      expect(line.organizer_fee_cents).to be_positive

      cancel(nights.first)
      item = pass_refunds(order).sole.refund_items.sole
      expect(item).to have_attributes(organizer_proceeds_cents: 0, organizer_fee_cents: 0, tax_cents: 0,
        fee_cents: line.fee_cents / 3)
    end

    it "keeps every component within what the buyer funded and never puts a cent on a zero component" do
      taxed = OrderItem.new(subtotal_cents: 1000, discount_cents: 0, organizer_fee_cents: 150, fee_cents: 0, tax_cents: 75,
        organizer_proceeds_cents: 850)
      # The old allocator hands remainder cents out by position.
      expect(Commerce::MoneyAllocator.call(7, [850, 0, 150, 75])[1]).to eq(1)
      allocation = Commerce::LineLedger.allocate(taxed, 7)
      expect(allocation[1]).to eq(0)
      expect(allocation.sum).to eq(7)

      scoped = OrderItem.new(subtotal_cents: 4000, discount_cents: 1500, organizer_fee_cents: 300, fee_cents: 200,
        tax_cents: 0, organizer_proceeds_cents: 2200)
      expect(Commerce::LineLedger.funded(scoped)).to eq([2200, 200, 300, 0])
      full = Commerce::LineLedger.allocate(scoped, 2700)
      expect(full).to eq([2200, 200, 300, 0])
      expect { Commerce::LineLedger.allocate(scoped, 2701) }.to raise_error(Commerce::BoundedAllocator::OutOfBounds)
    end
  end

  it "keeps pass items away from the previous release's job during a rolling deploy (H6)" do
    load_base_job = lambda do
      next if defined?(BaseEventCancellationRefundJob709ce460)

      source = Rails.root.join("spec/support/legacy_709ce460/event_cancellation_refund_job.rb.txt").read
      Object.class_eval(source.sub("class EventCancellationRefundJob ", "class BaseEventCancellationRefundJob709ce460 "),
        "event_cancellation_refund_job@709ce460")
    end
    load_base_job.call
    order = buy_pass
    EventLifecycle.call(event: nights.first, action: :cancel, actor: owner, reason: "Gym closed")
    run = nights.first.reload.event_cancellation_refund_run
    item = pass_item(nights.first, order)
    expect(item).to be_pending

    BaseEventCancellationRefundJob709ce460.new.perform(run.id)
    expect(stripe_refunds).to be_empty
    expect(order.reload.refunds).to be_empty
    expect(item.reload).to have_attributes(status: "pending", amount_cents: parent_of(order).price_share_cents / 3)

    EventCancellationRefundJob.perform_now(run.id)
    expect(stripe_refunds).to eq([parent_of(order).price_share_cents / 3])
  end

  describe "night basis fixed at purchase" do
    let(:bonus) do
      create(:event, :published, organizer_profile: profile, organization: org, title: "Bonus Night",
        max_capacity: 50, starts_at: 6.days.from_now, ends_at: 6.days.from_now + 3.hours)
    end

    it "treats a night added after purchase as a bonus and keeps the remainder over the original nights" do
      early = buy_pass(email: "early@example.com")
      TicketTypeIncludedEvent.create!(ticket_type: pass_tt, included_event: bonus, position: 3)
      Passes::SyncPassHolders.call(ticket_type: pass_tt.reload, actor: owner)
      late = buy_pass(email: "late@example.com")
      early_parent = parent_of(early)
      late_parent = parent_of(late)
      expect(early_parent.reload.pass_night_event_ids).to eq(nights.map(&:id).sort)
      expect(early_parent.child_tickets.count).to eq(4)
      expect(late_parent.pass_night_event_ids).to eq((nights.map(&:id) + [bonus.id]).sort)

      cancel(bonus)
      expect(pass_refunds(early)).to be_empty
      expect(pass_refunds(late).sole.amount_cents).to eq(late_parent.price_share_cents / 4)

      nights.each { |night| cancel(night) }
      expect(pass_refunds(early).sum(&:amount_cents)).to eq(early_parent.price_share_cents)
      expect(pass_refunds(early).map(&:amount_cents).first(2)).to eq([early_parent.price_share_cents / 3] * 2)
      expect(pass_refunds(late).sum(&:amount_cents)).to eq(late_parent.price_share_cents)
    end
  end

  it "refuses a paused pass even when an access code unlocks it" do
    pass_tt.update!(visibility: "hidden")
    access = build(:promo_code, event: pass_event, code: "ALUMNI", kind: "access", discount_value: 0)
    access.promo_code_ticket_types.build(ticket_type: pass_tt)
    access.save!
    expect(checkout([{ ticket_type_id: pass_tt.id, quantity: 1 }], promo_code: "ALUMNI").order).to be_persisted

    cancel(nights.first)
    expect(pass_tt.reload).to be_sales_paused
    expect { checkout([{ ticket_type_id: pass_tt.id, quantity: 1 }], email: "coded@example.com", promo_code: "ALUMNI") }
      .to raise_error(Commerce::OrderCreator::SalesClosed, /not currently on sale/)
  end

  describe "round 3 (CodeRabbit on 1284a420)" do
    it "plans the share again when a custom refund lowers the balance between planning and reservation" do
      pass_tt.update!(price_cents: 5500)
      order = buy_pass
      price = parent_of(order).price_share_cents
      planned = price / 3
      allow(Commerce::RefundCreator).to receive(:call).and_wrap_original do |method, **options|
        if options[:pass_night] && !order.refunds.exists?(idempotency_key: "custom-between")
          # Only the custom refund lands in the gap; its own wake-up would
          # otherwise run the job inline here.
          allow(EventCancellationRefundItem).to receive(:resume_runs_for_order!)
          method.call(order: order.reload, amount_cents: price - 1000, reason: "goodwill", requested_by: owner,
            organizer_initiated: true, preserve_tickets: true, idempotency_key: "custom-between")
          allow(EventCancellationRefundItem).to receive(:resume_runs_for_order!).and_call_original
        end
        method.call(**options)
      end
      cancel(nights.first)

      item = pass_item(nights.first, order)
      expect(planned).to be > 1000
      expect(item).to have_attributes(status: "refunded", amount_cents: 1000)
      expect(pass_refunds(order).sole.amount_cents).to eq(1000)
      expect(order.reload.refunds.succeeded.sum(:amount_cents)).to eq(price)
    end

    it "previews and stores only what the pass line can still refund" do
      single = create(:ticket_type, event: pass_event, name: "Opening Night", price_cents: 6000, quantity_available: 50)
      order = complete(checkout([{ ticket_type_id: pass_tt.id, quantity: 1 }, { ticket_type_id: single.id, quantity: 1 }]))
      Commerce::RefundCreator.call(order: order, amount_cents: 5000, reason: "goodwill", requested_by: owner,
        organizer_initiated: true, preserve_tickets: true, idempotency_key: "custom-preview")
      left_on_line = Commerce::LineLedger.capacity(order.order_items.find_by!(ticket_type: pass_tt))
      expect(left_on_line).to be < parent_of(order).price_share_cents / 3

      expect(EventCancellationRefunds.preview(nights.first).dig(:pass, :total_cents)).to eq(left_on_line)
      EventLifecycle.call(event: nights.first, action: :cancel, actor: owner, reason: "Gym closed")
      item = pass_item(nights.first, order)
      expect(item.amount_cents).to eq(left_on_line)
      expect(item.pass_ticket_shares.values.sum).to eq(parent_of(order).price_share_cents / 3)
    end

    it "keeps a pending whole-pass refund actionable in the reconciliation queue without counting the share twice" do
      order = buy_pass
      allow(StripeService).to receive(:refund_payment).and_return(
        OpenStruct.new(id: "re_whole_queue", status: "pending", amount: parent_of(order).price_share_cents, currency: "usd"))
      whole = Commerce::RefundCreator.call(order: order, tickets: [parent_of(order)], reason: "requested_by_customer",
        requested_by: owner, idempotency_key: "whole-queue")
      EventLifecycle.call(event: nights.first, action: :cancel, actor: owner, reason: "Gym closed")
      expect(pass_item(nights.first, order)).to be_waiting_on_pending_refund

      entries = RefundReconciliationQueue.new(event_id: pass_event.id).entries
      refund_row = entries.find { |entry| entry[:type] == "refund" }
      night_row = entries.find { |entry| entry[:type] == "cancellation" }
      expect(refund_row).to include(id: whole.id, status: "pending", amount_cents: whole.amount_cents)
      expect(night_row).to include(status: "waiting_on_pending_refund", amount_cents: 0)
      expect(entries.sum { |entry| entry[:amount_cents] }).to eq(whole.amount_cents)
    end
  end

  describe "round 4 (Gemini on 3e5a6228)" do
    let(:admin) { create(:user, :admin) }

    def fail_first_stripe_refund
      calls = 0
      allow(StripeService).to receive(:refund_payment) do |_pi, amount_cents:, **|
        calls += 1
        raise Stripe::InvalidRequestError.new("Card closed", nil) if calls == 1

        stripe_refunds << amount_cents
        OpenStruct.new(id: "re_retry_#{SecureRandom.hex(6)}", status: "succeeded", amount: amount_cents, currency: "usd")
      end
    end

    def retry_item(item)
      perform_enqueued_jobs(only: EventCancellationRefundJob) do
        RefundReconciliationActions.call(type: "cancellation", id: item.id, action: "retry", actor: admin)
      end
    end

    it "drops a superseded failed pass-night attempt from the queue and refuses a generic retry of it (H1)" do
      fail_first_stripe_refund
      order = buy_pass
      share = parent_of(order).price_share_cents / 3
      cancel(nights.first)
      item = pass_item(nights.first, order)
      failed = order.reload.refunds.failed.sole
      expect(item).to be_failed
      expect(failed.pass_night_shares).to eq(parent_of(order).id => share)

      retry_item(item)
      expect(item.reload).to be_refunded
      expect(order.reload.refunds.succeeded.sum(:amount_cents)).to eq(share)
      expect(RefundReconciliationQueue.new(event_id: pass_event.id).entries).to be_empty
      expect(RefundReconciliationQueue.outstanding_for_event?(pass_event)).to be(false)

      expect do
        RefundReconciliationActions.call(type: "refund", id: failed.id, action: "retry", actor: admin)
      end.to raise_error(RefundReconciliationActions::ActionError, /Retry it from the cancellation item/)
      expect(stripe_refunds).to eq([share])
      expect(order.reload.refunds.count).to eq(2)
    end

    it "keeps an ordinary refund off the funded balance a pending night share needs on its line (M2)" do
      pass_event.update!(fee_policy: :split_fees, buyer_fee_percent: 50)
      promo = build(:promo_code, event: pass_event, code: "PASSFREE", discount_type: "percentage", discount_value: 100)
      promo.promo_code_ticket_types.build(ticket_type: pass_tt)
      promo.save!
      single = create(:ticket_type, event: pass_event, name: "Opening Night", price_cents: 6000, quantity_available: 10)
      order = complete(checkout([{ ticket_type_id: pass_tt.id, quantity: 1 }, { ticket_type_id: single.id, quantity: 1 }],
        promo_code: "PASSFREE"))
      pass_line = order.order_items.find_by!(ticket_type: pass_tt)
      expect(Commerce::LineLedger.funded(pass_line)).to eq([0, pass_line.fee_cents, 0, 0])
      expect(pass_line.organizer_fee_cents).to be_positive

      allow(StripeService).to receive(:refund_payment) do |_pi, amount_cents:, **|
        status = stripe_refunds.empty? ? "pending" : "succeeded"
        stripe_refunds << amount_cents
        OpenStruct.new(id: "re_m2_#{stripe_refunds.size}", status: status, amount: amount_cents, currency: "usd")
      end
      cancel(nights.first)
      night = pass_refunds(order).sole
      expect(night).to be_pending
      share = night.amount_cents

      custom = Commerce::RefundCreator.call(order: order.reload, amount_cents: 500, reason: "goodwill", requested_by: owner,
        organizer_initiated: true, preserve_tickets: true, idempotency_key: "custom-m2")
      expect(custom).to be_succeeded
      on_pass_line = custom.refund_items.find_by(order_item: pass_line)
      expect(on_pass_line.amount_cents).to eq(pass_line.fee_cents - share)
      expect(on_pass_line).to have_attributes(organizer_fee_cents: 0, organizer_proceeds_cents: 0)

      settled = Commerce::RefundCreator.reconcile_refund!(refund: night.reload, identity_verified: true,
        provider_refund: OpenStruct.new(id: "re_m2_1", status: "succeeded", amount: share, currency: "usd"))
      expect(settled).to be_succeeded
      expect(settled.refund_items.sole).to have_attributes(order_item_id: pass_line.id, fee_cents: share, organizer_fee_cents: 0)
      expect(Commerce::LineLedger.capacity(pass_line)).to eq(0)
    end

    def pending_custom(order, cents, key)
      allow(StripeService).to receive(:refund_payment).and_return(
        OpenStruct.new(id: "re_#{key}", status: "pending", amount: cents, currency: "usd"))
      Commerce::RefundCreator.call(order: order.reload, amount_cents: cents, reason: "goodwill", requested_by: owner,
        organizer_initiated: true, preserve_tickets: true, idempotency_key: key)
    end

    def queue_rows
      RefundReconciliationQueue.new(event_id: pass_event.id).entries
    end

    it "shows the night row at its capped amount after an earlier custom refund (L4)" do
      order = buy_pass
      price = parent_of(order).price_share_cents
      Commerce::RefundCreator.call(order: order, amount_cents: price - 1000, reason: "goodwill", requested_by: owner,
        organizer_initiated: true, preserve_tickets: true, idempotency_key: "custom-earlier")
      pending = pending_custom(order, 500, "custom-pending-l4")
      EventLifecycle.call(event: nights.first, action: :cancel, actor: owner, reason: "Gym closed")
      expect(pass_item(nights.first, order)).to be_waiting_on_pending_refund

      night_row = queue_rows.find { |entry| entry[:type] == "cancellation" }
      refund_row = queue_rows.find { |entry| entry[:type] == "refund" }
      expect(refund_row).to include(id: pending.id, amount_cents: 500)
      expect(night_row[:amount_cents]).to eq(500)
      expect(queue_rows.sum { |entry| entry[:amount_cents] }).to eq(1000)
    end

    it "adds a pending partial refund and the night share without undercounting either (L4)" do
      order = buy_pass
      share = parent_of(order).price_share_cents / 3
      pending_custom(order, 500, "custom-pending-only")
      EventLifecycle.call(event: nights.first, action: :cancel, actor: owner, reason: "Gym closed")

      expect(queue_rows.find { |entry| entry[:type] == "cancellation" }[:amount_cents]).to eq(share)
      expect(queue_rows.sum { |entry| entry[:amount_cents] }).to eq(share + 500)
    end

    it "does the same for an ordinary single-night order's superseded failed attempt" do
      fail_first_stripe_refund
      night_tt = create(:ticket_type, event: nights.second, name: "Night 2 GA", price_cents: 2000, quantity_available: 10)
      checkout = Commerce::OrderCreator.call(event: nights.second, line_items: [{ ticket_type_id: night_tt.id, quantity: 1 }],
        buyer_email: "single@example.com", buyer_name: "Single", payment_required: true)
      order = complete(checkout)
      cancel(nights.second)
      item = nights.second.reload.event_cancellation_refund_run.items.find_by!(order: order)
      failed = order.reload.refunds.failed.sole
      expect(item).to be_failed

      retry_item(item)
      expect(item.reload).to be_refunded
      expect(RefundReconciliationQueue.outstanding_for_event?(nights.second)).to be(false)
      expect do
        RefundReconciliationActions.call(type: "refund", id: failed.id, action: "retry", actor: admin)
      end.to raise_error(RefundReconciliationActions::ActionError, /Retry it from the cancellation item/)
      expect(stripe_refunds).to eq([order.total_cents])
    end
  end

  describe "round 5 (CodeRabbit on 9abad73d)" do
    let(:bonus) do
      create(:event, :published, organizer_profile: profile, organization: org, title: "Bonus Night",
        max_capacity: 50, starts_at: 6.days.from_now, ends_at: 6.days.from_now + 3.hours)
    end

    # A pass the previous release sold during the deploy overlap: no basis.
    def legacy_pass
      order = buy_pass
      parent_of(order).update_columns(pass_night_event_ids: nil)
      order
    end

    it "records a legacy pass's basis before a bonus night is synced, so the share keeps the original count" do
      order = legacy_pass
      price = parent_of(order).price_share_cents
      TicketTypeIncludedEvent.create!(ticket_type: pass_tt, included_event: bonus, position: 3)
      Passes::SyncPassHolders.call(ticket_type: pass_tt.reload, actor: owner)
      expect(parent_of(order).reload.pass_night_event_ids).to eq(nights.map(&:id).sort)
      expect(parent_of(order).child_tickets.count).to eq(4)

      cancel(nights.first)
      expect(pass_refunds(order).sole.amount_cents).to eq(price / 3)
    end

    it "keeps a legacy pass's bonus night out of its share even when nothing recorded the basis" do
      order = legacy_pass
      parent = parent_of(order)
      price = parent.price_share_cents
      # The previous release's sync added the bonus night without a basis.
      travel_to(1.minute.from_now) do
        Ticket.create!(order: order, event: bonus, ticket_type: pass_tt, parent_ticket: parent, qr_code: SecureRandom.uuid,
          attendee_name: parent.attendee_name, attendee_email: parent.attendee_email)
      end
      expect(parent.reload.pass_night_event_ids).to be_nil
      expect(Passes::NightRefunds.basis_event_ids(parent.reload)).to eq(nights.map(&:id).sort)

      cancel(bonus)
      expect(pass_refunds(order)).to be_empty
      cancel(nights.first)
      expect(pass_refunds(order).sole.amount_cents).to eq(price / 3)
    end

    it "leaves a legacy pass without a bonus night unchanged" do
      order = legacy_pass
      cancel(nights.first)
      expect(pass_refunds(order).sole.amount_cents).to eq(parent_of(order).price_share_cents / 3)
    end

    it "keeps an open dispute's row next to a pass night's share without counting the overlap twice" do
      order = buy_pass
      price = parent_of(order).price_share_cents
      Dispute.create!(order: order, payment: order.payments.first, provider: "stripe", status: :open,
        provider_dispute_id: "dp_open_queue", amount_cents: price - 1000, currency: "usd", opened_at: Time.current)
      EventLifecycle.call(event: nights.first, action: :cancel, actor: owner, reason: "Gym closed")
      expect(pass_item(nights.first, order)).to be_waiting_on_dispute

      rows = RefundReconciliationQueue.new(event_id: pass_event.id).entries
      expect(rows.find { |row| row[:type] == "dispute" }).to include(amount_cents: price - 1000)
      expect(rows.find { |row| row[:type] == "cancellation" }[:amount_cents]).to eq(1000)
      expect(rows.sum { |row| row[:amount_cents] }).to eq(price)
    end

    it "gives a generic pause reason to a member who cannot see the cancelled night" do
      buy_pass
      cancel(nights.first)
      # Box office staff see only the events they are assigned to.
      marketer = create(:user)
      create(:organization_membership, organization: org, user: marketer, role: :box_office)
      create(:event_staff_assignment, organization: org, event: pass_event, user: marketer, role: :manager)

      get "/api/v1/organizer/events/#{pass_event.id}", headers: auth_headers(marketer).merge("X-Organization-Id" => org.id.to_s)
      expect(response).to have_http_status(:ok)
      reason = response.parsed_body.fetch("ticket_types").find { |type| type["id"] == pass_tt.id }["sales_pause_reason"]
      expect(reason).to eq(Passes::NightRefunds::GENERIC_PAUSE_REASON)
      expect(response.body).not_to include("Night 1")

      get "/api/v1/organizer/events/#{pass_event.id}", headers: auth_headers(owner).merge("X-Organization-Id" => org.id.to_s)
      expect(response.parsed_body.fetch("ticket_types").find { |type| type["id"] == pass_tt.id }["sales_pause_reason"])
        .to include("Night 1")
    end

    it "keeps the cancelled night's title from a scoped member after that night leaves the pass" do
      cancel(nights.first)
      pass_tt.ticket_type_included_events.find_by!(included_event: nights.first).destroy!
      member = create(:user)
      create(:organization_membership, organization: org, user: member, role: :box_office)
      ([pass_event] + nights.drop(1)).each do |event|
        create(:event_staff_assignment, organization: org, event: event, user: member, role: :manager)
      end

      get "/api/v1/organizer/events/#{pass_event.id}", headers: auth_headers(member).merge("X-Organization-Id" => org.id.to_s)
      expect(response).to have_http_status(:ok)
      reason = response.parsed_body.fetch("ticket_types").find { |type| type["id"] == pass_tt.id }["sales_pause_reason"]
      expect(reason).to eq(Passes::NightRefunds::GENERIC_PAUSE_REASON)
      expect(response.body).not_to include(nights.first.title)
    end

    it "answers a second concurrent manual card return with a conflict and leaves the recorded item alone" do
      order = buy_pass
      order.update_columns(payment_method: "door_card", created_at: 1.hour.ago)
      Payment.where(order_id: order.id).update_all(provider: "square", provider_payment_id: "sq_#{order.id}")
      cancel(nights.first)
      item = pass_item(nights.first, order)
      expect(item).to be_needs_manual
      admin = create(:user, :admin)
      allow_any_instance_of(EventCancellationRefundItem).to receive(:with_lock).and_wrap_original do |method, *args, &block|
        # The first request committed in between: the item is already refunded.
        EventCancellationRefundItem.where(id: method.receiver.id).update_all(status: EventCancellationRefundItem.statuses[:refunded])
        method.call(*args, &block)
      end

      post "/api/v1/admin/events/#{nights.first.id}/cancellation_refunds/#{order.id}/mark_card_refunded",
        headers: auth_headers(admin), params: { reference: "SQ-1", returned_at: Time.current.iso8601 }
      expect(response).to have_http_status(:conflict)
      # The simulated first request shares this test's transaction, which the
      # conflict rolls back; what matters is that this one wrote nothing:
      # no second return and no "skipped" overwrite.
      expect(item.reload).not_to be_skipped
      expect(order.reload.refunds).to be_empty
    end

    it "loads each order's refunds once for all of its passes in the preview" do
      refunds_selects = lambda do |quantity|
        order = complete(checkout([{ ticket_type_id: pass_tt.id, quantity: quantity }], email: "q#{quantity}@example.com"))
        selects = []
        subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _start, _finish, _id, payload|
          selects << payload[:sql] if payload[:sql].to_s.match?(/\ASELECT .* FROM "refunds"/m)
        end
        Passes::NightRefunds.preview(nights.first)
        ActiveSupport::Notifications.unsubscribe(subscriber)
        Refund.where(order: order).delete_all
        order.tickets.update_all(status: Ticket.statuses[:cancelled])
        selects.length
      end
      expect(refunds_selects.call(3)).to eq(refunds_selects.call(1))
    end
  end
end
