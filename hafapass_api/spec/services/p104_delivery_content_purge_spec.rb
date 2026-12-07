# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("db/migrate/20261204021000_add_encrypted_delivery_content_and_replay_block")

RSpec.describe "Delivery content finalization, legacy backfill, and 30-day purge (p1.04)", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:admin) { create(:user, :admin) }
  let(:support_user) { create(:user, role: :support) }
  let(:order) { create(:order, buyer_email: "buyer@example.test", event: create(:event, :past)) }

  before do
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return("true")
    SiteSetting.instance.update_columns(retention_purge_enabled: true)
  end

  def raw_content_row(delivery_id)
    ActiveRecord::Base.connection.select_one(<<~SQL.squish)
      SELECT outbound_payload::text AS outbound_payload,
             outbound_wire_body,
             encrypted_outbound_payload,
             encrypted_outbound_wire_body,
             wire_body_digest,
             content_finalized_at,
             content_purged_at,
             content_replay_blocked_at,
             content_replay_block_reason
      FROM message_deliveries
      WHERE id = #{Integer(delivery_id)}
    SQL
  end

  def build_prepared_attrs(recipient: order.buyer_email, encrypted: false, html: "<p>Secret ticket link</p>")
    payload = {
      "from" => "tickets@example.test",
      "to" => recipient,
      "subject" => "Your HåfaPass order",
      "html" => html
    }
    wire = JSON.generate(payload)
    digest = Digest::SHA256.hexdigest(wire)
    payload_digest = MessageWirePayload.payload_digest_for(payload)

    if encrypted
      {
        outbound_payload: {},
        outbound_wire_body: nil,
        encrypted_outbound_payload: wire,
        encrypted_outbound_wire_body: wire,
        wire_body_digest: digest,
        payload_digest: payload_digest
      }
    else
      {
        outbound_payload: payload,
        outbound_wire_body: wire,
        encrypted_outbound_payload: nil,
        encrypted_outbound_wire_body: nil,
        wire_body_digest: digest,
        payload_digest: payload_digest
      }
    end
  end

  def enqueued_delivery_jobs(delivery)
    MessageDeliveryJob.queue_adapter.enqueued_jobs.select do |entry|
      entry["job_class"] == "MessageDeliveryJob" && entry["arguments"].first == delivery.id
    end
  end

  # Runs the queued executions themselves (same job IDs), as a worker would.
  def perform_enqueued_delivery_jobs(delivery)
    enqueued_delivery_jobs(delivery).each do |entry|
      MessageDeliveryJob.queue_adapter.enqueued_jobs.delete(entry)
      ActiveJob::Base.execute(entry)
    end
  end

  describe "durable finalization (content_finalized_at)" do
    it "stamps content_finalized_at when MessageDeliveryJob durably settles a sent delivery and keeps it stable across late webhooks" do
      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend::Emails).to receive(:send).and_return({ id: "re_p104_sent_1" })

      delivery = nil
      sent_time = Time.zone.parse("2026-10-01 12:00:00 UTC")
      travel_to(sent_time) do
        delivery = EmailService.send_order_confirmation_async(order)
        expect(delivery.content_finalized_at).to be_nil

        perform_enqueued_delivery_jobs(delivery)
      end

      delivery.reload
      expect(delivery.status).to eq("sent")
      expect(delivery.provider_id).to eq("re_p104_sent_1")
      expect(delivery.content_finalized_at).to be_within(1.second).of(sent_time)
      original_finalized_at = delivery.content_finalized_at

      # Late provider receipts (delivered, then complained) arrive without moving content_finalized_at
      travel_to(sent_time + 2.hours) do
        MessageProviderEventProcessor.call(
          provider_event_id: "evt_p104_delivered",
          event: {
            "type" => "email.delivered",
            "created_at" => (sent_time + 1.hour).iso8601,
            "data" => { "email_id" => "re_p104_sent_1" }
          }
        )
        expect(delivery.reload.status).to eq("delivered")
        expect(delivery.content_finalized_at).to eq(original_finalized_at)
      end

      travel_to(sent_time + 5.days) do
        MessageProviderEventProcessor.call(
          provider_event_id: "evt_p104_complained",
          event: {
            "type" => "email.complained",
            "created_at" => (sent_time + 5.days).iso8601,
            "data" => { "email_id" => "re_p104_sent_1" }
          }
        )
        expect(delivery.reload.status).to eq("complained")
        expect(delivery.content_finalized_at).to eq(original_finalized_at)
      end
    end

    it "does not stamp content_finalized_at on retryable failure or unknown provider outcome, and does stamp on known terminal suppression" do
      allow(EmailService).to receive(:configured?).and_return(true)

      # Known rejection -> failed, still retryable -> NOT finalized
      retryable_delivery = create(:message_delivery, order: order, event: order.event, status: :queued)
      allow(Resend::Emails).to receive(:send).and_raise(Resend::Error::RateLimitExceededError.new("rate limit"))
      expect { MessageDeliveryJob.new.perform(retryable_delivery.id) }.to raise_error(Resend::Error::RateLimitExceededError)
      retryable_delivery.reload
      expect(retryable_delivery.status).to eq("failed")
      expect(retryable_delivery.retryable?).to be(true)
      expect(retryable_delivery.content_finalized_at).to be_nil

      # Unknown provider outcome (network timeout) -> NOT finalized
      unknown_delivery = create(:message_delivery, order: order, event: order.event, status: :queued)
      allow(Resend::Emails).to receive(:send).and_raise(Timeout::Error.new("timeout"))
      expect { MessageDeliveryJob.new.perform(unknown_delivery.id) }.to raise_error(Timeout::Error)
      unknown_delivery.reload
      expect(unknown_delivery.status).to eq("failed")
      expect(unknown_delivery.provider_outcome_unknown?).to be(true)
      expect(unknown_delivery.content_finalized_at).to be_nil

      # Synchronous invalid recipient on first attempt -> suppressed, not unknown -> finalized
      suppressed_delivery = create(:message_delivery, order: order, event: order.event, status: :queued)
      allow(Resend::Emails).to receive(:send).and_raise(Resend::Error::InvalidRequestError.new("invalid recipient mailbox does not exist"))
      expect { MessageDeliveryJob.new.perform(suppressed_delivery.id) }.to raise_error(Resend::Error::InvalidRequestError)
      suppressed_delivery.reload
      expect(suppressed_delivery.status).to eq("suppressed")
      expect(suppressed_delivery.provider_outcome_unknown?).to be(false)
      expect(suppressed_delivery.content_finalized_at).to be_present
    end

    it "does not stamp content_finalized_at when an unfinalized row receives a transient bounce or delivery_delayed receipt" do
      delivery = create(:message_delivery, order: order, event: order.event, status: :sent,
        provider: "resend", provider_id: "re_p104_transient", content_finalized_at: nil)

      MessageProviderEventProcessor.call(
        provider_event_id: "evt_p104_delayed",
        event: {
          "type" => "email.delivery_delayed",
          "created_at" => Time.current.iso8601,
          "data" => { "email_id" => "re_p104_transient" }
        }
      )
      expect(delivery.reload.status).to eq("delayed")
      expect(delivery.content_finalized_at).to be_nil

      MessageProviderEventProcessor.call(
        provider_event_id: "evt_p104_transient_bounce",
        event: {
          "type" => "email.bounced",
          "created_at" => (Time.current + 1.minute).iso8601,
          "data" => {
            "email_id" => "re_p104_transient",
            "bounce" => { "type" => "Transient", "subType" => "MailboxFull", "message" => "Mailbox full" }
          }
        }
      )
      expect(delivery.reload.status).to eq("bounced")
      expect(delivery.metadata["bounce_classification"]).to eq("transient")
      expect(delivery.content_finalized_at).to be_nil
    end

    it "prevents overwriting or clearing content_finalized_at and content_purged_at via model updates" do
      finalized_at = 35.days.ago
      delivery = create(:message_delivery, order: order, status: :sent, content_finalized_at: finalized_at)

      expect(delivery.update(content_finalized_at: 10.days.ago)).to be(false)
      expect(delivery.errors[:content_finalized_at]).to include("cannot be changed once stamped")

      expect(delivery.reload.update(content_finalized_at: nil)).to be(false)
      expect(delivery.errors[:content_finalized_at]).to include("cannot be changed once stamped")

      expect(DataRetention.purge_delivery_content!(delivery.reload)).to be(true)
      purged_at = delivery.reload.content_purged_at
      expect(purged_at).to be_present

      expect(delivery.update(content_purged_at: 1.day.ago)).to be(false)
      expect(delivery.errors[:content_purged_at]).to include("cannot be changed once purged")
    end

    it "prevents finalized or purged deliveries from transitioning back to queued and prevents finalizing pending campaign reauthorizations" do
      finalized = create(:message_delivery, order: order, status: :sent, content_finalized_at: 35.days.ago)
      expect(finalized.update(status: :queued)).to be(false)
      expect(finalized.errors[:status]).to include("cannot be queued once delivery content is finalized or purged")

      expect(DataRetention.purge_delivery_content!(finalized.reload)).to be(true)
      expect(finalized.reload.update(status: :queued)).to be(false)
      expect(finalized.errors[:status]).to include("cannot be queued once delivery content is finalized or purged")

      campaign = create(:communication_campaign, event: order.event, status: :sent, sent_at: 1.minute.ago)
      reauth_delivery = create(:message_delivery, order: order, event: order.event,
        communication_campaign: campaign, template: "communication_campaign",
        status: :cancelled, last_error: CommunicationCampaign::DELIVERY_AUTHORIZATION_ERROR)
      expect(reauth_delivery.update(content_finalized_at: Time.current)).to be(false)
      expect(reauth_delivery.errors[:content_finalized_at]).to include("cannot be stamped while campaign reauthorization is pending")
    end

    it "does not prematurely finalize a sent-campaign delivery on authorization failure and delivers cleanly after reauthorization retry (Opus B1)" do
      allow(EmailService).to receive(:configured?).and_return(true)
      sent_calls = []
      allow(Resend::Emails).to receive(:send) do |payload, **_kwargs|
        sent_calls << payload
        { id: "re_p104_campaign_recovered_#{sent_calls.size}" }
      end

      event = create(:event, :published)
      event.organization.update!(
        marketing_mailing_address: "123 Marine Drive, Hagåtña, GU 96910",
        marketing_address_certified_at: Time.current
      )
      ticket_type = create(:ticket_type, event: event)
      opted_order = create(:order, event: event, buyer_email: "campaign-buyer@example.test", marketing_opt_in: true)
      create(:ticket, order: opted_order, event: event, ticket_type: ticket_type)

      marketer = create(:user)
      membership = create(:organization_membership, organization: event.organization, user: marketer, role: :marketer)
      owner = event.organizer_profile.user

      campaign = create(:communication_campaign, event: event, created_by_user: marketer,
        subject: "VIP Update", body: "Doors open early")

      # Sender queues the delivery; dispatch marks the campaign sent before MessageDeliveryJob runs
      CommunicationCampaigns::Sender.call(campaign, actor: marketer)
      CommunicationCampaignDispatchJob.perform_now(campaign.id)

      expect(campaign.reload).to be_sent
      delivery = campaign.message_deliveries.sole
      expect(delivery.status).to eq("queued")
      expect(delivery.content_finalized_at).to be_nil

      # Revoke the marketer's permission before MessageDeliveryJob runs while campaign is still `sent`
      membership.update!(expires_at: 1.second.ago)
      perform_enqueued_delivery_jobs(delivery)

      # (a) Delivery is cancelled for authorization failure and NOT prematurely finalized
      delivery.reload
      expect(delivery.status).to eq("cancelled")
      expect(delivery.last_error).to eq(CommunicationCampaign::DELIVERY_AUTHORIZATION_ERROR)
      expect(delivery.content_finalized_at).to be_nil
      expect(delivery.campaign_reauthorization_pending?).to be(true)
      expect(sent_calls).to be_empty

      # (b) Campaign moves from sent -> failed
      campaign.reload
      expect(campaign).to be_failed
      expect(campaign.last_error).to eq(CommunicationCampaign::AUTHORIZATION_ERROR)

      # (c) Moving campaign back to draft and retrying via Sender requeues and delivers cleanly
      campaign.update!(status: :draft, last_error: nil)
      expect { CommunicationCampaigns::Sender.call(campaign, actor: owner) }.not_to change(MessageDelivery, :count)
      expect(delivery.reload).to have_attributes(status: "queued", requested_by_id: owner.id, last_error: nil)

      CommunicationCampaignDispatchJob.perform_now(campaign.id)
      perform_enqueued_delivery_jobs(delivery)

      delivery.reload
      expect(sent_calls.size).to eq(1)
      expect(delivery.status).to eq("sent")
      expect(delivery.provider_id).to eq("re_p104_campaign_recovered_1")
      expect(delivery.content_finalized_at).to be_present
    end

    it "excludes only the executing MessageDeliveryJob from the pending replay check so a sibling queued replay defers finalization" do
      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend::Emails).to receive(:send).and_return({ id: "re_p104_with_sibling" }, { id: "re_p104_lone" })

      with_sibling = EmailService.send_order_confirmation_async(order)
      MessageDeliveryJob.perform_later(with_sibling.id)
      current, sibling = enqueued_delivery_jobs(with_sibling)
      expect(sibling).to be_present

      # The executing job stays visible in the queue: only its own job ID is excluded.
      ActiveJob::Base.execute(current)
      with_sibling.reload
      expect(with_sibling).to have_attributes(status: "sent", provider_id: "re_p104_with_sibling", replay_requested_at: nil)
      expect(with_sibling.content_finalized_at).to be_nil
      expect(with_sibling.eligible_for_content_finalization?(current_active_job_id: current["job_id"])).to be(false)

      # Once no sibling execution remains, the legacy backfill stamps the settled row.
      MessageDeliveryJob.queue_adapter.enqueued_jobs.delete(current)
      MessageDeliveryJob.queue_adapter.enqueued_jobs.delete(sibling)
      expect(MessageDeliveries::FinalizationBackfill.call[:finalized]).to eq(1)
      expect(with_sibling.reload.content_finalized_at).to be_within(1.second).of(with_sibling.sent_at)

      lone_order = create(:order, buyer_email: "lone@example.test", event: create(:event, :past))
      lone = EmailService.send_order_confirmation_async(lone_order)
      ActiveJob::Base.execute(enqueued_delivery_jobs(lone).sole)
      lone.reload
      expect(lone).to have_attributes(status: "sent", provider_id: "re_p104_lone")
      expect(lone.content_finalized_at).to be_within(1.second).of(lone.sent_at)
    end

    it "excludes only the claimed SolidQueue execution and still treats a sibling ready job as a pending replay" do
      delivery = create(:message_delivery, order: order, event: order.event, status: :sent,
        provider: "resend", provider_id: "re_p104_sq_sibling", sent_at: Time.current)
      allow(PrivacyRequestProcessor).to receive(:solid_queue_message_delivery_adapter?).and_return(true)

      worker = SolidQueue::Process.create!(kind: "Worker", last_heartbeat_at: Time.current, pid: Process.pid,
        hostname: "test-worker", name: "worker-p104-sibling")
      current = SolidQueue::Job.create!(queue_name: "emails", class_name: "MessageDeliveryJob",
        arguments: { "arguments" => [delivery.id] }, active_job_id: SecureRandom.uuid)
      current.ready_execution&.destroy!
      SolidQueue::ClaimedExecution.create!(job: current, process: worker)
      current_job = { current_active_job_id: current.active_job_id, current_provider_job_id: current.id }

      expect(delivery.pending_replay?).to be(true)
      expect(delivery.pending_replay?(**current_job)).to be(false)
      expect(delivery.eligible_for_content_finalization?(**current_job)).to be(true)

      sibling = SolidQueue::Job.create!(queue_name: "emails", class_name: "MessageDeliveryJob",
        arguments: { "arguments" => [delivery.id] }, active_job_id: SecureRandom.uuid)
      expect(SolidQueue::ReadyExecution.where(job_id: sibling.id)).to exist
      expect(delivery.pending_replay?(**current_job)).to be(true)
      expect(delivery.eligible_for_content_finalization?(**current_job)).to be(false)

      delivery.dispatch_current_job_ids = current_job
      delivery.update_with_finalization!({ last_error: nil })
      expect(delivery.reload.content_finalized_at).to be_nil

      SolidQueue::ReadyExecution.where(job_id: sibling.id).delete_all
      sibling.update!(finished_at: Time.current)
      delivery.dispatch_current_job_ids = current_job
      delivery.update_with_finalization!({ last_error: nil })
      expect(delivery.reload.content_finalized_at).to be_present
    end

    it "allows late provider webhooks on an already-purged row without reopening content or moving timestamps" do
      finalized_at = 40.days.ago
      delivery = create(:message_delivery, order: order, event: order.event, status: :sent,
        provider: "resend", provider_id: "re_p104_late_webhook", sent_at: finalized_at,
        content_finalized_at: finalized_at, **build_prepared_attrs(encrypted: true))

      expect(DataRetention.purge_delivery_content!(delivery)).to be(true)
      delivery.reload
      purged_at = delivery.content_purged_at

      MessageProviderEventProcessor.call(
        provider_event_id: "evt_p104_late_delivered",
        event: {
          "type" => "email.delivered",
          "created_at" => Time.current.iso8601,
          "data" => { "email_id" => "re_p104_late_webhook" }
        }
      )

      delivery.reload
      expect(delivery.status).to eq("delivered")
      expect(delivery.delivered_at).to be_present
      expect(delivery.content_finalized_at).to be_within(1.second).of(finalized_at)
      expect(delivery.content_purged_at).to eq(purged_at)
      expect(delivery.prepared_request?).to be(false)
    end
  end

  describe "guest challenge failure finalization (EmailService.send_guest_privacy_challenge_now writer)" do
    def guest_challenge_request(email)
      guest_order = create(:order, user: nil, buyer_email: email)
      PrivacyRequest.create!(kind: "access", order: guest_order, requester_email: guest_order.buyer_email)
    end

    def credential_for(privacy_request)
      GuestOrderAccess.challenge_credential(GuestOrderAccess.issue!(privacy_request.order))
    end

    before do
      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_p104_guest_key")
    end

    it "stamps content_finalized_at on an owned, known pre-I/O failure" do
      req = guest_challenge_request("p104-gc-pre-io@example.test")
      expect(Resend::Emails).not_to receive(:send)
      allow(EmailService).to receive(:guest_challenge_dispatch_deadline!).and_wrap_original do |original, request, delivery, payload, **kwargs|
        delivery.update_columns(send_lease_expires_at: 1.second.ago)
        original.call(request, delivery, payload, **kwargs)
      end

      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      travel_to(now) do
        expect do
          EmailService.send_guest_privacy_challenge_now(req, "246810", credential: credential_for(req))
        end.to raise_error(MessageDeliveryJob::UnknownProviderResult, /expired before transport/)
      end

      delivery = MessageDelivery.find_by!(privacy_request: req)
      expect(delivery).to have_attributes(status: "failed", provider_outcome_unknown: false, send_lease_token: nil)
      expect(delivery.content_finalized_at).to be_within(1.second).of(now)
    end

    it "does not stamp content_finalized_at when the provider outcome is unknown" do
      req = guest_challenge_request("p104-gc-unknown@example.test")
      allow(Resend::Emails).to receive(:send).and_raise(Timeout::Error.new("provider read timeout"))

      expect do
        EmailService.send_guest_privacy_challenge_now(req, "135790", credential: credential_for(req))
      end.to raise_error(Timeout::Error)

      delivery = MessageDelivery.find_by!(privacy_request: req)
      expect(delivery).to have_attributes(status: "failed", provider_outcome_unknown: true)
      expect(delivery.content_finalized_at).to be_nil
    end

    it "does not stamp content_finalized_at when the send lease was lost to another owner" do
      req = guest_challenge_request("p104-gc-lost-lease@example.test")
      expect(Resend::Emails).not_to receive(:send)
      allow(EmailService).to receive(:guest_challenge_dispatch_deadline!).and_wrap_original do |original, request, delivery, payload, **kwargs|
        delivery.update_columns(send_lease_token: "newer-owner-token", send_lease_expires_at: 3.minutes.from_now)
        original.call(request, delivery, payload, **kwargs)
      end

      expect do
        EmailService.send_guest_privacy_challenge_now(req, "975310", credential: credential_for(req))
      end.to raise_error(MessageDeliveryJob::UnknownProviderResult, /lease changed/)

      delivery = MessageDelivery.find_by!(privacy_request: req)
      expect(delivery).to have_attributes(status: "queued", send_lease_token: "newer-owner-token")
      expect(delivery.content_finalized_at).to be_nil
    end
  end

  describe "bounded, resumable legacy backfill (MessageDeliveries::FinalizationBackfill)" do
    it "backfills historical timestamps for settled rows, starts clock at now when unprovable, and never uses updated_at" do
      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      travel_to(now) do
        sent_row = create(:message_delivery, order: order, status: :sent, provider: "resend",
          provider_id: "re_bf_sent", sent_at: 45.days.ago, content_finalized_at: nil)
        delivered_row = create(:message_delivery, order: order, status: :delivered, provider: "resend",
          provider_id: "re_bf_deliv", sent_at: nil, delivered_at: 42.days.ago, content_finalized_at: nil)
        hard_bounced = create(:message_delivery, order: order, status: :bounced, provider: "resend",
          provider_id: "re_bf_bounce", sent_at: nil, bounced_at: 40.days.ago,
          metadata: { "bounce_classification" => "definitive" }, content_finalized_at: nil)
        cancelled_no_evidence = create(:message_delivery, order: order, status: :cancelled,
          provider: "resend", content_finalized_at: nil)
        cancelled_no_evidence.update_columns(created_at: 90.days.ago, updated_at: 85.days.ago)
        transient_provider_accepted_no_sent_at = create(:message_delivery, order: order, status: :bounced,
          provider: "resend", provider_id: "re_bf_trans_acc", sent_at: nil, bounced_at: 50.days.ago,
          metadata: { "bounce_classification" => "transient" }, content_finalized_at: nil)
        transient_provider_accepted_no_sent_at.update_columns(updated_at: 50.days.ago)

        result = MessageDeliveries::FinalizationBackfill.call(now: now)
        expect(result[:finalized]).to eq(5)
        expect(result[:exhausted]).to be(true)

        expect(sent_row.reload.content_finalized_at).to be_within(1.second).of(45.days.ago)
        expect(delivered_row.reload.content_finalized_at).to be_within(1.second).of(42.days.ago)
        expect(hard_bounced.reload.content_finalized_at).to be_within(1.second).of(40.days.ago)
        # Never uses updated_at/created_at when no provable settlement timestamp exists
        expect(cancelled_no_evidence.reload.content_finalized_at).to be_within(1.second).of(now)
        # Transient bounce timestamp is not terminal settlement evidence; clock starts at now
        expect(transient_provider_accepted_no_sent_at.reload.content_finalized_at).to be_within(1.second).of(now)
      end
    end

    it "never finalizes replayable failed rows, legacy unknown rows, active leases, pending replays, or unaccepted transient bounces" do
      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      travel_to(now) do
        replayable_failed = create(:message_delivery, order: order, status: :failed, provider: "resend",
          provider_id: nil, attempts: 5, failed_at: 60.days.ago, provider_outcome_unknown: false)
        unknown_explicit = create(:message_delivery, order: order, status: :cancelled, provider: "resend",
          provider_id: nil, attempts: 1, provider_attempted_at: 60.days.ago, provider_outcome_unknown: true)
        legacy_unknown_failed = create(:message_delivery, order: order, status: :failed, provider: "resend",
          provider_id: nil, provider_attempted_at: nil, attempts: 1, provider_outcome_unknown: false,
          failed_at: 60.days.ago)
        legacy_unknown_cancelled = create(:message_delivery, order: order, status: :cancelled, provider: "resend",
          provider_id: nil, provider_attempted_at: nil, attempts: 2, provider_outcome_unknown: false)
        legacy_unknown_sent = create(:message_delivery, order: order, status: :sent, provider: "resend",
          provider_id: nil, provider_attempted_at: nil, attempts: 1, provider_outcome_unknown: false,
          sent_at: 60.days.ago)
        active_lease = create(:message_delivery, order: order, status: :sent, provider: "resend",
          provider_id: "re_lease", sent_at: 40.days.ago, send_lease_token: "tok", send_lease_expires_at: 5.minutes.from_now)
        pending_replay = create(:message_delivery, order: order, status: :sent, provider: "resend",
          provider_id: "re_replay", sent_at: 40.days.ago, replay_requested_at: 1.minute.ago)
        unaccepted_transient_bounce = create(:message_delivery, order: order, status: :bounced, provider: "resend",
          provider_id: nil, sent_at: nil, bounced_at: 40.days.ago, metadata: { "bounce_classification" => "transient" })
        queued_row = create(:message_delivery, order: order, status: :queued)
        delayed_row = create(:message_delivery, order: order, status: :delayed, provider_id: "re_delayed", sent_at: 40.days.ago)

        campaign = CommunicationCampaign.create!(
          event: order.event, created_by_user: admin, name: "Promo", subject: "Hi", body: "Body",
          segment: { "type" => "all_attendees" }, status: :failed,
          last_error: CommunicationCampaign::AUTHORIZATION_ERROR
        )
        reauthorizable_campaign_delivery = create(:message_delivery, order: order, event: order.event,
          communication_campaign: campaign, template: "communication_campaign", status: :cancelled,
          last_error: CommunicationCampaign::DELIVERY_AUTHORIZATION_ERROR)

        result = MessageDeliveries::FinalizationBackfill.call(now: now)
        expect(result[:finalized]).to eq(0)

        [
          replayable_failed, unknown_explicit, legacy_unknown_failed, legacy_unknown_cancelled,
          legacy_unknown_sent, active_lease, pending_replay, unaccepted_transient_bounce,
          queued_row, delayed_row, reauthorizable_campaign_delivery
        ].each do |row|
          expect(row.reload.content_finalized_at).to be_nil, "Expected delivery #{row.id} (#{row.status}) to remain unfinalized"
        end

        # Once the campaign is permanently cancelled, its authorization-cancelled delivery becomes finalizable
        campaign.update!(status: :cancelled)
        after_cancel = MessageDeliveries::FinalizationBackfill.call(now: now)
        expect(after_cancel[:finalized]).to eq(1)
        expect(reauthorizable_campaign_delivery.reload.content_finalized_at).to be_within(1.second).of(now)
      end
    end

    it "pages in bounded slices and resumes cleanly via after_id" do
      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      rows = 5.times.map do |i|
        create(:message_delivery, order: order, status: :sent, provider: "resend",
          provider_id: "re_page_#{i}", sent_at: (40 + i).days.ago, content_finalized_at: nil)
      end

      dry = MessageDeliveries::FinalizationBackfill.call(max_rows: 2, batch_size: 2, now: now, dry_run: true)
      expect(dry).to include(examined: 2, finalized: 2, skipped: 0, exhausted: false)
      expect(rows.map { |r| r.reload.content_finalized_at }).to all(be_nil)

      first = MessageDeliveries::FinalizationBackfill.call(max_rows: 2, batch_size: 1, now: now)
      expect(first).to include(examined: 2, finalized: 2, last_id: rows[1].id, exhausted: false)

      second = MessageDeliveries::FinalizationBackfill.call(after_id: first[:last_id], max_rows: 2, batch_size: 2, now: now)
      expect(second).to include(examined: 2, finalized: 2, last_id: rows[3].id, exhausted: false)

      third = MessageDeliveries::FinalizationBackfill.call(after_id: second[:last_id], max_rows: 2, batch_size: 2, now: now)
      expect(third).to include(examined: 1, finalized: 1, last_id: rows[4].id, exhausted: true)

      expect(rows.map { |r| r.reload.content_finalized_at }).to all(be_present)
    end

    it "does not starve high-ID eligible legacy rows behind low-ID unfinalizable rows exceeding batch_size and max_rows" do
      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      travel_to(now) do
        failed_campaign = create(:communication_campaign, event: order.event, status: :failed,
          last_error: CommunicationCampaign::AUTHORIZATION_ERROR)

        # Low-ID SQL-filtered unfinalizable rows (reauthorizable campaign cancellations)
        3.times do |i|
          create(:message_delivery, order: order, event: order.event,
            communication_campaign: failed_campaign, template: "communication_campaign",
            recipient: "reauth-#{i}@example.test", status: :cancelled,
            last_error: CommunicationCampaign::DELIVERY_AUTHORIZATION_ERROR, content_finalized_at: nil)
        end

        # Low-ID Ruby-skipped unfinalizable rows (unaccepted transient bounces)
        4.times do |i|
          create(:message_delivery, order: order, event: order.event,
            recipient: "transient-#{i}@example.test", status: :bounced, provider: "resend",
            provider_id: nil, sent_at: nil, bounced_at: 40.days.ago,
            metadata: { "bounce_classification" => "transient" }, content_finalized_at: nil)
        end

        # High-ID eligible legacy row that must NOT be starved
        eligible = create(:message_delivery, order: order, event: order.event, status: :sent,
          provider: "resend", provider_id: "re_high_id_eligible", sent_at: 45.days.ago,
          content_finalized_at: nil)

        result = MessageDeliveries::FinalizationBackfill.call(batch_size: 2, max_rows: 2, now: now)
        expect(result[:finalized]).to eq(1)
        expect(result[:skipped]).to eq(4)
        expect(result[:errors]).to eq(0)
        expect(result[:exhausted]).to be(true)
        expect(eligible.reload.content_finalized_at).to be_within(1.second).of(45.days.ago)
      end
    end

    it "isolates per-row errors in FinalizationBackfill so subsequent legacy rows still backfill and purge still runs" do
      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      travel_to(now) do
        corrupt_legacy = create(:message_delivery, order: order, event: order.event, status: :sent,
          provider: "resend", provider_id: "re_corrupt_bf", sent_at: 45.days.ago, content_finalized_at: nil)
        corrupt_legacy.update_columns(recipient: "")

        good_legacy = create(:message_delivery, order: order, event: order.event, status: :sent,
          provider: "resend", provider_id: "re_good_bf", sent_at: 45.days.ago, content_finalized_at: nil,
          **build_prepared_attrs(encrypted: true))

        counts = DataRetentionPurgeJob.perform_now(at: now)
        expect(counts["message_delivery_finalization_errors"]).to eq(1)
        expect(counts["message_delivery_finalizations"]).to eq(1)
        expect(counts["message_delivery_content_purges"]).to eq(1)

        expect(corrupt_legacy.reload.content_finalized_at).to be_nil
        expect(good_legacy.reload.content_finalized_at).to be_within(1.second).of(45.days.ago)
        expect(good_legacy.content_purged_at).to be_within(1.second).of(now)
        expect(good_legacy.prepared_request?).to be(false)
      end
    end
    it "uses delivered_at, not an earlier sent_at, as the settlement timestamp for delivered rows" do
      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      travel_to(now) do
        delayed_then_delivered = create(:message_delivery, order: order, event: order.event, status: :delivered,
          provider: "resend", provider_id: "re_bf_delayed_delivery", sent_at: 60.days.ago, delivered_at: 20.days.ago,
          content_finalized_at: nil, **build_prepared_attrs(encrypted: true))

        expect(delayed_then_delivered.historical_finalization_timestamp(now: now)).to be_within(1.second).of(20.days.ago)
        counts = DataRetentionPurgeJob.perform_now(at: now)
        expect(counts["message_delivery_finalizations"]).to eq(1)
        expect(counts.fetch("message_delivery_content_purges", 0)).to eq(0)

        delayed_then_delivered.reload
        expect(delayed_then_delivered.content_finalized_at).to be_within(1.second).of(20.days.ago)
        expect(delayed_then_delivered.content_purged_at).to be_nil
        expect(delayed_then_delivered.prepared_request?).to be(true)
      end
    end

    it "keeps cancelled campaign deliveries with a NULL last_error eligible while excluding reauthorizable authorization cancellations" do
      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      travel_to(now) do
        campaign = create(:communication_campaign, event: order.event, status: :sent, sent_at: 40.days.ago)
        null_error = create(:message_delivery, order: order, event: order.event, communication_campaign: campaign,
          template: "communication_campaign", recipient: "null-error@example.test", status: :cancelled,
          last_error: nil, reconciled_at: 35.days.ago, content_finalized_at: nil)
        reauthorizable = create(:message_delivery, order: order, event: order.event, communication_campaign: campaign,
          template: "communication_campaign", recipient: "reauth@example.test", status: :cancelled,
          last_error: CommunicationCampaign::DELIVERY_AUTHORIZATION_ERROR, content_finalized_at: nil)

        result = MessageDeliveries::FinalizationBackfill.call(now: now)
        expect(result).to include(examined: 1, finalized: 1, errors: 0, exhausted: true)
        expect(null_error.reload.content_finalized_at).to be_within(1.second).of(35.days.ago)
        expect(reauthorizable.reload.content_finalized_at).to be_nil
      end
    end

    it "rechecks the destructive switch under each row lock and propagates DestructiveDisabled instead of counting a row error" do
      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      travel_to(now) do
        first = create(:message_delivery, order: order, event: order.event, status: :sent, provider: "resend",
          provider_id: "re_bf_switch_1", sent_at: 45.days.ago, content_finalized_at: nil)
        second = create(:message_delivery, order: order, event: order.event, status: :sent, provider: "resend",
          provider_id: "re_bf_switch_2", sent_at: 44.days.ago, content_finalized_at: nil)

        # An admin disables destructive retention right after the first stamp commits.
        allow(DataRetention).to receive(:dry_run?).and_wrap_original do |original|
          MessageDelivery.where.not(content_finalized_at: nil).exists? || original.call
        end

        expect { MessageDeliveries::FinalizationBackfill.call(now: now) }
          .to raise_error(DataRetention::DestructiveDisabled)
        expect(first.reload.content_finalized_at).to be_within(1.second).of(45.days.ago)
        expect(second.reload.content_finalized_at).to be_nil

        dry = MessageDeliveries::FinalizationBackfill.call(now: now, dry_run: true)
        expect(dry).to include(finalized: 1, errors: 0)
        expect(second.reload.content_finalized_at).to be_nil
      end
    end

    it "persists the scheduled backfill scan cursor across runs and restarts a pass after exhausting it" do
      stub_const("DataRetentionPurgeJob::FINALIZATION_BACKFILL_MAX_SCAN", 3)
      cursor_store = Operations::PostgresThrottleStore.new
      cursor_key = DataRetentionPurgeJob::FINALIZATION_BACKFILL_CURSOR
      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      leased = nil
      stuck = nil
      eligible = nil

      travel_to(now) do
        # Temporarily skipped while its send lease is active.
        leased = create(:message_delivery, order: order, event: order.event, status: :sent, provider: "resend",
          provider_id: "re_bf_cursor_leased", sent_at: 45.days.ago, send_lease_token: "tok",
          send_lease_expires_at: 5.minutes.from_now, content_finalized_at: nil)
        # Permanently skipped: unaccepted transient bounces, more than one scan allowance.
        stuck = 5.times.map do |i|
          create(:message_delivery, order: order, event: order.event, recipient: "stuck-#{i}@example.test",
            status: :bounced, provider: "resend", provider_id: nil, sent_at: nil, bounced_at: 40.days.ago,
            metadata: { "bounce_classification" => "transient" }, content_finalized_at: nil)
        end
        eligible = create(:message_delivery, order: order, event: order.event, status: :sent, provider: "resend",
          provider_id: "re_bf_cursor_high", sent_at: 45.days.ago, content_finalized_at: nil)

        first = DataRetentionPurgeJob.perform_now(at: now)
        expect(first.fetch("message_delivery_finalizations", 0)).to eq(0)
        expect(cursor_store.read(cursor_key)).to eq(stuck[2].id)

        second = DataRetentionPurgeJob.perform_now(at: now)
        expect(second["message_delivery_finalizations"]).to eq(1)
        expect(eligible.reload.content_finalized_at).to be_within(1.second).of(45.days.ago)
        expect(cursor_store.read(cursor_key)).to be_nil
      end

      travel_to(now + 10.minutes) do
        third = DataRetentionPurgeJob.perform_now(at: Time.current)
        expect(third["message_delivery_finalizations"]).to eq(1)
        expect(leased.reload.content_finalized_at).to be_within(1.second).of(now - 45.days)
        expect(cursor_store.read(cursor_key)).to eq(stuck[1].id)
        expect(stuck.map { |row| row.reload.content_finalized_at }).to all(be_nil)
      end
    end

    it "projects same-run backfill stamps into the dry-run purge preview without persisting them and applies purge guards" do
      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      travel_to(now) do
        legacy = create(:message_delivery, order: order, event: order.event, status: :sent, provider: "resend",
          provider_id: "re_preview_old", sent_at: 45.days.ago, content_finalized_at: nil,
          **build_prepared_attrs(encrypted: true))
        recent = create(:message_delivery, order: order, event: order.event, status: :sent, provider: "resend",
          provider_id: "re_preview_recent", sent_at: 10.days.ago, content_finalized_at: nil,
          **build_prepared_attrs(encrypted: false))
        held_order = create(:order, buyer_email: "held-preview@example.test", event: create(:event, :past))
        held = create(:message_delivery, order: held_order, event: held_order.event, status: :sent,
          provider: "resend", provider_id: "re_preview_held", sent_at: 45.days.ago, content_finalized_at: nil,
          **build_prepared_attrs(recipient: held_order.buyer_email, encrypted: true))
        LegalHold.place!(scope_type: "order", scope_value: held_order.id.to_s,
          reason: "Preserve projected delivery content", actor: admin)

        allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return(nil)
        dry = DataRetentionPurgeJob.perform_now(at: now)
        expect(dry["message_delivery_finalizations"]).to eq(3)
        expect(dry["message_delivery_content_purges"]).to eq(1)
        [legacy, recent, held].each do |row|
          row.reload
          expect(row.content_finalized_at).to be_nil
          expect(row.content_purged_at).to be_nil
          expect(row.prepared_request?).to be(true)
        end

        allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return("true")
        live = DataRetentionPurgeJob.perform_now(at: now)
        expect(live["message_delivery_finalizations"]).to eq(3)
        expect(live["message_delivery_content_purges"]).to eq(dry["message_delivery_content_purges"])
        expect(legacy.reload.content_purged_at).to be_present
        expect(recent.reload.content_purged_at).to be_nil
        expect(held.reload.content_purged_at).to be_nil
        expect(held.prepared_request?).to be(true)
      end
    end

    it "leaves rows due for seven-year anonymization out of the dry-run purge preview so it matches the live run" do
      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      travel_to(now) do
        anonymizable = create(:message_delivery, order: order, event: order.event, status: :sent, provider: "resend",
          provider_id: "re_preview_seven_year", sent_at: 8.years.ago, created_at: 8.years.ago,
          content_finalized_at: nil, **build_prepared_attrs(encrypted: true))
        recent_legacy = create(:message_delivery, order: order, event: order.event, status: :sent, provider: "resend",
          provider_id: "re_preview_thirty_day", sent_at: 45.days.ago, content_finalized_at: nil,
          **build_prepared_attrs(encrypted: false))

        allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return(nil)
        dry = DataRetentionPurgeJob.perform_now(at: now)
        expect(dry["message_deliveries"]).to eq(1)
        expect(dry["message_delivery_content_purges"]).to eq(1)
        expect(anonymizable.reload.retention_anonymized_at).to be_nil
        expect(anonymizable.content_finalized_at).to be_nil

        allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return("true")
        live = DataRetentionPurgeJob.perform_now(at: now)
        expect(live["message_deliveries"]).to eq(1)
        expect(live["message_delivery_content_purges"]).to eq(dry["message_delivery_content_purges"])
        anonymizable.reload
        expect(anonymizable.retention_anonymized_at).to be_within(1.second).of(now)
        expect(anonymizable.content_finalized_at).to be_within(1.second).of(now)
        expect(anonymizable.content_purged_at).to be_nil
        expect(recent_legacy.reload.content_finalized_at).to be_within(1.second).of(45.days.ago)
        expect(recent_legacy.content_purged_at).to be_present
      end
    end

    it "stamps historical finalization from wall time so a past +at+ never backdates settlement or shortens the window" do
      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      settled = nil
      travel_to(now) do
        settled = create(:message_delivery, order: order, event: order.event, status: :sent, provider: "resend",
          provider_id: "re_bf_past_at", sent_at: 1.day.ago, content_finalized_at: nil,
          **build_prepared_attrs(encrypted: true))

        historical = DataRetentionPurgeJob.perform_now(at: now - 40.days)
        expect(historical["message_delivery_finalizations"]).to eq(1)
        expect(settled.reload.content_finalized_at).to be_within(1.second).of(now - 1.day)

        current = DataRetentionPurgeJob.perform_now
        expect(current.fetch("message_delivery_content_purges", 0)).to eq(0)
        expect(settled.reload.content_purged_at).to be_nil
      end

      travel_to(now + 29.days - 1.minute) do
        expect(DataRetentionPurgeJob.perform_now.fetch("message_delivery_content_purges", 0)).to eq(0)
        expect(settled.reload.prepared_request?).to be(true)
      end

      travel_to(now + 29.days + 1.minute) do
        expect(DataRetentionPurgeJob.perform_now["message_delivery_content_purges"]).to eq(1)
        expect(settled.reload.content_purged_at).to be_present
      end
    end

    it "serializes scheduled runs and keeps an overlapping run's newer backfill cursor when this run ends its pass" do
      expect(DataRetentionPurgeJob.concurrency_limit).to eq(1)
      expect(DataRetentionPurgeJob.concurrency_group).to eq("DataRetentionPurgeJob")
      expect(DataRetentionPurgeJob.new.concurrency_key).to eq(DataRetentionPurgeJob.new(at: 1.day.ago).concurrency_key)

      cursor_store = Operations::PostgresThrottleStore.new
      cursor_key = DataRetentionPurgeJob::FINALIZATION_BACKFILL_CURSOR
      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      travel_to(now) do
        cursor_store.write(cursor_key, 5, expires_in: DataRetentionPurgeJob::FINALIZATION_BACKFILL_CURSOR_TTL)
        calls = 0
        allow(MessageDeliveries::FinalizationBackfill).to receive(:call).and_wrap_original do |original, **kwargs|
          result = original.call(**kwargs)
          # An overlapping run saves its progress after this run read the cursor.
          if (calls += 1) == 1
            cursor_store.write(cursor_key, 9, expires_in: DataRetentionPurgeJob::FINALIZATION_BACKFILL_CURSOR_TTL)
          end
          result
        end

        DataRetentionPurgeJob.perform_now(at: now)
        expect(calls).to eq(1)
        expect(cursor_store.read(cursor_key)).to eq(9)

        # With no overlap, the cursor this run read is cleared at the end of its pass.
        DataRetentionPurgeJob.perform_now(at: now)
        expect(cursor_store.read(cursor_key)).to be_nil
      end
    end
  end

  describe "30-day content purge boundaries, dual formats, guards, and rollback-floor safety" do
    it "respects the exact 30-day boundary and atomically clears both legacy and encrypted formats while preserving metadata and receipts" do
      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      travel_to(now) do
        just_before = create(:message_delivery, order: order, event: order.event, status: :delivered,
          provider: "resend", provider_id: "re_just_before", sent_at: 30.days.ago + 1.second,
          delivered_at: 30.days.ago + 1.second, content_finalized_at: 30.days.ago + 1.second,
          **build_prepared_attrs(encrypted: true))

        at_boundary_legacy = create(:message_delivery, order: order, event: order.event, status: :delivered,
          provider: "resend", provider_id: "re_at_boundary_legacy", sent_at: 30.days.ago,
          delivered_at: 30.days.ago, content_finalized_at: 30.days.ago,
          metadata: { "custom_outcome_marker" => "keep-me" },
          transport_context_digest: "ctx-digest-legacy",
          **build_prepared_attrs(encrypted: false))

        past_boundary_encrypted = create(:message_delivery, order: order, event: order.event, status: :delivered,
          provider: "resend", provider_id: "re_past_boundary_enc", sent_at: 31.days.ago,
          delivered_at: 31.days.ago, content_finalized_at: 31.days.ago,
          metadata: { "custom_outcome_marker" => "keep-enc" },
          transport_context_digest: "ctx-digest-enc",
          **build_prepared_attrs(encrypted: true))

        receipt = MessageProviderEvent.create!(
          provider: "resend",
          provider_event_id: "evt_preserve_receipt",
          provider_message_id: past_boundary_encrypted.provider_id,
          message_delivery: past_boundary_encrypted,
          event_type: "email.delivered",
          occurred_at: 31.days.ago,
          received_at: 31.days.ago,
          processed_at: 31.days.ago,
          payload: { "tags" => { "category" => "order_confirmation" } }
        )
        audit = AuditLogger.record!(action: "message_delivery.replayed", auditable: past_boundary_encrypted, actor: support_user)

        counts = DataRetentionPurgeJob.perform_now(at: now)
        expect(counts["message_delivery_content_purges"]).to eq(2)

        # Just before 30-day boundary remains untouched
        just_before.reload
        expect(just_before.content_purged_at).to be_nil
        expect(just_before.content_replay_blocked?).to be(false)
        expect(just_before.effective_outbound_payload["html"]).to include("Secret ticket link")
        expect(just_before.wire_body_digest).to be_present

        # Both legacy and encrypted rows past/at boundary are cleared atomically
        [at_boundary_legacy, past_boundary_encrypted].each do |row|
          row.reload
          raw = raw_content_row(row.id)
          expect(raw["outbound_payload"]).to eq("{}")
          expect(raw["outbound_wire_body"]).to be_nil
          expect(raw["encrypted_outbound_payload"]).to be_nil
          expect(raw["encrypted_outbound_wire_body"]).to be_nil
          expect(raw["wire_body_digest"]).to be_nil
          expect(row.content_purged_at).to be_within(1.second).of(now)
          expect(row.content_replay_blocked_at).to be_within(1.second).of(now)
          expect(row.content_replay_block_reason).to eq("content_purged")
          expect(row.status).to eq("delivered")
          expect(row.delivered_at).to be_present
          expect(row.recipient).to eq(order.buyer_email)
          expect(row.payload_digest).to be_present
          expect(row.transport_context_digest).to be_present
        end

        expect(at_boundary_legacy.metadata).to eq("custom_outcome_marker" => "keep-me")
        expect(past_boundary_encrypted.metadata).to eq("custom_outcome_marker" => "keep-enc")
        expect(receipt.reload.payload).to eq("tags" => { "category" => "order_confirmation" })
        expect(AuditLog.exists?(audit.id)).to be(true)

        # Re-running is idempotent
        second_counts = DataRetentionPurgeJob.perform_now(at: now)
        expect(second_counts.fetch("message_delivery_content_purges", 0)).to eq(0)
      end
    end

    it "prevents purging rows protected by legal holds, active leases, pending replays, unknown outcomes, delayed status, or unfinished privacy requests" do
      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      travel_to(now) do
        # 1. Legal hold
        held_order = create(:order, buyer_email: "held@example.test", event: create(:event, :past))
        held_delivery = create(:message_delivery, order: held_order, event: held_order.event, status: :delivered,
          provider: "resend", provider_id: "re_held", sent_at: 40.days.ago, content_finalized_at: 40.days.ago,
          **build_prepared_attrs(recipient: held_order.buyer_email, encrypted: true))
        LegalHold.place!(scope_type: "order", scope_value: held_order.id.to_s,
          reason: "Preserve delivery content for dispute", actor: admin)

        # 2. Active send lease
        leased = create(:message_delivery, order: order, event: order.event, status: :sent,
          provider: "resend", provider_id: "re_leased", sent_at: 40.days.ago, content_finalized_at: 40.days.ago,
          send_lease_token: "active-lease", send_lease_expires_at: 5.minutes.from_now,
          **build_prepared_attrs(encrypted: false))

        # 3. Pending replay via replay_requested_at
        replaying = create(:message_delivery, order: order, event: order.event, status: :sent,
          provider: "resend", provider_id: "re_replaying", sent_at: 40.days.ago, content_finalized_at: 40.days.ago,
          replay_requested_at: 1.minute.ago, **build_prepared_attrs(encrypted: false))

        # 4. Pending replay via enqueued job after finalization
        queued_replay_job = create(:message_delivery, order: order, event: order.event, status: :sent,
          provider: "resend", provider_id: "re_job_pending", sent_at: 40.days.ago, content_finalized_at: 40.days.ago,
          **build_prepared_attrs(encrypted: true))
        MessageDeliveryJob.perform_later(queued_replay_job.id)

        # 5. Unresolved explicit unknown outcome
        unknown_explicit = create(:message_delivery, order: order, event: order.event, status: :cancelled,
          provider: "resend", provider_id: nil, provider_attempted_at: 40.days.ago, provider_outcome_unknown: true,
          content_finalized_at: 40.days.ago, **build_prepared_attrs(encrypted: false))

        # 6. Legacy unknown predicate
        legacy_unknown = create(:message_delivery, order: order, event: order.event, status: :sent,
          provider: "resend", provider_id: nil, provider_attempted_at: nil, attempts: 1,
          provider_outcome_unknown: false, content_finalized_at: 40.days.ago,
          **build_prepared_attrs(encrypted: false))

        # 7. Delayed delivery
        delayed = create(:message_delivery, order: order, event: order.event, status: :delayed,
          provider: "resend", provider_id: "re_delayed", sent_at: 40.days.ago, content_finalized_at: 40.days.ago,
          **build_prepared_attrs(encrypted: false))

        # 8. Unfinished privacy request
        unfinished_pr = PrivacyRequest.create!(kind: "deletion", user: create(:user),
          requester_email: "unfinished@example.test", status: "verified", verified_at: 40.days.ago)
        pr_delivery = create(:message_delivery, order: nil, event: nil, privacy_request: unfinished_pr,
          template: "privacy_request_confirmation", recipient: unfinished_pr.requester_email,
          status: :sent, provider: "resend", provider_id: "re_pr", sent_at: 40.days.ago,
          content_finalized_at: 40.days.ago, **build_prepared_attrs(recipient: unfinished_pr.requester_email, encrypted: true))

        counts = DataRetentionPurgeJob.perform_now(at: now)
        expect(counts.fetch("message_delivery_content_purges", 0)).to eq(0)

        [held_delivery, leased, replaying, queued_replay_job, unknown_explicit, legacy_unknown, delayed, pr_delivery].each do |row|
          row.reload
          expect(row.content_purged_at).to be_nil, "Expected delivery #{row.id} to stay unpurged"
          expect(row.prepared_request?).to be(true), "Expected delivery #{row.id} to retain content"
        end
      end
    end

    it "pages by (content_finalized_at, id) past held rows with identical timestamps without starving later rows" do
      stub_const("DataRetention::BATCH_SIZE", 2)
      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      shared_time = now - 35.days

      travel_to(now) do
        held_order = create(:order, buyer_email: "held-page@example.test", event: create(:event, :past))
        LegalHold.place!(scope_type: "order", scope_value: held_order.id.to_s,
          reason: "Hold mid-page delivery", actor: admin)

        rows = 5.times.map do |i|
          target_order = i == 1 || i == 2 ? held_order : order
          create(:message_delivery, order: target_order, event: target_order.event, status: :delivered,
            provider: "resend", provider_id: "re_keyset_#{i}", sent_at: shared_time,
            content_finalized_at: shared_time, **build_prepared_attrs(recipient: target_order.buyer_email, encrypted: i.even?))
        end

        counts = DataRetentionPurgeJob.perform_now(at: now)
        expect(counts["message_delivery_content_purges"]).to eq(3)

        expect(rows[0].reload.content_purged_at).to be_present
        expect(rows[1].reload.content_purged_at).to be_nil
        expect(rows[2].reload.content_purged_at).to be_nil
        expect(rows[3].reload.content_purged_at).to be_present
        expect(rows[4].reload.content_purged_at).to be_present
      end
    end

    it "respects dry-run and destructive kill switches and preserves privacy_redacted reason on partially redacted digests" do
      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      travel_to(now) do
        digest = create(:message_delivery, order: nil, event: order.event, template: "refund_reconciliation_digest",
          recipient: admin.email, status: :delivered, provider: "resend", provider_id: "re_digest_1",
          sent_at: 35.days.ago, content_finalized_at: 35.days.ago,
          content_replay_blocked_at: 20.days.ago, content_replay_block_reason: "privacy_redacted",
          **build_prepared_attrs(recipient: admin.email, encrypted: true))

        allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return(nil)
        expect { DataRetention.purge_delivery_content!(digest) }.to raise_error(DataRetention::DestructiveDisabled)
        dry_counts = DataRetentionPurgeJob.perform_now(at: now)
        expect(dry_counts["message_delivery_content_purges"]).to eq(1)
        expect(digest.reload.content_purged_at).to be_nil
        expect(digest.prepared_request?).to be(true)

        allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return("true")
        expect(DataRetention.purge_delivery_content!(digest)).to be(true)
        digest.reload
        expect(digest.content_purged_at).to be_present
        expect(digest.content_replay_block_reason).to eq("privacy_redacted")
        expect(digest.prepared_request?).to be(false)
      end
    end

    # Post-purge rollback floor: p1.03 (795e1638). Before the first destructive
    # purge, the expand-only p1.04 migrations still run under a9548f19. After
    # purge, a9548f19 is not a supported application rollback target: it
    # predates the replay-block columns, and its retryable? is
    # `failed? && provider_id.blank? && !provider_replay_expired?`, so Support
    # resend would accept and enqueue a replay for a purged failed row.
    it "proves the p1.03 (795e1638) post-purge rollback floor and current replay entry points cannot resend purged content" do
      allow(EmailService).to receive(:configured?).and_return(true)
      expect(Resend::Emails).not_to receive(:send)

      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      travel_to(now) do
        sent_purged = create(:message_delivery, order: order, event: order.event, status: :sent,
          provider: "resend", provider_id: "re_rb_sent", sent_at: 40.days.ago, content_finalized_at: 40.days.ago,
          transport_context_digest: EmailService.transport_context_digest,
          **build_prepared_attrs(encrypted: true))
        failed_non_retryable_purged = create(:message_delivery, order: nil, event: nil,
          privacy_request: PrivacyRequest.create!(kind: "access", order: order, requester_email: order.buyer_email,
            status: "completed", executed_at: 40.days.ago),
          template: PrivacyRequest::GUEST_CHALLENGE_TEMPLATE, recipient: order.buyer_email,
          status: :failed, provider: "resend", provider_id: nil, failed_at: 40.days.ago,
          content_finalized_at: 40.days.ago, **build_prepared_attrs(encrypted: false))

        expect(DataRetention.purge_delivery_content!(sent_purged)).to be(true)
        expect(DataRetention.purge_delivery_content!(failed_non_retryable_purged)).to be(true)

        # Frozen copies of the replay gates at each release (models/message_delivery.rb
        # retryable?/provider_replay_expired? and the Support resend gate that calls it).
        replay_expired = lambda do |row|
          unknown = row.provider_outcome_unknown? ||
            (row.provider == "resend" && row.provider_attempted_at.nil? && row.attempts.positive?)
          unknown && (row.provider_attempted_at || row.created_at) <= Time.current - MessageDelivery::PROVIDER_REPLAY_WINDOW
        end
        p103_retryable = lambda do |row|
          row.failed? && row.template != "guest_privacy_challenge" && row.provider_id.blank? &&
            !row.content_replay_blocked? && !replay_expired.call(row)
        end
        a9548f19_retryable = ->(row) { row.failed? && row.provider_id.blank? && !replay_expired.call(row) }
        p103_retryable_scope = MessageDelivery.failed.not_content_replay_blocked
          .where.not(template: "guest_privacy_challenge")
          .where("provider_id IS NULL OR provider_id ~ '^[[:space:]]*$'")

        failed_non_retryable_purged.reload
        expect(p103_retryable.call(failed_non_retryable_purged)).to be(false)
        expect(p103_retryable_scope.where(id: failed_non_retryable_purged.id)).not_to exist
        # a9548f19 would accept this purged row for a Support replay, so it is
        # below the post-purge floor.
        expect(a9548f19_retryable.call(failed_non_retryable_purged)).to be(true)

        [sent_purged.reload, failed_non_retryable_purged].each do |row|
          expect(p103_retryable.call(row)).to be(false)

          # p1.03 rollback-floor markers are set
          expect(row.content_replay_blocked?).to be(true)
          expect(row.content_replay_block_reason).to eq("content_purged")
          expect(MessageDelivery.not_content_replay_blocked.where(id: row.id)).not_to exist
          expect(RuntimeRecoveryJob.recoverable_deliveries(MessageDelivery.where(id: row.id))).not_to exist

          # Direct dispatch and wire helpers fail closed
          expect { EmailService.send_delivery_payload(row) }.to raise_error(MessageWirePayload::Unavailable)
          expect { MessageWirePayload.for_delivery(row) }.to raise_error(MessageWirePayload::Unavailable, /content_purged/)
          expect { MessageWirePayload.prepare(row, { "to" => order.buyer_email }) }
            .to raise_error(MessageWirePayload::Unavailable, /content_purged/)
          expect { MessageWirePayload.verify!(row, { "to" => order.buyer_email }) }
            .to raise_error(MessageWirePayload::Unavailable, /content_purged/)

          # MessageDeliveryJob never calls provider
          expect { MessageDeliveryJob.perform_now(row.id) }.not_to raise_error

          # Support single resend rejects cleanly
          expect do
            post "/api/v1/support/message_deliveries/#{row.id}/resend", headers: auth_headers(support_user)
          end.not_to have_enqueued_job(MessageDeliveryJob)
          expect(response).to have_http_status(:unprocessable_entity)
        end

        # Schema rollback below p1.03 is refused once purged rows exist. This runs
        # before any privacy-redacted fixture, so only content_purged rows can block it.
        expect(MessageDelivery.where.not(content_replay_block_reason: [nil, "content_purged"])).not_to exist
        expect(MessageDelivery.where.not(encrypted_outbound_payload: nil)
          .or(MessageDelivery.where.not(encrypted_outbound_wire_body: nil))).not_to exist
        expect(MessageDelivery.where(content_replay_block_reason: "content_purged").count).to eq(2)
        down_migration = AddEncryptedDeliveryContentAndReplayBlock.new
        expect(down_migration).not_to receive(:remove_check_constraint)
        expect do
          ActiveRecord::Base.transaction(requires_new: true) { down_migration.down }
        end.to raise_error(ActiveRecord::IrreversibleMigration, %r{encrypted/blocked})

        # Support bulk_resend skips purged failed rows under content_replay_blocked
        forced_failed_purged = create(:message_delivery, order: order, event: order.event, status: :failed,
          provider: "resend", provider_id: nil, failed_at: 40.days.ago, content_finalized_at: 40.days.ago,
          content_replay_blocked_at: 40.days.ago, content_replay_block_reason: "privacy_redacted",
          **build_prepared_attrs(encrypted: true))
        expect(DataRetention.purge_delivery_content!(forced_failed_purged)).to be(true)

        expect do
          post "/api/v1/support/message_deliveries/bulk_resend",
            params: { status: "failed", event_id: order.event_id },
            headers: auth_headers(support_user), as: :json
        end.not_to have_enqueued_job(MessageDeliveryJob)
        expect(response).to have_http_status(:accepted)
        expect(response.parsed_body).to include("queued" => 0, "skipped" => { "content_replay_blocked" => 1 })
        expect(p103_retryable.call(forced_failed_purged.reload)).to be(false)
        expect(p103_retryable_scope.where(id: forced_failed_purged.id)).not_to exist
        expect(a9548f19_retryable.call(forced_failed_purged)).to be(true)


        # 7-year retention anonymization after 30-day content purge remains valid
        expect(DataRetention.anonymize_message_delivery!(sent_purged.reload, clear_digests: true)).to be(true)
        sent_purged.reload
        expect(sent_purged.retention_anonymized_at).to be_present
        expect(sent_purged.content_purged_at).to be_present
        expect(sent_purged.content_replay_block_reason).to eq("content_purged")
      end
    end

    it "prevents purging when a live SolidQueue scheduled MessageDeliveryJob exists and purges once finished" do
      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      travel_to(now) do
        delivery = create(:message_delivery, order: order, event: order.event, status: :sent,
          provider: "resend", provider_id: "re_sq_pending", sent_at: 35.days.ago,
          content_finalized_at: 35.days.ago, **build_prepared_attrs(encrypted: true))

        allow(PrivacyRequestProcessor).to receive(:solid_queue_message_delivery_adapter?).and_return(true)
        sq_job = SolidQueue::Job.create!(
          queue_name: "emails",
          class_name: "MessageDeliveryJob",
          arguments: { "arguments" => [delivery.id] },
          scheduled_at: 5.minutes.from_now,
          active_job_id: SecureRandom.uuid
        )
        expect(SolidQueue::ScheduledExecution.where(job_id: sq_job.id)).to exist

        expect(DataRetention.purge_delivery_content!(delivery, at: now)).to be(false)
        expect(delivery.reload.content_purged_at).to be_nil

        SolidQueue::ScheduledExecution.where(job_id: sq_job.id).delete_all
        sq_job.update!(finished_at: now)

        expect(DataRetention.purge_delivery_content!(delivery, at: now)).to be(true)
        expect(delivery.reload.content_purged_at).to be_present
        expect(delivery.content_replay_block_reason).to eq("content_purged")
      end
    end

    it "isolates per-row purge errors in DataRetentionPurgeJob so subsequent eligible rows still purge" do
      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      travel_to(now) do
        corrupt = create(:message_delivery, order: order, event: order.event, status: :delivered,
          provider: "resend", provider_id: "re_corrupt_purge", sent_at: 40.days.ago,
          content_finalized_at: 40.days.ago, **build_prepared_attrs(encrypted: true))
        corrupt.update_columns(recipient: "")

        healthy = create(:message_delivery, order: order, event: order.event, status: :delivered,
          provider: "resend", provider_id: "re_healthy_purge", sent_at: 39.days.ago,
          content_finalized_at: 39.days.ago, **build_prepared_attrs(encrypted: true))

        counts = DataRetentionPurgeJob.perform_now(at: now)
        expect(counts["message_delivery_content_purge_errors"]).to eq(1)
        expect(counts["message_delivery_content_purges"]).to eq(1)

        expect(corrupt.reload.content_purged_at).to be_nil
        expect(healthy.reload.content_purged_at).to be_within(1.second).of(now)
        expect(healthy.prepared_request?).to be(false)
      end
    end

    it "strips email content keys from metadata on campaign, audience mailing, and confirmation deliveries while preserving non-content metadata" do
      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      travel_to(now) do
        campaign = create(:communication_campaign, event: order.event, status: :sent, sent_at: 40.days.ago)
        campaign_delivery = create(:message_delivery, order: order, event: order.event,
          communication_campaign: campaign, template: "communication_campaign",
          recipient: order.buyer_email, status: :delivered, provider: "resend",
          provider_id: "re_campaign_meta_purge", sent_at: 40.days.ago, delivered_at: 40.days.ago,
          content_finalized_at: 40.days.ago,
          metadata: {
            "subject" => "Private promo subject",
            "body" => "Personal campaign body text",
            "html_body" => "<p>Secret html</p>",
            "text_body" => "Secret plain text",
            "mailing_address" => "123 Marine Drive, Hagåtña, GU 96910",
            "organizer_name" => "Island Events",
            "bounce_classification" => "definitive",
            "custom_outcome_marker" => "preserve-me"
          },
          **build_prepared_attrs(encrypted: true))

        subscriber = PlatformSubscriber.create!(email: "sub@example.test", source: "footer", status: "confirmed")
        confirm_delivery = create(:message_delivery, order: nil, event: nil,
          platform_subscriber: subscriber, template: "platform_confirmation",
          recipient: subscriber.email, status: :sent, provider: "resend",
          provider_id: "re_confirm_meta_purge", sent_at: 40.days.ago,
          content_finalized_at: 40.days.ago,
          metadata: { "token" => "signed-secret-token", "audit_marker" => "keep" },
          **build_prepared_attrs(recipient: subscriber.email, encrypted: false))

        expect(DataRetention.purge_delivery_content!(campaign_delivery, at: now)).to be(true)
        expect(DataRetention.purge_delivery_content!(confirm_delivery, at: now)).to be(true)

        campaign_delivery.reload
        expect(campaign_delivery.content_purged_at).to be_present
        expect(campaign_delivery.communication_campaign_id).to eq(campaign.id)
        expect(campaign_delivery.metadata).to eq(
          "mailing_address" => "123 Marine Drive, Hagåtña, GU 96910",
          "organizer_name" => "Island Events",
          "bounce_classification" => "definitive",
          "custom_outcome_marker" => "preserve-me"
        )
        expect(campaign_delivery.metadata.keys).not_to include("subject", "body", "html_body", "text_body")

        confirm_delivery.reload
        expect(confirm_delivery.content_purged_at).to be_present
        expect(confirm_delivery.metadata).to eq("audit_marker" => "keep")
        expect(confirm_delivery.metadata).not_to have_key("token")
      end
    end

    it "honors organization legal holds via organization_membership and audience_mailing in DataRetention.held? and content purge" do
      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      travel_to(now) do
        org = create(:organization)
        invited_user = create(:user, email: "invitee@example.test")
        membership = create(:organization_membership, organization: org, user: invited_user, role: :manager)
        org_invite_delivery = create(:message_delivery, order: nil, event: nil,
          organization_membership: membership, template: "organization_invitation",
          recipient: invited_user.email, status: :delivered, provider: "resend",
          provider_id: "re_org_member_hold", sent_at: 40.days.ago, delivered_at: 40.days.ago,
          content_finalized_at: 40.days.ago,
          **build_prepared_attrs(recipient: invited_user.email, encrypted: true))

        mailing = AudienceMailing.create!(organization: org, created_by: admin,
          subject: "Org news", body: "Exclusive content", audience: "buyers")
        mailing_delivery = create(:message_delivery, order: nil, event: nil,
          audience_mailing: mailing, template: "audience_mailing",
          recipient: "audience-member@example.test", status: :delivered, provider: "resend",
          provider_id: "re_audience_org_hold", sent_at: 40.days.ago, delivered_at: 40.days.ago,
          content_finalized_at: 40.days.ago,
          metadata: { "subject" => mailing.subject, "body" => mailing.body, "organizer_name" => org.name },
          **build_prepared_attrs(recipient: "audience-member@example.test", encrypted: true))

        hold = LegalHold.place!(scope_type: "organization", scope_value: org.id.to_s,
          reason: "Organization-wide litigation hold", actor: admin)

        expect(DataRetention.held?(org_invite_delivery)).to be(true)
        expect(DataRetention.held?(mailing_delivery)).to be(true)
        expect(DataRetention.purge_delivery_content!(org_invite_delivery, at: now)).to be(false)
        expect(DataRetention.purge_delivery_content!(mailing_delivery, at: now)).to be(false)
        expect(org_invite_delivery.reload.content_purged_at).to be_nil
        expect(mailing_delivery.reload.content_purged_at).to be_nil

        hold.release!(actor: admin)

        expect(DataRetention.held?(org_invite_delivery.reload)).to be(false)
        expect(DataRetention.held?(mailing_delivery.reload)).to be(false)
        expect(DataRetention.purge_delivery_content!(org_invite_delivery, at: now)).to be(true)
        expect(DataRetention.purge_delivery_content!(mailing_delivery, at: now)).to be(true)
        expect(org_invite_delivery.reload.content_purged_at).to be_present
        expect(mailing_delivery.reload.content_purged_at).to be_present
        expect(mailing_delivery.metadata).to eq("organizer_name" => org.name)
      end
    end

    it "never lets a future at widen the 30-day window to content finalized less than 30 days ago" do
      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      travel_to(now) do
        recent = create(:message_delivery, order: order, event: order.event, status: :delivered,
          provider: "resend", provider_id: "re_future_at", sent_at: 5.days.ago, delivered_at: 5.days.ago,
          content_finalized_at: 5.days.ago, **build_prepared_attrs(encrypted: true))
        future = now + 40.days

        expect(DataRetention.delivery_content_purge_cutoff(at: future)).to eq(now - 30.days)
        expect(DataRetention.delivery_content_purge_eligible?(recent, at: future)).to be(false)
        expect(DataRetention.purge_delivery_content!(recent, at: future)).to be(false)
        counts = DataRetentionPurgeJob.perform_now(at: future)
        expect(counts.fetch("message_delivery_content_purges", 0)).to eq(0)

        recent.reload
        expect(recent.content_purged_at).to be_nil
        expect(recent.prepared_request?).to be(true)
      end
    end

    it "scrubs the rendered admin note from decision emails while keeping review IDs and delivery outcome" do
      now = Time.zone.parse("2026-12-06 12:00:00 UTC")
      travel_to(now) do
        payout_decision = create(:message_delivery, order: nil, event: order.event,
          template: "payout_method_decision", recipient: "owner@example.test", status: :delivered,
          provider: "resend", provider_id: "re_payout_note", sent_at: 40.days.ago, delivered_at: 40.days.ago,
          content_finalized_at: 40.days.ago,
          metadata: {
            "organization_name" => "Island Events", "decision" => "change_request",
            "note" => "Bank letter name does not match the W-9", "payout_method" => "bank transfer",
            "review_by" => "2027-01-31", "payment_readiness_review_id" => 4242
          },
          **build_prepared_attrs(recipient: "owner@example.test", encrypted: true))
        verification_decision = create(:message_delivery, order: nil, event: order.event,
          template: "verification_decision", recipient: "owner@example.test", status: :sent,
          provider: "resend", provider_id: "re_verification_note", sent_at: 40.days.ago,
          content_finalized_at: 40.days.ago,
          metadata: { "organizer_profile_id" => 77, "status" => "rejected", "note" => "ID photo is unreadable" },
          **build_prepared_attrs(recipient: "owner@example.test", encrypted: false))

        expect(DataRetention.purge_delivery_content!(payout_decision, at: now)).to be(true)
        expect(DataRetention.purge_delivery_content!(verification_decision, at: now)).to be(true)

        payout_decision.reload
        expect(payout_decision.metadata).not_to have_key("note")
        expect(payout_decision.metadata).to include("payment_readiness_review_id" => 4242, "decision" => "change_request")
        expect(payout_decision).to have_attributes(status: "delivered", provider_id: "re_payout_note",
          content_replay_block_reason: "content_purged")
        expect(payout_decision.delivered_at).to be_within(1.second).of(40.days.ago)
        expect(payout_decision.attributes.to_json).not_to include("Bank letter")

        verification_decision.reload
        expect(verification_decision.metadata).to eq("organizer_profile_id" => 77, "status" => "rejected")
        expect(verification_decision).to have_attributes(status: "sent", provider_id: "re_verification_note")
        expect(verification_decision.content_purged_at).to be_present

        # The model invariant matches the purge: a purged row cannot regain the note.
        verification_decision.metadata = verification_decision.metadata.merge("note" => "reintroduced")
        expect(verification_decision).not_to be_valid
        expect(verification_decision.errors[:content_purged_at])
          .to include("requires message content keys to be cleared from metadata")
      end
    end
  end
end
