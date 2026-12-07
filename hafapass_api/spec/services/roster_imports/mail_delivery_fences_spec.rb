# frozen_string_literal: true

require "rails_helper"

RSpec.describe "RosterImports a1.03 delivery fences: pacing, retries, reconciliation, correction, and release races" do
  include ActiveJob::TestHelper
  include ActiveSupport::Testing::TimeHelpers

  let(:organization) { create(:organization) }
  let(:owner) { create(:user) }
  let!(:owner_membership) { create(:organization_membership, organization: organization, user: owner, role: :owner, status: :active) }
  let(:admin) { create(:user, role: :admin) }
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

  def with_mail_release_enabled(enabled = true)
    prev_flag = ENV["ROSTER_IMPORT_MAIL_RELEASE_ENABLED"]
    prev_spacing = ENV["ROSTER_MAIL_MIN_SPACING_SECONDS"]
    ENV["ROSTER_IMPORT_MAIL_RELEASE_ENABLED"] = enabled ? "true" : "false"
    ENV["ROSTER_MAIL_MIN_SPACING_SECONDS"] = "2.0"
    yield
  ensure
    prev_flag.nil? ? ENV.delete("ROSTER_IMPORT_MAIL_RELEASE_ENABLED") : ENV["ROSTER_IMPORT_MAIL_RELEASE_ENABLED"] = prev_flag
    prev_spacing.nil? ? ENV.delete("ROSTER_MAIL_MIN_SPACING_SECONDS") : ENV["ROSTER_MAIL_MIN_SPACING_SECONDS"] = prev_spacing
  end

  def issue_participant!(index, email: "fence#{index}@example.test")
    result = RosterImports::ManualIssuer.call(
      organization: organization,
      event: event,
      actor: owner,
      channel: "pre_event",
      display_name: "Fence Athlete #{index}",
      email: email,
      member_id: "FENCE-#{index}",
      idempotency_key: "fence-#{index}-#{SecureRandom.uuid}"
    )
    RosterParticipantTicket.find_by!(order_id: result.order.id)
  end

  def release!(*pts, **options)
    RosterImports::MailReleaser.call(
      organization: organization, event: event, actor: owner, participant_ticket_ids: pts.map(&:id), **options
    )
  end

  def released_delivery(pt)
    MessageDelivery.find(release!(pt).items.sole.delivery_id)
  end

  # Leaves a released roster delivery with an unconfirmed provider outcome.
  def unknown_delivery(pt)
    delivery = released_delivery(pt)
    allow(Resend::Emails).to receive(:send).and_raise(Net::ReadTimeout, "timeout")
    MessageDeliveryJob.perform_now(delivery.id)
    delivery.reload
    expect(delivery.unconfirmed_provider_result?).to be(true)
    delivery
  end

  def reconcile!(delivery, outcome:, **options)
    RosterImports::DeliveryReconciler.reconcile!(
      organization: organization, event: event, actor: owner, delivery_id: delivery.id, outcome: outcome, **options
    )
  end

  def correct!(pt, new_email, **options)
    RosterImports::RecipientCorrector.call(
      organization: organization, event: event, actor: owner, participant_ticket_id: pt.id, new_email: new_email, **options
    )
  end

  before do
    clear_enqueued_jobs
    EmailRateSlot.delete_all
  end

  describe "MessageDeliveryJob retries and paced dispatch" do
    before { allow(EmailRateSlot).to receive(:sleep) }

    it "applies one retry budget across mixed timeout and 429 failures" do
      order = create(:order, :completed)
      message = create(:message_delivery, order: order, template: "order_confirmation")
      allow(EmailService).to receive(:send_delivery_payload)
        .and_raise(Resend::Error::RateLimitExceededError.new("rate limited"))

      # Four earlier timeouts already spent the shared budget: the 429 stops here.
      exhausted = MessageDeliveryJob.new(message.id)
      exhausted.exception_executions = { "[StandardError]" => 4 }
      expect { exhausted.perform_now }.to raise_error(Resend::Error::RateLimitExceededError)
      expect(enqueued_jobs.select { |j| j[:job] == MessageDeliveryJob }).to be_empty

      retrying = MessageDeliveryJob.new(message.id)
      retrying.exception_executions = { "[StandardError]" => 3 }
      expect { retrying.perform_now }.not_to raise_error
      expect(enqueued_jobs.count { |j| j[:job] == MessageDeliveryJob }).to eq(1)
    end

    it "spaces overdue bulk dispatches by their actual start, not their elapsed reservations" do
      with_mail_release_enabled do
        allow(EmailService).to receive(:configured?).and_return(true)
        send_times = []
        allow(Resend::Emails).to receive(:send) do
          send_times << Time.current
          { "id" => "re_overdue_#{send_times.size}" }
        end
        allow(EmailRateSlot).to receive(:sleep) { |seconds| travel(seconds) }

        base = Time.current.change(usec: 0)
        travel_to(base)
        result = release!(issue_participant!(1), issue_participant!(2))
        deliveries = result.items.map { |item| MessageDelivery.find(item.delivery_id) }
        expect(deliveries.last.paced_slot_at - deliveries.first.paced_slot_at).to be >= 1.99

        # The worker resumes long after both reservations elapsed.
        travel_to(base + 30.seconds)
        deliveries.each { |delivery| MessageDeliveryJob.perform_now(delivery.id) }

        expect(deliveries.map { |d| d.reload.status }).to eq(%w[sent sent])
        expect(send_times.size).to eq(2)
        expect(send_times.last - send_times.first).to be >= 1.99
      ensure
        travel_back
      end
    end

    it "rechecks the 429 cooldown after an inline wait instead of sending inside it" do
      with_mail_release_enabled do
        allow(EmailService).to receive(:configured?).and_return(true)
        send_times = []
        allow(Resend::Emails).to receive(:send) do
          send_times << Time.current
          { "id" => "re_after_cooldown" }
        end
        cooldown_until = nil
        allow(EmailRateSlot).to receive(:sleep) do |seconds|
          if cooldown_until.nil?
            # Another paced send records a 429 cooldown while this worker waits.
            EmailRateSlot.backoff!(seconds: 20)
            cooldown_until = EmailRateSlot.peek_backoff_until
          end
          travel(seconds)
        end

        base = Time.current.change(usec: 0)
        travel_to(base)
        result = release!(issue_participant!(3), issue_participant!(4))
        second = MessageDelivery.find(result.items.last.delivery_id)
        MessageDeliveryJob.perform_now(second.id)

        expect(second.reload.status).to eq("sent")
        expect(cooldown_until).to be_present
        expect(send_times.sole).to be >= cooldown_until
      ensure
        travel_back
      end
    end

    it "sends on the first attempt when a bulk delivery has no stored paced slot" do
      with_mail_release_enabled do
        allow(EmailService).to receive(:configured?).and_return(true)
        allow(Resend::Emails).to receive(:send).and_return({ "id" => "re_fallback_slot" })
        delivery = released_delivery(issue_participant!(5))
        delivery.update_columns(metadata: delivery.metadata.except("paced_slot_at"))
        clear_enqueued_jobs

        MessageDeliveryJob.perform_now(delivery.id)

        delivery.reload
        expect(delivery.status).to eq("sent")
        expect(delivery.attempts).to eq(1)
        expect(delivery.paced_slot_at).to be_present
        expect(enqueued_jobs.select { |j| j[:job] == MessageDeliveryJob }).to be_empty
      end
    end

    it "computes the guest access target after locking the order" do
      guest_order = create(:order, event: event, user: nil, status: :completed, buyer_email: "late-edit@example.test",
        guest_access_expires_at: nil)
      delivery = MessageDelivery.create!(order: guest_order, event: event, channel: "email", template: "order_confirmation",
        recipient: guest_order.buyer_email, provider: "simulated", idempotency_key: "late-edit/#{guest_order.id}",
        status: :queued)
      new_end = 120.days.from_now.change(usec: 0)
      edited = false
      allow_any_instance_of(Order).to receive(:with_lock).and_wrap_original do |method, *args, &block|
        unless edited
          # An event postponement commits between the pre-check and the lock.
          edited = true
          Event.where(id: event.id).update_all(starts_at: new_end - 8.hours, ends_at: new_end)
        end
        method.call(*args, &block)
      end

      MessageDeliveryJob.perform_now(delivery.id)

      expect(edited).to be(true)
      expect(guest_order.reload.guest_access_expires_at).to be >= new_end + GuestOrderAccess::AFTER_EVENT - 1.second
    end

    it "returns the attempt and keeps the original replay window when the kill switch pauses an unknown replay" do
      with_mail_release_enabled do
        allow(EmailService).to receive(:configured?).and_return(true)
        delivery = unknown_delivery(issue_participant!(6))
        delivery.update_columns(attempts: 4)
        attempted_at = delivery.provider_attempted_at
        later_sends = 0
        allow(Resend::Emails).to receive(:send) do
          later_sends += 1
          { "id" => "re_should_not_send" }
        end

        lease_observed = false
        allow(RosterImports::Config).to receive(:mail_release_enabled?).and_wrap_original do |_orig, **|
          leased = MessageDelivery.where(id: delivery.id).where.not(send_lease_token: nil).pick(:attempts)
          lease_observed ||= leased == 5
          leased.nil?
        end
        MessageDeliveryJob.perform_now(delivery.id)

        delivery.reload
        expect(lease_observed).to be(true)
        expect(later_sends).to eq(0)
        expect(delivery.attempts).to eq(4)
        expect(delivery.provider_outcome_unknown).to be(true)
        expect(delivery.provider_attempted_at).to be_within(1.second).of(attempted_at)
        expect(delivery.send_lease_token).to be_nil
        expect(RuntimeRecoveryJob.recoverable_deliveries.where(id: delivery.id)).to exist
      end
    end
  end

  describe "provider timing and quota headroom" do
    it "honors a valid provider Retry-After above the fallback cap, up to the provider ceiling" do
      error = Resend::Error::RateLimitExceededError.new("Too many requests", 429, { "retry-after" => "600" })
      expect(EmailRateSlot.extract_retry_after_seconds(error)).to eq(600.0)
      runaway = Resend::Error::RateLimitExceededError.new("Too many requests", 429, { "retry-after" => "7200" })
      expect(EmailRateSlot.extract_retry_after_seconds(runaway)).to eq(EmailRateSlot::MAX_PROVIDER_BACKOFF_SECONDS)

      freeze_time do
        EmailRateSlot.backoff!(seconds: 600)
        expect(EmailRateSlot.peek_backoff_until).to eq(600.seconds.from_now)
      end
    end

    it "counts provider-accepted sends that later failed and queued mail older than 24 hours" do
      with_mail_release_enabled do
        base = { event: event, channel: "email", template: "order_confirmation", provider: "resend" }
        MessageDelivery.create!(base.merge(recipient: "accepted-failed@example.test", idempotency_key: "quota-accepted-failed",
          status: :failed, provider_id: "re_accepted", sent_at: 1.hour.ago, failed_at: 30.minutes.ago))
        MessageDelivery.create!(base.merge(recipient: "old-queued@example.test", idempotency_key: "quota-old-queued",
          status: :queued, created_at: 2.days.ago))
        MessageDelivery.create!(base.merge(recipient: "rejected@example.test", idempotency_key: "quota-rejected",
          status: :failed, failed_at: 1.hour.ago))

        quota = RosterImports::MailPacer.quota_status(event: event)
        expect(quota[:organization_sent_or_queued_last_24h]).to eq(2)
      end
    end
  end

  describe "unknown replay and reconciliation fences" do
    before do
      allow(EmailService).to receive(:configured?).and_return(true)
      allow(EmailRateSlot).to receive(:sleep)
    end

    it "keeps a pending replay's slot on a repeated request and reserves again after a lost enqueue" do
      with_mail_release_enabled do
        previous_adapter = ActiveJob::Base.queue_adapter
        delivery = unknown_delivery(issue_participant!(10))
        ActiveJob::Base.queue_adapter = :solid_queue
        SolidQueue::Job.delete_all
        replay = lambda do
          RosterImports::DeliveryReconciler.replay_unknown!(
            organization: organization, event: event, actor: owner, delivery_id: delivery.id
          )
        end

        first = replay.call
        slot_after_first = EmailRateSlot.peek_available_at
        second = replay.call
        expect(second.scheduled_at).to eq(first.scheduled_at)
        expect(EmailRateSlot.peek_available_at).to eq(slot_after_first)
        expect(SolidQueue::Job.where(class_name: "MessageDeliveryJob").count).to eq(1)

        SolidQueue::Job.delete_all
        third = replay.call
        expect(third.scheduled_at).to be > first.scheduled_at
        expect(SolidQueue::Job.where(class_name: "MessageDeliveryJob").count).to eq(1)
      ensure
        SolidQueue::Job.delete_all
        ActiveJob::Base.queue_adapter = previous_adapter
      end
    end

    it "rejects a replay whose next paced slot falls outside the provider replay window" do
      with_mail_release_enabled do
        delivery = unknown_delivery(issue_participant!(11))
        delivery.update_columns(provider_attempted_at: 22.hours.ago)
        EmailRateSlot.find_or_create_by!(name: EmailRateSlot::DEFAULT_SLOT) { |row| row.available_at = Time.current }
          .update!(available_at: 2.hours.from_now)
        clear_enqueued_jobs

        expect {
          RosterImports::DeliveryReconciler.replay_unknown!(
            organization: organization, event: event, actor: owner, delivery_id: delivery.id
          )
        }.to raise_error(RosterImports::DeliveryReconciler::Error) { |e| expect(e.code).to eq("replay_window_expired") }
        expect(delivery.reload.replay_requested_at).to be_nil
        expect(enqueued_jobs.select { |j| j[:job] == MessageDeliveryJob }).to be_empty
      end
    end

    it "refuses to record acceptance for a queued delivery that never reached the provider" do
      with_mail_release_enabled do
        delivery = released_delivery(issue_participant!(12))

        expect { reconcile!(delivery, outcome: "accepted", provider_id: "re_invented") }
          .to raise_error(RosterImports::DeliveryReconciler::Error) { |e| expect(e.code).to eq("no_provider_attempt") }
        expect(delivery.reload.status).to eq("queued")
        expect(delivery.provider_id).to be_nil
      end
    end

    it "blocks dispatch and recovery of the original after not_sent until a replacement is authorized" do
      with_mail_release_enabled do
        delivery = unknown_delivery(issue_participant!(13))
        reconcile!(delivery, outcome: "not_sent")
        # The reconciliation settles the original, so Support cannot replay it.
        expect(delivery.reload.retryable?).to be(false)

        later_sends = 0
        allow(Resend::Emails).to receive(:send) do
          later_sends += 1
          { "id" => "re_replacement" }
        end
        allow(RuntimeConfiguration).to receive(:solid_queue?).and_return(true)
        clear_enqueued_jobs
        RuntimeRecoveryJob.perform_now
        expect(enqueued_jobs.select { |j| j[:job] == MessageDeliveryJob && j[:args] == [delivery.id] }).to be_empty

        MessageDeliveryJob.perform_now(delivery.id)
        expect(later_sends).to eq(0)
        expect(delivery.reload.status).to eq("cancelled")
        expect(delivery.last_error).to include("reconciled")

        replacement = RosterImports::DeliveryReconciler.authorize_replacement!(
          organization: organization, event: event, actor: owner, delivery_id: delivery.id
        )
        MessageDeliveryJob.perform_now(replacement.replacement_delivery_id)
        expect(MessageDelivery.find(replacement.replacement_delivery_id).status).to eq("sent")
        expect(later_sends).to eq(1)
      end
    end

    it "blocks replay of an unknown confirmation after rotate_only while keeping the outcome unknown" do
      with_mail_release_enabled do
        delivery = unknown_delivery(issue_participant!(14))
        result = reconcile!(delivery, outcome: "rotate_only")
        expect(result.credentials_rotated).to be(true)

        expect {
          RosterImports::DeliveryReconciler.replay_unknown!(
            organization: organization, event: event, actor: owner, delivery_id: delivery.id
          )
        }.to raise_error(RosterImports::DeliveryReconciler::Error) { |e| expect(e.code).to eq("delivery_ineligible") }

        later_sends = 0
        allow(Resend::Emails).to receive(:send) do
          later_sends += 1
          { "id" => "re_should_not_send" }
        end
        MessageDeliveryJob.perform_now(delivery.id)
        expect(later_sends).to eq(0)
        expect(delivery.reload.unconfirmed_provider_result?).to be(true)
      end
    end
  end

  describe "release races" do
    it "rechecks the release deadline after the order lock wait crosses event end" do
      with_mail_release_enabled do
        pt = issue_participant!(20)
        crossed = false
        allow(Order).to receive(:lock).and_wrap_original do |method, *args|
          unless crossed
            crossed = true
            travel_to(event.ends_at + 1.minute)
          end
          method.call(*args)
        end

        expect { release!(pt) }
          .to raise_error(RosterImports::MailReleaser::Error) { |e| expect(e.code).to eq("event_mail_expired") }
        expect(pt.reload.confirmation_state).to eq("held")
        expect(MessageDelivery.where(roster_participant_ticket_id: pt.id)).to be_empty
      ensure
        travel_back
      end
    end

    it "reports committed releases alongside a later target that fails eligibility under lock" do
      with_mail_release_enabled do
        pt_a = issue_participant!(21)
        pt_b = issue_participant!(22)
        locks = 0
        allow(RosterParticipantTicket).to receive(:lock).and_wrap_original do |method, *args|
          locks += 1
          if locks == 2
            # Erasure commits for B after A's release committed.
            RosterParticipantTicket.where(id: pt_b.id).update_all(status: "erased", confirmation_state: "erased", erased_at: Time.current)
          end
          method.call(*args)
        end

        result = release!(pt_a, pt_b)

        expect(result.released_count).to eq(1)
        expect(result.rejected_count).to eq(1)
        expect(result.items.map(&:outcome)).to eq(%w[released rejected])
        expect(result.items.last).to have_attributes(participant_ticket_id: pt_b.id, reason_code: "participant_erased")
        released = result.items.first
        expect(enqueued_jobs.select { |j| j[:job] == MessageDeliveryJob }.map { |j| j[:args] }).to eq([[released.delivery_id]])
        expect(pt_a.reload.confirmation_state).to eq("released")
      end
    end

    it "keeps the all-or-nothing rejection when nothing has committed yet" do
      with_mail_release_enabled do
        pt_a = issue_participant!(23)
        pt_b = issue_participant!(24)
        allow(RosterParticipantTicket).to receive(:lock).and_wrap_original do |method, *args|
          RosterParticipantTicket.where(id: pt_a.id).update_all(status: "erased", confirmation_state: "erased", erased_at: Time.current)
          method.call(*args)
        end

        expect { release!(pt_a, pt_b) }
          .to raise_error(RosterImports::MailReleaser::Error) { |e| expect(e.code).to eq("participant_erased") }
        expect(pt_b.reload.confirmation_state).to eq("held")
      end
    end
  end

  describe "recipient correction fences" do
    it "never sends a fulfillment resend queued before correction to the previous address" do
      with_mail_release_enabled do
        pt = issue_participant!(30, email: "old-inbox@example.test")
        confirmation = released_delivery(pt)
        MessageDeliveryJob.perform_now(confirmation.id)
        expect(confirmation.reload.status).to eq("sent")

        resend = EmailService.send_order_confirmation_async(pt.order.reload, template: "fulfillment_resend")
        expect(resend.recipient).to eq("old-inbox@example.test")

        corrected = correct!(pt, "new-inbox@example.test")
        expect(corrected.credentials_rotated).to be(true)

        MessageDeliveryJob.perform_now(resend.id)
        expect(resend.reload.status).to eq("cancelled")
        expect(resend.last_error).to include("Recipient was corrected")
        expect(resend.outbound_payload).to be_blank

        MessageDeliveryJob.perform_now(corrected.replacement_delivery_id)
        replacement = MessageDelivery.find(corrected.replacement_delivery_id)
        expect(replacement.status).to eq("sent")
        expect(MessageDelivery.where(order_id: pt.order_id, status: :sent).where.not(id: confirmation.id).pluck(:recipient))
          .to eq(["new-inbox@example.test"])
      end
    end

    it "refuses correction while a sibling ticket email for the order is in flight" do
      with_mail_release_enabled do
        pt = issue_participant!(31)
        confirmation = released_delivery(pt)
        MessageDeliveryJob.perform_now(confirmation.id)
        resend = EmailService.send_order_confirmation_async(pt.order.reload, template: "fulfillment_resend")
        resend.update_columns(send_lease_token: SecureRandom.uuid, send_lease_expires_at: 2.minutes.from_now)

        expect { correct!(pt, "inflight-fixed@example.test") }
          .to raise_error(RosterImports::RecipientCorrector::Error) { |e| expect(e.code).to eq("delivery_in_flight") }
        expect(pt.order.reload.buyer_email).to eq("fence31@example.test")
      end
    end

    it "requires rotation when an earlier delivery in the chain exposed the current credentials" do
      with_mail_release_enabled do
        pt = issue_participant!(32, email: "first-inbox@example.test")
        first = released_delivery(pt)
        MessageDeliveryJob.perform_now(first.id)
        expect(first.reload.status).to eq("sent")
        reconcile!(first, outcome: "accepted", provider_id: first.provider_id.presence || "re_first_accepted")

        # Same-address replacement without rotation leaves a queued delivery as the active one.
        replacement = RosterImports::DeliveryReconciler.authorize_replacement!(
          organization: organization, event: event, actor: owner, delivery_id: first.id
        )
        expect(replacement.credentials_rotated).to be(false)
        expect(MessageDelivery.find(replacement.replacement_delivery_id).status).to eq("queued")

        expect { correct!(pt, "second-inbox@example.test", rotate_credentials: false) }
          .to raise_error(RosterImports::RecipientCorrector::Error) { |e| expect(e.code).to eq("credential_rotation_required") }

        corrected = correct!(pt, "second-inbox@example.test")
        expect(corrected.credentials_rotated).to be(true)
      end
    end

    it "forces credential rotation on RecipientCorrector and DeliveryReconciler when a ticket_reminder was accepted at a mistyped address" do
      with_mail_release_enabled do
        # Case 1: RecipientCorrector sees an accepted ticket_reminder to wrong address A
        # even if the active confirmation delivery itself is unsent/failed.
        pt = issue_participant!(33, email: "mistyped-a@example.test")
        confirmation = released_delivery(pt)
        confirmation.update!(status: :failed, last_error: "temporary reject")
        create(
          :message_delivery,
          order: pt.order,
          event: event,
          template: "ticket_reminder",
          recipient: "mistyped-a@example.test",
          status: :sent,
          provider_id: "re_reminder_exposed_1",
          sent_at: Time.current
        )
        old_scan_cred = pt.ticket.reload.scan_credential
        old_display_cred = pt.ticket.display_credential
        gen_before = event.reload.admission_manifest_generation

        expect { correct!(pt, "corrected-b@example.test", rotate_credentials: false) }
          .to raise_error(RosterImports::RecipientCorrector::Error) { |e| expect(e.code).to eq("credential_rotation_required") }

        corrected = correct!(pt, "corrected-b@example.test")
        expect(corrected.credentials_rotated).to be(true)
        expect(pt.ticket.reload.scan_credential).not_to eq(old_scan_cred)
        expect(pt.ticket.display_credential).not_to eq(old_display_cred)
        expect(event.reload.admission_manifest_generation).to eq(gen_before + 1)

        # Case 2: DeliveryReconciler.authorize_replacement! also rotates when an
        # accepted ticket_reminder exposed credentials to mistyped address A.
        pt2 = issue_participant!(34, email: "mistyped-c@example.test")
        confirmation2 = released_delivery(pt2)
        confirmation2.update!(status: :failed, last_error: "temporary reject")
        create(
          :message_delivery,
          order: pt2.order,
          event: event,
          template: "ticket_reminder",
          recipient: "mistyped-c@example.test",
          status: :delivered,
          provider_id: "re_reminder_exposed_2",
          sent_at: Time.current
        )
        old_scan_cred2 = pt2.ticket.reload.scan_credential
        gen_before2 = event.reload.admission_manifest_generation

        replacement = RosterImports::DeliveryReconciler.authorize_replacement!(
          organization: organization,
          event: event,
          actor: owner,
          delivery_id: confirmation2.id,
          new_email: "corrected-d@example.test",
          rotate_credentials: false
        )
        expect(replacement.credentials_rotated).to be(true)
        expect(pt2.ticket.reload.scan_credential).not_to eq(old_scan_cred2)
        expect(event.reload.admission_manifest_generation).to eq(gen_before2 + 1)
      end
    end

    it "refuses correction and replacement while a sibling ticket_reminder is in flight" do
      with_mail_release_enabled do
        pt = issue_participant!(35, email: "inflight-rem@example.test")
        confirmation = released_delivery(pt)
        MessageDeliveryJob.perform_now(confirmation.id)

        reminder = create(
          :message_delivery,
          order: pt.order,
          event: event,
          template: "ticket_reminder",
          recipient: "inflight-rem@example.test",
          status: :queued,
          send_lease_token: SecureRandom.uuid,
          send_lease_expires_at: 2.minutes.from_now
        )
        expect(reminder.active_send_lease?).to be(true)

        expect { correct!(pt, "inflight-rem-fixed@example.test") }
          .to raise_error(RosterImports::RecipientCorrector::Error) { |e| expect(e.code).to eq("delivery_in_flight") }
        expect(pt.order.reload.buyer_email).to eq("inflight-rem@example.test")

        expect {
          RosterImports::DeliveryReconciler.authorize_replacement!(
            organization: organization,
            event: event,
            actor: owner,
            delivery_id: confirmation.id,
            new_email: "inflight-rem-fixed@example.test"
          )
        }.to raise_error(RosterImports::DeliveryReconciler::Error) { |e| expect(e.code).to eq("delivery_in_flight") }
      end
    end
  end

  describe "organizer-supplied references as personal data" do
    it "clears name-bearing references on individual erasure and delivery anonymization" do
      with_mail_release_enabled do
        pt = issue_participant!(40, email: "jane.doe@example.test")
        delivery = MessageDelivery.find(release!(pt, release_reference: "Jane.Doe").items.sole.delivery_id)
        corrected = correct!(pt, "jane.doe2@example.test", correction_reference: "Jane.Doe.fix")
        replacement = MessageDelivery.find(corrected.replacement_delivery_id)
        expect(pt.reload).to have_attributes(confirmation_release_reference: "Jane.Doe", last_correction_reference: "Jane.Doe.fix")
        expect(replacement.correction_reference).to eq("Jane.Doe.fix")

        binding = RosterImports::IndividualEraser.build_subject_binding(
          event: event, reference_type: "member_id", reference_value: "FENCE-40",
          verified_by: admin, verification_basis: "official_registry_verified"
        )
        privacy_case = PrivacyRequest.create!(
          kind: "deletion", status: "verified", user: create(:user, email: "jane.doe2@example.test"),
          order: pt.order, requester_email: "jane.doe2@example.test", verified_at: Time.current, verified_by: admin,
          verified_emails: ["jane.doe2@example.test"],
          result: { RosterImports::IndividualEraser::SUBJECT_BINDING_KEY => binding }
        )
        RosterImports::IndividualEraser.call(
          event: event, privacy_request_id: privacy_case.id, reference_type: "member_id",
          reference_value: "FENCE-40", actor: admin
        )
        expect(pt.reload).to have_attributes(confirmation_release_reference: nil, last_correction_reference: nil)

        SiteSetting.instance.update_columns(retention_purge_enabled: true)
        allow(DataRetention).to receive(:dry_run?).and_return(false)
        DataRetention.anonymize_message_delivery!(delivery)
        DataRetention.anonymize_message_delivery!(replacement)
        expect(delivery.reload).to have_attributes(release_reference: nil, correction_reference: nil)
        expect(replacement.reload).to have_attributes(release_reference: nil, correction_reference: nil)
      end
    end
  end
end
