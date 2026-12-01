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
end
