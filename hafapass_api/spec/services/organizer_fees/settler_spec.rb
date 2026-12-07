# frozen_string_literal: true

require "rails_helper"

# Organizer-paid fees for one event: 50¢ per paid cash box-office ticket and
# $450 per agreed assisted event day, deducted from this event's card
# proceeds after the reserve and transfers, with any remainder invoiced.
# Fictional event shaped like Copa: Saturday, Jan 30, 2027, Guam time.
RSpec.describe OrganizerFees::Settler do
  include ActiveSupport::Testing::TimeHelpers

  let(:admin) { create(:user, :admin) }
  let(:profile) { create(:organizer_profile, :verified) }
  let(:organization) { profile.organization }
  let(:seller) { profile.user }
  let(:event) do
    create(:event, :published, organization: organization, organizer_profile: profile,
      starts_at: guam(2027, 1, 30, 9), ends_at: guam(2027, 1, 30, 18), timezone: "Pacific/Guam")
  end
  let(:card_type) { create(:ticket_type, event: event, name: "Adult", price_cents: 1700, quantity_available: 500) }
  let(:door_type) { create(:ticket_type, event: event, name: "Door", price_cents: 1200, quantity_available: 500) }
  let(:free_type) { create(:ticket_type, event: event, name: "Athlete", price_cents: 0, quantity_available: 500) }

  before do
    allow(EmailService).to receive(:send_order_confirmation_async)
    allow(EmailService).to receive(:send_refund_notification_async)
    allow(StripeService).to receive(:refund_payment).and_raise("Cash must not use a provider refund")
    allow(PayoutGateway).to receive(:submit) do |payout|
      PayoutGateway::Result.new(provider_payout_id: "manual_po_#{payout.id}", status: :processing)
    end
  end

  around do |example|
    travel_to(guam(2027, 1, 30, 12)) { example.run }
  end

  def cash_sale!(quantity, type: door_type)
    record_door_cash_sale!(event, ticket_type: type, user: seller, quantity: quantity)
  end

  def cash_return!(order, amount: nil, tickets: nil, key: SecureRandom.hex(6))
    Commerce::RefundCreator.call(order: order, amount_cents: amount, tickets: tickets, requested_by: seller,
      reason: "Cash physically returned at the door", idempotency_key: "cash-return-#{key}",
      cash_return: { reference: "Drawer 1 return #{key}", returned_at: Time.current.utc.iso8601(6) })
  end

  def agreement!(assisted_days: ["2027-01-30"], activate: true, on: event)
    OrganizerFees::AgreementManager.save_draft!(event: on, actor: admin, attributes: {
      terms_revision: "copa-2027-terms-2026-12-04", covered_sales_starts_at: "2027-01-01T00:00",
      covered_sales_ends_at: "2027-02-01T00:00", organizer_assent_at: "2026-12-10T09:00",
      organizer_assent_reference: "Reply email from Marianas Open, Dec 10 2026", assisted_days: assisted_days
    })
    return on.reload.organizer_fee_agreement unless activate

    OrganizerFees::AgreementManager.activate!(event: on, actor: admin,
      approval_reference: "Leon activation approval email, Dec 12 2026")
  end

  def manual_debit!(amount_cents, effective_at: Time.current)
    organization.balance_adjustments.create!(event: event, kind: "manual_debit", amount_cents: -amount_cents,
      currency: "usd", status: :posted, reason: "Copa support package settled by hand", effective_at: effective_at,
      created_by_user: admin)
  end

  def fee_rows(csv)
    csv.select { |row| row.first == "HåfaPass organizer fees" }
  end

  def complete_event!
    travel_to(guam(2027, 2, 1, 10))
    event.update!(status: :completed)
  end

  def account
    OrganizerFees::Account.for(event.reload)
  end

  def settle!
    described_class.settle!(event: event, actor: admin)
  end

  # A database refusal aborts the statement; a savepoint keeps the example's
  # transaction usable afterwards.
  def in_savepoint(&)
    ActiveRecord::Base.transaction(requires_new: true, &)
  end

  def finalize!
    Settlements::Finalizer.call(event: event, actor: admin)
  end

  describe "off by default" do
    it "charges nothing without an agreement, with a draft, or for another organization's event" do
      cash_sale!(4)
      record_card_sale!(event, ticket_type: card_type, quantity: 10)
      complete_event!
      expect(account).not_to be_chargeable
      expect(account.targets.values).to all(eq(0))
      expect { settle! }.to raise_error(described_class::SettlementError, "Organizer fees are not active for this event")

      agreement!(activate: false)
      expect(account).to be_present
      expect(account).not_to be_chargeable
      expect(account.targets.values).to all(eq(0))
      expect(account.payout_blocker).to be_nil
      expect { settle! }.to raise_error(described_class::SettlementError, "Organizer fees are not active for this event")

      other_org_event = create(:event, :completed)
      expect do
        OrganizerFeeAgreement.create!(organization: organization, event: other_org_event)
      end.to raise_error(ActiveRecord::RecordInvalid, /same organization/)
      expect do
        in_savepoint do
          OrganizerFeeAgreement.insert!({ organization_id: organization.id, event_id: other_org_event.id,
            created_at: Time.current, updated_at: Time.current })
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /event's organization/)
      expect(OrganizerFees::Account.for(other_org_event)).not_to be_chargeable
      expect(OrganizerFeeEntry.count).to eq(0)
      expect(BalanceAdjustment.count).to eq(0)
    end

    it "needs assent, terms revision and covered period, then a separate activation; active terms are frozen" do
      expect do
        OrganizerFees::AgreementManager.save_draft!(event: event, actor: create(:user), attributes: {})
      end.to raise_error(OrganizerFees::AgreementManager::AgreementError, "Administrator access is required")
      OrganizerFees::AgreementManager.save_draft!(event: event, actor: admin, attributes: { assisted_days: ["2027-01-30"] })
      expect do
        OrganizerFees::AgreementManager.activate!(event: event, actor: admin, approval_reference: "Leon said yes in email")
      end.to raise_error(OrganizerFees::AgreementManager::AgreementError,
        "Record the approved terms revision, the covered sales period, and the organizer's written assent before activating")
      expect do
        OrganizerFees::AgreementManager.save_draft!(event: event, actor: admin, attributes: { assisted_days: ["2027-01-31"] })
      end.to raise_error(OrganizerFees::AgreementManager::AgreementError, /event's own dates \(2027-01-30, Pacific\/Guam\)/)
      expect do
        OrganizerFees::AgreementManager.activate!(event: event, actor: admin, approval_reference: "short")
      end.to raise_error(OrganizerFees::AgreementManager::AgreementError, /activation approval/)

      agreement = agreement!
      expect(agreement).to have_attributes(status: "active", cash_ticket_fee_cents: 50, assisted_day_rate_cents: 45_000,
        invoice_due_days: 15, assisted_dates: [Date.new(2027, 1, 30)], activation_approved_by_user: admin)
      expect(agreement.covered_sales_starts_at).to eq(guam(2027, 1, 1))
      expect(AuditLog.where(action: %w[organizer_fees.agreement_saved organizer_fees.agreement_activated]).count).to eq(3)

      expect do
        OrganizerFees::AgreementManager.save_draft!(event: event, actor: admin, attributes: { cash_ticket_fee_cents: 100 })
      end.to raise_error(OrganizerFees::AgreementManager::AgreementError, /active and can no longer be changed/)
      expect(agreement.update(cash_ticket_fee_cents: 100)).to be(false)
      expect do
        in_savepoint { OrganizerFeeAgreement.where(id: agreement.id).update_all(cash_ticket_fee_cents: 100) }
      end.to raise_error(ActiveRecord::StatementInvalid, /cannot be changed/)
      expect(agreement.reload.cash_ticket_fee_cents).to eq(50)
    end
  end

  describe "what counts" do
    it "counts paid cash units in the covered period, net of voids, full returns and selected-ticket returns" do
      agreement!
      kept = cash_sale!(3)
      partly = cash_sale!(2)
      fully = cash_sale!(2)
      cash_sale!(4, type: free_type)
      record_card_sale!(event, ticket_type: card_type, quantity: 5)
      cash_return!(partly, tickets: [partly.tickets.order(:id).first])
      cash_return!(fully)
      # Recorded after the covered period ended.
      cash_sale!(6).update_columns(completed_at: guam(2027, 2, 2, 9))
      # A late offline sync: completed after the period, but its validated
      # sale time is inside it.
      offline = cash_sale!(1)
      offline.update_columns(completed_at: guam(2027, 2, 3, 9),
        offline_cash_details: { "occurred_at" => guam(2027, 1, 30, 15).utc.iso8601(6) })

      count = OrganizerFees::CashTicketCount.call(event.organizer_fee_agreement.reload)
      expect(count.blockers).to eq([])
      by_order = count.orders.index_by(&:order_id)
      expect(by_order.fetch(kept.id)).to have_attributes(units: 3, status: "counted")
      expect(by_order.fetch(partly.id)).to have_attributes(sold_units: 2, excluded_units: 1, units: 1, status: "partly_returned")
      expect(by_order.fetch(fully.id)).to have_attributes(units: 0, status: "fully_returned")
      expect(by_order.fetch(offline.id)).to have_attributes(units: 1, offline: true)
      expect(count.orders.count { |order| order.status == "outside_covered_period" }).to eq(1)
      expect(count.units).to eq(3 + 1 + 1)
      expect(account.targets).to eq("cash_ticket_fee" => 250, "assisted_day" => 45_000)
    end

    it "fails closed on an amount-only partial cash return and on an open offline drawer" do
      agreement!
      order = cash_sale!(3)
      cash_return!(order, amount: 500)
      pack = OfflineCashPack.create!(event: event, seller: seller, device_id: "device-1", sales_location: "Gate A",
        opens_at: 1.hour.ago, expires_at: 1.hour.from_now, lines: [])
      record_card_sale!(event, ticket_type: card_type, quantity: 40)
      complete_event!
      PayoutReserves.hold!(event: event, actor: admin)

      expect(account.blockers).to eq([
        "Reconcile 1 partial cash return recorded by amount only (no tickets selected) before issuing organizer fees",
        "Close out 1 open offline cash drawer before issuing organizer fees"
      ])
      expect(account.count.amount_only_returns.first).to include(order_id: order.id, amount_cents: 500)
      expect { settle! }.to raise_error(described_class::SettlementError, /partial cash return recorded by amount only/)
      expect(OrganizerFeeEntry.count).to eq(0)

      settlement = finalize!
      create(:connected_account, organization: organization)
      expect { PayoutCreator.call(settlement: settlement, actor: admin, idempotency_key: "blocked-by-fees") }
        .to raise_error(PayoutCreator::PayoutError, "Settle organizer fees before paying out this event")
      pack.update!(closed_at: Time.current)
      expect(account.blockers.size).to eq(1)

      # Finance records how many tickets the amount-only return covered; that
      # audited decision clears the blocker and feeds the count.
      refund = order.refunds.succeeded.sole
      reconcile = ->(units, key = nil) do
        described_class.reconcile_return!(event: event, actor: admin, refund_id: refund.id, excluded_units: units,
          reason: "Drawer note: one $12 ticket returned, change kept#{key}")
      end
      expect { reconcile.call(4) }.to raise_error(described_class::SettlementError, "The order has 3 paid tickets not already returned")
      expect { reconcile.call("x") }.to raise_error(described_class::SettlementError, /how many tickets/)
      reconcile.call(1)
      expect(AuditLog.where(action: "organizer_fees.return_reconciled").count).to eq(1)
      expect { reconcile.call(0, " again") }
        .to raise_error(described_class::SettlementError, /not an unreconciled amount-only cash return/)
      expect(account.blockers).to eq([])
      expect(account.count.orders.find { |item| item.order_id == order.id }).to have_attributes(units: 2, status: "partly_returned")
      expect(settle!.totals).to include(charged_cents: 100 + 45_000, deducted_cents: 45_100)
      expect { OrganizerFeeUnitReconciliation.sole.update!(excluded_units: 0) }.to raise_error(ActiveRecord::ReadOnlyRecord)
    end
  end

  describe "deduction from card proceeds" do
    it "holds the reserve on card proceeds first, then deducts the fees in full when proceeds cover them" do
      agreement!
      cash_sale!(10)
      # 40 × $17.00 − $0.60 × 40 processing... one order: $680.00 − $0.60.
      record_card_sale!(event, ticket_type: card_type, quantity: 40)
      complete_event!
      expect { settle! }.to raise_error(described_class::SettlementError, /Hold the chargeback reserve/)

      hold = PayoutReserves.hold!(event: event, actor: admin)
      expect(hold.amount_cents).to eq(-6794) # 10% of $679.40, before any organizer fee

      result = settle!
      expect(result.totals).to include(charged_cents: 45_500, deducted_cents: 45_500, due_cents: 0, invoice_open_cents: 0)
      adjustment = event.balance_adjustments.find_by!(kind: "organizer_fee_deduction")
      expect(adjustment).to have_attributes(amount_cents: -45_500, status: "posted")
      expect(adjustment.reason).to eq(
        "HåfaPass organizer fees deducted from card proceeds (10 cash tickets × $0.50 + 1 assisted day × $450.00)"
      )
      # The reserve base adds the fees back; what HåfaPass holds does not.
      schedule = PayoutSchedule.for(event)
      expect(schedule.reserve_base_cents).to eq(67_940)
      expect(schedule.custodial_net_cents).to eq(67_940 - 45_500)
      expect(schedule.suggested_reserve_cents).to eq(6794)
      expect(schedule.owed_cents).to eq(67_940 - 6794 - 45_500)
      expect { PayoutReserves.hold!(event: event, actor: admin) }.to raise_error(PayoutReserves::ReserveError)

      # A retry posts nothing and deducts nothing more.
      expect { settle! }.not_to change(OrganizerFeeEntry, :count)
      expect(event.balance_adjustments.where(kind: "organizer_fee_deduction").count).to eq(1)

      settlement = finalize!
      expect(settlement.payable_cents).to eq(67_940 - 6794 - 45_500)
      expect(settlement.settlement_items.where(source_type: "BalanceAdjustment", source_id: adjustment.id).sum(:amount_cents))
        .to eq(-45_500)
      create(:connected_account, organization: organization)
      payout = PayoutCreator.call(settlement: settlement, actor: admin, idempotency_key: "copa-first-transfer")
      expect(payout.amount_cents).to eq(15_646)

      statement = PayoutStatement.call(event: event.reload)
      expect_statement_to_reconcile(statement, event)
      fees = statement.fetch(:organizer_fees)
      expect(fees[:lines]).to contain_exactly(
        include(key: "cash_ticket_fee", units: 10, rate_cents: 50, charged_cents: 500),
        include(key: "assisted_day", units: 1, rate_cents: 45_000, charged_cents: 45_000, dates: ["2027-01-30"])
      )
      expect(statement[:sections].flat_map { |section| section[:lines] })
        .to include(include(label: "HåfaPass organizer fees", amount_cents: -45_500))
      csv = PayoutStatement.new(event: event).csv_rows
      expect(csv).to include(["HåfaPass organizer fees", "Cash ticket fee (10 × $0.50)", 500, nil],
        ["HåfaPass organizer fees", "Event support package (1 × $450.00)", 45_000, "2027-01-30"],
        ["HåfaPass organizer fees", "Fees charged", 45_500, nil],
        ["HåfaPass organizer fees", "Taken from card proceeds", -45_500, nil],
        ["HåfaPass organizer fees", "Still due", 0, nil])
    end

    it "deducts what card proceeds cover, invoices the rest, and never collects the invoice from the reserve release" do
      agreement!
      2.times { cash_sale!(10) }
      record_card_sale!(event, ticket_type: card_type, quantity: 20) # $340.00 − $0.60
      complete_event!
      PayoutReserves.hold!(event: event, actor: admin) # $33.94

      result = settle!
      available = 33_940 - 3394
      expect(result.totals).to include(charged_cents: 46_000, deducted_cents: available, due_cents: 46_000 - available)
      expect(PayoutSchedule.for(event).owed_cents).to eq(0)

      expect { described_class.invoice!(event: event, actor: admin, invoice_reference: "") }
        .to raise_error(described_class::SettlementError, /Invoice number/)
      invoiced = described_class.invoice!(event: event, actor: admin, invoice_reference: "INV-2027-001")
      expect(invoiced.totals).to include(invoiced_cents: 15_454, invoice_open_cents: 15_454, uninvoiced_due_cents: 0)
      expect(invoiced.open_invoices).to contain_exactly(include(reference: "INV-2027-001", due_on: Date.new(2027, 2, 16),
        amount_cents: 15_454, open_cents: 15_454))
      # The same invoice number again is a replay, not a second invoice.
      expect { described_class.invoice!(event: event, actor: admin, invoice_reference: "INV-2027-001") }
        .not_to change(OrganizerFeeEntry, :count)

      settlement = finalize!
      expect(settlement.payable_cents).to eq(0)
      statement = PayoutStatement.call(event: event)
      expect_statement_to_reconcile(statement, event)
      expect(statement[:notes]).to include(a_string_including("INV-2027-001", "Feb 16, 2027"))

      travel_to(guam(2027, 3, 2, 10))
      PayoutReserves.release!(event: event, actor: admin)
      expect { settle! }.not_to change(OrganizerFeeEntry, :count)
      expect(PayoutSchedule.for(event).owed_cents).to eq(3394)
      expect(account.payout_blocker).to be_nil

      paid = described_class.record_collection!(event: event, actor: admin, amount_cents: 15_454,
        reference: "Check 1042", idempotency_key: "copa-invoice-payment")
      expect(paid.totals).to include(due_cents: 0, invoice_open_cents: 0, collected_cents: 15_454)
      expect do
        described_class.record_collection!(event: event, actor: admin, amount_cents: 15_454,
          reference: "Check 1042", idempotency_key: "copa-invoice-payment")
      end.not_to change(OrganizerFeeEntry, :count)
      expect do
        described_class.record_collection!(event: event, actor: admin, amount_cents: 100,
          reference: "Check 1042", idempotency_key: "copa-invoice-payment")
      end.to raise_error(described_class::SettlementError, /different amount/)
    end

    it "settles an all-cash event with zero proceeds through the zero-payout finalizer path and invoices it all" do
      agreement!(assisted_days: [])
      cash_sale!(8)
      complete_event!
      result = settle!
      expect(result.totals).to include(charged_cents: 400, deducted_cents: 0, due_cents: 400)
      expect(BalanceAdjustment.where(kind: BalanceAdjustment::ORGANIZER_FEE_KINDS).count).to eq(0)
      expect(account.payout_blocker).to be_nil
      settlement = finalize!
      expect(settlement.payable_cents).to eq(0)
      invoiced = described_class.invoice!(event: event, actor: admin, invoice_reference: "INV-2027-002")
      expect(invoiced.totals).to include(invoice_open_cents: 400)
      expect_statement_to_reconcile(PayoutStatement.call(event: event), event)
    end
  end

  describe "the reserve and organizer fees" do
    it "re-holds a reversed reserve after fees were deducted, up to what HåfaPass still holds" do
      agreement!
      cash_sale!(10)
      record_card_sale!(event, ticket_type: card_type, quantity: 40)
      complete_event!
      hold = PayoutReserves.hold!(event: event, actor: admin)
      settle!
      # Reversed the way Admin → Balance adjustments reverses a hold.
      organization.balance_adjustments.create!(event: event, kind: "reserve_release", amount_cents: 6794,
        currency: "usd", status: :posted, reason: "Reversal of adjustment #{hold.id}", effective_at: Time.current,
        reversal_of: hold, created_by_user: admin, reversed_by_user: admin)
      hold.update!(status: :reversed, reversed_by_user: admin)

      schedule = PayoutSchedule.for(event)
      expect(schedule.next_step).to eq("hold_reserve")
      expect(schedule.suggested_reserve_cents).to eq(6794)
      expect(schedule.owed_cents).to eq(67_940 - 45_500)
      expect { PayoutReserves.hold!(event: event, actor: admin, amount_cents: 67_940 - 45_500 + 1) }
        .to raise_error(PayoutReserves::ReserveError, /cannot be more than the \$224\.40 HåfaPass still holds/)
      expect(PayoutReserves.hold!(event: event, actor: admin).amount_cents).to eq(-6794)
      expect(PayoutSchedule.for(event).owed_cents).to eq(67_940 - 45_500 - 6794)
    end

    it "adds back only the cited part of a manual debit cited as a fee collection" do
      record_card_sale!(event, ticket_type: card_type, quantity: 40) # $679.40 net
      cited = manual_debit!(45_000)
      manual_debit!(500)
      agreement!(activate: false)
      described_class.record_collection!(event: event, actor: admin, amount_cents: 40_000, reference: "Manual settlement",
        balance_adjustment_id: cited.id, idempotency_key: "copa-partly-cited")
      complete_event!

      schedule = PayoutSchedule.for(event)
      expect(schedule.custodial_net_cents).to eq(67_940 - 45_000 - 500)
      expect(schedule.cited_fee_debit_cents).to eq(40_000)
      expect(schedule.reserve_base_cents).to eq(67_940 - 5_000 - 500)
      expect(schedule.suggested_reserve_cents).to eq(6244)
      expect(PayoutReserves.hold!(event: event, actor: admin).amount_cents).to eq(-6244)
    end
  end

  describe "changes after settlement" do
    it "credits a later selected-ticket return and returns the overcharge to this event's proceeds" do
      agreement!(assisted_days: [])
      order = cash_sale!(4)
      record_card_sale!(event, ticket_type: card_type, quantity: 10)
      complete_event!
      PayoutReserves.hold!(event: event, actor: admin)
      settle!
      first = finalize!
      expect(account.totals).to include(charged_cents: 200, deducted_cents: 200)

      cash_return!(order, tickets: [order.tickets.order(:id).last])
      expect(account).not_to be_assessment_current
      expect(account.payout_blocker).to eq("Settle organizer fees before paying out this event")
      create(:connected_account, organization: organization)
      expect { PayoutCreator.call(settlement: first, actor: admin, idempotency_key: "stale-fees") }
        .to raise_error(PayoutCreator::PayoutError, "Settle organizer fees before paying out this event")

      result = settle!
      expect(result.totals).to include(charged_cents: 200, credited_cents: 50, deducted_cents: 150, due_cents: 0)
      credit = event.balance_adjustments.find_by!(kind: "organizer_fee_credit")
      expect(credit.amount_cents).to eq(50)
      expect(result.entries.map(&:kind)).to eq(%w[charge deduction credit deduction_reversal])
      expect { settle! }.not_to change(OrganizerFeeEntry, :count)

      second = finalize!
      expect(second.version).to eq(first.version + 1)
      expect(first.reload.payable_cents).not_to eq(second.payable_cents)
      expect_statement_to_reconcile(PayoutStatement.call(event: event), event)
      expect { in_savepoint { BalanceAdjustment.where(id: credit.id).update_all(status: BalanceAdjustment.statuses[:reversed]) } }
        .to raise_error(ActiveRecord::StatementInvalid, /cannot be reversed/)
    end

    it "honours a manual collection recorded before activation so activation cannot charge it again" do
      cash_sale!(2)
      record_card_sale!(event, ticket_type: card_type, quantity: 40)
      complete_event!
      PayoutReserves.hold!(event: event, actor: admin)
      debit = organization.balance_adjustments.create!(event: event, kind: "manual_debit", amount_cents: -45_000,
        currency: "usd", status: :posted, reason: "Copa support package settled by hand", effective_at: Time.current,
        created_by_user: admin)
      agreement!(activate: false)
      described_class.record_collection!(event: event, actor: admin, amount_cents: 45_000, reference: "Manual settlement",
        balance_adjustment_id: debit.id, idempotency_key: "copa-manual-package")
      expect do
        described_class.record_collection!(event: event, actor: admin, amount_cents: 45_000, reference: "Again",
          balance_adjustment_id: debit.id, idempotency_key: "copa-manual-package-2")
      end.to raise_error(described_class::SettlementError, /already cited/)

      OrganizerFees::AgreementManager.activate!(event: event, actor: admin,
        approval_reference: "Leon activation approval email, Dec 12 2026")
      result = settle!
      expect(result.totals).to include(charged_cents: 45_100, collected_cents: 45_000, deducted_cents: 100, due_cents: 0)
      expect_statement_to_reconcile(PayoutStatement.call(event: event), event)
    end

    it "records audited corrections and refuses generic reversal of fee adjustments" do
      agreement!(assisted_days: ["2027-01-30"])
      record_card_sale!(event, ticket_type: card_type, quantity: 40)
      complete_event!
      PayoutReserves.hold!(event: event, actor: admin)
      settle!
      expect do
        described_class.correct!(event: event, actor: admin, kind: "credit", line: "assisted_day", amount_cents: 50_000,
          reason: "Support package waived by Leon", idempotency_key: "copa-waive-1")
      end.to raise_error(described_class::SettlementError, /cannot be more than/)
      result = described_class.correct!(event: event, actor: admin, kind: "credit", line: "assisted_day",
        amount_cents: 45_000, reason: "Support package waived by Leon", idempotency_key: "copa-waive-1")
      expect(result.totals).to include(charged_cents: 45_000, credited_cents: 45_000, deducted_cents: 0, due_cents: 0)
      # A manual credit is not undone by the next assessment.
      expect { settle! }.not_to change(OrganizerFeeEntry, :count)
      expect(AuditLog.where(action: "organizer_fees.corrected").count).to eq(1)
      deduction = event.balance_adjustments.find_by!(kind: "organizer_fee_deduction")
      expect do
        organization.balance_adjustments.create!(event: event, kind: "manual_credit", amount_cents: 45_000,
          currency: "usd", status: :posted, reason: "Reverse", effective_at: Time.current, reversal_of: deduction)
      end.to raise_error(ActiveRecord::StatementInvalid, /cannot be reversed/)
      expect { OrganizerFeeEntry.first.update!(reason: "edited") }.to raise_error(ActiveRecord::ReadOnlyRecord)
      expect { in_savepoint { OrganizerFeeEntry.where(id: OrganizerFeeEntry.first.id).update_all(reason: "edited") } }
        .to raise_error(ActiveRecord::StatementInvalid, /append-only/)
    end
  end

  describe "agreement integrity" do
    it "clears the organizer's assent when a draft term changes without new assent" do
      agreement = agreement!(activate: false)
      expect(agreement.organizer_assent_at).to be_present
      OrganizerFees::AgreementManager.save_draft!(event: event, actor: admin, attributes: { cash_ticket_fee_cents: 100 })
      agreement.reload
      expect(agreement).to have_attributes(cash_ticket_fee_cents: 100, organizer_assent_at: nil,
        organizer_assent_reference: nil, assent_recorded_by_user_id: nil)
      expect(AuditLog.where(action: "organizer_fees.agreement_saved").last.metadata).to include("assent_cleared" => true)
      expect do
        OrganizerFees::AgreementManager.activate!(event: event, actor: admin,
          approval_reference: "Leon activation approval email, Dec 12 2026")
      end.to raise_error(OrganizerFees::AgreementManager::AgreementError, /organizer's written assent/)

      # Saving the same assent again with no term change keeps it.
      OrganizerFees::AgreementManager.save_draft!(event: event, actor: admin, attributes: {
        organizer_assent_at: "2026-12-11T09:00", organizer_assent_reference: "Second reply email agreeing to $1.00"
      })
      OrganizerFees::AgreementManager.save_draft!(event: event, actor: admin, attributes: { cash_ticket_fee_cents: 100 })
      expect(agreement.reload.organizer_assent_reference).to eq("Second reply email agreeing to $1.00")
      OrganizerFees::AgreementManager.activate!(event: event, actor: admin,
        approval_reference: "Leon activation approval email, Dec 12 2026", reviewed_revision: agreement.revision)
      expect(agreement.reload).to be_status_active
    end

    it "keeps assent across a term change only with a new assent reference, and audits every reference" do
      agreement = agreement!(activate: false)
      first_reference = agreement.organizer_assent_reference
      # A new assent time alone would leave the earlier reference standing for the new terms.
      expect do
        OrganizerFees::AgreementManager.save_draft!(event: event, actor: admin,
          attributes: { cash_ticket_fee_cents: 100, organizer_assent_at: "2026-12-11T09:00" })
      end.to raise_error(OrganizerFees::AgreementManager::AgreementError, /assent reference for the new terms/)
      expect(agreement.reload).to have_attributes(cash_ticket_fee_cents: 50, organizer_assent_reference: first_reference)

      other_admin = create(:user, :admin)
      OrganizerFees::AgreementManager.save_draft!(event: event, actor: other_admin, attributes: {
        cash_ticket_fee_cents: 100, organizer_assent_at: "2026-12-11T09:00",
        organizer_assent_reference: "Second reply email agreeing to $1.00"
      })
      expect(agreement.reload).to have_attributes(cash_ticket_fee_cents: 100,
        organizer_assent_reference: "Second reply email agreeing to $1.00", assent_recorded_by_user_id: other_admin.id)
      replaced = AuditLog.where(action: "organizer_fees.agreement_saved").order(:id).last
      expect(replaced.before_data).to include("organizer_assent_reference" => first_reference,
        "assent_recorded_by_user_id" => admin.id)
      expect(replaced.after_data).to include("organizer_assent_reference" => "Second reply email agreeing to $1.00",
        "assent_recorded_by_user_id" => other_admin.id)

      # A reference-only edit is on record both ways.
      OrganizerFees::AgreementManager.save_draft!(event: event, actor: admin,
        attributes: { organizer_assent_reference: "Second reply email, Dec 11 2026" })
      edited = AuditLog.where(action: "organizer_fees.agreement_saved").order(:id).last
      expect(edited.before_data["organizer_assent_reference"]).to eq("Second reply email agreeing to $1.00")
      expect(edited.after_data["organizer_assent_reference"]).to eq("Second reply email, Dec 11 2026")

      # Clearing assent after a term change keeps the cleared reference in the audit.
      OrganizerFees::AgreementManager.save_draft!(event: event, actor: admin, attributes: { invoice_due_days: 30 })
      cleared = AuditLog.where(action: "organizer_fees.agreement_saved").order(:id).last
      expect(cleared.metadata).to include("assent_cleared" => true)
      expect(cleared.before_data).to include("organizer_assent_reference" => "Second reply email, Dec 11 2026")
      expect(cleared.after_data).to include("organizer_assent_reference" => nil, "assent_recorded_by_user_id" => nil)
    end

    it "refuses to activate a draft that changed after review, or whose assisted days left the event's dates" do
      agreement = agreement!(activate: false)
      reviewed = agreement.revision
      OrganizerFees::AgreementManager.save_draft!(event: event, actor: admin, attributes: {
        assisted_day_rate_cents: 50_000, organizer_assent_at: "2026-12-11T09:00",
        organizer_assent_reference: "Organizer agreed to $500 per day by email"
      })
      expect do
        OrganizerFees::AgreementManager.activate!(event: event, actor: admin,
          approval_reference: "Leon activation approval email, Dec 12 2026", reviewed_revision: reviewed)
      end.to raise_error(OrganizerFees::AgreementManager::AgreementError, /changed after you reviewed it/)

      event.update_columns(starts_at: guam(2027, 2, 6, 9), ends_at: guam(2027, 2, 6, 18))
      expect do
        OrganizerFees::AgreementManager.activate!(event: event.reload, actor: admin,
          approval_reference: "Leon activation approval email, Dec 12 2026", reviewed_revision: agreement.reload.revision)
      end.to raise_error(OrganizerFees::AgreementManager::AgreementError, /Assisted days must fall on the event's own dates \(2027-02-06/)
      expect(agreement.reload).to be_status_draft
    end
  end

  describe "review fixes" do
    it "refuses to reverse a manual debit cited as a fee collection, in the database too" do
      cash_sale!(2)
      record_card_sale!(event, ticket_type: card_type, quantity: 40)
      complete_event!
      PayoutReserves.hold!(event: event, actor: admin)
      debit = manual_debit!(45_000)
      agreement!(activate: false)
      expect do
        described_class.record_collection!(event: event, actor: admin, amount_cents: 100, reference: "Later debit",
          balance_adjustment_id: manual_debit!(100, effective_at: 1.day.from_now).id, idempotency_key: "future-debit-1")
      end.to raise_error(described_class::SettlementError, /not effective yet/)
      described_class.record_collection!(event: event, actor: admin, amount_cents: 45_000, reference: "Manual settlement",
        balance_adjustment_id: debit.id, idempotency_key: "copa-manual-package")

      expect { in_savepoint { BalanceAdjustment.where(id: debit.id).update_all(status: BalanceAdjustment.statuses[:reversed]) } }
        .to raise_error(ActiveRecord::StatementInvalid, /cited by organizer fees cannot be reversed/)
      expect do
        in_savepoint do
          organization.balance_adjustments.create!(event: event, kind: "manual_credit", amount_cents: 45_000,
            currency: "usd", status: :posted, reason: "Reverse", effective_at: Time.current, reversal_of: debit)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /cited by organizer fees cannot be reversed/)
      expect(debit.reload).to be_status_posted

      # A fee entry cannot cite an adjustment that was already reversed.
      uncited = manual_debit!(300)
      BalanceAdjustment.where(id: uncited.id).update_all(status: BalanceAdjustment.statuses[:reversed])
      expect do
        in_savepoint do
          OrganizerFeeEntry.insert!({ organization_id: organization.id, event_id: event.id,
            organizer_fee_agreement_id: event.organizer_fee_agreement.id, sequence: 99, kind: "collection",
            source: "manual", amount_cents: 300, due_delta_cents: -300, invoice_delta_cents: 0,
            balance_adjustment_id: uncited.id, idempotency_key: "raw-cite-reversed", created_at: Time.current })
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /posted, unreversed balance adjustment/)
    end

    it "keeps lines, credits, deductions, invoices and the amount still due adding up after returns, waivers, voids and payments" do
      agreement!(assisted_days: ["2027-01-30"])
      order = cash_sale!(4)
      complete_event!
      settle!
      described_class.invoice!(event: event, actor: admin, invoice_reference: "INV-2027-001", amount_cents: 40_000)
      travel_to(guam(2027, 2, 5, 10))
      described_class.invoice!(event: event, actor: admin, invoice_reference: "INV-2027-002")
      cash_return!(order, tickets: [order.tickets.order(:id).last])
      settle!
      described_class.correct!(event: event, actor: admin, kind: "credit", line: "assisted_day", amount_cents: 5_000,
        reason: "Support package discounted by Leon", idempotency_key: "copa-discount-1")
      described_class.void_invoice!(event: event, actor: admin, invoice_reference: "INV-2027-002", amount_cents: 200,
        reason: "Organizer disputed a late fee", idempotency_key: "copa-void-0001")
      paid = described_class.record_collection!(event: event, actor: admin, amount_cents: 10_000, reference: "Check 1042",
        invoice_reference: "INV-2027-001", received_on: "2027-02-05", idempotency_key: "copa-payment-001")

      expect(paid.totals).to include(charged_cents: 45_200, credited_cents: 5_050, net_charged_cents: 40_150,
        deducted_cents: 0, collected_cents: 10_000, due_cents: 30_150, invoiced_cents: 45_200,
        invoice_voided_cents: 5_250, invoice_paid_cents: 10_000, invoice_open_cents: 29_950)
      expect(paid.open_invoices.map { |invoice| invoice.slice(:reference, :due_on, :open_cents) }).to eq([
        { reference: "INV-2027-001", due_on: Date.new(2027, 2, 16), open_cents: 24_950 },
        { reference: "INV-2027-002", due_on: Date.new(2027, 2, 20), open_cents: 5_000 }
      ])
      expect(paid.entries.last.metadata).to include("received_on" => "2027-02-05")

      statement = PayoutStatement.call(event: event.reload)
      expect_statement_to_reconcile(statement, event)
      fees = statement.fetch(:organizer_fees)
      totals = fees.fetch(:totals)
      expect(fees[:lines].sum { |line| line[:charged_cents] }).to eq(totals[:net_charged_cents])
      expect(fees[:lines].sum { |line| line[:gross_cents] - line[:credited_cents] }).to eq(totals[:net_charged_cents])
      expect(totals[:net_charged_cents] - totals[:deducted_cents] - totals[:collected_cents]).to eq(totals[:due_cents])
      expect(totals[:invoiced_cents] - totals[:invoice_voided_cents] - totals[:invoice_paid_cents])
        .to eq(fees[:invoices].sum { |invoice| invoice[:open_cents] })
      expect(statement[:notes]).to include(a_string_including("INV-2027-001 ($249.50, due Feb 16, 2027)",
        "INV-2027-002 ($50.00, due Feb 20, 2027)"))

      section = "HåfaPass organizer fees"
      expect(fee_rows(PayoutStatement.new(event: event).csv_rows)).to eq([
        [section, "Cash ticket fee (3 × $0.50)", 150, "$2.00 charged, $0.50 credited"],
        [section, "Event support package (1 × $450.00)", 40_000, "2027-01-30; $450.00 charged, $50.00 credited"],
        [section, "Fees charged", 40_150, "$452.00 charged, $50.50 credited"],
        [section, "Taken from card proceeds", 0, nil],
        [section, "Paid to HåfaPass directly", -10_000, nil],
        [section, "Still due", 30_150, nil],
        [section, "Invoiced", 45_200, nil],
        [section, "Invoice withdrawn", -5_250, nil],
        [section, "Paid on invoices", -10_000, nil],
        [section, "Open on invoice INV-2027-001", 24_950, "Due 2027-02-16"],
        [section, "Open on invoice INV-2027-002", 5_000, "Due 2027-02-20"],
        [section, "Open on invoices", 29_950, nil]
      ])
    end

    it "never takes a waived line below $0 when a ticket is returned afterwards" do
      agreement!(assisted_days: [])
      order = cash_sale!(10)
      record_card_sale!(event, ticket_type: card_type, quantity: 40)
      complete_event!
      PayoutReserves.hold!(event: event, actor: admin)
      settle!
      waived = described_class.correct!(event: event, actor: admin, kind: "credit", line: "cash_ticket_fee",
        amount_cents: 500, reason: "Cash ticket fee waived by Leon", idempotency_key: "copa-waive-cash")
      expect(waived.totals).to include(due_cents: 0, deducted_cents: 0)

      cash_return!(order, tickets: [order.tickets.order(:id).last])
      expect(account.count.units).to eq(9)
      expect(account).to be_assessment_current
      expect(account.payout_blocker).to be_nil
      expect { settle! }.not_to change(OrganizerFeeEntry, :count)
      expect(account.totals).to include(due_cents: 0, net_charged_cents: 0)
      expect(account.lines).to contain_exactly(include(key: "cash_ticket_fee", units: 9, charged_cents: 0,
        gross_cents: 500, credited_cents: 500))
      expect(PayoutStatement.call(event: event.reload).dig(:organizer_fees, :totals, :due_cents)).to eq(0)
    end

    it "credits a partly waived line only down to $0" do
      agreement!(assisted_days: [])
      order = cash_sale!(10)
      record_card_sale!(event, ticket_type: card_type, quantity: 40)
      complete_event!
      PayoutReserves.hold!(event: event, actor: admin)
      settle!
      described_class.correct!(event: event, actor: admin, kind: "credit", line: "cash_ticket_fee",
        amount_cents: 200, reason: "Four cash ticket fees waived", idempotency_key: "copa-waive-four")
      cash_return!(order, tickets: order.tickets.order(:id).last(8))
      result = settle!
      expect(result.entries.last(2).map { |entry| [entry.kind, entry.amount_cents] })
        .to eq([["credit", 300], ["deduction_reversal", 300]])
      expect(result.totals).to include(due_cents: 0, deducted_cents: 0, net_charged_cents: 0)
      expect(result.line_charged_cents("cash_ticket_fee")).to eq(0)
    end

    it "binds an idempotency key or invoice number to the whole request" do
      agreement!(assisted_days: [])
      cash_sale!(8)
      complete_event!
      settle!
      described_class.invoice!(event: event, actor: admin, invoice_reference: "INV-A-001", amount_cents: 300)
      expect { described_class.invoice!(event: event, actor: admin, invoice_reference: "INV-A-001", amount_cents: 300) }
        .not_to change(OrganizerFeeEntry, :count)
      expect { described_class.invoice!(event: event, actor: admin, invoice_reference: "INV-A-001") }
        .not_to change(OrganizerFeeEntry, :count)
      # Amounts compare as parsed cents, the way the first request was read.
      expect { described_class.invoice!(event: event, actor: admin, invoice_reference: "INV-A-001", amount_cents: "0300") }
        .not_to change(OrganizerFeeEntry, :count)
      expect { described_class.invoice!(event: event, actor: admin, invoice_reference: "INV-A-001", amount_cents: 400) }
        .to raise_error(described_class::ConflictError, "Invoice INV-A-001 was already recorded for $3.00")

      void = ->(**changes) do
        described_class.void_invoice!(event: event, actor: admin, amount_cents: 100,
          reason: "Organizer disputed one ticket", idempotency_key: "void-key-0001", **changes)
      end
      void.call
      expect { void.call }.not_to change(OrganizerFeeEntry, :count)
      # The amount was named, so the same key without one is a different
      # request (it would void whatever is open), not a replay.
      expect { void.call(amount_cents: nil) }.to raise_error(described_class::ConflictError, /different amount/)
      expect { void.call(amount_cents: " 0100 ") }.not_to change(OrganizerFeeEntry, :count)
      expect { void.call(amount_cents: 50) }.to raise_error(described_class::ConflictError, /different amount/)
      expect { void.call(reason: "A different reason entirely") }.to raise_error(described_class::ConflictError, /different request/)
      expect { void.call(invoice_reference: "INV-A-001") }.to raise_error(described_class::ConflictError, /different request/)
      expect do
        described_class.correct!(event: event, actor: admin, kind: "credit", line: "cash_ticket_fee", amount_cents: 100,
          reason: "Organizer disputed one ticket", idempotency_key: "void-key-0001")
      end.to raise_error(described_class::ConflictError, /different request/)
      expect do
        described_class.record_collection!(event: event, actor: admin, amount_cents: 100, reference: "Check 11",
          idempotency_key: "void-key-0001")
      end.to raise_error(described_class::ConflictError, /different request/)

      described_class.record_collection!(event: event, actor: admin, amount_cents: 100, reference: "Check 12",
        idempotency_key: "payment-key-0001")
      expect do
        described_class.record_collection!(event: event, actor: admin, reference: "Check 12",
          idempotency_key: "payment-key-0001")
      end.to raise_error(described_class::ConflictError, /different amount/)
      expect do
        described_class.record_collection!(event: event, actor: admin, amount_cents: 100, reference: "Check 13",
          idempotency_key: "payment-key-0001")
      end.to raise_error(described_class::ConflictError, /different request/)
      expect(account.entries.count { |entry| entry.source == "manual" && entry.kind != "invoice" }).to eq(2)
    end

    it "binds whether an amount was supplied to the key of a void or correction" do
      agreement!(assisted_days: [])
      cash_sale!(8)
      complete_event!
      settle!
      described_class.invoice!(event: event, actor: admin, invoice_reference: "INV-A-001", amount_cents: 300)

      void = ->(**changes) do
        described_class.void_invoice!(event: event, actor: admin, reason: "Organizer disputed the invoice",
          idempotency_key: "void-omit-0001", **changes)
      end
      void.call
      expect(account.invoice_open_cents).to eq(0)
      expect { void.call }.not_to change(OrganizerFeeEntry, :count)
      expect { void.call(amount_cents: 300) }.to raise_error(described_class::ConflictError, /different amount/)

      correct = ->(**changes) do
        described_class.correct!(event: event, actor: admin, kind: "charge", line: "cash_ticket_fee",
          reason: "Organizer asked for one more ticket", idempotency_key: "correct-key-0001", **changes)
      end
      correct.call(amount_cents: 50)
      expect { correct.call(amount_cents: 50) }.not_to change(OrganizerFeeEntry, :count)
      expect { correct.call }.to raise_error(described_class::ConflictError, /different amount/)
    end

    it "answers a key another event took at the same moment with a conflict, not a server error" do
      other = create(:event, :published, organization: organization, organizer_profile: profile,
        starts_at: guam(2027, 1, 30, 9), ends_at: guam(2027, 1, 30, 18), timezone: "Pacific/Guam")
      agreement!(assisted_days: [], activate: false, on: other)
      described_class.record_collection!(event: other, actor: admin, amount_cents: 100, reference: "Check 77",
        idempotency_key: "shared-race-key")
      agreement!(assisted_days: [], activate: false)
      # The cross-event check before the locks has already passed.
      allow_any_instance_of(described_class).to receive(:key_option).and_return("manual:shared-race-key")
      expect do
        in_savepoint do
          described_class.record_collection!(event: event, actor: admin, amount_cents: 100, reference: "Check 78",
            idempotency_key: "shared-race-key")
        end
      end.to raise_error(described_class::ConflictError, "Idempotency key was already used for another request")

      other_order = record_door_cash_sale!(other, ticket_type: create(:ticket_type, event: other, price_cents: 1200),
        user: seller, quantity: 2)
      Commerce::RefundCreator.call(order: other_order, amount_cents: 500, requested_by: seller,
        reason: "Cash physically returned at the door", idempotency_key: "cash-return-other",
        cash_return: { reference: "Drawer 9 return", returned_at: Time.current.utc.iso8601(6) })
      expect do
        in_savepoint do
          OrganizerFeeUnitReconciliation.create!(organizer_fee_agreement: event.organizer_fee_agreement,
            refund: other_order.refunds.sole, excluded_units: 1, reason: "Wrong event's return")
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /return on its agreement's event/)
    end

    it "invoices nothing new while the event is still selling" do
      agreement!(assisted_days: [])
      described_class.correct!(event: event, actor: admin, kind: "charge", line: "cash_ticket_fee", amount_cents: 300,
        reason: "Six cash tickets found in the drawer log", idempotency_key: "copa-open-charge")
      expect(account).to be_assessment_current
      expect { described_class.invoice!(event: event, actor: admin, invoice_reference: "INV-OPEN-1") }
        .to raise_error(described_class::SettlementError, "Complete the event before invoicing organizer fees")
      expect(account.invoices).to eq([])

      complete_event!
      settle!
      expect(described_class.invoice!(event: event, actor: admin, invoice_reference: "INV-OPEN-1").totals)
        .to include(invoice_open_cents: 300)
    end

    it "invoices only after the reserve is decided while the event has card proceeds" do
      agreement!(assisted_days: [])
      record_card_sale!(event, ticket_type: card_type, quantity: 40)
      complete_event!
      described_class.correct!(event: event, actor: admin, kind: "charge", line: "cash_ticket_fee", amount_cents: 300,
        reason: "Six cash tickets found in the drawer log", idempotency_key: "copa-extra-charge")
      expect { described_class.invoice!(event: event, actor: admin, invoice_reference: "INV-EARLY-1") }
        .to raise_error(described_class::SettlementError, /Hold the chargeback reserve/)
      PayoutReserves.hold!(event: event, actor: admin)
      expect { described_class.invoice!(event: event, actor: admin, invoice_reference: "INV-EARLY-1") }
        .to raise_error(described_class::SettlementError, /settle organizer fees first/)
      expect(settle!.totals).to include(deducted_cents: 300, due_cents: 0, invoice_open_cents: 0)
    end

    it "refuses a payment larger than the open balance of the invoice it names" do
      agreement!(assisted_days: ["2027-01-30"])
      cash_sale!(4)
      complete_event!
      settle!
      described_class.invoice!(event: event, actor: admin, invoice_reference: "INV-OVER-001", amount_cents: 40_000)
      described_class.invoice!(event: event, actor: admin, invoice_reference: "INV-OVER-002")
      expect do
        described_class.record_collection!(event: event, actor: admin, amount_cents: 5_300, reference: "Check 4001",
          invoice_reference: "INV-OVER-002", idempotency_key: "copa-over-named")
      end.to raise_error(described_class::SettlementError, /Only \$52\.00 is open on invoice INV-OVER-002/)
      expect(account.totals).to include(collected_cents: 0, invoice_voided_cents: 0, invoice_open_cents: 45_200)

      paid = described_class.record_collection!(event: event, actor: admin, amount_cents: 5_200, reference: "Check 4002",
        invoice_reference: "INV-OVER-002", idempotency_key: "copa-exact-named")
      expect(paid.totals).to include(collected_cents: 5_200, invoice_paid_cents: 5_200, invoice_voided_cents: 0,
        invoice_open_cents: 40_000)
    end

    it "hands back only what was overpaid outside HåfaPass" do
      agreement!(assisted_days: [])
      cash_sale!(8)
      complete_event!
      settle!
      described_class.record_collection!(event: event, actor: admin, amount_cents: 400, reference: "Check 2001",
        idempotency_key: "copa-full-payment")
      refund = ->(cents, key) do
        described_class.correct!(event: event, actor: admin, kind: "collection_refund", amount_cents: cents,
          reason: "Organizer paid twice by check", idempotency_key: key)
      end
      expect { refund.call(100, "copa-refund-001") }
        .to raise_error(described_class::SettlementError, "Only $0.00 was overpaid outside HåfaPass and can be handed back")
      described_class.record_collection!(event: event, actor: admin, amount_cents: 150, reference: "Check 2002",
        idempotency_key: "copa-overpayment")
      expect { refund.call(200, "copa-refund-002") }.to raise_error(described_class::SettlementError, /Only \$1\.50/)
      expect(refund.call(150, "copa-refund-003").totals).to include(due_cents: 0, collected_cents: 400)
    end

    it "keeps reconciled units within the order's paid tickets and corrects a wrong count with a new decision" do
      agreement!(assisted_days: [])
      order = cash_sale!(3)
      cash_return!(order, amount: 1200, key: "first")
      cash_return!(order, amount: 1200, key: "second")
      first, second = order.refunds.succeeded.order(:id).to_a
      reconcile = ->(refund, units, **extra) do
        described_class.reconcile_return!(event: event, actor: admin, refund_id: refund.id, excluded_units: units,
          reason: "Drawer note for this return", **extra)
      end
      reconcile.call(first, 2)
      expect { reconcile.call(second, 2) }
        .to raise_error(described_class::SettlementError, "The order has 1 paid ticket not already returned")
      reconcile.call(second, 1)
      expect(account.count.units).to eq(0)
      expect(account.blockers).to eq([])

      original = OrganizerFeeUnitReconciliation.find_by!(refund: first)
      corrected = reconcile.call(first, 1, replaces_reconciliation_id: original.id)
      expect(corrected.count.units).to eq(1)
      expect(corrected.count.reconciled_returns.find { |item| item[:refund_id] == first.id }).to include(excluded_units: 1)
      expect(OrganizerFeeUnitReconciliation.where(refund: first).pluck(:excluded_units)).to eq([2, 1])
      expect(AuditLog.where(action: "organizer_fees.return_reconciled").last.before_data).to eq("excluded_units" => 2)
      expect { reconcile.call(first, 0, replaces_reconciliation_id: original.id) }
        .to raise_error(described_class::ConflictError, /already corrected/)
      expect { reconcile.call(first, 3, replaces_reconciliation_id: OrganizerFeeUnitReconciliation.last.id) }
        .to raise_error(described_class::SettlementError, "The order has 2 paid tickets not already returned")
      expect do
        in_savepoint do
          OrganizerFeeUnitReconciliation.create!(organizer_fee_agreement: event.organizer_fee_agreement, refund: second,
            excluded_units: 0, reason: "Supersedes another return", supersedes: original)
        end
      end.to raise_error(ActiveRecord::StatementInvalid, /same return/)
    end

    it "needs no decision for an amount-only return on an order without paid ticket units" do
      agreement!(assisted_days: [])
      order = cash_sale!(2)
      cash_return!(order, amount: 500)
      # A ticket discounted to $0 is not a paid ticket.
      order.order_items.update_all("discount_cents = subtotal_cents")
      count = OrganizerFees::CashTicketCount.call(event.organizer_fee_agreement.reload)
      expect(count.amount_only_returns).to eq([])
      expect(count.blockers).to eq([])
      expect(count.orders.find { |item| item.order_id == order.id }).to have_attributes(units: 0, status: "counted")
    end

    it "counts no units for a positive-priced add-on, and needs no decision for a return on an add-on-only sale" do
      agreement!(assisted_days: [])
      towel = create(:catalog_item, event: event, name: "Copa towel", price_cents: 800)
      mixed = cash_sale!(3)
      mixed.order_items.create!(catalog_item: towel, item_kind: :add_on, name: towel.name, unit_price_cents: 800,
        quantity: 2, subtotal_cents: 1600, discount_cents: 0, fee_cents: 0, tax_cents: 0,
        organizer_proceeds_cents: 1600, organizer_fee_cents: 0, currency: "usd")
      add_on_only = cash_sale!(2)
      cash_return!(add_on_only, amount: 500)
      # Shaped like an add-on-only cash sale: its lines are paid add-ons.
      add_on_only.order_items.update_all(item_kind: OrderItem.item_kinds[:add_on], ticket_type_id: nil,
        catalog_item_id: towel.id)

      count = OrganizerFees::CashTicketCount.call(event.organizer_fee_agreement.reload)
      expect(count.amount_only_returns).to eq([])
      expect(count.blockers).to eq([])
      by_order = count.orders.index_by(&:order_id)
      expect(by_order.fetch(mixed.id)).to have_attributes(sold_units: 3, units: 3, status: "counted")
      expect(by_order.fetch(add_on_only.id)).to have_attributes(sold_units: 0, units: 0, status: "counted")
      complete_event!
      expect(settle!.totals).to include(charged_cents: 150)
    end

    it "blocks when return decisions and selected returns add up to more tickets than the sale had" do
      agreement!(assisted_days: [])
      order = cash_sale!(3)
      cash_return!(order, amount: 500, key: "amount-only")
      refund = order.refunds.succeeded.sole
      original = described_class.reconcile_return!(event: event, actor: admin, refund_id: refund.id, excluded_units: 2,
        reason: "Drawer note: two tickets returned").count.reconciled_returns.sole
      # The amount-only return left every ticket active, so two can still be
      # selected and returned.
      cash_return!(order, tickets: order.tickets.order(:id).first(2), key: "selected")

      count = account.count
      expect(count.orders.find { |item| item.order_id == order.id })
        .to have_attributes(sold_units: 3, selected_units: 2, reconciled_units: 2, excluded_units: 3, units: 0,
          status: "returns_exceed_sold")
      expect(count.blockers).to eq(["Correct the return decisions on 1 cash order that return more tickets than it " \
        "sold before issuing organizer fees"])
      expect(account.payout_blocker).to eq("Settle organizer fees before paying out this event")
      complete_event!
      expect { settle! }.to raise_error(described_class::SettlementError, /return more tickets than it sold/)

      correct = ->(replaces, units) do
        described_class.reconcile_return!(event: event, actor: admin, refund_id: refund.id, excluded_units: units,
          reason: "Recount of the drawer note", replaces_reconciliation_id: replaces)
      end
      expect { correct.call(original[:reconciliation_id], 2) }
        .to raise_error(described_class::SettlementError, "The order has 1 paid ticket not already returned")
      zero = correct.call(original[:reconciliation_id], 0)
      expect(zero.blockers).to eq([])
      one = correct.call(zero.count.reconciled_returns.sole[:reconciliation_id], 1)
      expect(one.count.orders.find { |item| item.order_id == order.id })
        .to have_attributes(excluded_units: 3, units: 0, status: "partly_returned")
      expect(settle!.totals).to include(charged_cents: 0)
    end

    it "rechecks organizer fees when the payout is submitted and releases a reservation they now block" do
      agreement!(assisted_days: [])
      order = cash_sale!(4)
      record_card_sale!(event, ticket_type: card_type, quantity: 10)
      complete_event!
      PayoutReserves.hold!(event: event, actor: admin)
      settle!
      settlement = finalize!
      create(:connected_account, organization: organization)
      # A cash return recorded by amount only commits after the reservation
      # released its locks and before the submission takes them.
      allow_any_instance_of(PayoutCreator).to receive(:reserve!).and_wrap_original do |original, *args|
        original.call(*args).tap { cash_return!(order, amount: 500, key: "between") }
      end
      expect { PayoutCreator.call(settlement: settlement, actor: admin, idempotency_key: "fees-changed-1") }
        .to raise_error(PayoutCreator::PayoutError, "Settle organizer fees before paying out this event")
      payout = Payout.find_by!(idempotency_key: "fees-changed-1")
      expect(payout).to have_attributes(status: "failed", failure_code: "organizer_fees_changed")
      expect(PayoutGateway).not_to have_received(:submit)
      expect(AuditLog.where(auditable: payout, action: "payout.submission_requested")).to be_empty
      expect(PayoutSchedule.for(event).in_flight_cents).to eq(0)
    end

    it "counts the payout being submitted as proceeds when rechecking organizer fees" do
      agreement!(assisted_days: [])
      cash_sale!(4)
      record_card_sale!(event, ticket_type: card_type, quantity: 10)
      complete_event!
      PayoutReserves.hold!(event: event, actor: admin)
      settle!
      settlement = finalize!
      create(:connected_account, organization: organization)
      # A manual charge after the reservation leaves assessments current and no
      # blocker, but puts a fee due that is not invoiced. The reserved payout is
      # no longer owed proceeds, so only its own amount keeps the guard shut.
      allow_any_instance_of(PayoutCreator).to receive(:reserve!).and_wrap_original do |original, *args|
        original.call(*args).tap do
          described_class.correct!(event: event, actor: admin, kind: "charge", line: "cash_ticket_fee", amount_cents: 50,
            reason: "Organizer asked for one more ticket", idempotency_key: "late-charge-0001")
        end
      end
      expect { PayoutCreator.call(settlement: settlement, actor: admin, idempotency_key: "late-charge-1") }
        .to raise_error(PayoutCreator::PayoutError, "Settle organizer fees before paying out this event")
      expect(Payout.find_by!(idempotency_key: "late-charge-1"))
        .to have_attributes(status: "failed", failure_code: "organizer_fees_changed")
      expect(PayoutGateway).not_to have_received(:submit)
      expect(PayoutSchedule.for(event).in_flight_cents).to eq(0)
    end

    it "validates when a payment was received" do
      agreement!(assisted_days: [], activate: false)
      collect = ->(received_on) do
        described_class.record_collection!(event: event, actor: admin, amount_cents: 100, reference: "Check 3001",
          received_on: received_on, idempotency_key: "received-#{received_on.hash.abs}")
      end
      expect { collect.call("2027-13-01") }.to raise_error(described_class::SettlementError, /must be a date/)
      expect { collect.call("next week") }.to raise_error(described_class::SettlementError, /must be a date/)
      expect { collect.call("2027-01-31") }.to raise_error(described_class::SettlementError, /cannot be in the future/)
      expect { collect.call("123-45-6789") }.to raise_error(described_class::SettlementError, BackupWithholding::TIN_WARNING)
      expect(collect.call("2027-01-29").entries.last.metadata).to include("received_on" => "2027-01-29")

      # The receipt date is part of the request a key binds.
      keyed = ->(received_on) do
        described_class.record_collection!(event: event, actor: admin, amount_cents: 100, reference: "Check 3002",
          received_on: received_on, idempotency_key: "received-replay-1")
      end
      keyed.call("2027-01-28")
      expect { keyed.call("2027-01-28") }.not_to change(OrganizerFeeEntry, :count)
      expect { keyed.call("2027-01-27") }.to raise_error(described_class::ConflictError, /different request/)
      expect { keyed.call(nil) }.to raise_error(described_class::ConflictError, /different request/)
      expect(account.entries.last.metadata).to include("received_on" => "2027-01-28")
    end
  end
end
