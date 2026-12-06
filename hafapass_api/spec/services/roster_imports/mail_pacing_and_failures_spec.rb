# frozen_string_literal: true

require "rails_helper"

RSpec.describe "RosterImports a1.03 pilot pacing, priority latency, provider failures, and rollback compatibility" do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:owner) { create(:user) }
  let!(:owner_membership) { create(:organization_membership, organization: organization, user: owner, role: :owner, status: :active) }
  let(:event) do
    create(
      :event,
      organization: organization,
      title: "Copa de Marianas 2027",
      status: :published,
      max_capacity: 500,
      starts_at: 7.days.from_now,
      ends_at: 7.days.from_now + 8.hours
    )
  end
  let(:athlete_type) do
    create(
      :ticket_type,
      event: event,
      name: "Athlete Comp Pass",
      price_cents: 0,
      quantity_available: 100,
      visibility: :hidden,
      is_pass: false,
      max_per_buyer: nil
    )
  end
  let(:spectator_type) do
    create(
      :ticket_type,
      event: event,
      name: "Spectator GA",
      price_cents: 2500,
      quantity_available: 100,
      visibility: "public",
      is_pass: false
    )
  end
  let(:bulk_hold) { InventoryAllocation.create!(ticket_type: athlete_type, name: "Bulk Hold", purpose: "comps", quantity: 80) }
  let(:late_hold) { InventoryAllocation.create!(ticket_type: athlete_type, name: "Late Hold", purpose: "comps", quantity: 20) }
  let!(:roster_config) do
    RosterImports::ConfigurationManager.configure!(
      organization: organization,
      event: event,
      actor: owner,
      ticket_type_id: athlete_type.id,
      bulk_inventory_allocation_id: bulk_hold.id,
      late_inventory_allocation_id: late_hold.id
    )
  end

  def with_mail_release_enabled
    prev_flag = ENV["ROSTER_IMPORT_MAIL_RELEASE_ENABLED"]
    prev_spacing = ENV["ROSTER_MAIL_MIN_SPACING_SECONDS"]
    ENV["ROSTER_IMPORT_MAIL_RELEASE_ENABLED"] = "true"
    ENV["ROSTER_MAIL_MIN_SPACING_SECONDS"] = "2.0"
    yield
  ensure
    prev_flag.nil? ? ENV.delete("ROSTER_IMPORT_MAIL_RELEASE_ENABLED") : ENV["ROSTER_IMPORT_MAIL_RELEASE_ENABLED"] = prev_flag
    prev_spacing.nil? ? ENV.delete("ROSTER_MAIL_MIN_SPACING_SECONDS") : ENV["ROSTER_MAIL_MIN_SPACING_SECONDS"] = prev_spacing
  end

  def issue_pilot_ticket!(index)
    result = RosterImports::ManualIssuer.call(
      organization: organization,
      event: event,
      actor: owner,
      channel: "pre_event",
      display_name: "Pilot Athlete #{index}",
      email: "pilot#{index}@example.test",
      member_id: "PILOT-#{index}",
      idempotency_key: "pilot-#{index}-#{SecureRandom.uuid}"
    )
    RosterParticipantTicket.find_by!(order_id: result.order.id)
  end

  before do
    clear_enqueued_jobs
    EmailRateSlot.delete_all
  end

  describe "permissioned pilot of 5 synthetic tickets alongside a normal paid receipt" do
    it "paces bulk sends on :marketing, preserves immediate priority :emails lane for paid receipts, verifies guest links and quota headroom" do
      with_mail_release_enabled do
        pilot_pts = (1..5).map { |i| issue_pilot_ticket!(i) }

        quota_before = RosterImports::MailPacer.quota_status(event: event)
        expect(quota_before[:held_pending_release]).to eq(5)
        expect(quota_before[:sufficient_headroom_for_held]).to be(true)
        expect(quota_before[:min_spacing_seconds]).to eq(2.0)

        release_result = RosterImports::MailReleaser.call(
          organization: organization,
          event: event,
          actor: owner,
          participant_ticket_ids: pilot_pts.map(&:id),
          release_reference: "pilot-5-synthetic"
        )
        expect(release_result.released_count).to eq(5)

        # Normal paid checkout receipt queued concurrently
        paid_order = create(:order, event: event, user: nil, status: :completed, buyer_email: "paid-buyer@example.test")
        create(:ticket, order: paid_order, event: event, ticket_type: spectator_type)
        paid_delivery = EmailService.send_order_confirmation_async(paid_order)

        bulk_jobs = enqueued_jobs.select { |j| j[:job] == MessageDeliveryJob && j[:queue] == "marketing" }
        priority_jobs = enqueued_jobs.select { |j| j[:job] == MessageDeliveryJob && j[:queue] == "emails" }

        expect(bulk_jobs.size).to eq(5)
        expect(priority_jobs.size).to eq(1)
        expect(priority_jobs.sole[:args]).to eq([paid_delivery.id])
        # Priority paid receipt has zero bulk delay
        expect(priority_jobs.sole[:at]).to be_nil

        # Bulk sends are strictly spaced by at least 2.0s
        scheduled_times = release_result.items.map(&:scheduled_at)
        scheduled_times.each_cons(2) do |earlier, later|
          expect(later - earlier).to be >= 1.99
        end

        # Execute all deliveries (simulated transport; zero real Resend calls) and verify usable guest links
        release_result.items.each do |item|
          delivery = MessageDelivery.find(item.delivery_id)
          MessageDeliveryJob.perform_now(delivery.id)
          delivery.reload
          expect(delivery.status).to eq("sent")
          expect(delivery.recipient).to match(/\Apilot[1-5]@example\.test\z/)

          raw_token = delivery.effective_outbound_payload["html"][/#guest_token=([^"&'\s<>]+)/, 1]
          expect(raw_token).to be_present
          expect(GuestOrderAccess.find(CGI.unescape(raw_token))&.id).to eq(item.order_id)
        end

        MessageDeliveryJob.perform_now(paid_delivery.id)
        expect(paid_delivery.reload.status).to eq("sent")
      end
    end

    it "executes a 12-ticket batch cleanly on real SolidQueueAdapter without double-reserving slots or deferring forever (B1)" do
      with_mail_release_enabled do
        previous_adapter = ActiveJob::Base.queue_adapter
        ActiveJob::Base.queue_adapter = :solid_queue
        allow(EmailService).to receive(:configured?).and_return(true)
        sent_ids = []
        allow(Resend::Emails).to receive(:send) do |_params|
          sent_ids << "re_sq_#{sent_ids.size + 1}"
          { "id" => sent_ids.last }
        end
        sleep_calls = 0
        allow(EmailRateSlot).to receive(:sleep) { sleep_calls += 1 }

        begin
          SolidQueue::Job.delete_all
          batch_pts = (1..12).map { |i| issue_pilot_ticket!(300 + i) }
          base_time = Time.current.change(usec: 0)

          travel_to(base_time)
          release_result = RosterImports::MailReleaser.call(
            organization: organization,
            event: event,
            actor: owner,
            participant_ticket_ids: batch_pts.map(&:id),
            release_reference: "solid-queue-12-batch"
          )
          expect(release_result.released_count).to eq(12)

          sq_jobs = SolidQueue::Job.where(class_name: "MessageDeliveryJob", queue_name: "marketing").order(:id).to_a
          expect(sq_jobs.size).to eq(12)

          slot_after_release = EmailRateSlot.peek_available_at
          expect(slot_after_release).to be >= base_time + 23.seconds

          # Early execution (> MAX_INLINE_PACE_WAIT before reserved slot) re-enqueues
          # for its SAME reserved slot without advancing EmailRateSlot again.
          last_delivery = MessageDelivery.find(release_result.items.last.delivery_id)
          expect(last_delivery.paced_slot_at).to be >= base_time + 21.seconds
          MessageDeliveryJob.perform_now(last_delivery.id)
          expect(last_delivery.reload.status).to eq("queued")
          expect(EmailRateSlot.peek_available_at).to eq(slot_after_release)

          # Walking through each ticket at its reserved slot sends ALL 12 cleanly
          # with zero extra slot reservations, zero deferrals, and zero sleeps.
          release_result.items.each do |item|
            delivery = MessageDelivery.find(item.delivery_id)
            travel_to(delivery.paced_slot_at)
            MessageDeliveryJob.perform_now(delivery.id)
            expect(delivery.reload.status).to eq("sent")
          end

          expect(sent_ids.size).to eq(12)
          expect(sleep_calls).to eq(0)
          expect(EmailRateSlot.peek_available_at).to eq(slot_after_release)
        ensure
          travel_back
          SolidQueue::Job.delete_all
          ActiveJob::Base.queue_adapter = previous_adapter
        end
      end
    end

    it "defers subsequent batch tickets past an active 429 cooldown on SolidQueueAdapter, then sends cleanly once cooldown passes (B1)" do
      with_mail_release_enabled do
        previous_adapter = ActiveJob::Base.queue_adapter
        ActiveJob::Base.queue_adapter = :solid_queue
        allow(EmailService).to receive(:configured?).and_return(true)

        begin
          SolidQueue::Job.delete_all
          pt1 = issue_pilot_ticket!(401)
          pt2 = issue_pilot_ticket!(402)
          base_time = Time.current.change(usec: 0)

          travel_to(base_time)
          rel = RosterImports::MailReleaser.call(
            organization: organization, event: event, actor: owner,
            participant_ticket_ids: [pt1.id, pt2.id]
          )
          d1 = MessageDelivery.find(rel.items.first.delivery_id)
          d2 = MessageDelivery.find(rel.items.second.delivery_id)

          # Ticket 1 hits a 429 with Retry-After: 17s
          rate_error = Resend::Error::RateLimitExceededError.new("Too many requests", 429, { "retry-after" => "17" })
          allow(Resend::Emails).to receive(:send).and_raise(rate_error)
          MessageDeliveryJob.perform_now(d1.id)
          expect(d1.reload.status).to eq("failed")
          expect(EmailRateSlot.peek_backoff_until).to be >= base_time + 16.seconds

          # Ticket 2 wakes up at T+2s (inside the 17s cooldown) -> defers past cooldown
          allow(Resend::Emails).to receive(:send).and_return({ "id" => "re_after_cooldown_402" })
          travel_to(d2.paced_slot_at)
          MessageDeliveryJob.perform_now(d2.id)
          expect(d2.reload.status).to eq("queued")
          expect(d2.paced_slot_at).to be >= base_time + 16.seconds

          # Once time reaches ticket 2's rescheduled slot past cooldown, it sends cleanly
          travel_to(d2.paced_slot_at)
          MessageDeliveryJob.perform_now(d2.id)
          expect(d2.reload.status).to eq("sent")
        ensure
          travel_back
          SolidQueue::Job.delete_all
          ActiveJob::Base.queue_adapter = previous_adapter
        end
      end
    end

    it "reports quota headroom safely without leaking another organization's raw platform email count" do
      with_mail_release_enabled do
        other_org = create(:organization)
        other_event = create(:event, organization: other_org, status: :published, starts_at: 7.days.from_now)
        other_order = create(:order, event: other_event, status: :completed, buyer_email: "other-org@example.test")
        3.times do |i|
          MessageDelivery.create!(
            order: other_order,
            event: other_event,
            channel: "email",
            template: "order_confirmation",
            recipient: "other-org-#{i}@example.test",
            provider: "simulated",
            idempotency_key: "other-org-quota/#{other_order.id}/#{i}",
            status: :sent,
            sent_at: 10.minutes.ago
          )
        end

        own_order = create(:order, event: event, status: :completed, buyer_email: "own-org@example.test")
        MessageDelivery.create!(
          order: own_order,
          event: event,
          channel: "email",
          template: "order_confirmation",
          recipient: "own-org@example.test",
          provider: "simulated",
          idempotency_key: "own-org-quota/#{own_order.id}",
          status: :sent,
          sent_at: 5.minutes.ago
        )

        issue_pilot_ticket!(501)
        quota = RosterImports::MailPacer.quota_status(event: event)
        expect(quota).not_to have_key(:sent_or_queued_last_24h)
        expect(quota).not_to have_key(:daily_quota_limit)
        expect(quota).not_to have_key(:remaining_daily_headroom)
        expect(quota).not_to have_key(:rate_slot_available_at)
        expect(quota[:organization_sent_or_queued_last_24h]).to eq(1)
        expect(quota[:next_batch_size]).to eq(1)
        expect(quota[:max_batch_size]).to eq(RosterImports::MailReleaser::DEFAULT_BATCH_LIMIT)
        expect(quota[:headroom_status]).to eq("available")
        expect(quota[:sufficient_headroom_for_next_batch]).to be(true)
        expect(quota[:sufficient_headroom_for_held]).to be(true)
      end
    end
  end

  describe "429 with and without provider timing, bounce, suppression, unknown, and lost enqueue" do
    let(:pt) { issue_pilot_ticket!(99) }

    before do
      allow(EmailService).to receive(:configured?).and_return(true)
      allow(EmailRateSlot).to receive(:sleep)
    end

    it "handles 429 WITH provider Retry-After timing and stays paced on retry" do
      with_mail_release_enabled do
        released = RosterImports::MailReleaser.call(
          organization: organization, event: event, actor: owner, participant_ticket_ids: [pt.id]
        )
        delivery = MessageDelivery.find(released.items.sole.delivery_id)
        clear_enqueued_jobs

        rate_error = Resend::Error::RateLimitExceededError.new("Too many requests", 429, { "retry-after" => "17" })
        allow(Resend::Emails).to receive(:send).and_raise(rate_error)

        MessageDeliveryJob.perform_now(delivery.id)

        delivery.reload
        expect(delivery.status).to eq("failed")
        expect(delivery.provider_outcome_unknown).to be(false)

        retry_job = enqueued_jobs.find { |j| j[:job] == MessageDeliveryJob }
        expect(retry_job).to be_present
        expect(retry_job[:queue]).to eq("marketing")
        expect(retry_job[:at] - Time.current.to_f).to be_between(15, 25)
        expect(EmailRateSlot.peek_available_at).to be > 15.seconds.from_now
      end
    end

    it "handles 429 WITHOUT provider timing using bounded fallback backoff and paced slot" do
      with_mail_release_enabled do
        released = RosterImports::MailReleaser.call(
          organization: organization, event: event, actor: owner, participant_ticket_ids: [pt.id]
        )
        delivery = MessageDelivery.find(released.items.sole.delivery_id)
        clear_enqueued_jobs

        rate_error = Resend::Error::RateLimitExceededError.new("Too many requests", 429, {})
        allow(Resend::Emails).to receive(:send).and_raise(rate_error)

        MessageDeliveryJob.perform_now(delivery.id)

        delivery.reload
        expect(delivery.status).to eq("failed")
        expect(delivery.provider_outcome_unknown).to be(false)

        retry_job = enqueued_jobs.find { |j| j[:job] == MessageDeliveryJob }
        expect(retry_job).to be_present
        expect(retry_job[:queue]).to eq("marketing")
        expect(retry_job[:at] - Time.current.to_f).to be >= 28
        expect(EmailRateSlot.peek_available_at).to be > 28.seconds.from_now
      end
    end

    it "handles permanent bounce, provider suppression, and UnknownProviderResult cleanly" do
      with_mail_release_enabled do
        # 1. Accepted then hard bounced via webhook -> blocks future sends to that address
        pt_bounce = issue_pilot_ticket!(101)
        released = RosterImports::MailReleaser.call(
          organization: organization, event: event, actor: owner, participant_ticket_ids: [pt_bounce.id]
        )
        delivery = MessageDelivery.find(released.items.sole.delivery_id)
        allow(Resend::Emails).to receive(:send).and_return({ "id" => "re_bounced_101" })
        MessageDeliveryJob.perform_now(delivery.id)
        expect(delivery.reload.status).to eq("sent")

        MessageProviderEventProcessor.call(
          provider_event_id: "evt_bounce_101",
          event: {
            "type" => "email.bounced",
            "created_at" => Time.current.iso8601,
            "data" => {
              "email_id" => "re_bounced_101",
              "bounce" => { "type" => "Permanent", "subType" => "General", "message" => "User unknown" }
            }
          }
        )
        expect(delivery.reload.status).to eq("bounced")

        # 2. Subsequent delivery to that hard-bounced address is suppressed with zero Resend calls
        pt_suppressed = RosterImports::ManualIssuer.call(
          organization: organization, event: event, actor: owner, channel: "pre_event",
          display_name: "Suppressed Recipient", email: "pilot101@example.test", member_id: "SUP-101",
          idempotency_key: "sup-101-#{SecureRandom.uuid}"
        )
        sup_pt = RosterParticipantTicket.find_by!(order_id: pt_suppressed.order.id)
        sup_release = RosterImports::MailReleaser.call(
          organization: organization, event: event, actor: owner, participant_ticket_ids: [sup_pt.id]
        )
        sup_delivery = MessageDelivery.find(sup_release.items.sole.delivery_id)
        suppressed_send_calls = 0
        allow(Resend::Emails).to receive(:send) do
          suppressed_send_calls += 1
          { "id" => "re_unexpected" }
        end
        MessageDeliveryJob.perform_now(sup_delivery.id)
        expect(suppressed_send_calls).to eq(0)
        expect(sup_delivery.reload.status).to eq("suppressed")

        # 3. UnknownProviderResult (missing message ID) sets provider_outcome_unknown=true and paces retry
        pt_unknown = issue_pilot_ticket!(102)
        unk_release = RosterImports::MailReleaser.call(
          organization: organization, event: event, actor: owner, participant_ticket_ids: [pt_unknown.id]
        )
        unk_delivery = MessageDelivery.find(unk_release.items.sole.delivery_id)
        clear_enqueued_jobs
        allow(Resend::Emails).to receive(:send).and_return({})
        MessageDeliveryJob.perform_now(unk_delivery.id)

        unk_delivery.reload
        expect(unk_delivery.status).to eq("failed")
        expect(unk_delivery.provider_outcome_unknown).to be(true)
        expect(unk_delivery.wire_body_digest).to be_present
        unk_retry = enqueued_jobs.find { |j| j[:job] == MessageDeliveryJob }
        expect(unk_retry[:queue]).to eq("marketing")
        expect(unk_retry[:at]).to be_present
      end
    end

    it "recovers lost enqueue for bulk_transactional deliveries through RuntimeRecoveryJob while staying paced" do
      with_mail_release_enabled do
        pt1 = issue_pilot_ticket!(201)
        pt2 = issue_pilot_ticket!(202)
        r1 = RosterImports::MailReleaser.call(organization: organization, event: event, actor: owner, participant_ticket_ids: [pt1.id])
        r2 = RosterImports::MailReleaser.call(organization: organization, event: event, actor: owner, participant_ticket_ids: [pt2.id])
        d1 = MessageDelivery.find(r1.items.sole.delivery_id)
        d2 = MessageDelivery.find(r2.items.sole.delivery_id)

        # Simulate lost enqueue: no SolidQueue::Job rows exist
        clear_enqueued_jobs
        EmailRateSlot.delete_all
        allow(RuntimeConfiguration).to receive(:solid_queue?).and_return(true)

        RuntimeRecoveryJob.perform_now

        recovered_jobs = enqueued_jobs.select { |j| j[:job] == MessageDeliveryJob }
        expect(recovered_jobs.map { |j| j[:args].first }).to contain_exactly(d1.id, d2.id)
        expect(recovered_jobs.all? { |j| j[:queue] == "marketing" }).to be(true)
        scheduled_at_values = recovered_jobs.map { |j| j[:at] || Time.current.to_f }.sort
        expect(scheduled_at_values.last - scheduled_at_values.first).to be >= 1.9
      end
    end

    it "cancels >50 permanently ineligible bulk deliveries in RuntimeRecoveryJob so they never starve paid receipt recovery (SF4)" do
      with_mail_release_enabled do
        allow(RuntimeConfiguration).to receive(:solid_queue?).and_return(true)

        # Create 55 bulk roster deliveries that become permanently ineligible
        # (mix of erased, voided, and ended-event deliveries) BEFORE the paid receipt.
        dead_delivery_ids = []
        55.times do |idx|
          order = create(
            :order,
            event: event,
            user: nil,
            status: :completed,
            source: "roster_manual",
            buyer_name: "Dead Bulk #{idx}",
            buyer_email: "deadbulk#{idx}@example.test"
          )
          ticket = create(:ticket, order: order, event: event, ticket_type: athlete_type)
          pt_status = idx.even? ? "erased" : "voided"
          pt_conf = idx.even? ? "erased" : "released"
          pt = RosterParticipantTicket.create!(
            organization: organization,
            event: event,
            order: order,
            ticket: ticket,
            inventory_allocation: bulk_hold,
            issuance_kind: "manual_pre_event",
            email_intent: "held",
            confirmation_state: pt_conf,
            status: pt_status,
            erased_at: idx.even? ? Time.current : nil,
            voided_at: idx.odd? ? Time.current : nil
          )
          d = MessageDelivery.create!(
            order: order,
            ticket: ticket,
            event: event,
            roster_participant_ticket: pt,
            channel: "email",
            template: "order_confirmation",
            delivery_lane: "bulk_transactional",
            recipient: "deadbulk#{idx}@example.test",
            provider: "simulated",
            idempotency_key: "sf4-dead-bulk/#{order.id}/#{idx}",
            status: :queued
          )
          dead_delivery_ids << d.id
        end

        # Paid checkout receipt created AFTER all 55 dead bulk rows (higher ID!)
        paid_order = create(:order, event: event, user: nil, status: :completed, buyer_email: "paid-starve-check@example.test")
        create(:ticket, order: paid_order, event: event, ticket_type: spectator_type)
        paid_delivery = MessageDelivery.create!(
          order: paid_order,
          event: event,
          channel: "email",
          template: "order_confirmation",
          delivery_lane: "standard",
          recipient: "paid-starve-check@example.test",
          provider: "simulated",
          idempotency_key: "sf4-paid-receipt/#{paid_order.id}",
          status: :queued
        )

        clear_enqueued_jobs
        RuntimeRecoveryJob.perform_now

        # All 55 dead bulk rows are closed cleanly to terminal :cancelled
        statuses = MessageDelivery.where(id: dead_delivery_ids).distinct.pluck(:status)
        expect(statuses).to eq(["cancelled"])
        expect(RuntimeRecoveryJob.recoverable_deliveries.where(id: dead_delivery_ids).count).to eq(0)

        # And the paid checkout receipt was recovered in the SAME run without starvation!
        recovered_paid = enqueued_jobs.select { |j| j[:job] == MessageDeliveryJob && j[:args] == [paid_delivery.id] }
        expect(recovered_paid.size).to eq(1)
        expect(recovered_paid.sole[:queue]).to eq("emails")
      end
    end

    it "enforces kill switch at dispatch and recovery while keeping :emails unaffected and resuming cleanly when re-enabled (SF-1)" do
      prev_flag = ENV["ROSTER_IMPORT_MAIL_RELEASE_ENABLED"]
      prev_spacing = ENV["ROSTER_MAIL_MIN_SPACING_SECONDS"]
      ENV["ROSTER_MAIL_MIN_SPACING_SECONDS"] = "2.0"

      begin
        # 1. Release while flag is ON
        ENV["ROSTER_IMPORT_MAIL_RELEASE_ENABLED"] = "true"
        pt_kill = issue_pilot_ticket!(601)
        rel = RosterImports::MailReleaser.call(
          organization: organization, event: event, actor: owner, participant_ticket_ids: [pt_kill.id]
        )
        bulk_delivery = MessageDelivery.find(rel.items.sole.delivery_id)
        expect(bulk_delivery.delivery_lane).to eq("bulk_transactional")

        # Also create a normal paid receipt on :emails
        paid_order = create(:order, event: event, user: nil, status: :completed, buyer_email: "paid-killswitch@example.test")
        create(:ticket, order: paid_order, event: event, ticket_type: spectator_type)
        paid_delivery = MessageDelivery.create!(
          order: paid_order,
          event: event,
          channel: "email",
          template: "order_confirmation",
          delivery_lane: "standard",
          recipient: "paid-killswitch@example.test",
          provider: "resend",
          idempotency_key: "sf1-killswitch-paid/#{paid_order.id}",
          status: :queued
        )

        # 2. Flip kill switch OFF before execution
        ENV["ROSTER_IMPORT_MAIL_RELEASE_ENABLED"] = "false"
        clear_enqueued_jobs
        resend_calls = []
        allow(Resend::Emails).to receive(:send) do |payload, **_opts|
          resend_calls.concat(Array(payload["to"] || payload[:to]))
          { "id" => "re_ks_#{resend_calls.size}" }
        end

        # (a) Already-queued bulk delivery executes with ZERO Resend calls, no stuck lease, stays queued
        MessageDeliveryJob.perform_now(bulk_delivery.id)
        bulk_delivery.reload
        expect(resend_calls).to be_empty
        expect(bulk_delivery.status).to eq("queued")
        expect(bulk_delivery.send_lease_token).to be_nil
        expect(bulk_delivery.send_lease_expires_at).to be_nil
        expect(bulk_delivery.provider_outcome_unknown).to be(false)
        expect(bulk_delivery.attempts).to eq(0)
        expect(enqueued_jobs.select { |j| j[:job] == MessageDeliveryJob }).to be_empty

        # (a2) Mid-flight kill switch: the flag flips OFF only once a claimed
        # lease is observed (the dispatch gate), so the assertions prove the
        # pause released a real lease and returned the attempt it claimed.
        lease_observed = false
        allow(RosterImports::Config).to receive(:mail_release_enabled?).and_wrap_original do |_orig, **|
          leased = MessageDelivery.where(id: bulk_delivery.id).where.not(send_lease_token: nil).pick(:attempts)
          lease_observed ||= leased == 1
          leased.nil?
        end
        MessageDeliveryJob.perform_now(bulk_delivery.id)
        bulk_delivery.reload
        expect(lease_observed).to be(true)
        expect(resend_calls).to be_empty
        expect(bulk_delivery.status).to eq("queued")
        expect(bulk_delivery.send_lease_token).to be_nil
        expect(bulk_delivery.send_lease_expires_at).to be_nil
        expect(bulk_delivery.provider_outcome_unknown).to be(false)
        expect(bulk_delivery.attempts).to eq(0)
        allow(RosterImports::Config).to receive(:mail_release_enabled?).and_call_original

        # (b) RuntimeRecoveryJob skips bulk_transactional while flag is OFF, but still recovers :emails
        allow(RuntimeConfiguration).to receive(:solid_queue?).and_return(true)
        clear_enqueued_jobs
        RuntimeRecoveryJob.perform_now

        bulk_recovered = enqueued_jobs.select { |j| j[:job] == MessageDeliveryJob && j[:args] == [bulk_delivery.id] }
        paid_recovered = enqueued_jobs.select { |j| j[:job] == MessageDeliveryJob && j[:args] == [paid_delivery.id] }
        expect(bulk_recovered).to be_empty
        expect(paid_recovered.size).to eq(1)
        expect(paid_recovered.sole[:queue]).to eq("emails")

        # Standard :emails delivery sends normally while kill switch is OFF
        MessageDeliveryJob.perform_now(paid_delivery.id)
        expect(paid_delivery.reload.status).to eq("sent")
        expect(resend_calls).to eq(["paid-killswitch@example.test"])

        # (c) Flip kill switch back ON -> RuntimeRecoveryJob recovers bulk delivery and it sends cleanly
        ENV["ROSTER_IMPORT_MAIL_RELEASE_ENABLED"] = "true"
        clear_enqueued_jobs
        RuntimeRecoveryJob.perform_now

        resumed_bulk = enqueued_jobs.select { |j| j[:job] == MessageDeliveryJob && j[:args] == [bulk_delivery.id] }
        expect(resumed_bulk.size).to eq(1)
        expect(resumed_bulk.sole[:queue]).to eq("marketing")

        MessageDeliveryJob.perform_now(bulk_delivery.id)
        bulk_delivery.reload
        expect(bulk_delivery.status).to eq("sent")
        expect(bulk_delivery.provider_id).to eq("re_ks_2")
        expect(resend_calls).to eq(["paid-killswitch@example.test", "pilot601@example.test"])
      ensure
        prev_flag.nil? ? ENV.delete("ROSTER_IMPORT_MAIL_RELEASE_ENABLED") : ENV["ROSTER_IMPORT_MAIL_RELEASE_ENABLED"] = prev_flag
        prev_spacing.nil? ? ENV.delete("ROSTER_MAIL_MIN_SPACING_SECONDS") : ENV["ROSTER_MAIL_MIN_SPACING_SECONDS"] = prev_spacing
      end
    end
  end

  describe "rollback build queue and schema compatibility" do
    it "routes bulk_transactional to the existing :marketing worker pool and supports incumbent SQL inserts omitting A1-M3 columns" do
      queue_config = YAML.safe_load_file(Rails.root.join("config/queue.yml"), aliases: true)
      worker_queues = queue_config.fetch("production").fetch("workers").flat_map { |w| w.fetch("queues") }
      expect(worker_queues).to include("emails", "marketing")

      # Simulate incumbent/rollback build inserting into message_deliveries without A1-M3 columns
      order = create(:order, event: event, buyer_email: "rollback@example.test")
      inserted_id = ActiveRecord::Base.connection.select_value(<<~SQL)
        INSERT INTO message_deliveries (
          order_id, event_id, channel, template, recipient, provider,
          idempotency_key, status, attempts, metadata, outbound_payload,
          provider_outcome_unknown, created_at, updated_at
        ) VALUES (
          #{order.id}, #{event.id}, 'email', 'order_confirmation', 'rollback@example.test', 'simulated',
          'rollback-compat/#{SecureRandom.uuid}', 0, 0, '{}'::jsonb, '{}'::jsonb,
          false, NOW(), NOW()
        ) RETURNING id
      SQL

      delivery = MessageDelivery.find(inserted_id)
      expect(delivery.delivery_lane).to eq("standard")
      expect(delivery.roster_participant_ticket_id).to be_nil
      expect(delivery.supersedes_message_delivery_id).to be_nil
    end
  end
end
