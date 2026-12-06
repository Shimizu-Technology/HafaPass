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

  def agreement!(assisted_days: ["2027-01-30"], activate: true)
    OrganizerFees::AgreementManager.save_draft!(event: event, actor: admin, attributes: {
      terms_revision: "copa-2027-terms-2026-12-04", covered_sales_starts_at: "2027-01-01T00:00",
      covered_sales_ends_at: "2027-02-01T00:00", organizer_assent_at: "2026-12-10T09:00",
      organizer_assent_reference: "Reply email from Marianas Open, Dec 10 2026", assisted_days: assisted_days
    })
    return event.reload.organizer_fee_agreement unless activate

    OrganizerFees::AgreementManager.activate!(event: event, actor: admin,
      approval_reference: "Leon activation approval email, Dec 12 2026")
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
      expect { reconcile.call(4) }.to raise_error(described_class::SettlementError, "The order sold 3 paid tickets")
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
      schedule = PayoutSchedule.for(event)
      expect(schedule.custodial_net_cents).to eq(67_940)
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
        ["HåfaPass organizer fees", "Deducted from card proceeds", 45_500, nil],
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
      expect(invoiced.latest_invoice).to have_attributes(invoice_due_on: Date.new(2027, 2, 16), amount_cents: 15_454)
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
        .to raise_error(PayoutCreator::PayoutError)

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
end
