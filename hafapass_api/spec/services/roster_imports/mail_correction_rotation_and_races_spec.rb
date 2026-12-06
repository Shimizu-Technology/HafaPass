# frozen_string_literal: true

require "rails_helper"

RSpec.describe "RosterImports a1.03 recipient correction, credential rotation, byte-identical replay, and erasure races" do
  include ActiveJob::TestHelper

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

  def with_mail_release_enabled(encrypted: false)
    prev_flag = ENV["ROSTER_IMPORT_MAIL_RELEASE_ENABLED"]
    prev_enc = ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"]
    ENV["ROSTER_IMPORT_MAIL_RELEASE_ENABLED"] = "true"
    ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "true" if encrypted
    yield
  ensure
    prev_flag.nil? ? ENV.delete("ROSTER_IMPORT_MAIL_RELEASE_ENABLED") : ENV["ROSTER_IMPORT_MAIL_RELEASE_ENABLED"] = prev_flag
    prev_enc.nil? ? ENV.delete("HAFAPASS_ENCRYPTED_DELIVERY_WRITES") : ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = prev_enc
  end

  def issue_participant!(name:, email:, member_id:)
    res = RosterImports::ManualIssuer.call(
      organization: organization,
      event: event,
      actor: owner,
      channel: "pre_event",
      display_name: name,
      email: email,
      member_id: member_id,
      idempotency_key: "issue-#{member_id}-#{SecureRandom.uuid}"
    )
    RosterParticipantTicket.find_by!(order_id: res.order.id)
  end

  def create_verified_erasure_case!(email:, member_id:, order:)
    binding = RosterImports::IndividualEraser.build_subject_binding(
      event: event,
      reference_type: "member_id",
      reference_value: member_id,
      verified_by: admin,
      verification_basis: "official_registry_verified"
    )
    requester = create(:user, email: email)
    PrivacyRequest.create!(
      kind: "deletion",
      status: "verified",
      user: requester,
      order: order,
      requester_email: email,
      verified_at: Time.current,
      verified_by: admin,
      verified_emails: [email],
      result: { RosterImports::IndividualEraser::SUBJECT_BINDING_KEY => binding }
    )
  end

  before do
    clear_enqueued_jobs
    EmailRateSlot.delete_all
    allow(EmailRateSlot).to receive(:sleep)
  end

  describe "correcting a verified unsent recipient" do
    it "cancels and supersedes the old delivery so it cannot dispatch, and sends cleanly to the corrected recipient" do
      pt = issue_participant!(name: "Typo Athlete", email: "typo@example.test", member_id: "CORR-1")

      with_mail_release_enabled do
        released = RosterImports::MailReleaser.call(
          organization: organization, event: event, actor: owner, participant_ticket_ids: [pt.id]
        )
        old_delivery = MessageDelivery.find(released.items.sole.delivery_id)
        expect(old_delivery.status).to eq("queued")

        corrected = RosterImports::RecipientCorrector.call(
          organization: organization,
          event: event,
          actor: owner,
          participant_ticket_id: pt.id,
          new_email: "fixed@example.test",
          reason: "Verified typo in registration email",
          correction_reference: "corr-unsent-001"
        )

        old_delivery.reload
        new_delivery = MessageDelivery.find(corrected.replacement_delivery_id)

        expect(old_delivery.status).to eq("cancelled")
        expect(old_delivery.superseded?).to be(true)
        expect(old_delivery.superseded_reason).to eq("recipient_corrected")
        expect(old_delivery.retryable?).to be(false)
        expect(MessageDeliveryJob.terminal?(old_delivery)).to be(true)
        expect(RuntimeRecoveryJob.recoverable_deliveries.where(id: old_delivery.id)).to be_empty

        # Old delivery MUST NOT dispatch even if a stale job runs for it
        allow(EmailService).to receive(:configured?).and_return(true)
        expect(Resend::Emails).not_to receive(:send)
        MessageDeliveryJob.perform_now(old_delivery.id)

        # Replacement dispatches cleanly to the corrected address
        expect(new_delivery.supersedes_message_delivery_id).to eq(old_delivery.id)
        expect(new_delivery.correction_reference).to eq("corr-unsent-001")
        expect(new_delivery.recipient).to eq("fixed@example.test")
        expect(pt.reload.active_message_delivery_id).to eq(new_delivery.id)
        expect(pt.order.reload.buyer_email).to eq("fixed@example.test")
        expect(pt.roster_participant.reload.contact_email).to eq("fixed@example.test")

        allow(EmailService).to receive(:configured?).and_return(false)
        MessageDeliveryJob.perform_now(new_delivery.id)
        expect(new_delivery.reload.status).to eq("sent")
        token = new_delivery.effective_outbound_payload["html"][/#guest_token=([^"&'\s<>]+)/, 1]
        expect(GuestOrderAccess.find(CGI.unescape(token))&.id).to eq(pt.order_id)
      end
    end
  end

  describe "reconciling accepted/unknown attempts and rotating exposed credentials" do
    it "rotates guest order, scan, and display credentials, advances manifest generation, and invalidates exposed links" do
      pt = issue_participant!(name: "Exposed Athlete", email: "wrong-inbox@example.test", member_id: "ROT-1")

      with_mail_release_enabled do
        allow(EmailService).to receive(:configured?).and_return(true)
        released = RosterImports::MailReleaser.call(
          organization: organization, event: event, actor: owner, participant_ticket_ids: [pt.id]
        )
        old_delivery = MessageDelivery.find(released.items.sole.delivery_id)
        allow(Resend::Emails).to receive(:send).and_return({ "id" => "re_exposed_1" })
        MessageDeliveryJob.perform_now(old_delivery.id)
        expect(old_delivery.reload.status).to eq("sent")

        old_guest_token = CGI.unescape(old_delivery.effective_outbound_payload["html"][/#guest_token=([^"&'\s<>]+)/, 1])
        old_scan_cred = pt.ticket.reload.scan_credential
        old_display_cred = pt.ticket.display_credential
        generation_before = event.reload.admission_manifest_generation

        expect(GuestOrderAccess.find(old_guest_token)&.id).to eq(pt.order_id)

        # Refuses correction without credential rotation after provider acceptance
        expect {
          RosterImports::RecipientCorrector.call(
            organization: organization,
            event: event,
            actor: owner,
            participant_ticket_id: pt.id,
            new_email: "true-athlete@example.test",
            rotate_credentials: false
          )
        }.to raise_error(RosterImports::RecipientCorrector::Error) { |err| expect(err.code).to eq("credential_rotation_required") }

        # Correcting with rotation rotates all exposed credentials and bumps manifest generation
        corrected = RosterImports::RecipientCorrector.call(
          organization: organization,
          event: event,
          actor: owner,
          participant_ticket_id: pt.id,
          new_email: "true-athlete@example.test",
          rotate_credentials: true,
          reason: "Wrong inbox received original ticket"
        )

        expect(corrected.credentials_rotated).to be(true)
        expect(event.reload.admission_manifest_generation).to eq(generation_before + 1)
        expect(corrected.manifest_generation).to eq(generation_before + 1)

        # Exposed guest link and ticket credentials are now invalid
        expect(GuestOrderAccess.find(old_guest_token)).to be_nil
        expect(pt.ticket.reload.scan_credential).not_to eq(old_scan_cred)
        expect(pt.ticket.display_credential).not_to eq(old_display_cred)

        # New replacement delivery carries a fresh valid guest token for the true athlete
        new_delivery = MessageDelivery.find(corrected.replacement_delivery_id)
        allow(Resend::Emails).to receive(:send).and_return({ "id" => "re_replacement_1" })
        MessageDeliveryJob.perform_now(new_delivery.id)
        expect(new_delivery.reload.status).to eq("sent")
        new_guest_token = CGI.unescape(new_delivery.effective_outbound_payload["html"][/#guest_token=([^"&'\s<>]+)/, 1])
        expect(GuestOrderAccess.find(new_guest_token)&.id).to eq(pt.order_id)

        # Reconciling an accepted attempt with rotate_only also advances manifest generation
        gen_after_correct = event.reload.admission_manifest_generation
        reconciled = RosterImports::DeliveryReconciler.reconcile!(
          organization: organization,
          event: event,
          actor: owner,
          delivery_id: new_delivery.id,
          outcome: "rotate_only",
          reason: "Forwarded confirmation link"
        )
        expect(reconciled.credentials_rotated).to be(true)
        expect(event.reload.admission_manifest_generation).to eq(gen_after_correct + 1)
      end
    end
  end

  describe "byte-identical unknown replay and single replacement authorization (#319 contract)" do
    it "replays an eligible unknown with byte-identical wire bytes and idempotency key, then authorizes at most one replacement after reconciliation" do
      pt = issue_participant!(name: "Replay Athlete", email: "replay@example.test", member_id: "REP-1")

      with_mail_release_enabled(encrypted: true) do
        allow(EmailService).to receive(:configured?).and_return(true)
        released = RosterImports::MailReleaser.call(
          organization: organization, event: event, actor: owner, participant_ticket_ids: [pt.id]
        )
        delivery = MessageDelivery.find(released.items.sole.delivery_id)

        sent_calls = []
        allow(Resend::Emails).to receive(:send) do |payload, options:|
          sent_calls << { wire_json: payload.to_json, idempotency_key: options[:idempotency_key] }
          if sent_calls.size == 1
            raise Net::ReadTimeout, "simulated timeout after send"
          end
          { "id" => "re_replayed_ok" }
        end

        # Attempt 1: timeout leaves delivery in unknown state with encrypted frozen wire bytes
        MessageDeliveryJob.perform_now(delivery.id)
        delivery.reload
        expect(delivery.status).to eq("failed")
        expect(delivery.provider_outcome_unknown).to be(true)
        expect(delivery.encrypted_content?).to be(true)
        expect(delivery.outbound_wire_body).to be_nil

        # Direct replacement is REFUSED while outcome is still unknown
        expect {
          RosterImports::DeliveryReconciler.authorize_replacement!(
            organization: organization, event: event, actor: owner, delivery_id: delivery.id
          )
        }.to raise_error(RosterImports::DeliveryReconciler::Error) { |err| expect(err.code).to eq("reconciliation_required") }

        # Replay eligible unknown -> sends BYTE-IDENTICAL wire JSON and SAME idempotency_key
        replay = RosterImports::DeliveryReconciler.replay_unknown!(
          organization: organization, event: event, actor: owner, delivery_id: delivery.id
        )
        expect(replay.idempotency_key).to eq(delivery.idempotency_key)
        expect(replay.wire_body_digest).to eq(delivery.wire_body_digest)

        MessageDeliveryJob.perform_now(delivery.id)
        expect(sent_calls.size).to eq(2)
        expect(sent_calls[1][:wire_json]).to eq(sent_calls[0][:wire_json])
        expect(sent_calls[1][:idempotency_key]).to eq(sent_calls[0][:idempotency_key])
        expect(Digest::SHA256.hexdigest(sent_calls[1][:wire_json])).to eq(delivery.wire_body_digest)
        expect(delivery.reload.status).to eq("sent")
        expect(delivery.provider_id).to eq("re_replayed_ok")

        # Now test an unknown that provider confirms was NOT sent -> reconcile not_sent -> authorize EXACTLY ONE replacement
        pt2 = issue_participant!(name: "Reconcile Replace", email: "replace@example.test", member_id: "REP-2")
        rel2 = RosterImports::MailReleaser.call(
          organization: organization, event: event, actor: owner, participant_ticket_ids: [pt2.id]
        )
        d2 = MessageDelivery.find(rel2.items.sole.delivery_id)
        allow(Resend::Emails).to receive(:send).and_raise(Net::ReadTimeout, "lost response")
        MessageDeliveryJob.perform_now(d2.id)
        expect(d2.reload.provider_outcome_unknown).to be(true)

        reconciled = RosterImports::DeliveryReconciler.reconcile!(
          organization: organization, event: event, actor: owner, delivery_id: d2.id,
          outcome: "not_sent", reason: "Confirmed absent in Resend logs"
        )
        expect(reconciled.status).to eq("failed")
        expect(d2.reload.provider_outcome_unknown).to be(false)

        rep_first = RosterImports::DeliveryReconciler.authorize_replacement!(
          organization: organization, event: event, actor: owner, delivery_id: d2.id,
          correction_reference: "single-replacement-001"
        )
        expect(rep_first.replacement_delivery_id).to be_present
        expect(MessageDelivery.where(supersedes_message_delivery_id: d2.id).count).to eq(1)

        # Second replacement authorization for the SAME delivery is strictly refused
        expect {
          RosterImports::DeliveryReconciler.authorize_replacement!(
            organization: organization, event: event, actor: owner, delivery_id: d2.id,
            correction_reference: "single-replacement-002"
          )
        }.to raise_error(RosterImports::DeliveryReconciler::Error) { |err| expect(err.code).to eq("already_replaced") }
        expect(MessageDelivery.where(supersedes_message_delivery_id: d2.id).count).to eq(1)
      end
    end
  end

  describe "targeted roster erasure without suppressing unrelated mail and zero order locks under delivery lock" do
    it "closes eligibility for the erased participant's pending send without suppressing a sibling or unrelated paid order sharing the same email" do
      shared_email = "guardian@example.test"
      pt_a = issue_participant!(name: "Sibling A", email: shared_email, member_id: "SIB-A")
      pt_b = issue_participant!(name: "Sibling B", email: shared_email, member_id: "SIB-B")
      unrelated_order = create(:order, event: event, user: nil, status: :completed, buyer_email: shared_email)
      create(:ticket, order: unrelated_order, event: event, ticket_type: spectator_type)

      with_mail_release_enabled do
        rel = RosterImports::MailReleaser.call(
          organization: organization,
          event: event,
          actor: owner,
          participant_ticket_ids: [pt_a.id, pt_b.id]
        )
        delivery_a = MessageDelivery.find(rel.items.find { |i| i.participant_ticket_id == pt_a.id }.delivery_id)
        delivery_b = MessageDelivery.find(rel.items.find { |i| i.participant_ticket_id == pt_b.id }.delivery_id)
        unrelated_delivery = EmailService.send_order_confirmation_async(unrelated_order)

        # Erase ONLY Sibling A via verified privacy case
        privacy_case = create_verified_erasure_case!(email: shared_email, member_id: "SIB-A", order: pt_a.order)
        RosterImports::IndividualEraser.call(
          event: event,
          privacy_request_id: privacy_case.id,
          reference_type: "member_id",
          reference_value: "SIB-A",
          actor: admin
        )

        # Verify ZERO PrivacyEmailSuppression was added
        expect(PrivacyEmailSuppression.for?(shared_email)).to be(false)

        # Dispatch all three deliveries
        MessageDeliveryJob.perform_now(delivery_a.id)
        MessageDeliveryJob.perform_now(delivery_b.id)
        MessageDeliveryJob.perform_now(unrelated_delivery.id)

        expect(delivery_a.reload.status).to eq("cancelled")
        expect(delivery_a.last_error).to include("erased")
        expect(delivery_b.reload.status).to eq("sent")
        expect(unrelated_delivery.reload.status).to eq("sent")
      end
    end

    it "takes ZERO order row locks or order writes while rendering under the delivery lock" do
      pt = issue_participant!(name: "No Lock Athlete", email: "nolock@example.test", member_id: "NOLOCK-1")

      with_mail_release_enabled do
        rel = RosterImports::MailReleaser.call(
          organization: organization, event: event, actor: owner, participant_ticket_ids: [pt.id]
        )
        delivery = MessageDelivery.find(rel.items.sole.delivery_id)

        order_lock_or_write_sql = []
        subscriber = ActiveSupport::Notifications.subscribe("sql.active_record") do |_name, _start, _finish, _id, payload|
          sql = payload[:sql].to_s
          next unless sql.match?(/\b"orders"\b/i)
          if sql.match?(/\bFOR\s+(?:NO\s+KEY\s+)?(?:UPDATE|SHARE)\b/i) || sql.match?(/\A\s*UPDATE\s+"orders"/i)
            order_lock_or_write_sql << sql
          end
        end

        begin
          MessageDeliveryJob.perform_now(delivery.id)
        ensure
          ActiveSupport::Notifications.unsubscribe(subscriber)
        end

        expect(order_lock_or_write_sql).to be_empty
        expect(delivery.reload.status).to eq("sent")
        token = delivery.effective_outbound_payload["html"][/#guest_token=([^"&'\s<>]+)/, 1]
        expect(GuestOrderAccess.find(CGI.unescape(token))&.id).to eq(pt.order_id)
      end
    end
  end

  describe "two-connection PostgreSQL races: correction and rendering vs erasure", :concurrency do
    self.use_transactional_tests = false

    def pop_within(queue, what)
      queue.pop(timeout: LockRaceHelpers::RACE_DEADLINE_SECONDS) || raise("timed out waiting for #{what}")
    end

    # Workers reset their session lock_timeout before publishing an outcome, so
    # let each finish its own cleanup; kill only a worker that misses the join.
    def stop_race_threads(*threads)
      threads.compact.each do |thread|
        next if thread.join(LockRaceHelpers::RACE_DEADLINE_SECONDS)

        thread.kill
        thread.join(5)
      end
    end

    it "serializes concurrent RecipientCorrector vs IndividualEraser cleanly without deadlocking" do
      pt = issue_participant!(name: "Race Athlete", email: "race@example.test", member_id: "RACE-1")
      privacy_case = create_verified_erasure_case!(email: "race@example.test", member_id: "RACE-1", order: pt.order)

      with_mail_release_enabled do
        RosterImports::MailReleaser.call(
          organization: organization, event: event, actor: owner, participant_ticket_ids: [pt.id]
        )

        eraser_holds_org = Queue.new
        release_eraser = Queue.new
        corrector_pid = Queue.new
        outcomes = Queue.new
        eraser_thread = nil
        corrector_thread = nil

        # Pause the real IndividualEraser right after it takes the Organization
        # row lock (its next lock is the Event row), so the corrector has to
        # queue behind it instead of merely starting later.
        allow(Event).to receive(:lock).and_wrap_original do |orig, *args|
          if Thread.current[:roster_race_eraser]
            Thread.current[:roster_race_eraser] = false
            eraser_holds_org << true
            pop_within(release_eraser, "the eraser release signal")
          end
          orig.call(*args)
        end

        begin
          eraser_thread = Thread.new do
            Thread.current[:roster_race_eraser] = true
            outcome = nil
            ActiveRecord::Base.connection_pool.with_connection do |conn|
              conn.execute("SET lock_timeout = '#{LockRaceHelpers::RACE_LOCK_TIMEOUT}'")
              begin
                RosterImports::IndividualEraser.call(
                  event: event,
                  privacy_request_id: privacy_case.id,
                  reference_type: "member_id",
                  reference_value: "RACE-1",
                  actor: admin
                )
                outcome = :committed
              rescue StandardError => e
                outcome = "#{e.class}: #{e.message}"
              ensure
                conn.execute("RESET lock_timeout")
              end
            end
            outcomes << [:eraser, outcome]
          rescue StandardError => e
            outcomes << [:eraser, "#{e.class}: #{e.message}"]
          end

          pop_within(eraser_holds_org, "the eraser to hold the organization lock")

          corrector_thread = Thread.new do
            outcome = nil
            ActiveRecord::Base.connection_pool.with_connection do |conn|
              corrector_pid << conn.select_value("SELECT pg_backend_pid()")
              conn.execute("SET lock_timeout = '#{LockRaceHelpers::RACE_LOCK_TIMEOUT}'")
              begin
                RosterImports::RecipientCorrector.call(
                  organization: organization,
                  event: event,
                  actor: owner,
                  participant_ticket_id: pt.id,
                  new_email: "after-race@example.test"
                )
                outcome = :succeeded
              rescue RosterImports::RecipientCorrector::Error => e
                outcome = e.code
              rescue StandardError => e
                outcome = "#{e.class}: #{e.message}"
              ensure
                conn.execute("RESET lock_timeout")
              end
            end
            outcomes << [:corrector, outcome]
          rescue StandardError => e
            outcomes << [:corrector, "#{e.class}: #{e.message}"]
          end

          # Require observed contention: PostgreSQL must report the corrector
          # blocked behind the paused eraser before erasure may finish.
          pid = pop_within(corrector_pid, "the corrector backend pid")
          deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + LockRaceHelpers::RACE_DEADLINE_SECONDS
          until ActiveRecord::Base.connection.select_value("SELECT cardinality(pg_blocking_pids(#{pid.to_i}))").to_i.positive?
            raise "corrector never blocked behind the eraser" if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

            sleep 0.02
          end
          release_eraser << true

          results = Array.new(2) { pop_within(outcomes, "race outcomes") }.to_h
          expect(results[:eraser]).to eq(:committed)
          expect(results[:corrector]).to eq("participant_erased")
          expect(pt.reload.erased?).to be(true)
          expect(pt.order.reload.buyer_email).to eq("race@example.test")
        ensure
          release_eraser << true
          stop_race_threads(eraser_thread, corrector_thread)
        end
      end
    end

    it "allows rendering under the delivery lock to finish without waiting on an order lock held by erasure, then cancels before transport" do
      pt = issue_participant!(name: "Render Race", email: "renderrace@example.test", member_id: "RRACE-1")

      with_mail_release_enabled do
        rel = RosterImports::MailReleaser.call(
          organization: organization, event: event, actor: owner, participant_ticket_ids: [pt.id]
        )
        delivery = MessageDelivery.find(rel.items.sole.delivery_id)
        allow(EmailService).to receive(:configured?).and_return(true)

        order_locked = Queue.new
        rendered_done = Queue.new
        erasure_committed = Queue.new
        outcomes = Queue.new
        send_called = false
        erasure_thread = nil
        render_thread = nil

        allow(Resend::Emails).to receive(:send) do
          send_called = true
          { "id" => "re_should_never_happen" }
        end

        begin
          # Connection A holds Order FOR UPDATE and RosterParticipantTicket FOR UPDATE,
          # simulating an in-progress privacy erasure/anonymization transaction.
          erasure_thread = Thread.new do
            ActiveRecord::Base.connection_pool.with_connection do
              Order.transaction do
                Order.connection.execute("SET LOCAL lock_timeout = '#{LockRaceHelpers::RACE_LOCK_TIMEOUT}'")
                Order.lock("FOR UPDATE").find(pt.order_id)
                RosterParticipantTicket.lock("FOR UPDATE").find(pt.id)
                order_locked << true
                # Wait (bounded) until Connection B finishes rendering while we STILL hold the Order lock.
                pop_within(rendered_done, "rendering to finish under the delivery lock")
                RosterParticipantTicket.where(id: pt.id).update_all(
                  confirmation_state: "erased",
                  status: "erased",
                  erased_at: Time.current,
                  updated_at: Time.current
                )
              end
              erasure_committed << true
            end
            outcomes << [:erasure, :committed]
          rescue StandardError => e
            outcomes << [:erasure, "#{e.class}: #{e.message}"]
          end

          pop_within(order_locked, "the erasure transaction to lock the order")

          # Intercept right after prepare_delivery_payload completes (still inside delivery lock)
          delivery_lock_probe = nil
          allow(EmailService).to receive(:prepare_delivery_payload).and_wrap_original do |orig, d|
            payload = orig.call(d)
            # Prove from another connection that rendering ran under the delivery row lock.
            delivery_lock_probe = Thread.new do
              ActiveRecord::Base.connection_pool.with_connection do
                MessageDelivery.transaction { MessageDelivery.lock("FOR UPDATE NOWAIT").find(d.id) }
                :acquired
              rescue ActiveRecord::LockWaitTimeout
                :held_by_renderer
              end
            end.value
            rendered_done << true
            pop_within(erasure_committed, "the erasure commit")
            payload
          end

          render_thread = Thread.new do
            ActiveRecord::Base.connection_pool.with_connection do |conn|
              conn.execute("SET lock_timeout = '500ms'")
              begin
                MessageDeliveryJob.perform_now(delivery.id)
              ensure
                conn.execute("RESET lock_timeout")
              end
            end
            outcomes << [:render, :finished]
          rescue StandardError => e
            # Unblock the erasure thread so it releases its row locks promptly.
            rendered_done << true
            outcomes << [:render, "#{e.class}: #{e.message}"]
          end

          results = Array.new(2) { pop_within(outcomes, "race outcomes") }.to_h
          expect(results).to eq(erasure: :committed, render: :finished)
          expect(delivery_lock_probe).to eq(:held_by_renderer)
          expect(send_called).to be(false)
          expect(delivery.reload.status).to eq("cancelled")
          expect(delivery.last_error).to include("erased")
        ensure
          rendered_done << true
          erasure_committed << true
          stop_race_threads(erasure_thread, render_thread)
        end
      end
    end

    it "uses a distinct correction idempotency key when active_message_delivery is nil so it never collides with the release key" do
      pt = issue_participant!(name: "Key Collision Check", email: "keycheck@example.test", member_id: "KEY-COLL-1")

      with_mail_release_enabled do
        rel = RosterImports::MailReleaser.call(
          organization: organization, event: event, actor: owner, participant_ticket_ids: [pt.id]
        )
        release_delivery = MessageDelivery.find(rel.items.sole.delivery_id)
        expect(release_delivery.idempotency_key).to eq("order-confirmation/#{pt.order_id}")

        # Detach active_message_delivery_id while the original release key still exists
        pt.update_columns(active_message_delivery_id: nil)

        corrected = RosterImports::RecipientCorrector.call(
          organization: organization,
          event: event,
          actor: owner,
          participant_ticket_id: pt.id,
          new_email: "keycheck.fixed@example.test",
          correction_reference: "corr-key-no-collision"
        )
        replacement = MessageDelivery.find(corrected.replacement_delivery_id)
        expect(replacement.idempotency_key).to start_with("order-confirmation/#{pt.order_id}/correction/")
        expect(replacement.idempotency_key).not_to eq(release_delivery.idempotency_key)
        expect(replacement.recipient).to eq("keycheck.fixed@example.test")
      end
    end
  end
end
