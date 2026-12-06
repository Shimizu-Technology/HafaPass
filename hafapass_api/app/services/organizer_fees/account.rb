# frozen_string_literal: true

module OrganizerFees
  # Read-only view of one event's organizer fee account: what the active
  # agreement charges now, what the entries already record, and what may still
  # be deducted from this event's card proceeds. Every total is a sum of
  # OrganizerFeeEntry rows; nothing else stores a fee balance.
  class Account
    LINE_LABELS = {
      "cash_ticket_fee" => "Cash ticket fee",
      "assisted_day" => "Event support package"
    }.freeze

    attr_reader :event, :agreement

    def self.for(event)
      new(event)
    end

    def initialize(event, agreement: nil)
      @event = event
      @agreement = agreement || event.organizer_fee_agreement
    end

    def present?
      agreement.present?
    end

    # Charges are only ever assessed for an active agreement of this event's
    # own organization. A draft, a missing agreement or a mismatch charges $0.
    def chargeable?
      agreement.present? && agreement.chargeable_for?(event)
    end

    def entries
      @entries ||= agreement ? agreement.organizer_fee_entries.order(:sequence).to_a : []
    end

    def count
      return @count if defined?(@count)

      @count = chargeable? ? CashTicketCount.call(agreement) : nil
    end

    def blockers
      count&.blockers || []
    end

    # What each line should be charged in total now: count × rate, agreed
    # days × day rate. Zero unless the agreement is chargeable.
    def targets
      @targets ||= OrganizerFeeAgreement::LINES.index_with do |line|
        next 0 unless chargeable?

        line == "cash_ticket_fee" ? count.units * agreement.cash_ticket_fee_cents : assisted_day_cents
      end
    end

    def assisted_day_cents
      agreement.assisted_dates.size * agreement.assisted_day_rate_cents
    end

    # What earlier assessments recorded per line. Manual corrections are kept
    # out, so re-assessing never undoes an audited correction.
    def assessed
      @assessed ||= OrganizerFeeAgreement::LINES.index_with do |line|
        entries.select { |entry| entry.source == "assessment" && entry.line == line }.sum(&:due_delta_cents)
      end
    end

    # Finance's own charges (+) and credits (−) on a line.
    def manual_cents(line)
      entries.select { |entry| entry.source == "manual" && entry.line == line }.sum(&:due_delta_cents)
    end

    # What the assessments on a line should add up to. Normally the target;
    # after a manual credit (a waiver) it never drops below that credit, so a
    # later return on a waived line cannot take the line below $0 and invent
    # money HåfaPass owes the organizer.
    def assessment_target(line)
      [targets.fetch(line), -manual_cents(line)].max
    end

    def assessment_deltas
      targets.keys.to_h { |line| [line, assessment_target(line) - assessed.fetch(line)] }
    end

    def assessment_current?
      assessment_deltas.values.all?(&:zero?)
    end

    def sum_of(*kinds)
      entries.select { |entry| kinds.include?(entry.kind) }.sum(&:amount_cents)
    end

    def charged_cents = sum_of("charge")
    def credited_cents = sum_of("credit")
    def net_charged_cents = charged_cents - credited_cents
    def deducted_cents = sum_of("deduction") - sum_of("deduction_reversal")
    def collected_cents = sum_of("collection") - sum_of("collection_refund")
    def invoiced_cents = sum_of("invoice")
    def invoice_voided_cents = sum_of("invoice_void")

    # Collections applied to invoices (each collection's invoice delta).
    def invoice_paid_cents
      -entries.select { |entry| entry.kind == "collection" }.sum(&:invoice_delta_cents)
    end

    # Still owed by the organizer. Negative: HåfaPass holds more than is owed.
    def due_cents
      entries.sum(&:due_delta_cents)
    end

    # Invoiced and not yet paid or withdrawn.
    def invoice_open_cents
      entries.sum(&:invoice_delta_cents)
    end

    # Due and not on an invoice: the only part a deduction may take.
    def uninvoiced_due_cents
      [due_cents - invoice_open_cents, 0].max
    end

    def line_charged_cents(line)
      entries.select { |entry| entry.line == line }.sum(&:due_delta_cents)
    end

    def line_gross_cents(line)
      entries.select { |entry| entry.line == line && entry.kind == "charge" }.sum(&:amount_cents)
    end

    def line_credited_cents(line)
      entries.select { |entry| entry.line == line && entry.kind == "credit" }.sum(&:amount_cents)
    end

    # Every invoice with what is still open on it. A withdrawal or payment
    # that names an invoice reduces that invoice; one that names none reduces
    # the oldest open invoices first. The open amounts add up to
    # invoice_open_cents.
    def invoices
      @invoices ||= entries.each_with_object([]) do |entry, invoices|
        if entry.kind == "invoice"
          invoices << { reference: entry.invoice_reference, due_on: entry.invoice_due_on,
            issued_on: entry.created_at && PayoutCalendar.local_date(entry.created_at, event),
            amount_cents: entry.amount_cents, voided_cents: 0, paid_cents: 0, open_cents: entry.amount_cents }
        elsif entry.invoice_delta_cents.negative?
          field = entry.kind == "invoice_void" ? :voided_cents : :paid_cents
          named = invoices.select { |invoice| invoice[:reference] == entry.invoice_reference }
          remaining = -entry.invoice_delta_cents
          (named + (invoices - named)).each do |invoice|
            applied = [remaining, invoice[:open_cents]].min
            next unless applied.positive?

            invoice[field] += applied
            invoice[:open_cents] -= applied
            remaining -= applied
          end
        end
      end
    end

    def open_invoices
      invoices.select { |invoice| invoice[:open_cents].positive? }
    end

    # Lines for statements and the finance view.
    def lines
      return [] unless agreement

      OrganizerFeeAgreement::LINES.filter_map do |line|
        charged = line_charged_cents(line)
        next if charged.zero? && targets.fetch(line).zero? && !line_configured?(line)

        line_json(line, charged)
      end
    end

    # PayoutCreator's guard for an event with active organizer fees: no
    # payout leaves while the assessment is out of date, a fee blocker is
    # open, or fees that this event's proceeds could cover are not deducted.
    # At submission, the payout being submitted is already reserved; pass it
    # as pending_payout so its own amount still counts as proceeds, exactly
    # as when it was reserved.
    def payout_blocker(schedule = PayoutSchedule.for(event), pending_payout: nil)
      return unless chargeable?

      owed = schedule.owed_cents + (pending_payout&.amount_cents || 0)
      return if blockers.empty? && assessment_current? && !(uninvoiced_due_cents.positive? && owed.positive?)

      "Settle organizer fees before paying out this event"
    end

    def totals
      {
        charged_cents: charged_cents,
        credited_cents: credited_cents,
        net_charged_cents: net_charged_cents,
        deducted_cents: deducted_cents,
        collected_cents: collected_cents,
        invoiced_cents: invoiced_cents,
        invoice_voided_cents: invoice_voided_cents,
        invoice_paid_cents: invoice_paid_cents,
        invoice_open_cents: invoice_open_cents,
        due_cents: due_cents,
        uninvoiced_due_cents: uninvoiced_due_cents
      }
    end

    private

    def line_configured?(line)
      line == "assisted_day" ? agreement.assisted_dates.any? : agreement.cash_ticket_fee_cents.positive?
    end

    # charged_cents is the line's net (charges less credits), so the lines add
    # up to net_charged_cents; gross and credited explain it. The count is the
    # current one once the assessment is current (a capped return on a waived
    # line posts nothing), else what the last assessment recorded.
    def line_json(line, charged)
      last = entries.reverse.find { |entry| entry.source == "assessment" && entry.line == line }
      current = chargeable? && assessment_current?
      base = { key: line, label: LINE_LABELS.fetch(line), charged_cents: charged,
               gross_cents: line_gross_cents(line), credited_cents: line_credited_cents(line) }
      if line == "cash_ticket_fee"
        units = current ? count.units : last&.units || 0
        base.merge(units: units, rate_cents: last&.rate_cents || agreement.cash_ticket_fee_cents)
      else
        dates = current ? agreement.assisted_dates : last&.assisted_days || agreement.assisted_dates
        base.merge(units: dates.size, rate_cents: last&.rate_cents || agreement.assisted_day_rate_cents,
          dates: dates.map(&:iso8601))
      end
    end
  end
end
