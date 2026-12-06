# frozen_string_literal: true

require "rails_helper"

# Organizer fee settlement across real connections (docs/LOCKING.md,
# "Organizer fees"): two settlements at once deduct once, a settlement and a
# payout reservation serialize on the organization → event prefix, and a
# settlement never deadlocks with an order lifecycle step's audit insert.
RSpec.describe OrganizerFees::Settler, :non_transactional do
  self.use_transactional_tests = false

  let(:admin) { create(:user, :admin) }
  let(:profile) { create(:organizer_profile, :verified) }
  let(:organization) { profile.organization }
  let(:event) do
    create(:event, :completed, organization: organization, organizer_profile: profile,
      starts_at: guam(2027, 1, 30, 9), ends_at: guam(2027, 1, 30, 18))
  end

  before do
    raise "Concurrency fixtures require test" unless Rails.env.test?

    NonTransactionalCleanup.truncate_all!
    record_card_sale!(event, ticket_type: create(:ticket_type, event: event, price_cents: 2000), quantity: 30,
      processing_fee_cents: 100)
    OrganizerFees::AgreementManager.save_draft!(event: event, actor: admin, attributes: {
      terms_revision: "copa-2027-terms-2026-12-04", covered_sales_starts_at: "2027-01-01T00:00",
      covered_sales_ends_at: "2027-02-01T00:00", organizer_assent_at: "2026-12-10T09:00",
      organizer_assent_reference: "Reply email from the organizer", assisted_days: ["2027-01-30"]
    })
    OrganizerFees::AgreementManager.activate!(event: event, actor: admin,
      approval_reference: "Activation approval email, Dec 12 2026")
    PayoutReserves.skip!(event: event, actor: admin, skip_reason: "Fixture without a reserve")
  end

  after do
    expect(ActiveRecord::Base.connection_pool.stat[:busy]).to be <= 1
  end

  it "refuses an organizer fee adjustment committed without the fee entry that accounts for it" do
    expect do
      organization.balance_adjustments.create!(event: event, kind: "organizer_fee_deduction", amount_cents: -100,
        currency: "usd", status: :posted, reason: "Orphan fee deduction", effective_at: Time.current)
    end.to raise_error(ActiveRecord::StatementInvalid, /needs the organizer fee entry/)
    expect(BalanceAdjustment.where(kind: "organizer_fee_deduction").count).to eq(0)
  end

  it "deducts once when two settlements race" do
    start = Queue.new
    threads = Array.new(2) do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do
          start.pop
          described_class.settle!(event: Event.find(event.id), actor: User.find(admin.id)).totals
        end
      rescue StandardError => error
        error
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end
    end
    2.times { start << true }
    results = threads.map { |thread| thread.join(30) && thread.value }
    expect(results).to all(include(deducted_cents: 45_000, due_cents: 0))
    expect(OrganizerFeeEntry.where(kind: "deduction").count).to eq(1)
    expect(BalanceAdjustment.where(kind: "organizer_fee_deduction").sum(:amount_cents)).to eq(-45_000)
  end

  it "settles while an order lifecycle step holds the event and writes its audit" do
    outcome = race_against_event_audit(event: event, organization: organization) do
      described_class.settle!(event: Event.find(event.id), actor: User.find(admin.id)).totals
    end
    expect(outcome.fetch(:holder)).to eq(:committed)
    expect(outcome.fetch(:worker)).to include(deducted_cents: 45_000)
  end

  it "keeps a payout reservation from slipping between the assessment and the deduction" do
    approved_bank_account!(organization, actor: profile.user, admin: admin)
    allow(PayoutGateway).to receive(:submit) do |payout|
      PayoutGateway::Result.new(provider_payout_id: "manual_po_#{payout.id}", status: :processing)
    end
    described_class.settle!(event: event, actor: admin)
    settlement = Settlements::Finalizer.call(event: event, actor: admin)
    start = Queue.new
    settle = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do
        start.pop
        described_class.settle!(event: Event.find(event.id), actor: User.find(admin.id)).totals
      end
    rescue StandardError => error
      error
    ensure
      ActiveRecord::Base.connection_pool.release_connection
    end
    pay = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection(prevent_permanent_checkout: true) do
        start.pop
        PayoutCreator.call(settlement: Settlement.find(settlement.id), actor: User.find(admin.id),
          idempotency_key: "race-fee-payout").amount_cents
      end
    rescue StandardError => error
      error
    ensure
      ActiveRecord::Base.connection_pool.release_connection
    end
    2.times { start << true }
    settled, paid = [settle, pay].map { |thread| thread.join(30) && thread.value }
    expect(settled).to include(deducted_cents: 45_000, due_cents: 0)
    expect(paid).to eq(59_900 - 45_000)
    expect(OrganizerFeeEntry.where(kind: "deduction").count).to eq(1)
    expect(PayoutSchedule.for(event.reload).owed_cents).to eq(0)
  end
end
