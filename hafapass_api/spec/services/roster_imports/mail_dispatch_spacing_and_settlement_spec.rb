# frozen_string_literal: true

require "rails_helper"

RSpec.describe "RosterImports a1.03 dispatch spacing, credential exposure, and settlement fences" do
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

  def with_mail_release_enabled(spacing: "2.0")
    prev_flag = ENV["ROSTER_IMPORT_MAIL_RELEASE_ENABLED"]
    prev_spacing = ENV["ROSTER_MAIL_MIN_SPACING_SECONDS"]
    ENV["ROSTER_IMPORT_MAIL_RELEASE_ENABLED"] = "true"
    ENV["ROSTER_MAIL_MIN_SPACING_SECONDS"] = spacing
    yield
  ensure
    prev_flag.nil? ? ENV.delete("ROSTER_IMPORT_MAIL_RELEASE_ENABLED") : ENV["ROSTER_IMPORT_MAIL_RELEASE_ENABLED"] = prev_flag
    prev_spacing.nil? ? ENV.delete("ROSTER_MAIL_MIN_SPACING_SECONDS") : ENV["ROSTER_MAIL_MIN_SPACING_SECONDS"] = prev_spacing
  end

  def with_solid_queue
    previous_adapter = ActiveJob::Base.queue_adapter
    ActiveJob::Base.queue_adapter = :solid_queue
    SolidQueue::Job.delete_all
    yield
  ensure
    SolidQueue::Job.delete_all
    ActiveJob::Base.queue_adapter = previous_adapter
  end

  def issue_participant!(index, email: "spacing#{index}@example.test")
    result = RosterImports::ManualIssuer.call(
      organization: organization,
      event: event,
      actor: owner,
      channel: "pre_event",
      display_name: "Spacing Athlete #{index}",
      email: email,
      member_id: "SPACING-#{index}",
      idempotency_key: "spacing-#{index}-#{SecureRandom.uuid}"
    )
    RosterParticipantTicket.find_by!(order_id: result.order.id)
  end

  def release!(*pts)
    RosterImports::MailReleaser.call(
      organization: organization, event: event, actor: owner, participant_ticket_ids: pts.map(&:id)
    )
  end

  def released_delivery(pt)
    MessageDelivery.find(release!(pt).items.sole.delivery_id)
  end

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

  def accepted_recovery!(order, recipient:, metadata: {})
    MessageDelivery.create!(order: order, event: order.event, channel: "email", template: "order_recovery",
      recipient: recipient, provider: "resend", idempotency_key: "order-recovery/#{SecureRandom.uuid}",
      status: :sent, provider_id: "re_recovery_#{SecureRandom.hex(4)}", sent_at: 1.minute.ago,
      provider_attempted_at: 1.minute.ago, attempts: 1, metadata: metadata)
  end

  def accepted_event_change!(order, recipient:, template: "event_change", metadata: { "audience" => "buyer" })
    MessageDelivery.create!(order: order, event: order.event, channel: "email", template: template,
      recipient: recipient, provider: "resend", idempotency_key: "#{template}/#{SecureRandom.uuid}",
      status: :sent, provider_id: "re_change_#{SecureRandom.hex(4)}", sent_at: 1.minute.ago,
      provider_attempted_at: 1.minute.ago, attempts: 1, metadata: metadata)
  end

  before do
    clear_enqueued_jobs
    EmailRateSlot.delete_all
    allow(EmailService).to receive(:configured?).and_return(true)
  end

  describe "provider dispatch spacing" do
    it "sends woken paced deliveries at the starts they claimed without claiming the gap again (4818145141)" do
      with_mail_release_enabled(spacing: "10.0") do
        with_solid_queue do
          send_times = []
          allow(Resend::Emails).to receive(:send) do
            send_times << Time.current
            { "id" => "re_claimed_#{send_times.size}" }
          end
          allow(EmailRateSlot).to receive(:sleep) { |seconds| travel(seconds) }
          base = Time.current.change(usec: 0)
          travel_to(base)
          deliveries = release!(*(1..3).map { |i| issue_participant!(i) }).items
            .map { |item| MessageDelivery.find(item.delivery_id) }

          # All three reservations elapsed long ago; the worker picks them up together.
          travel_to(base + 60.seconds)
          deliveries.each { |delivery| MessageDeliveryJob.perform_now(delivery.id) }
          expect(deliveries.map { |d| d.reload.status }).to eq(%w[sent queued queued])
          deliveries.drop(1).each do |deferred|
            # Deferring returned the attempt it claimed: nothing looks like a provider attempt.
            expect(deferred).to have_attributes(attempts: 0, provider_attempted_at: nil,
              provider_outcome_unknown: false, send_lease_token: nil)
          end
          claims = deliveries.drop(1).map(&:paced_dispatch_claim_at)
          expect(claims).to eq([base + 70.seconds, base + 80.seconds])
          expect(deliveries.drop(1).map(&:paced_slot_at)).to eq(claims)
          gap_after_claims = EmailRateSlot.peek_available_at(name: EmailRateSlot::DISPATCH_GAP_SLOT)
          expect(gap_after_claims).to eq(base + 90.seconds)

          # Each deferred job wakes at its claimed start and sends without another claim.
          deliveries.drop(1).each do |delivery|
            travel_to(delivery.paced_dispatch_claim_at)
            MessageDeliveryJob.perform_now(delivery.id)
            expect(delivery.reload).to have_attributes(status: "sent", attempts: 1)
            expect(delivery.paced_dispatch_claim_at).to be_nil
          end

          expect(send_times).to eq([base + 60.seconds, base + 70.seconds, base + 80.seconds])
          # Three sends, three gap advances (60 -> 90): no wake consumed an extra slot.
          expect(EmailRateSlot.peek_available_at(name: EmailRateSlot::DISPATCH_GAP_SLOT)).to eq(gap_after_claims)
        ensure
          travel_back
        end
      end
    end

    it "measures the gap between provider calls after payload preparation (4818145139)" do
      with_mail_release_enabled do
        send_times = []
        allow(Resend::Emails).to receive(:send) do
          send_times << Time.current
          { "id" => "re_render_#{send_times.size}" }
        end
        allow(EmailRateSlot).to receive(:sleep) { |seconds| travel(seconds) }
        slow_render = true
        allow(EmailService).to receive(:prepare_delivery_payload).and_wrap_original do |method, *args, **kwargs|
          if slow_render
            # The first payload takes three seconds to render.
            slow_render = false
            travel(3.seconds)
          end
          method.call(*args, **kwargs)
        end
        base = Time.current.change(usec: 0)
        travel_to(base)
        deliveries = release!(issue_participant!(10), issue_participant!(11)).items
          .map { |item| MessageDelivery.find(item.delivery_id) }

        travel_to(base + 30.seconds)
        deliveries.each { |delivery| MessageDeliveryJob.perform_now(delivery.id) }

        expect(deliveries.map { |d| d.reload.status }).to eq(%w[sent sent])
        expect(send_times.first).to eq(base + 33.seconds)
        expect(send_times.last - send_times.first).to be >= 2.0
      ensure
        travel_back
      end
    end

    it "defers instead of sending through a cooldown that outlasts the pacing passes on other adapters" do
      with_mail_release_enabled do
        allow(Resend::Emails).to receive(:send).and_return({ "id" => "re_through_cooldown" })
        base = Time.current.change(usec: 0)
        travel_to(base)
        delivery = released_delivery(issue_participant!(12))
        clear_enqueued_jobs
        EmailRateSlot.backoff!(seconds: 20)
        allow(EmailRateSlot).to receive(:sleep) do |seconds|
          travel(seconds)
          # Other paced sends keep hitting 429s while this worker waits.
          EmailRateSlot.backoff!(seconds: 20)
        end

        expect(ActiveJob::Base.queue_adapter).not_to be_a(ActiveJob::QueueAdapters::SolidQueueAdapter)
        MessageDeliveryJob.perform_now(delivery.id)

        expect(Resend::Emails).not_to have_received(:send)
        expect(delivery.reload).to have_attributes(status: "queued", attempts: 0)
        deferred = enqueued_jobs.select { |j| j[:job] == MessageDeliveryJob && j[:args] == [delivery.id] }
        expect(deferred.size).to eq(1)
        expect(Time.zone.at(deferred.sole[:at])).to be >= EmailRateSlot.peek_backoff_until - 1.second
      ensure
        travel_back
      end
    end
  end

  describe "provider attempt evidence" do
    it "refuses acceptance for a send that failed before provider I/O (4818145161)" do
      with_mail_release_enabled do
        allow(EmailRateSlot).to receive(:sleep)
        delivery = released_delivery(issue_participant!(20))
        allow(MessageWirePayload).to receive(:for_delivery).and_raise(EmailService::ProviderDisabled, "Staging email is restricted")

        MessageDeliveryJob.perform_now(delivery.id)

        delivery.reload
        expect(delivery).to have_attributes(status: "failed", provider_outcome_unknown: false, attempts: 1)
        expect(delivery.provider_attempted_at).to be_present
        expect { reconcile!(delivery, outcome: "accepted", provider_id: "re_invented") }
          .to raise_error(RosterImports::DeliveryReconciler::Error) { |e| expect(e.code).to eq("no_provider_attempt") }
        expect(delivery.reload.status).to eq("failed")
      end
    end

    it "settles a recovery-cancelled unknown attempt when staff later confirm acceptance (Neon SF-1)" do
      with_mail_release_enabled do
        allow(EmailRateSlot).to receive(:sleep)
        delivery = unknown_delivery(issue_participant!(21))
        reconcile!(delivery, outcome: "rotate_only")
        allow(RuntimeConfiguration).to receive(:solid_queue?).and_return(true)
        RuntimeRecoveryJob.perform_now
        expect(delivery.reload.status).to eq("cancelled")

        result = reconcile!(delivery, outcome: "accepted", provider_id: "re_confirmed_late")

        expect(result.status).to eq("sent")
        expect(delivery.reload).to have_attributes(status: "sent", provider_id: "re_confirmed_late",
          provider_outcome_unknown: false)
      end
    end
  end

  describe "unknown replay slots" do
    before { allow(EmailRateSlot).to receive(:sleep) }

    it "does not report a replay whose only job failed permanently as already pending (4818145174)" do
      with_mail_release_enabled do
        delivery = unknown_delivery(issue_participant!(30))
        with_solid_queue do
          replay = lambda do
            RosterImports::DeliveryReconciler.replay_unknown!(
              organization: organization, event: event, actor: owner, delivery_id: delivery.id
            )
          end
          first = replay.call
          job = SolidQueue::Job.where(class_name: "MessageDeliveryJob").sole
          expect(RosterImports::MailPacer.job_pending?(delivery.id)).to be(true)

          # The replay exhausted its retries: Solid Queue keeps the job unfinished beside a FailedExecution.
          job.failed_with(Net::ReadTimeout.new("timeout"))
          expect(job.reload.finished_at).to be_nil
          expect(RosterImports::MailPacer.job_pending?(delivery.id)).to be(false)

          second = replay.call
          expect(second.scheduled_at).to be > first.scheduled_at
          expect(SolidQueue::Job.where(class_name: "MessageDeliveryJob").count).to eq(2)
        end
      end
    end

    it "rejects a pending replay whose slot a cooldown pushed past the provider deadline (4818145152)" do
      with_mail_release_enabled do
        delivery = unknown_delivery(issue_participant!(31))
        with_solid_queue do
          RosterImports::DeliveryReconciler.replay_unknown!(
            organization: organization, event: event, actor: owner, delivery_id: delivery.id
          )
          expect(RosterImports::MailPacer.job_pending?(delivery.id)).to be(true)
          # The attempt is now 22h old (deadline in 1h) and a 429 moved the pending slot 2h out.
          delivery.update_columns(provider_attempted_at: 22.hours.ago)
          RosterImports::MailPacer.record_paced_slot!(delivery, 2.hours.from_now)

          expect {
            RosterImports::DeliveryReconciler.replay_unknown!(
              organization: organization, event: event, actor: owner, delivery_id: delivery.id
            )
          }.to raise_error(RosterImports::DeliveryReconciler::Error) { |e| expect(e.code).to eq("replay_window_expired") }
        end
      end
    end

    it "rejects a pending replay when an active cooldown pushes execution past the provider deadline (4818478174)" do
      with_mail_release_enabled do
        delivery = unknown_delivery(issue_participant!(32))
        with_solid_queue do
          RosterImports::DeliveryReconciler.replay_unknown!(
            organization: organization, event: event, actor: owner, delivery_id: delivery.id
          )
          expect(RosterImports::MailPacer.job_pending?(delivery.id)).to be(true)
          # The pending slot itself is still within the 23h window, but an active
          # 429 cooldown pushes the earliest possible send past the deadline.
          delivery.update_columns(provider_attempted_at: 22.hours.ago)
          RosterImports::MailPacer.record_paced_slot!(delivery, 5.minutes.from_now)
          EmailRateSlot.backoff!(seconds: 3600)

          expect {
            RosterImports::DeliveryReconciler.replay_unknown!(
              organization: organization, event: event, actor: owner, delivery_id: delivery.id
            )
          }.to raise_error(RosterImports::DeliveryReconciler::Error) { |e| expect(e.code).to eq("replay_window_expired") }
        end
      end
    end
  end

  describe "guest recovery links and recipient correction" do
    before { allow(EmailService).to receive(:configured?).and_return(false) }

    it "rotates guest access when an accepted recovery email reached the previous inbox (4818145179)" do
      with_mail_release_enabled do
        pt = issue_participant!(40, email: "old-recovery@example.test")
        confirmation = released_delivery(pt)
        expect(confirmation.status).to eq("queued")
        order = pt.order.reload
        accepted_recovery!(order, recipient: "old-recovery@example.test")
        old_version = order.guest_access_version

        corrected = correct!(pt, "new-recovery@example.test")

        expect(corrected.credentials_rotated).to be(true)
        expect(order.reload.guest_access_version).to be > old_version
      end
    end

    it "counts a multi-order recovery list that linked the corrected order (4818145179)" do
      with_mail_release_enabled do
        pt = issue_participant!(41, email: "list-recovery@example.test")
        released_delivery(pt)
        other = create(:order, event: event, user: nil, status: :completed, buyer_email: "list-recovery@example.test")
        accepted_recovery!(other, recipient: "list-recovery@example.test", metadata: { "order_ids" => [other.id, pt.order_id] })

        expect(correct!(pt, "list-fixed@example.test").credentials_rotated).to be(true)
      end
    end

    it "never sends a pending recovery link to the inbox a correction replaced (4818145179)" do
      with_mail_release_enabled do
        pt = issue_participant!(42, email: "pending-recovery@example.test")
        released_delivery(pt)
        recovery = EmailService.send_order_recovery_async(pt.order.reload, idempotency_key: "order-recovery/pending-#{pt.id}")
        expect(recovery.recipient).to eq("pending-recovery@example.test")

        corrected = correct!(pt, "pending-fixed@example.test")
        expect(corrected.credentials_rotated).to be(false)

        MessageDeliveryJob.perform_now(recovery.id)
        expect(recovery.reload.status).to eq("cancelled")
        expect(recovery.last_error).to eq("Guest order recovery link is no longer active")
        expect(recovery.outbound_payload).to be_blank
      end
    end
  end

  describe "replacement authorization exposure (Neon SF-2 / Sonnet SF-2)" do
    before { allow(EmailService).to receive(:configured?).and_return(false) }

    def failed_confirmation(pt)
      delivery = released_delivery(pt)
      delivery.update_columns(status: MessageDelivery.statuses.fetch("failed"), failed_at: Time.current)
      delivery
    end

    def authorize!(delivery, **options)
      RosterImports::DeliveryReconciler.authorize_replacement!(
        organization: organization, event: event, actor: owner, delivery_id: delivery.id, **options
      )
    end

    it "refuses replacement while a sibling credential email is in flight" do
      with_mail_release_enabled do
        pt = issue_participant!(50)
        delivery = failed_confirmation(pt)
        sibling = EmailService.send_order_confirmation_async(pt.order.reload, template: "fulfillment_resend")
        sibling.update_columns(send_lease_token: SecureRandom.uuid, send_lease_expires_at: 2.minutes.from_now)

        expect { authorize!(delivery) }
          .to raise_error(RosterImports::DeliveryReconciler::Error) { |e| expect(e.code).to eq("delivery_in_flight") }
        expect(MessageDelivery.where(supersedes_message_delivery_id: delivery.id)).to be_empty
      end
    end

    it "rotates when a recovery link reached another address, even for a same-address replacement" do
      with_mail_release_enabled do
        pt = issue_participant!(51)
        delivery = failed_confirmation(pt)
        accepted_recovery!(pt.order.reload, recipient: "earlier-inbox@example.test")

        result = authorize!(delivery)

        expect(result.credentials_rotated).to be(true)
        expect(result.recipient).to eq("spacing51@example.test")
      end
    end

    it "forces rotation when an accepted buyer event_change email reached the old inbox (4818478172)" do
      with_mail_release_enabled do
        pt_correct = issue_participant!(52, email: "old-change@example.test")
        confirmation_correct = released_delivery(pt_correct)
        expect(confirmation_correct.status).to eq("queued")
        accepted_event_change!(pt_correct.order.reload, recipient: "old-change@example.test",
          template: "event_change", metadata: { "audience" => "buyer" })
        old_version = pt_correct.order.reload.guest_access_version

        expect { correct!(pt_correct, "new-change@example.test", rotate_credentials: false) }
          .to raise_error(RosterImports::RecipientCorrector::Error) { |e| expect(e.code).to eq("credential_rotation_required") }

        corrected = correct!(pt_correct, "new-change@example.test")
        expect(corrected.credentials_rotated).to be(true)
        expect(pt_correct.order.reload.guest_access_version).to be > old_version

        pt_replace = issue_participant!(53, email: "old-replace-change@example.test")
        failed_replace = failed_confirmation(pt_replace)
        accepted_event_change!(pt_replace.order.reload, recipient: "old-replace-change@example.test",
          template: "pass_event_change", metadata: {})

        replaced = authorize!(failed_replace, new_email: "new-replace-change@example.test", rotate_credentials: false)
        expect(replaced.credentials_rotated).to be(true)
        expect(replaced.recipient).to eq("new-replace-change@example.test")
      end
    end

    it "does not force rotation for holder-only event_change or pass_event_change notices (4818478172)" do
      with_mail_release_enabled do
        pt_correct = issue_participant!(54, email: "holder-notice@example.test")
        released_delivery(pt_correct)
        accepted_event_change!(pt_correct.order.reload, recipient: "other-holder@example.test",
          template: "event_change", metadata: { "audience" => "holder" })

        corrected = correct!(pt_correct, "holder-fixed@example.test", rotate_credentials: false)
        expect(corrected.credentials_rotated).to be(false)

        pt_replace = issue_participant!(55, email: "pass-holder-notice@example.test")
        failed_replace = failed_confirmation(pt_replace)
        accepted_event_change!(pt_replace.order.reload, recipient: "other-pass-holder@example.test",
          template: "pass_event_change", metadata: { "audience" => "pass_holder" })

        replaced = authorize!(failed_replace, new_email: "pass-holder-fixed@example.test", rotate_credentials: false)
        expect(replaced.credentials_rotated).to be(false)
        expect(replaced.recipient).to eq("pass-holder-fixed@example.test")
      end
    end
  end

  describe "erasure and settled originals" do
    def erase!(pt, member_id:, email:)
      privacy_case = deletion_case!(pt, member_id: member_id, email: email)
      RosterImports::IndividualEraser.call(
        event: event, privacy_request_id: privacy_case.id, reference_type: "member_id",
        reference_value: member_id, actor: admin
      )
      privacy_case
    end

    def deletion_case!(pt, member_id:, email:)
      binding = RosterImports::IndividualEraser.build_subject_binding(
        event: event, reference_type: "member_id", reference_value: member_id,
        verified_by: admin, verification_basis: "official_registry_verified"
      )
      PrivacyRequest.create!(
        kind: "deletion", status: "verified", user: create(:user, email: email),
        order: pt.order, requester_email: email, verified_at: Time.current, verified_by: admin,
        verified_emails: [email],
        result: { RosterImports::IndividualEraser::SUBJECT_BINDING_KEY => binding }
      )
    end

    it "detaches and cancels only the erased participant's queued confirmation (4818145171)" do
      with_mail_release_enabled do
        allow(EmailService).to receive(:configured?).and_return(false)
        pt = issue_participant!(60, email: "erase-me@example.test")
        other_pt = issue_participant!(61)
        delivery = released_delivery(pt)
        other_delivery = released_delivery(other_pt)

        erase!(pt, member_id: "SPACING-60", email: "erase-me@example.test")

        expect(pt.reload).to have_attributes(status: "erased", active_message_delivery_id: nil)
        expect(delivery.reload).to have_attributes(status: "cancelled", last_error: "Roster participant was erased")
        expect(other_pt.reload.active_message_delivery_id).to eq(other_delivery.id)
        expect(other_delivery.reload.status).to eq("queued")
      end
    end

    it "cancels a pending delivery linked only via active_message_delivery_id on erasure (4818493552)" do
      with_mail_release_enabled do
        allow(EmailService).to receive(:configured?).and_return(false)
        pt = issue_participant!(64, email: "active-only-erase@example.test")
        delivery = released_delivery(pt)
        delivery.update_columns(roster_participant_ticket_id: nil)
        expect(pt.reload.active_message_delivery_id).to eq(delivery.id)

        erase!(pt, member_id: "SPACING-64", email: "active-only-erase@example.test")

        expect(pt.reload).to have_attributes(status: "erased", active_message_delivery_id: nil)
        expect(delivery.reload).to have_attributes(status: "cancelled", last_error: "Roster participant was erased")
      end
    end

    it "clears name-bearing references and active delivery link when restore replays a participant erasure (Neon SF-3)" do
      with_mail_release_enabled do
        allow(EmailService).to receive(:configured?).and_return(false)
        pt = issue_participant!(62, email: "restore-me@example.test")
        RosterImports::MailReleaser.call(organization: organization, event: event, actor: owner,
          participant_ticket_ids: [pt.id], release_reference: "Restore.Me")
        pt.update_columns(last_correction_reference: "Restore.Me.fix")
        expect(pt.reload.active_message_delivery_id).to be_present

        privacy_case = deletion_case!(pt, member_id: "SPACING-62", email: "restore-me@example.test")
        evidence = nil
        # Capture the erasure evidence, then roll back to stand in for a restored backup.
        ActiveRecord::Base.transaction(requires_new: true) do
          RosterImports::IndividualEraser.call(
            event: event, privacy_request_id: privacy_case.id, reference_type: "member_id",
            reference_value: "SPACING-62", actor: admin
          )
          evidence = RosterImports::RestoreReconciliation.export_evidence
          raise ActiveRecord::Rollback
        end
        expect(pt.reload).to have_attributes(confirmation_release_reference: "Restore.Me",
          last_correction_reference: "Restore.Me.fix")
        expect(pt.active_message_delivery_id).to be_present
        expect(evidence.sole.fetch(:erased_participant_ids)).to be_present

        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:[]).with("ROSTER_IMPORT_INTAKE_ENABLED").and_return("false")
        allow(ENV).to receive(:[]).with("ROSTER_IMPORT_PURGE_ENABLED").and_return("false")
        database = ActiveRecord::Base.connection_db_config.database
        RosterImports::RestoreReconciliation.replay!(evidence, expected_database: database)

        expect(pt.reload).to have_attributes(status: "erased", confirmation_release_reference: nil,
          last_correction_reference: nil, active_message_delivery_id: nil)
      end
    end

    it "keeps a not_sent original out of Support replay eligibility and excludes provider-accepted rows from the settled scope (4818145176)" do
      with_mail_release_enabled do
        allow(EmailRateSlot).to receive(:sleep)
        delivery = unknown_delivery(issue_participant!(63))
        reconcile!(delivery, outcome: "not_sent")
        delivery.reload

        accepted = unknown_delivery(issue_participant!(65))
        reconcile!(accepted, outcome: "accepted", provider_id: "re_accepted_settled_scope")
        accepted.reload

        expect(delivery.status).to eq("failed")
        expect(delivery.roster_reconciliation_settled?).to be(true)
        expect(MessageDelivery.roster_reconciliation_settled.where(id: delivery.id)).to exist
        expect(accepted.roster_reconciliation_settled?).to be(false)
        expect(MessageDelivery.roster_reconciliation_settled.where(id: accepted.id)).to be_empty
        expect(delivery.retryable?).to be(false)
        expect(MessageDelivery.retryable.where(id: delivery.id)).to be_empty
        expect(RosterImports::MailPacer.enqueue!(delivery)).to be_nil
      end
    end
  end
end
