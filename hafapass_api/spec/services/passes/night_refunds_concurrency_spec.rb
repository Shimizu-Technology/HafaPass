# frozen_string_literal: true

require "rails_helper"
require "ostruct"

# Pro-rated pass refunds on real PostgreSQL connections (docs/LOCKING.md).
# Two cancelled nights of one pass, and a cancelled night against the buyer's
# own refund of the pass, must never return more than the pass price.
RSpec.describe "Pass night refund concurrency", :non_transactional do
  self.use_transactional_tests = false

  DEADLINE = 15

  def clean_test_data
    unless Rails.env.test? && ActiveRecord::Base.connection_db_config.database.end_with?("_test")
      raise "Isolated test database required"
    end

    ActiveRecord::Base.connection.execute(<<~SQL)
      TRUNCATE TABLE audit_logs, audit_write_failures, organizations, users, organizer_profiles, events, site_settings,
        webhook_events, checkout_attempts
      RESTART IDENTITY CASCADE
    SQL
  end

  before do
    clean_test_data
    allow(EmailService).to receive(:send_ticket_transfer_async)
    allow(EmailService).to receive(:send_order_confirmation_async)
    allow(EmailService).to receive(:send_refund_notification_async)
    allow(StripeService).to receive(:payment_enabled?).and_return(true)
    allow(StripeService).to receive(:verify_payment_context!).and_return(true)
    allow(StripeService).to receive(:create_payment_intent) do |order, **|
      OpenStruct.new(id: "pi_race_#{order.id}", client_secret: "cs_race_#{order.id}",
        allowed_payment_method_types: ["card"], payment_method_types: ["card"])
    end
    allow(StripeService).to receive(:refund_payment) do |_pi, amount_cents:, **|
      OpenStruct.new(id: "re_race_#{SecureRandom.hex(6)}", status: "succeeded", amount: amount_cents, currency: "usd")
    end
    allow(StripeProcessingFees).to receive(:require_adjustment_review!)
  end

  after do
    clean_test_data
    expect(ActiveRecord::Base.connection_pool.stat[:busy]).to be <= 1
  end

  def setup_pass(nights_count:, price_cents: 5001, admissions: 1)
    owner = create(:user)
    profile = create(:organizer_profile, user: owner)
    org = profile.organization
    pass_event = create(:event, :published, organizer_profile: profile, organization: org, title: "Race Pass",
      max_capacity: 100, starts_at: 2.days.from_now, ends_at: 10.days.from_now)
    nights = (1..nights_count).map do |number|
      create(:event, :published, organizer_profile: profile, organization: org, title: "Night #{number}",
        max_capacity: 50, starts_at: (number + 1).days.from_now, ends_at: (number + 1).days.from_now + 3.hours)
    end
    ticket_type = create(:ticket_type, event: pass_event, name: "Race Pass", price_cents: price_cents, quantity_available: 20, admissions_per_night: admissions)
    nights.each_with_index do |night, index|
      TicketTypeIncludedEvent.create!(ticket_type: ticket_type, included_event: night, position: index)
    end
    checkout = Commerce::OrderCreator.call(event: pass_event, line_items: [{ ticket_type_id: ticket_type.id, quantity: 1 }],
      buyer_email: "race@example.com", buyer_name: "Race Fan", payment_required: true)
    Commerce::OrderLifecycle.complete!(checkout.order, payment: checkout.payment,
      provider_amount_cents: checkout.payment.amount_cents, provider_currency: checkout.payment.currency)
    order = checkout.order.reload
    { owner: owner, org: org, nights: nights, order: order, parent: order.tickets.find_by!(parent_ticket_id: nil) }
  end

  def cancel(night, owner)
    EventLifecycle.call(event: Event.find(night.id), action: :cancel, actor: User.find(owner.id), reason: "Gym closed")
  end

  # Runs holder_work inside a transaction that first takes the organization
  # with holder_lock, waits until the worker's connection is blocked behind it,
  # then finishes holder_work and commits. Returns both outcomes.
  def race(org:, holder_lock:, holder_work:, worker_work:, holder_actor: nil)
    holding = Queue.new
    worker_pid = Queue.new
    results = Queue.new
    holder = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |connection|
        connection.transaction do
          connection.execute("SET LOCAL lock_timeout = '8s'")
          User.find(holder_actor.id).lock!("FOR NO KEY UPDATE") if holder_actor
          connection.select_value("SELECT id FROM organizations WHERE id = #{org.id.to_i} #{holder_lock}")
          holding << true
          pid = worker_pid.pop(timeout: DEADLINE) || raise("worker never started")
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + DEADLINE
          until connection.select_value("SELECT cardinality(pg_blocking_pids(#{pid.to_i}))").to_i.positive?
            raise "worker never blocked" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

            sleep 0.02
          end
          results << [:holder, holder_work.call]
        end
      end
    rescue StandardError => error
      results << [:holder, error]
    ensure
      ActiveRecord::Base.connection_pool.release_connection
    end
    worker = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do |connection|
        worker_pid << connection.select_value("SELECT pg_backend_pid()")
        holding.pop(timeout: DEADLINE) || raise("holder never locked the organization")
        connection.execute("SET lock_timeout = '8s'")
        begin
          results << [:worker, worker_work.call]
        ensure
          connection.execute("RESET lock_timeout")
        end
      end
    rescue StandardError => error
      results << [:worker, error]
    ensure
      ActiveRecord::Base.connection_pool.release_connection
    end
    [holder, worker].each { |thread| thread.join(DEADLINE * 2) }
    Array.new(2) { results.pop(timeout: 1) }.compact.to_h
  ensure
    [holder, worker].compact.each do |thread|
      thread.kill if thread.alive?
      thread.join(5)
    end
  end

  def returned(order)
    Refund.where(order_id: order.id, status: [:pending, :succeeded]).sum(:amount_cents)
  end

  it "returns the whole pass exactly once when its two nights are cancelled at the same time" do
    data = setup_pass(nights_count: 2)
    price = data[:parent].price_share_cents
    first, second = data[:nights]

    # The first cancellation holds the organization (FOR UPDATE, as
    # EventLifecycle does) while the second waits for it.
    outcome = race(org: data[:org], holder_lock: "FOR UPDATE",
      holder_work: -> { cancel(first, data[:owner]) && :cancelled },
      worker_work: -> { cancel(second, data[:owner]) && :cancelled })
    expect(outcome).to eq(holder: :cancelled, worker: :cancelled)

    shares = [first, second].map { |night| Event.find(night.id).event_cancellation_refund_run.pass_items.sole.pass_ticket_shares.values.sole }
    expect(shares).to eq([price / 2, price - (price / 2)])

    # Both runs' jobs reserve their refunds at the same time.
    runs = [first, second].map { |night| Event.find(night.id).event_cancellation_refund_run.id }
    threads = runs.map do |run_id|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection { EventCancellationRefundJob.perform_now(run_id) }
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end
    end
    threads.each { |thread| thread.join(DEADLINE * 2) }
    # Whichever reserved second waited for the first; the first's success
    # resumes it (Refund#resume_event_cancellation_refunds).
    runs.each { |run_id| EventCancellationRefundJob.perform_now(run_id) }

    order = data[:order]
    expect(Refund.where(order_id: order.id).pluck(:status).uniq).to eq(["succeeded"])
    expect(returned(order)).to eq(price)
    expect(order.reload).to be_refunded
    expect(EventCancellationRefundItem.where(order_id: order.id).pluck(:status)).to all(eq("refunded"))
  end

  it "skips the night's share when the buyer's whole-pass refund commits first" do
    data = setup_pass(nights_count: 3)
    price = data[:parent].price_share_cents
    cancel(data[:nights].first, data[:owner])
    run = Event.find(data[:nights].first.id).event_cancellation_refund_run

    outcome = race(org: data[:org], holder_lock: "FOR NO KEY UPDATE",
      holder_work: lambda {
        Commerce::RefundCreator.call(order: Order.find(data[:order].id), tickets: [Ticket.find(data[:parent].id)],
          reason: "requested_by_customer", requested_by: User.find(data[:owner].id), idempotency_key: "buyer-pass-refund")
      },
      worker_work: -> { EventCancellationRefundJob.perform_now(run.id); :ran })

    expect(outcome[:holder]).to be_a(Refund).and(be_succeeded)
    expect(outcome[:worker]).not_to be_a(StandardError)
    expect(returned(data[:order])).to eq(price)
    expect(run.pass_items.sole.reload).to have_attributes(status: "skipped")
    expect(Refund.where(order_id: data[:order].id, reason: Passes::NightRefunds::REASON)).to be_empty
  end

  it "returns only the rest of the pass when the night's share commits before the buyer's refund" do
    data = setup_pass(nights_count: 3)
    price = data[:parent].price_share_cents
    cancel(data[:nights].first, data[:owner])
    run = Event.find(data[:nights].first.id).event_cancellation_refund_run

    # The job's own locks are taken inside the holder's transaction.
    outcome = race(org: data[:org], holder_lock: "FOR UPDATE",
      holder_work: -> { EventCancellationRefundJob.new.perform(run.id); :ran },
      worker_work: lambda {
        Commerce::RefundCreator.call(order: Order.find(data[:order].id), tickets: [Ticket.find(data[:parent].id)],
          reason: "requested_by_customer", requested_by: User.find(data[:owner].id), idempotency_key: "buyer-pass-refund")
      })

    expect(outcome[:holder]).to eq(:ran)
    expect(outcome[:worker]).to be_a(Refund).and(be_succeeded)
    expect(outcome[:worker].amount_cents).to eq(price - (price / 3))
    expect(returned(data[:order])).to eq(price)
    expect(run.pass_items.sole.reload).to have_attributes(status: "refunded", amount_cents: price / 3)
  end

  context "when a whole-pass transfer races another writer" do
    let(:recipient) { create(:user, email: "recipient@example.com") }
    before { ScanAccessTrackingTestHelper.initialize_cutoff! }

    def pending_pass(nights_count: 2, admissions: 3)
      data = setup_pass(nights_count: nights_count, admissions: admissions)
      data[:parent].ticket_type.update!(pass_transfer_cap: 1)
      data[:parent].update!(holder_user: data[:owner], holder_email: data[:owner].email)
      allow(ClerkIdentity).to receive(:verified_email_addresses).with(recipient.clerk_id).and_return([recipient.email])
      transfer = TicketTransfers::Manager.create!(ticket: data[:parent], recipient_email: recipient.email,
        initiated_by: data[:owner])
      data.merge(transfer: transfer, token: TicketTransferCredential.issue(transfer))
    end

    def accept_pass(data)
      TicketTransfers::Manager.accept!(token: data[:token], user: recipient)
    end

    [true, false].each do |transfer_first|
      it "voids every admission for the cancelled night and refunds the payer when #{transfer_first ? 'transfer' : 'cancellation'} wins" do
        data = pending_pass
        first, second = data[:nights]
        send_pass = -> { accept_pass(data).status }
        cancel_night = -> { cancel(first, data[:owner]); "cancelled" }
        holder, worker = transfer_first ? [send_pass, cancel_night] : [cancel_night, send_pass]

        outcome = race(org: data[:org], holder_lock: transfer_first ? "FOR NO KEY UPDATE" : "FOR UPDATE",
          holder_work: holder, worker_work: worker)
        expect(outcome.values).to contain_exactly("accepted", "cancelled")

        EventCancellationRefundJob.perform_now(first.reload.event_cancellation_refund_run.id)
        order = data[:order].reload
        expect(order.buyer_email).to eq("race@example.com")
        expect(order.refunds.where(reason: Passes::NightRefunds::REASON).sole.amount_cents)
          .to eq(data[:parent].price_share_cents / 2)
        expect(order.tickets.where(event: first).pluck(:holder_user_id, :status))
          .to eq(Array.new(3, [recipient.id, "cancelled"]))
        expect(order.tickets.where(event: second).pluck(:holder_user_id, :status))
          .to eq(Array.new(3, [recipient.id, "issued"]))
      end
    end

    %w[online offline].each do |source|
      [true, false].each do |transfer_first|
        it "serializes #{source} admission and transfer when #{transfer_first ? 'transfer' : 'admission'} wins" do
          data = pending_pass
          night = data[:nights].first
          # Move doors forward after sending the invite. Its signed token is
          # still valid, so acceptance must recheck the event under the lock.
          unless transfer_first
            night.update!(doors_open_at: 1.minute.ago)
            expect { accept_pass(data) }.to raise_error(TicketTransfers::Manager::TransferError, /door opening/)
          end
          scanner = create(:scanner_device, event: night, organization: data[:org], user: data[:owner])
          manifest = Admissions::ManifestBuilder.call(event: scanner.event, actor: data[:owner])
          child = data[:parent].child_tickets.find_by!(event: scanner.event, pass_admission_number: 2)
          scanned_name = child.attendee_name
          input = {
            action_uuid: "pass-#{source}", kind: "admit", source: source, sequence: 1,
            manifest_version: manifest.version, occurred_at: Time.current.iso8601(6),
            ticket_id: child.id, credential_hash: Digest::SHA256.hexdigest(child.scan_credential)
          }
          send_pass = -> { accept_pass(data) }
          # Match reconciler's actor-before-organization lock order in the
          # harness when admission holds the organization first.
          scan = -> {
            Admissions::Reconciler.call(device: scanner, actor: User.find(data[:owner].id), actions: [input]).sole.action
          }
          holder, worker = transfer_first ? [send_pass, scan] : [scan, send_pass]
          outcome = race(org: data[:org], holder_lock: "FOR NO KEY UPDATE",
            holder_work: holder, worker_work: worker, holder_actor: transfer_first ? nil : data[:owner])

          if transfer_first
            expect(outcome[:holder]).to be_accepted
            expected_result = source == "offline" ? "conflict" : "rejected"
            expect(outcome[:worker]).to have_attributes(result: expected_result, reason_code: "credential_revoked")
            if source == "offline"
              expect(outcome[:worker].metadata).to include("offline_conflict" => true)
              expect(outcome[:worker].attendee_snapshot).to include("attendee_name" => scanned_name)
              expect(child.reload.attendee_name).not_to eq(scanned_name)
            end
            expect(child.reload).to be_issued
          else
            expect(outcome[:holder]).to be_result_accepted
            expect(outcome[:worker]).to be_a(TicketTransfers::Manager::TransferError)
            expect(outcome[:worker].message).to include("door opening")
            expect(data[:transfer].reload).to be_pending
            expect(child.reload).to be_checked_in
          end
        end
      end
    end

    [true, false].each do |transfer_first|
      it "serializes an administrative whole-pass refund when #{transfer_first ? 'transfer' : 'refund'} wins" do
        data = pending_pass
        send_pass = -> { accept_pass(data) }
        refund_pass = -> {
          Commerce::RefundCreator.call(order: Order.find(data[:order].id), tickets: [Ticket.find(data[:parent].id)],
            reason: "requested_by_customer", requested_by: User.find(data[:owner].id), idempotency_key: "race-pass-refund",
            admin_initiated: true)
        }
        holder, worker = transfer_first ? [send_pass, refund_pass] : [refund_pass, send_pass]
        outcome = race(org: data[:org], holder_lock: "FOR NO KEY UPDATE", holder_work: holder, worker_work: worker)

        expect(outcome[transfer_first ? :worker : :holder]).to be_a(Refund).and(be_succeeded)
        if transfer_first
          expect(outcome[:holder]).to be_accepted
        else
          expect(outcome[:worker]).to be_a(TicketTransfers::Manager::TransferError)
          expect(data[:transfer].reload).to be_pending
        end
        expect(data[:order].tickets.reload).to all(be_cancelled)
        expect(returned(data[:order])).to eq(data[:parent].price_share_cents)
      end
    end
  end

  describe "resume pass sales racing a night cancellation" do
    def paused_pass
      data = setup_pass(nights_count: 2)
      ticket_type = data[:parent].ticket_type
      ticket_type.update_columns(sales_paused_at: Time.current, sales_pause_reason: "Night cancelled")
      data.merge(ticket_type: ticket_type)
    end

    # The cancellation holds the organization (FOR UPDATE), then reaches for
    # the night, as EventLifecycle does.
    def cancellation_holder(data)
      -> { connection_night_lock(data[:nights].first) && :cancelled }
    end

    def connection_night_lock(night)
      ActiveRecord::Base.connection.select_value("SELECT id FROM events WHERE id = #{night.id.to_i} FOR UPDATE")
    end

    it "deadlocks with the old order: pass event and nights first, then the audit's organization key share" do
      data = paused_pass
      outcome = race(org: data[:org], holder_lock: "FOR UPDATE", holder_work: cancellation_holder(data),
        worker_work: lambda {
          TicketType.transaction do
            Passes::Locking.lock_events!([data[:ticket_type].event, *data[:nights]].map { |event| Event.find(event.id) })
            ActiveRecord::Base.connection.select_value("SELECT id FROM organizations WHERE id = #{data[:org].id.to_i} FOR KEY SHARE")
          end
          :resumed
        })
      errors = outcome.values.grep(StandardError)
      expect(errors.map { |error| "#{error.class} #{error.message}" }.join(" ")).to match(/Deadlock|deadlock/)
    end

    it "waits behind the cancellation without deadlocking now that it takes the organization first" do
      data = paused_pass
      outcome = race(org: data[:org], holder_lock: "FOR UPDATE", holder_work: cancellation_holder(data),
        worker_work: lambda {
          Passes::NightRefunds.resume_sales!(ticket_type: TicketType.find(data[:ticket_type].id), actor: User.find(data[:owner].id))
        })
      expect(outcome).to eq(holder: :cancelled, worker: true)
      expect(data[:ticket_type].reload).not_to be_sales_paused
    end
  end

  describe "recording a pass holder's manual return racing a pass-event order completion" do
    # The completion holds the pass event, then needs the organization
    # KEY SHARE for its audit row (LockRaceHelpers#race_against_event_audit).
    def cash_pass_item
      data = setup_pass(nights_count: 3)
      order = data[:order]
      order.update_columns(payment_method: "door_cash", created_at: 1.hour.ago)
      Payment.where(order_id: order.id).update_all(provider: "door_cash", provider_payment_id: "cash_race_#{order.id}")
      cancel(data[:nights].first, data[:owner])
      item = Event.find(data[:nights].first.id).event_cancellation_refund_run.pass_items.sole
      expect(item).to be_needs_manual
      data.merge(item: item, pass_event: order.event)
    end

    it "deadlocks with the old organization FOR UPDATE prefix" do
      data = cash_pass_item
      outcome = race_against_event_audit(event: data[:pass_event], organization: data[:org]) do
        Order.transaction do
          Organization.lock("FOR UPDATE").find(data[:org].id)
          Event.lock("FOR UPDATE").find(data[:pass_event].id)
        end
        :committed
      end
      errors = outcome.values.grep(StandardError)
      expect(errors.map { |error| "#{error.class} #{error.message}" }.join(" ")).to match(/Deadlock|deadlock/)
    end

    it "records the return after the completion commits" do
      data = cash_pass_item
      admin = create(:user, :admin)
      outcome = race_against_event_audit(event: data[:pass_event], organization: data[:org]) do
        RefundReconciliationActions.call(type: "cancellation", id: data[:item].id, action: "manual_return", actor: User.find(admin.id),
          params: { reference: "Envelope 7", returned_at: Time.current.iso8601, note: "Returned at the door" })
      end
      expect(outcome[:holder]).to eq(:committed)
      expect(outcome[:worker]).to be_a(Refund).and(be_succeeded)
      expect(data[:item].reload).to be_refunded
      expect(outcome[:worker].pass_night_shares).to eq(data[:parent].id => data[:parent].price_share_cents / 3)
    end
  end
end
