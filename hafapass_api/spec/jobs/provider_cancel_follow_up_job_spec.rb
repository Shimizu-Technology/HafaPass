# frozen_string_literal: true

require "rails_helper"

RSpec.describe ProviderCancelFollowUpJob do
  it "runs inline in every hold expiry run, not as its own recurring task" do
    schedule = YAML.safe_load(Rails.root.join("config/recurring.yml").read, aliases: true)
    %w[production staging development test].each do |environment|
      expect(schedule.fetch(environment).values.map { |task| task["class"] }).not_to include("ProviderCancelFollowUpJob")
    end

    runner = instance_double(described_class, perform: nil)
    allow(described_class).to receive(:new).and_return(runner)
    ExpireInventoryHoldsJob.perform_now(Time.current, budget: 0, concurrency: 16)
    expect(runner).to have_received(:perform).with(anything, concurrency: 4)
  end

  describe ".provider_concurrency" do
    it "defaults to four and never exceeds four" do
      allow(ENV).to receive(:fetch).and_call_original
      allow(ENV).to receive(:fetch).with("PROVIDER_CANCEL_FOLLOW_UP_CONCURRENCY", "4").and_return("2", "16", "0", "lots")

      expect(4.times.map { described_class.provider_concurrency }).to eq([2, 4, 4, 4])
    end
  end

  describe "budget" do
    let(:payments) { create_list(:payment, 3, status: :cancelled, provider_cancel_due_at: 5.minutes.ago) }

    it "stops starting batches at its budget and leaves the rest due for the next run" do
      payments
      allow(Rails.logger).to receive(:warn).and_call_original
      allow(StripeService).to receive(:retrieve_payment_intent)

      described_class.perform_now(Time.current, budget: 0, concurrency: 1)

      expect(StripeService).not_to have_received(:retrieve_payment_intent)
      expect(Payment.where(id: payments.map(&:id)).pluck(:provider_cancel_due_at)).to all(be < Time.current)
      expect(Rails.logger).to have_received(:warn)
        .with({ event: "provider_cancel_follow_up_budget_exhausted", deferred_payments: 3, budget_seconds: 0.0 }.to_json)
    end
  end

  describe "unexpected errors" do
    let!(:payment) { create(:payment, status: :cancelled, provider_cancel_due_at: 5.minutes.ago) }

    def open_failures
      ReconciliationException.open.where(payment_id: payment.id, code: "provider_payment_cancel_failed")
    end

    it "gives an unexpected settle error the lease-guarded backoff and the finance exception" do
      allow(StripeService).to receive(:retrieve_payment_intent) do |pay|
        OpenStruct.new(id: pay.provider_payment_id, status: "succeeded", amount_received: pay.amount_cents,
          currency: "usd", livemode: false)
      end
      allow(Commerce::OrderLifecycle).to receive(:complete!).and_raise(RuntimeError, "boom")

      described_class.perform_now(Time.current, concurrency: 1)

      payment.reload
      expect(payment.provider_cancel_attempts).to eq(1)
      expect(payment.provider_cancel_due_at)
        .to be_within(5.seconds).of(Time.current + Commerce::ProviderCancelFollowUp.backoff(1))
      expect(open_failures.count).to eq(1)
    end

    it "gives an unexpected lookup error after the claim the same backoff and exception" do
      allow(StripeService).to receive(:retrieve_payment_intent).and_raise(NoMethodError, "boom")

      described_class.perform_now(Time.current, concurrency: 1)

      expect(payment.reload.provider_cancel_attempts).to eq(1)
      expect(payment.provider_cancel_due_at)
        .to be_within(5.seconds).of(Time.current + Commerce::ProviderCancelFollowUp.backoff(1))
      expect(open_failures.count).to eq(1)
    end

    it "gives an unexpected cancel error the same backoff and exception" do
      allow(StripeService).to receive(:retrieve_payment_intent) do |pay|
        OpenStruct.new(id: pay.provider_payment_id, status: "requires_payment_method", livemode: false)
      end
      allow(StripeService).to receive(:cancel_payment_intent).and_raise(RuntimeError, "boom")

      described_class.perform_now(Time.current, concurrency: 1)

      expect(payment.reload.provider_cancel_attempts).to eq(1)
      expect(payment.provider_cancel_due_at).to be > Time.current
      expect(open_failures.count).to eq(1)
    end

    it "never raises when recording the failure fails too" do
      allow(StripeService).to receive(:retrieve_payment_intent) do |pay|
        OpenStruct.new(id: pay.provider_payment_id, status: "requires_payment_method", livemode: false)
      end
      allow(StripeService).to receive(:cancel_payment_intent).and_raise(RuntimeError, "boom")
      allow(Commerce::ProviderCancelFollowUp).to receive(:failed!).and_raise(ActiveRecord::StatementInvalid, "down")
      payment

      expect { described_class.perform_now(Time.current, concurrency: 1) }.not_to raise_error
    end
  end

  describe "calls the thread pool could not start" do
    let!(:payments) { create_list(:payment, 2, status: :cancelled, provider_cancel_due_at: 5.minutes.ago) }
    let(:idle_pool) { Concurrent::ThreadPoolExecutor.new(max_threads: 2, max_queue: 0, synchronous: true, fallback_policy: :abort) }
    let(:release) { Concurrent::Event.new }
    let(:busy_pool) do
      Concurrent::ThreadPoolExecutor.new(max_threads: 1, max_queue: 0, synchronous: true, fallback_policy: :abort)
        .tap { |pool| pool.post { release.wait } }
    end

    after do
      release.set
      [idle_pool, busy_pool].each do |pool|
        pool.shutdown
        pool.wait_for_termination(5)
      end
    end

    it "leaves an unstarted lookup due and unclaimed, with no finance exception" do
      allow(ParallelProviderCalls).to receive(:pool).and_return(busy_pool)
      allow(StripeService).to receive(:retrieve_payment_intent)

      described_class.perform_now(Time.current, concurrency: 2)

      expect(StripeService).not_to have_received(:retrieve_payment_intent)
      expect(Payment.where(id: payments.map(&:id)).pluck(:provider_cancel_attempts)).to eq([0, 0])
      expect(ReconciliationException.where(payment_id: payments.map(&:id))).to be_empty
    end

    it "never records an unstarted cancel as a failed one" do
      allow(ParallelProviderCalls).to receive(:pool).and_return(idle_pool, busy_pool)
      allow(StripeService).to receive(:retrieve_payment_intent) do |pay|
        OpenStruct.new(id: pay.provider_payment_id, status: "requires_payment_method", livemode: false)
      end
      allow(StripeService).to receive(:cancel_payment_intent)
      allow(Commerce::ProviderCancelFollowUp).to receive(:failed!).and_call_original

      described_class.perform_now(Time.current, concurrency: 2)

      expect(StripeService).not_to have_received(:cancel_payment_intent)
      expect(Commerce::ProviderCancelFollowUp).not_to have_received(:failed!)
      expect(ReconciliationException.where(payment_id: payments.map(&:id))).to be_empty
      expect(Payment.where(id: payments.map(&:id)).pluck(:provider_cancel_due_at)).to all(be > Time.current)
    end
  end
end
