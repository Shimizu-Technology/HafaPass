# frozen_string_literal: true

require "rails_helper"

# Two-connection PostgreSQL concurrency specs for Waivers v2 (docs/LOCKING.md).
# Verifies that signing a waiver via a sign-later link serializes cleanly without
# deadlock or stale attribution against:
# 1. Concurrent ticket transfer acceptance (both interleavings).
# 2. Concurrent ticket cancellation (both interleavings).
RSpec.describe "Waiver signing concurrency", :non_transactional do
  self.use_transactional_tests = false

  def clean_test_data
    unless Rails.env.test? && ActiveRecord::Base.connection_db_config.database.end_with?("_test")
      raise "Isolated test database required"
    end

    ActiveRecord::Base.connection.execute(<<~SQL)
      TRUNCATE TABLE waiver_signing_links, waiver_acceptances, event_waivers, ticket_transfers,
        tickets, order_items, orders, ticket_type_included_events, ticket_types, events, organizer_profiles, organizations,
        users, audit_logs, audit_write_failures, message_deliveries, site_settings
      RESTART IDENTITY CASCADE
    SQL
  end

  before do
    raise "Concurrency fixtures require test" unless Rails.env.test?

    clean_test_data
    allow(EmailService).to receive(:send_waiver_sign_link_async)
    allow(EmailService).to receive(:send_ticket_transfer_async)
    allow(ClerkIdentity).to receive(:email_matches?).and_return(true)
  end

  after do
    clean_test_data
    expect(ActiveRecord::Base.connection_pool.stat[:busy]).to be <= 1
  end

  def run_concurrently(count, ready_timeout: 15)
    ready = Queue.new
    go = Queue.new
    results = Array.new(count)
    threads = count.times.map do |idx|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |conn|
          conn.execute("SET lock_timeout = '5s'")
          ready << [:ready, idx]
          signal = go.pop
          next unless signal == :go

          results[idx] = begin
            [:ok, yield(idx)]
          rescue StandardError => e
            [:error, e]
          ensure
            conn.execute("RESET lock_timeout")
          end
        end
      rescue StandardError => e
        ready << [:setup_error, idx, e]
      end
    end

    setup_errors = []
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + ready_timeout
    count.times do
      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      item = remaining.positive? ? ready.pop(timeout: remaining) : nil
      if item.nil?
        setup_errors << RuntimeError.new("Timed out waiting for concurrent worker readiness")
        break
      end
      setup_errors << item[2] if item[0] == :setup_error
    end

    if setup_errors.any?
      count.times { go << :abort }
      threads.each { |t| t.join(5) }
      raise setup_errors.first
    end

    count.times { go << :go }
    threads.each { |t| t.join(30) }
    results
  ensure
    go&.close
    threads&.each { |t| t.join(5) if t.alive? }
  end

  let(:profile) { create(:organizer_profile) }
  let(:event) { create(:event, :published, organizer_profile: profile, organization: profile.organization, starts_at: 3.days.from_now, transfers_enabled: true) }
  let(:ticket_type) { create(:ticket_type, event: event, price_cents: 0, quantity_available: 10) }
  let(:waiver) { create(:event_waiver, event: event, title: "Player Waiver", version: "1.0", required: true, active: true) }
  let(:buyer) { create(:user, email: "buyer@example.test") }
  let(:recipient) { create(:user, email: "recipient@example.test") }

  def create_ticket_and_link
    order = create(:order, event: event, user: buyer, buyer_email: buyer.email, subtotal_cents: 0, service_fee_cents: 0, total_cents: 0)
    ticket = create(:ticket, event: event, order: order, ticket_type: ticket_type, holder_user: buyer, holder_email: buyer.email, attendee_name: "Original Player", attendee_email: buyer.email)
    link = Waivers::SigningLinks.issue!(ticket: ticket, send_email: false)[:link]
    [order, ticket, link]
  end

  it "serializes waiver signing racing a ticket transfer acceptance without deadlock or misattribution" do
    waiver
    _order, ticket, link = create_ticket_and_link
    transfer = TicketTransfers::Manager.create!(ticket: ticket, recipient_email: recipient.email, initiated_by: buyer)
    raw_sign_token = link.raw_token
    transfer_token = TicketTransferCredential.issue(transfer)

    results = run_concurrently(2) do |idx|
      if idx == 0
        Waivers::SignViaLink.sign!(
          token: raw_sign_token,
          waivers_payload: [{ event_waiver_id: waiver.id, version: "1.0", participant_name: "Original Player", signed_name: "Original Player" }]
        )
      else
        TicketTransfers::Manager.accept!(token: transfer_token, user: recipient)
      end
    end

    # Neither connection deadlocks or hits a lock timeout
    results.each do |status, value|
      if status == :error
        expect(value).not_to be_a(ActiveRecord::Deadlocked)
        expect(value).not_to be_a(ActiveRecord::LockWaitTimeout)
      end
    end

    # Transfer always succeeds; after transfer, ticket belongs to recipient at waiver_generation 1
    expect(results[1].first).to eq(:ok)
    ticket.reload
    expect(ticket.holder_user_id).to eq(recipient.id)
    expect(ticket.waiver_generation).to eq(1)

    # Regardless of which committed first, the new holder (generation 1) MUST NOT inherit the old holder's signature
    expect(Waivers::TicketStatus.for(ticket).waiver_signed?).to be(false)
    expect(WaiverAcceptance.where(ticket: ticket, holder_generation: 1)).to be_empty

    if results[0].first == :ok
      # Signing won first: historical gen-0 acceptance preserved, old link used/revoked
      expect(WaiverAcceptance.where(ticket: ticket, holder_generation: 0).count).to eq(1)
    else
      # Transfer won first: signing cleanly refused with SigningError
      expect(results[0][1]).to be_a(Waivers::SignViaLink::SigningError)
      expect(link.reload.revoked_at).to be_present
    end
  end

  it "serializes waiver signing racing ticket cancellation without deadlock or invalid state" do
    waiver
    _order, ticket, link = create_ticket_and_link
    raw_sign_token = link.raw_token

    results = run_concurrently(2) do |idx|
      if idx == 0
        Waivers::SignViaLink.sign!(
          token: raw_sign_token,
          waivers_payload: [{ event_waiver_id: waiver.id, version: "1.0", participant_name: "Original Player", signed_name: "Original Player" }]
        )
      else
        ticket.with_entry_lock do
          ticket.cancel_unused_and_release_inventory!(reason: "buyer_cancelled")
        end
      end
    end

    results.each do |status, value|
      if status == :error
        expect(value).not_to be_a(ActiveRecord::Deadlocked)
        expect(value).not_to be_a(ActiveRecord::LockWaitTimeout)
      end
    end

    expect(results[1].first).to eq(:ok)
    expect(ticket.reload).to be_cancelled

    if results[0].first == :ok
      # Signing committed first; historical acceptance stays append-only, ticket is cancelled
      expect(WaiverAcceptance.where(ticket: ticket).count).to eq(1)
    else
      # Cancellation committed first; signing cleanly refused with SigningError and zero acceptances created
      expect(results[0][1]).to be_a(Waivers::SignViaLink::SigningError)
      expect(WaiverAcceptance.where(ticket: ticket)).to be_empty
      expect(link.reload.revoked_at).to be_present
    end
  end

  it "serializes whole-pass transfer acceptance racing parent waiver signing across a 2-admission family pass without deadlock or lock upgrade" do
    night1 = create(:event, :published, organizer_profile: profile, organization: profile.organization, title: "Night 1", starts_at: 3.days.from_now, ends_at: 3.days.from_now + 3.hours, transfers_enabled: true)
    night2 = create(:event, :published, organizer_profile: profile, organization: profile.organization, title: "Night 2", starts_at: 4.days.from_now, ends_at: 4.days.from_now + 3.hours, transfers_enabled: true)
    pass_type = create(:ticket_type, event: event, name: "Family Pass", is_pass: true, admissions_per_night: 2, pass_transfer_cap: 2, price_cents: 0, quantity_available: 10)
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night1)
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night2)
    w1 = create(:event_waiver, event: night1, title: "Night 1 Waiver", version: "1.0", required: true, active: true)
    w2 = create(:event_waiver, event: night2, title: "Night 2 Waiver", version: "1.0", required: true, active: true)

    order = Commerce::OrderCreator.call(
      event: event,
      user: buyer,
      line_items: [{ ticket_type_id: pass_type.id, quantity: 1 }],
      buyer_name: "Original Family",
      buyer_email: buyer.email,
      payment_required: false
    ).order
    parent = order.tickets.find_by!(parent_ticket_id: nil)
    children = order.tickets.where(parent_ticket_id: parent.id).to_a
    link_adm1 = parent.waiver_signing_links.find_by!(pass_admission_number: 1)
    transfer = TicketTransfers::Manager.create!(ticket: parent, recipient_email: recipient.email, initiated_by: buyer)

    raw_sign_token = link_adm1.raw_token
    transfer_token = TicketTransferCredential.issue(transfer)

    results = run_concurrently(2) do |idx|
      if idx == 0
        Waivers::SignViaLink.sign!(
          token: raw_sign_token,
          waivers_payload: [w1, w2].map { |w| { event_waiver_id: w.id, version: "1.0", participant_name: "Original Family", signed_name: "Original Family" } }
        )
      else
        TicketTransfers::Manager.accept!(token: transfer_token, user: recipient)
      end
    end

    results.each do |status, value|
      if status == :error
        expect(value).not_to be_a(ActiveRecord::Deadlocked)
        expect(value).not_to be_a(ActiveRecord::LockWaitTimeout)
      end
    end

    # Whole-pass transfer always succeeds, rotating waiver_generation on parent and every child admission
    expect(results[1].first).to eq(:ok)
    parent.reload
    expect(parent.holder_user_id).to eq(recipient.id)
    expect(parent.waiver_generation).to eq(1)
    children.each do |child|
      child.reload
      expect(child.holder_user_id).to eq(recipient.id)
      expect(child.waiver_generation).to eq(1)
      expect(Waivers::TicketStatus.for(child).waiver_signed?).to be(false)
    end

    # Two fresh links issued on parent for generation 1 (one per admission)
    gen1_links = parent.waiver_signing_links.active_links.where(holder_generation: 1).order(:pass_admission_number).to_a
    expect(gen1_links.map(&:pass_admission_number)).to eq([1, 2])
    expect(WaiverAcceptance.where(ticket: parent, holder_generation: 1)).to be_empty

    if results[0].first == :ok
      expect(WaiverAcceptance.where(ticket: parent, holder_generation: 0, pass_admission_number: 1).count).to eq(2)
    else
      expect(results[0][1]).to be_a(Waivers::SignViaLink::SigningError)
      expect(link_adm1.reload.revoked_at).to be_present
    end
  end
end
