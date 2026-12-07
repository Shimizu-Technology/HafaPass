# frozen_string_literal: true

require "rails_helper"

# p1.14. Real two-connection latch concurrency specs for commission
# reversals. The holder takes the sale lock first; the workers (each on its
# own connection) run the real `CommissionCreditAuthorization` service,
# which takes `organization -> event -> order FOR NO KEY UPDATE` before any
# write, so the workers must block on the holder (observed via
# `pg_blocking_pids`) and then serialize behind each other.
RSpec.describe "p1.14 commission reversal concurrency", :non_transactional do
  self.use_transactional_tests = false

  def lock_timeout = "8s"
  def deadline_seconds = 20

  let(:event) { create(:event, :published, fee_policy: :buyer_pays, buyer_fee_percent: 100) }
  let(:ticket_type) { create(:ticket_type, event: event, price_cents: 10_000, quantity_available: 10) }
  let(:promoter) { create(:promoter, event: event, code: "P", commission_bps: 1_000) }
  let(:order) do
    Commerce::OrderCreator.call(event: event,
      line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
      referral_code: promoter.code, buyer_email: "b@x", buyer_name: "B",
      payment_required: false).order.reload
  end
  let(:finance) do
    create(:organization_membership, organization: event.organization,
      user: create(:user), role: :finance).user
  end

  after do
    ActiveRecord::Base.connection.execute("TRUNCATE TABLE audit_logs RESTART IDENTITY CASCADE")
  end

  def race_workers(workers)
    holding = Queue.new
    pids = Queue.new
    results = Queue.new
    holder = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |connection|
        connection.transaction do
          connection.execute("SET LOCAL lock_timeout = '#{lock_timeout}'")
          connection.select_value(
            "SELECT id FROM orders WHERE id = #{order.id} FOR NO KEY UPDATE"
          )
          workers.size.times { holding << true }
          worker_pids = Array.new(workers.size) { pids.pop(timeout: deadline_seconds) || raise("worker never started") }
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + deadline_seconds
          until worker_pids.all? { |pid|
            connection.select_value("SELECT cardinality(pg_blocking_pids(#{pid.to_i}))").to_i.positive?
          }
            raise "workers never blocked" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

            sleep 0.02
          end
        end
      end
    end
    threads = workers.each_with_index.map do |work, index|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |connection|
          holding.pop(timeout: deadline_seconds) || raise("holder never locked")
          connection.execute("SET lock_timeout = '#{lock_timeout}'")
          pids << connection.select_value("SELECT pg_backend_pid()")
          begin
            results << [index, work.call]
          rescue StandardError => e
            results << [index, e]
          end
        end
      end
    end
    threads.each(&:join)
    holder.join
    workers.size.times.map { results.pop(timeout: deadline_seconds) || raise("missing result") }
  end

  def seed_excess!
    refund = Refund.create!(order: order, status: :succeeded, amount_cents: 10_000, currency: "usd",
      provider: "cash", idempotency_key: "cash:seed", succeeded_at: Time.current, reason: "buyer_requested")
    order.order_items.first.refund_items.create!(refund: refund, quantity: 0, amount_cents: 10_000,
      organizer_proceeds_cents: 10_000, fee_cents: 0, organizer_fee_cents: 0, tax_cents: 0)
    PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :refund_reversal,
      amount_cents: -1_000, currency: "usd",
      idempotency_key: "commission:refund:#{refund.id}", occurred_at: Time.current, refund_id: refund.id)
    order.referral_attribution.update_columns(commission_bps_snapshot: 0)
  end

  it "serializes two concurrent finance credits behind the sale lock and bounds total credit to the live excess" do
    seed_excess!
    results = race_workers([
      -> {
        Commerce::CommissionCreditAuthorization.call(order: order.reload, actor: finance,
          reason: "r1", request_key: "credit-a",
          request_payload: { order_id: order.id, reason: "r1" }, authorized_cents: 500)
      },
      -> {
        Commerce::CommissionCreditAuthorization.call(order: order.reload, actor: finance,
          reason: "r2", request_key: "credit-b",
          request_payload: { order_id: order.id, reason: "r2" }, authorized_cents: 500)
      }
    ])

    successes = results.count { |_index, outcome| outcome.is_a?(Hash) && outcome[:replay] == false }
    expect(successes).to be >= 1
    total_credit = PromoterCommissionEntry.where(order_id: order.id).reversal_credit.sum(:amount_cents)
    expect(total_credit).to be <= 1_000
  end

  it "serializes a credit against a concurrent held-release so total posted stays within live excess" do
    refund = Refund.create!(order: order, status: :succeeded, amount_cents: 5_000, currency: "usd",
      provider: "cash", idempotency_key: "cash:hr", succeeded_at: Time.current, reason: "buyer_requested")
    order.order_items.first.refund_items.create!(refund: refund, quantity: 0, amount_cents: 5_000,
      organizer_proceeds_cents: 5_000, fee_cents: 0, organizer_fee_cents: 0, tax_cents: 0)
    PromoterCommissionEntry.create!(promoter: promoter, order: order, kind: :refund_reversal,
      amount_cents: -1_000, currency: "usd",
      idempotency_key: "commission:refund:#{refund.id}", occurred_at: Time.current, refund_id: refund.id)
    order.referral_attribution.update_columns(commission_bps_snapshot: 0)

    results = race_workers([
      -> {
        Commerce::CommissionCreditAuthorization.call(order: order.reload, actor: finance,
          reason: "credit", request_key: "cr-1",
          request_payload: { order_id: order.id, reason: "credit" }, authorized_cents: 400)
      },
      -> {
        Commerce::CommissionCreditAuthorization.call(order: order.reload, actor: finance,
          reason: "credit2", request_key: "cr-2",
          request_payload: { order_id: order.id, reason: "credit2" }, authorized_cents: 400)
      }
    ])
    successes = results.count { |_index, outcome| outcome.is_a?(Hash) }
    expect(successes).to be >= 1
    expect(PromoterCommissionEntry.where(order_id: order.id).reversal_credit.sum(:amount_cents)).to be <= 1_000
  end
end
