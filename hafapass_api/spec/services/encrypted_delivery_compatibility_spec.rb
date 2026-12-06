# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Encrypted delivery compatibility (p1.03)", :webmock do
  include ActiveSupport::Testing::TimeHelpers

  let(:http) { instance_double(Net::HTTP) }

  before do
    allow(EmailService).to receive(:configured?).and_return(true)
    allow(Resend).to receive(:api_key).and_return("re_synthetic_p103_key")
    allow(HTTParty::ConnectionAdapter).to receive(:call).and_return(http)
  end

  around do |example|
    original = ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"]
    ENV.delete("HAFAPASS_ENCRYPTED_DELIVERY_WRITES")
    example.run
  ensure
    original.nil? ? ENV.delete("HAFAPASS_ENCRYPTED_DELIVERY_WRITES") : ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = original
  end

  def provider_response(status, body)
    response = Net::HTTPResponse::CODE_TO_OBJ.fetch(status.to_s).new("1.1", status.to_s, "Fixture")
    response["content-type"] = "application/json"
    response.body = body
    response.instance_variable_set(:@read, true)
    response
  end

  def raw_columns(delivery_id)
    ActiveRecord::Base.connection.select_one(<<~SQL.squish)
      SELECT outbound_payload::text AS outbound_payload,
             outbound_wire_body,
             encrypted_outbound_payload,
             encrypted_outbound_wire_body,
             wire_body_digest,
             content_replay_blocked_at,
             content_replay_block_reason
      FROM message_deliveries
      WHERE id = #{Integer(delivery_id)}
    SQL
  end

  describe "staged write toggle and ciphertext-only storage" do
    it "defaults HAFAPASS_ENCRYPTED_DELIVERY_WRITES to off and writes legacy format only" do
      expect(MessageDelivery.encrypted_writes_enabled?).to be(false)
      delivery = create(:message_delivery, template: "order_recovery", provider: "resend")
      allow(http).to receive(:request).and_return(provider_response(200, '{"id":"legacy_msg_1"}'))

      MessageDeliveryJob.new.perform(delivery.id)

      delivery.reload
      raw = raw_columns(delivery.id)
      expect(delivery.content_format).to eq(:legacy)
      expect(raw["outbound_wire_body"]).to be_present
      expect(raw["encrypted_outbound_payload"]).to be_nil
      expect(raw["encrypted_outbound_wire_body"]).to be_nil
      expect(raw["wire_body_digest"]).to eq(Digest::SHA256.hexdigest(raw["outbound_wire_body"]))
    end

    it "writes ciphertext-only columns when HAFAPASS_ENCRYPTED_DELIVERY_WRITES is on, leaving legacy columns empty" do
      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "true"
      expect(MessageDelivery.encrypted_writes_enabled?).to be(true)

      order = create(:order, user: nil, buyer_email: "secret-buyer@example.test", buyer_name: "Maria Secret")
      delivery = create(:message_delivery, order: order, event: order.event, template: "order_recovery",
        recipient: order.buyer_email, provider: "resend")
      captured = nil
      allow(http).to receive(:request) do |request|
        captured = [request.body.dup, request["Idempotency-Key"]]
        provider_response(200, '{"id":"enc_msg_1"}')
      end

      MessageDeliveryJob.new.perform(delivery.id)

      delivery.reload
      raw = raw_columns(delivery.id)
      expect(delivery.content_format).to eq(:encrypted)
      expect(delivery).to have_attributes(status: "sent", provider_id: "enc_msg_1", provider_outcome_unknown: false)
      expect(raw["outbound_payload"]).to eq("{}")
      expect(raw["outbound_wire_body"]).to be_nil
      expect(raw["encrypted_outbound_payload"]).to be_present
      expect(raw["encrypted_outbound_wire_body"]).to be_present
      expect(raw["encrypted_outbound_payload"]).not_to include("secret-buyer@example.test", order.reference, "guest_token")
      expect(raw["encrypted_outbound_wire_body"]).not_to include("secret-buyer@example.test", order.reference, "guest_token")

      expect(delivery.effective_outbound_wire_body.b).to eq(captured.first.b)
      expect(raw["wire_body_digest"]).to eq(Digest::SHA256.hexdigest(captured.first))
      expect(JSON.parse(captured.first)).to eq(delivery.effective_outbound_payload)
      expect(captured.last).to eq(delivery.idempotency_key)
    end

    it "keeps payload-only simulated deliveries valid without wire bytes or digest in encrypted mode" do
      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "true"
      allow(EmailService).to receive(:configured?).and_return(false)
      delivery = create(:message_delivery, template: "order_confirmation", provider: "simulated")

      MessageDeliveryJob.new.perform(delivery.id)

      delivery.reload
      raw = raw_columns(delivery.id)
      expect(delivery).to have_attributes(status: "sent", provider: "simulated", wire_body_digest: nil)
      expect(delivery.content_format).to eq(:encrypted)
      expect(raw["outbound_payload"]).to eq("{}")
      expect(raw["outbound_wire_body"]).to be_nil
      expect(raw["encrypted_outbound_payload"]).to be_present
      expect(raw["encrypted_outbound_payload"]).not_to include(delivery.recipient)
      expect(raw["encrypted_outbound_wire_body"]).to be_nil
      expect(delivery.effective_outbound_payload.fetch("to")).to eq(delivery.recipient)
    end

    it "fails closed when HAFAPASS_ENCRYPTED_DELIVERY_WRITES is enabled without usable encryption keys" do
      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "true"
      allow(EncryptionConfiguration).to receive(:usable?).and_return(false)
      delivery = create(:message_delivery, template: "order_confirmation", provider: "resend")

      expect { MessageDeliveryJob.new.perform(delivery.id) }
        .to raise_error(MessageWirePayload::EncryptionUnavailable)
      expect(http).not_to receive(:request)
      raw = raw_columns(delivery.id)
      expect(raw["outbound_payload"]).to eq("{}")
      expect(raw["outbound_wire_body"]).to be_nil
      expect(raw["encrypted_outbound_payload"]).to be_nil
      expect(raw["encrypted_outbound_wire_body"]).to be_nil
    end
  end

  describe "rollback to the dual-format floor and byte-identical ambiguous replay" do
    it "replays an ambiguous encrypted request byte-identically with the same key after turning encrypted writes off" do
      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "true"
      order = create(:order, user: nil, buyer_email: "rollback-buyer@example.test")
      delivery = create(:message_delivery, order: order, event: order.event, template: "order_recovery",
        recipient: order.buyer_email, provider: "resend")

      requests = []
      allow(http).to receive(:request) do |request|
        requests << [request.body.dup, request["Idempotency-Key"]]
        raise IOError, "synthetic response lost after provider acceptance" if requests.one?

        provider_response(200, '{"id":"replayed_enc_msg"}')
      end

      expect { MessageDeliveryJob.new.perform(delivery.id) }.to raise_error(IOError)
      after_first = raw_columns(delivery.id)
      original_key = delivery.reload.idempotency_key
      expect(delivery).to have_attributes(status: "failed", provider_id: nil, provider_outcome_unknown: true, attempts: 1)
      expect(after_first["outbound_payload"]).to eq("{}")
      expect(after_first["outbound_wire_body"]).to be_nil

      # Simulate rolling web & workers back to the dual-format floor (encrypted writes OFF)
      # and changing underlying records so any unsafe template regeneration would diverge.
      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "false"
      order.update!(buyer_email: "changed-after-rollback@example.test", buyer_name: "Changed Name")
      order.event.update!(title: "Changed Event Title")
      allow(EmailService).to receive(:prepare_delivery_payload).and_raise("Must never regenerate a prepared request")

      MessageDeliveryJob.new.perform(delivery.id)

      expect(requests.size).to eq(2)
      expect(requests.last[0].b).to eq(requests.first[0].b)
      expect(requests.last[1]).to eq(original_key)
      expect(delivery.reload).to have_attributes(status: "sent", provider_id: "replayed_enc_msg",
        provider_outcome_unknown: false, attempts: 2, idempotency_key: original_key)
      expect(raw_columns(delivery.id).slice("outbound_payload", "outbound_wire_body", "encrypted_outbound_payload",
        "encrypted_outbound_wire_body", "wire_body_digest")).to eq(after_first.slice("outbound_payload",
          "outbound_wire_body", "encrypted_outbound_payload", "encrypted_outbound_wire_body", "wire_body_digest"))

      # Signed provider receipt settles cleanly on the encrypted row.
      MessageProviderEventProcessor.call(provider_event_id: "evt_enc_delivered", event: {
        "type" => "email.delivered",
        "created_at" => Time.current.iso8601,
        "data" => { "email_id" => "replayed_enc_msg" }
      })
      expect(delivery.reload).to be_delivered
    end

    it "supports direct prepared send on an encrypted active-lease delivery without regenerating" do
      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "true"
      order = create(:order, user: nil)
      delivery = create(:message_delivery, order: order, event: order.event, template: "order_confirmation",
        recipient: order.buyer_email, provider: "resend")
      payload = EmailService.prepare_delivery_payload(delivery)
      attrs = MessageWirePayload.prepare(delivery, payload, encrypted: true)
      delivery.update!(**attrs, payload_digest: Digest::SHA256.hexdigest(JSON.generate(payload.sort.to_h)),
        transport_context_digest: EmailService.transport_context_digest, attempts: 1,
        provider_attempted_at: 1.minute.ago, provider_outcome_unknown: true,
        send_lease_token: "direct-lease", send_lease_expires_at: 2.minutes.from_now)

      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "false"
      sent_body = nil
      sent_key = nil
      allow(http).to receive(:request) do |request|
        sent_body = request.body.dup
        sent_key = request["Idempotency-Key"]
        provider_response(200, '{"id":"direct_enc_msg"}')
      end

      response = EmailService.send_order_confirmation(order, delivery: delivery.reload)
      expect(response["id"] || response[:id]).to eq("direct_enc_msg")
      expect(sent_body.b).to eq(delivery.effective_outbound_wire_body.b)
      expect(sent_key).to eq(delivery.idempotency_key)
    end

    it "replays encrypted rows through staging rehearsal allowlist check using effective decrypted payload" do
      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "true"
      allow(Rails).to receive(:env).and_return(ActiveSupport::StringInquirer.new("staging"))
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("FRONTEND_URL").and_return("https://staging.hafapass.example")
      allow(ENV).to receive(:[]).with("MAILER_FROM_EMAIL").and_return("tickets@staging.hafapass.example")
      allow(ENV).to receive(:[]).with("ACTIVE_RECORD_ENCRYPTION_PRIMARY_KEY").and_return("staging-primary-key-fixture")
      allow(ENV).to receive(:[]).with("ACTIVE_RECORD_ENCRYPTION_DETERMINISTIC_KEY").and_return("staging-deterministic-key-fixture")
      allow(ENV).to receive(:[]).with("ACTIVE_RECORD_ENCRYPTION_KEY_DERIVATION_SALT").and_return("staging-salt-fixture")
      allowed = true
      allow(ProviderRehearsal).to receive(:email_payload_allowed?) do |params|
        allowed && params["to"] == "rehearsal-ok@example.test"
      end
      order = create(:order, buyer_email: "rehearsal-ok@example.test")
      delivery = create(:message_delivery, order: order, event: order.event, template: "order_confirmation",
        recipient: "rehearsal-ok@example.test", provider: "resend")
      requests = []
      allow(http).to receive(:request) do |request|
        requests << [request.body.dup, request["Idempotency-Key"]]
        raise IOError, "Synthetic response lost" if requests.one?

        provider_response(200, '{"id":"staging_enc_ok"}')
      end

      expect { MessageDeliveryJob.new.perform(delivery.id) }.to raise_error(IOError, "Synthetic response lost")
      expect(delivery.reload.content_format).to eq(:encrypted)
      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "false"
      allowed = false

      expect { MessageDeliveryJob.new.perform(delivery.id) }.to raise_error(EmailService::ProviderDisabled)
      expect(requests.length).to eq(1)
      expect(delivery.reload.provider_outcome_unknown).to be(true)

      allowed = true
      MessageDeliveryJob.new.perform(delivery.id)

      expect(requests).to eq([requests.first, requests.first])
      expect(delivery.reload).to have_attributes(status: "sent", provider_id: "staging_enc_ok")
      expect(delivery.content_format).to eq(:encrypted)
    end

    it "fails closed when encrypted wire bytes are tampered or do not match the stored digest" do
      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "true"
      delivery = create(:message_delivery, template: "order_confirmation", provider: "resend")
      payload = EmailService.prepare_delivery_payload(delivery)
      attrs = MessageWirePayload.prepare(delivery, payload, encrypted: true)
      delivery.update!(**attrs, payload_digest: Digest::SHA256.hexdigest(JSON.generate(payload.sort.to_h)),
        transport_context_digest: EmailService.transport_context_digest, attempts: 1, status: :failed,
        provider_attempted_at: 1.minute.ago, provider_outcome_unknown: true)

      tampered = JSON.generate(payload.merge("html" => "<p>tampered</p>"))
      delivery.update_columns(encrypted_outbound_wire_body: tampered,
        wire_body_digest: Digest::SHA256.hexdigest(tampered))
      expect(delivery.reload.effective_outbound_wire_body).to eq(tampered)
      expect(http).not_to receive(:request)

      expect { MessageDeliveryJob.new.perform(delivery.id) }
        .to raise_error(MessageWirePayload::Unavailable)
      expect(delivery.reload.provider_outcome_unknown).to be(true)
    end
  end

  describe "per-template live eligibility hook, gate closing after preparation, and legacy-unknown preservation" do
    after do
      MessageDeliveryJob.unregister_template_eligibility("sponsor_claim_link_fixture")
    end

    it "supports a per-template live eligibility hook (sponsor-link regression seam) before prepare and before transport" do
      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "true"
      order = create(:order)
      policy_enabled = true
      link_generation = 1
      phases_seen = []

      MessageDeliveryJob.register_template_eligibility("sponsor_claim_link_fixture") do |delivery, phase:|
        phases_seen << phase
        next { allowed: false, status: :cancelled, reason: "Sponsor claim policy is off" } unless policy_enabled
        if delivery.metadata["link_generation"].to_i != link_generation
          next { allowed: false, status: :cancelled, reason: "Sponsor claim link rotated" }
        end

        { allowed: true }
      end

      # 1. Gate closed before prepare: cancels without preparing or calling provider.
      policy_enabled = false
      blocked_before = create(:message_delivery, order: order, event: order.event,
        template: "sponsor_claim_link_fixture", recipient: order.buyer_email,
        metadata: { "link_generation" => 1 })
      allow(EmailService).to receive(:prepare_delivery_payload)
      MessageDeliveryJob.new.perform(blocked_before.id)
      expect(blocked_before.reload).to have_attributes(status: "cancelled", last_error: "Sponsor claim policy is off",
        attempts: 0, provider_outcome_unknown: false)
      expect(EmailService).not_to have_received(:prepare_delivery_payload)
      expect(phases_seen).to eq([:prepare])

      # 2. Gate open at prepare, then link rotates BEFORE pre-transport lease check:
      #    clears current dispatch lease and blocks transport without calling provider.
      policy_enabled = true
      phases_seen.clear
      rotated_mid_flight = create(:message_delivery, order: order, event: order.event,
        template: "sponsor_claim_link_fixture", recipient: order.buyer_email,
        metadata: { "link_generation" => 1 })
      allow(EmailService).to receive(:prepare_delivery_payload) do |d|
        link_generation = 2
        { "from" => "tickets@example.test", "to" => d.recipient, "subject" => "Sponsor link",
          "html" => "<p>https://app.example.test/claim#token=gen1</p>" }
      end

      allow(http).to receive(:request)
      MessageDeliveryJob.new.perform(rotated_mid_flight.id)

      expect(phases_seen).to eq([:prepare, :dispatch])
      expect(http).not_to have_received(:request)
      expect(rotated_mid_flight.reload).to have_attributes(status: "cancelled",
        last_error: "Sponsor claim link rotated", send_lease_token: nil, send_lease_expires_at: nil,
        provider_outcome_unknown: false)
      expect(rotated_mid_flight.content_format).to eq(:encrypted)

      # 3. Prior ambiguous encrypted send, then policy closes before retry:
      #    blocks retry and preserves provider_outcome_unknown reconciliation evidence.
      link_generation = 2
      ambiguous = create(:message_delivery, order: order, event: order.event,
        template: "sponsor_claim_link_fixture", recipient: order.buyer_email,
        metadata: { "link_generation" => 2 })
      allow(EmailService).to receive(:prepare_delivery_payload).and_return(
        "from" => "tickets@example.test", "to" => order.buyer_email, "subject" => "Sponsor link",
        "html" => "<p>https://app.example.test/claim#token=gen2</p>"
      )
      allow(http).to receive(:request).and_raise(IOError, "response lost")
      expect { MessageDeliveryJob.new.perform(ambiguous.id) }.to raise_error(IOError)
      expect(ambiguous.reload).to have_attributes(status: "failed", provider_outcome_unknown: true, attempts: 1)

      # Roll back write toggle and close policy gate before retry
      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "false"
      policy_enabled = false
      MessageDeliveryJob.new.perform(ambiguous.id)
      expect(ambiguous.reload).to have_attributes(status: "cancelled", last_error: "Sponsor claim policy is off",
        provider_outcome_unknown: true, provider_id: nil, attempts: 1,
        send_lease_token: nil, send_lease_expires_at: nil)
      expect(ambiguous.unconfirmed_provider_result?).to be(true)
    end

    it "preserves legacy ambiguous Resend disposition without regeneration when a gate closes after preparation" do
      order = create(:order)
      payload = { "from" => "tickets@example.test", "to" => order.buyer_email,
        "subject" => "Sponsor link", "html" => "<p>Legacy link</p>" }
      # Legacy ambiguous Resend row: attempts > 0, provider_id blank, provider_attempted_at nil, provider_outcome_unknown false
      legacy_unknown = create(:message_delivery, order: order, event: order.event,
        template: "sponsor_claim_link_fixture", recipient: order.buyer_email,
        provider: "resend", status: :failed, attempts: 1, provider_id: nil,
        provider_attempted_at: nil, provider_outcome_unknown: false,
        outbound_payload: payload)
      expect(legacy_unknown.unconfirmed_provider_result?).to be(true)

      MessageDeliveryJob.register_template_eligibility("sponsor_claim_link_fixture") do |_delivery, phase:|
        { allowed: false, status: :cancelled, reason: "Sponsor claim link revoked (#{phase})" }
      end
      allow(EmailService).to receive(:prepare_delivery_payload).and_raise("Must not regenerate")

      MessageDeliveryJob.new.perform(legacy_unknown.id)

      legacy_unknown.reload
      expect(legacy_unknown).to have_attributes(status: "cancelled", provider_outcome_unknown: true,
        attempts: 1, provider_id: nil, provider_attempted_at: nil)
      expect(legacy_unknown.unconfirmed_provider_result?).to be(true)
      expect(legacy_unknown.outbound_payload).to eq(payload)
      expect(http).not_to receive(:request)
    end

    it "rechecks invitation link generation on retry after encrypted preparation and preserves prior ambiguity" do
      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "true"
      owner = create(:user, :organizer)
      profile = create(:organizer_profile, user: owner)
      membership, = OrganizationTeam.invite!(organization: profile.organization, email: "invitee@example.test",
        role: "finance", actor: owner)
      delivery = MessageDelivery.find_by!(organization_membership: membership)

      allow(http).to receive(:request).and_raise(IOError, "lost invite response")
      expect { MessageDeliveryJob.new.perform(delivery.id) }.to raise_error(IOError)
      expect(delivery.reload).to have_attributes(status: "failed", provider_outcome_unknown: true, attempts: 1)
      expect(delivery.content_format).to eq(:encrypted)

      # Rotate/revoke the invitation after preparation
      OrganizationTeam.revoke!(membership: membership, actor: owner)
      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "false"

      MessageDeliveryJob.new.perform(delivery.id)

      expect(delivery.reload).to have_attributes(status: "cancelled", provider_outcome_unknown: true, attempts: 1)
      expect(delivery.last_error).to include("revoked")
    end

    it "refuses transport if the send lease changes before pre-transport verification" do
      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "true"
      delivery = create(:message_delivery, template: "order_confirmation", provider: "resend")
      job = MessageDeliveryJob.new
      first_lock = true
      allow(job).to receive(:with_delivery_lock).and_wrap_original do |original, row, &block|
        if first_lock
          first_lock = false
          original.call(row, &block)
        else
          row.update_columns(send_lease_token: "stolen-by-other-worker")
          original.call(row, &block)
        end
      end

      expect { job.perform(delivery.id) }.to raise_error(MessageDeliveryJob::UnknownProviderResult, /lease changed/)
      expect(http).not_to receive(:request)
    end
  end

  describe "Phase 1 mixed-pass delivery regression seam" do
    it "delivers and replays encrypted multi-night pass confirmation and pass_event_change across rollback" do
      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "true"
      profile = create(:organizer_profile, :verified)
      org = profile.organization
      pass_event = create(:event, :published, organizer_profile: profile, organization: org, title: "FD Mixed Pass",
        starts_at: 2.days.from_now, ends_at: 4.days.from_now)
      night_1 = create(:event, :published, organizer_profile: profile, organization: org, title: "Night 1 All Ages",
        starts_at: 2.days.from_now, ends_at: 2.days.from_now + 3.hours)
      night_2 = create(:event, :published, organizer_profile: profile, organization: org, title: "Night 2 21+",
        starts_at: 3.days.from_now, ends_at: 3.days.from_now + 3.hours, age_restriction: :twenty_one_plus)
      pass_tt = create(:ticket_type, event: pass_event, name: "2-Night Pass", price_cents: 0, quantity_available: 10)
      TicketTypeIncludedEvent.create!(ticket_type: pass_tt, included_event: night_1, position: 0)
      TicketTypeIncludedEvent.create!(ticket_type: pass_tt, included_event: night_2, position: 1)

      allow(MessageDeliveryJob).to receive(:perform_later)
      order = Commerce::OrderCreator.call(
        event: pass_event,
        line_items: [{ ticket_type_id: pass_tt.id, quantity: 1 }],
        buyer_email: "mixed-pass@example.test",
        buyer_name: "Mixed Pass Buyer",
        payment_required: false
      ).order

      confirm_delivery = MessageDelivery.find_by!(order: order, template: "order_confirmation")
      requests = []
      allow(http).to receive(:request) do |request|
        requests << [request.body.dup, request["Idempotency-Key"]]
        raise IOError, "lost pass response" if requests.one?

        provider_response(200, '{"id":"pass_enc_msg"}')
      end

      expect { MessageDeliveryJob.new.perform(confirm_delivery.id) }.to raise_error(IOError)
      raw = raw_columns(confirm_delivery.id)
      expect(raw["outbound_payload"]).to eq("{}")
      expect(raw["outbound_wire_body"]).to be_nil
      expect(raw["encrypted_outbound_wire_body"]).not_to include("mixed-pass@example.test", "FD Mixed Pass")

      # Roll back toggle and replay byte-identically with the same idempotency key.
      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "false"
      MessageDeliveryJob.new.perform(confirm_delivery.id)

      expect(requests.size).to eq(2)
      expect(requests.last).to eq(requests.first)
      expect(confirm_delivery.reload).to have_attributes(status: "sent", provider_id: "pass_enc_msg",
        provider_outcome_unknown: false)
    end
  end

  describe "JSONB nested key ordering compatibility and tamper detection (Item 1)" do
    it "dispatches a fresh legacy ticket email with nested PDF attachments when encrypted writes are off" do
      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "false"
      allow(PublicSiteUrl).to receive(:api).and_return("https://api.hafapass.example")
      event = create(:event, :published)
      order = create(:order, event: event, status: :completed)
      ticket = create(:ticket, order: order, event: event, status: :issued, attendee_email: order.buyer_email)
      delivery = create(:message_delivery, order: order, ticket: ticket, event: event,
        template: "ticket_delivery", recipient: ticket.attendee_email, provider: "resend")

      requests = []
      allow(http).to receive(:request) do |request|
        requests << [request.body.dup, request["Idempotency-Key"]]
        raise IOError, "lost pdf ticket response" if requests.one?

        provider_response(200, '{"id":"legacy_pdf_msg"}')
      end

      expect { MessageDeliveryJob.new.perform(delivery.id) }.to raise_error(IOError)
      delivery.reload
      expect(delivery.content_format).to eq(:legacy)
      # PostgreSQL jsonb reorders nested attachment keys ("path" before "filename").
      expect(delivery.outbound_payload.fetch("attachments").first.keys).to eq(%w[path filename])
      expect(JSON.parse(delivery.outbound_wire_body).fetch("attachments").first.keys).to eq(%w[filename path])

      MessageDeliveryJob.new.perform(delivery.id)
      expect(requests.size).to eq(2)
      expect(requests.last[0].b).to eq(requests.first[0].b)
      expect(requests.last[1]).to eq(delivery.idempotency_key)
      expect(delivery.reload).to have_attributes(status: "sent", provider_id: "legacy_pdf_msg",
        provider_outcome_unknown: false, attempts: 2)
    end

    it "replays an outgoing-generated ambiguous legacy row with nested PDF attachments without regenerating" do
      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "false"
      allow(PublicSiteUrl).to receive(:api).and_return("https://api.hafapass.example")
      event = create(:event, :published)
      order = create(:order, event: event, status: :completed)
      ticket = create(:ticket, order: order, event: event, status: :issued, attendee_email: order.buyer_email)
      delivery = create(:message_delivery, order: order, ticket: ticket, event: event,
        template: "order_confirmation", recipient: order.buyer_email, provider: "resend")

      # Simulate exact outgoing a9548f19 initial prepare: pre-jsonb nested key order in wire & payload_digest.
      outgoing_payload = EmailService.prepare_delivery_payload(delivery)
      expect(outgoing_payload.fetch("attachments").first.keys).to eq(%w[filename path])
      outgoing_wire = JSON.generate(outgoing_payload)
      outgoing_wire_digest = Digest::SHA256.hexdigest(outgoing_wire)
      outgoing_payload_digest = Digest::SHA256.hexdigest(JSON.generate(outgoing_payload.sort.to_h))
      delivery.update!(
        outbound_payload: outgoing_payload,
        outbound_wire_body: outgoing_wire,
        wire_body_digest: outgoing_wire_digest,
        payload_digest: outgoing_payload_digest,
        transport_context_digest: EmailService.transport_context_digest,
        status: :failed,
        attempts: 1,
        provider_attempted_at: 2.minutes.ago,
        provider_outcome_unknown: true
      )
      delivery.reload
      expect(delivery.outbound_payload.fetch("attachments").first.keys).to eq(%w[path filename])

      allow(EmailService).to receive(:prepare_delivery_payload)
      sent_body = nil
      sent_key = nil
      allow(http).to receive(:request) do |request|
        sent_body = request.body.dup
        sent_key = request["Idempotency-Key"]
        provider_response(200, '{"id":"outgoing_pdf_replayed"}')
      end

      MessageDeliveryJob.new.perform(delivery.id)

      expect(EmailService).not_to have_received(:prepare_delivery_payload)
      expect(sent_body.b).to eq(outgoing_wire.b)
      expect(sent_key).to eq(delivery.idempotency_key)
      expect(delivery.reload).to have_attributes(status: "sent", provider_id: "outgoing_pdf_replayed",
        provider_outcome_unknown: false)
    end

    it "replays encrypted nested PDF attachments and still rejects tampered content with mismatched payload_digest" do
      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "true"
      allow(PublicSiteUrl).to receive(:api).and_return("https://api.hafapass.example")
      event = create(:event, :published)
      order = create(:order, event: event, status: :completed)
      ticket = create(:ticket, order: order, event: event, status: :issued, attendee_email: order.buyer_email)
      delivery = create(:message_delivery, order: order, ticket: ticket, event: event,
        template: "order_confirmation", recipient: order.buyer_email, provider: "resend")

      requests = []
      allow(http).to receive(:request) do |request|
        requests << [request.body.dup, request["Idempotency-Key"]]
        raise IOError, "lost enc pdf response" if requests.one?

        provider_response(200, '{"id":"enc_pdf_ok"}')
      end

      expect { MessageDeliveryJob.new.perform(delivery.id) }.to raise_error(IOError)
      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "false"
      MessageDeliveryJob.new.perform(delivery.id)
      expect(requests.size).to eq(2)
      expect(requests.last[0].b).to eq(requests.first[0].b)
      expect(delivery.reload).to be_sent

      # Tamper both payload and wire+wire_body_digest while keeping original payload_digest -> rejected!
      tampered_delivery = create(:message_delivery, order: order, ticket: ticket, event: event,
        template: "order_confirmation", recipient: order.buyer_email, provider: "resend")
      original_payload = EmailService.prepare_delivery_payload(tampered_delivery)
      tampered_payload = original_payload.merge("subject" => "Tampered subject")
      tampered_wire = JSON.generate(tampered_payload)
      tampered_delivery.update_columns(
        outbound_payload: tampered_payload,
        outbound_wire_body: tampered_wire,
        wire_body_digest: Digest::SHA256.hexdigest(tampered_wire),
        payload_digest: Digest::SHA256.hexdigest(JSON.generate(original_payload.sort.to_h)),
        transport_context_digest: EmailService.transport_context_digest,
        status: MessageDelivery.statuses.fetch("failed"),
        attempts: 1,
        provider_attempted_at: 2.minutes.ago,
        provider_outcome_unknown: true
      )

      expect { MessageDeliveryJob.new.perform(tampered_delivery.id) }
        .to raise_error(MessageWirePayload::Unavailable, /payload digest does not match/)
      expect(tampered_delivery.reload.provider_outcome_unknown).to be(true)
    end
  end

  describe "Live eligibility for ticket_transfer and shipped link templates (Item 2)" do
    it "replays an active TicketTransfers::Manager transfer and cancels with preserved ambiguity after cancellation" do
      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "false"
      event = create(:event, :published, starts_at: 3.days.from_now, transfers_enabled: true)
      holder = create(:user)
      order = create(:order, user: holder, buyer_email: holder.email, event: event, status: :completed)
      ticket = create(:ticket, order: order, event: event, status: :issued,
        holder_user: holder, holder_email: holder.email, attendee_email: holder.email)

      # Allowed path: ambiguous first attempt -> still active -> replays byte-identically
      transfer_ok = TicketTransfers::Manager.create!(ticket: ticket, recipient_email: "friend-ok@example.test",
        initiated_by: holder)
      delivery_ok = MessageDelivery.find_by!(template: "ticket_transfer", idempotency_key: "ticket-transfer/#{transfer_ok.id}")
      requests_ok = []
      allow(http).to receive(:request) do |request|
        requests_ok << [request.body.dup, request["Idempotency-Key"]]
        raise IOError, "lost transfer response" if requests_ok.one?

        provider_response(200, '{"id":"transfer_ok_msg"}')
      end

      expect { MessageDeliveryJob.new.perform(delivery_ok.id) }.to raise_error(IOError)
      MessageDeliveryJob.new.perform(delivery_ok.id)
      expect(requests_ok.size).to eq(2)
      expect(requests_ok.last).to eq(requests_ok.first)
      expect(delivery_ok.reload).to have_attributes(status: "sent", provider_id: "transfer_ok_msg")

      # Revoked path: cancel via real TicketTransfers::Manager.cancel! after ambiguous send
      TicketTransfers::Manager.cancel!(transfer_ok, initiated_by: holder)
      transfer_revoked = TicketTransfers::Manager.create!(ticket: ticket.reload, recipient_email: "friend-revoked@example.test",
        initiated_by: holder)
      delivery_revoked = MessageDelivery.find_by!(template: "ticket_transfer",
        idempotency_key: "ticket-transfer/#{transfer_revoked.id}")

      revoked_calls = 0
      allow(http).to receive(:request) do
        revoked_calls += 1
        raise IOError, "lost transfer response before cancel"
      end

      expect { MessageDeliveryJob.new.perform(delivery_revoked.id) }.to raise_error(IOError)
      expect(revoked_calls).to eq(1)
      expect(delivery_revoked.reload).to have_attributes(status: "failed", provider_outcome_unknown: true, attempts: 1)

      TicketTransfers::Manager.cancel!(transfer_revoked, initiated_by: holder)
      MessageDeliveryJob.new.perform(delivery_revoked.id)

      expect(revoked_calls).to eq(1)
      expect(delivery_revoked.reload).to have_attributes(status: "cancelled", provider_outcome_unknown: true,
        attempts: 1, send_lease_token: nil)
      expect(delivery_revoked.last_error).to include("Ticket transfer is no longer active")
    end

    it "preserves legacy-unknown ambiguity on cancelled ticket_transfer without provider_id or provider_attempted_at" do
      event = create(:event, :published, starts_at: 3.days.from_now, transfers_enabled: true)
      holder = create(:user)
      order = create(:order, user: holder, buyer_email: holder.email, event: event, status: :completed)
      ticket = create(:ticket, order: order, event: event, status: :issued,
        holder_user: holder, holder_email: holder.email, attendee_email: holder.email)
      transfer = TicketTransfers::Manager.create!(ticket: ticket, recipient_email: "legacy-transfer@example.test",
        initiated_by: holder)
      delivery = MessageDelivery.find_by!(template: "ticket_transfer", idempotency_key: "ticket-transfer/#{transfer.id}")
      payload = EmailService.prepare_delivery_payload(delivery)
      delivery.update_columns(
        outbound_payload: payload,
        status: MessageDelivery.statuses.fetch("failed"),
        attempts: 1,
        provider_id: nil,
        provider_attempted_at: nil,
        provider_outcome_unknown: false
      )
      TicketTransfers::Manager.cancel!(transfer, initiated_by: holder)

      expect(http).not_to receive(:request)
      MessageDeliveryJob.new.perform(delivery.id)

      expect(delivery.reload).to have_attributes(status: "cancelled", provider_outcome_unknown: true,
        attempts: 1, provider_id: nil, provider_attempted_at: nil)
      expect(delivery.unconfirmed_provider_result?).to be(true)
    end

    it "blocks cancelled ticket_transfer, revoked guest order_recovery, and rotated platform_confirmation on direct and job paths" do
      event = create(:event, :published, starts_at: 3.days.from_now, transfers_enabled: true)
      order = create(:order, user: nil, event: event, status: :completed, buyer_email: "guest-link@example.test")
      ticket = create(:ticket, order: order, event: event, status: :issued,
        holder_email: order.buyer_email, attendee_email: order.buyer_email)

      # 1. Direct send on cancelled transfer with active lease -> blocked, zero HTTP, preserves ambiguity
      transfer = TicketTransfers::Manager.create!(ticket: ticket, recipient_email: "direct-cancel@example.test")
      transfer_delivery = MessageDelivery.find_by!(template: "ticket_transfer", idempotency_key: "ticket-transfer/#{transfer.id}")
      payload = EmailService.prepare_delivery_payload(transfer_delivery)
      attrs = MessageWirePayload.prepare(transfer_delivery, payload, encrypted: false)
      transfer_delivery.update!(**attrs, payload_digest: MessageWirePayload.payload_digest_for(payload),
        transport_context_digest: EmailService.transport_context_digest, attempts: 1, status: :queued,
        provider_attempted_at: 1.minute.ago, provider_outcome_unknown: true,
        send_lease_token: "direct-transfer-lease", send_lease_expires_at: 2.minutes.from_now)
      TicketTransfers::Manager.cancel!(transfer)

      expect(http).not_to receive(:request)
      expect { EmailService.send_ticket_transfer(transfer, delivery: transfer_delivery.reload) }
        .to raise_error(EmailService::DispatchBlocked, /Ticket transfer/)
      expect(transfer_delivery.reload).to have_attributes(status: "cancelled", provider_outcome_unknown: true,
        send_lease_token: nil)

      # 2. Guest order_recovery after GuestOrderAccess.revoke! -> blocked on job & direct
      GuestOrderAccess.issue!(order)
      recovery_delivery = create(:message_delivery, order: order, event: event, template: "order_recovery",
        recipient: order.buyer_email, provider: "resend")
      rec_payload = EmailService.prepare_delivery_payload(recovery_delivery)
      rec_attrs = MessageWirePayload.prepare(recovery_delivery, rec_payload, encrypted: false)
      recovery_delivery.update!(**rec_attrs, payload_digest: MessageWirePayload.payload_digest_for(rec_payload),
        transport_context_digest: EmailService.transport_context_digest, attempts: 1, status: :failed,
        provider_attempted_at: 1.minute.ago, provider_outcome_unknown: true)
      GuestOrderAccess.revoke!(order)

      MessageDeliveryJob.new.perform(recovery_delivery.id)
      expect(recovery_delivery.reload).to have_attributes(status: "cancelled", provider_outcome_unknown: true)

      # 3. Platform confirmation after subscriber confirms / rotates nonce -> blocked
      subscriber = PlatformSubscriber.create!(email: "confirm-link@example.test", source: "footer", status: "pending")
      confirm_delivery = subscriber.message_deliveries.create!(channel: "email", template: "platform_confirmation",
        recipient: subscriber.email, provider: "resend", status: :queued,
        idempotency_key: "platform-confirm/#{subscriber.id}/#{subscriber.confirmation_nonce}",
        metadata: { token: subscriber.confirmation_token })
      subscriber.update!(status: "confirmed", confirmed_at: Time.current)

      MessageDeliveryJob.new.perform(confirm_delivery.id)
      expect(confirm_delivery.reload).to have_attributes(status: "cancelled", attempts: 0)
    end
  end

  describe "Unified direct EmailService gates, stale-instance fencing, and campaign lease check (Item 3)" do
    after do
      MessageDeliveryJob.unregister_template_eligibility("direct_gate_fixture")
    end

    it "blocks direct EmailService when a live gate closes and refuses a stale instance after lease release + redaction" do
      order = create(:order, user: nil, buyer_email: "direct-stale@example.test")
      delivery = create(:message_delivery, order: nil, event: order.event, template: "order_confirmation",
        recipient: order.buyer_email, provider: "resend")
      wire_body = JSON.generate({
        "from" => "tickets@example.test",
        "to" => delivery.recipient,
        "subject" => "Your tickets",
        "html" => "<p>Original bytes</p>"
      })
      payload = JSON.parse(wire_body)
      attrs = MessageWirePayload.prepare(delivery, payload, encrypted: false)
      delivery.update!(**attrs, payload_digest: MessageWirePayload.payload_digest_for(payload),
        transport_context_digest: EmailService.transport_context_digest, attempts: 1, status: :queued,
        provider_attempted_at: 1.minute.ago, provider_outcome_unknown: true,
        send_lease_token: "worker-lease-1", send_lease_expires_at: 3.minutes.from_now)

      # Hold a stale in-memory copy with the original lease and bytes.
      stale = MessageDelivery.find(delivery.id)
      expect(stale.send_lease_token).to eq("worker-lease-1")
      expect(stale.outbound_wire_body).to be_present

      # Worker releases lease and retention/privacy redacts the row in DB.
      delivery.update!(send_lease_token: nil, send_lease_expires_at: nil)
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return("true")
      SiteSetting.instance.update_columns(retention_purge_enabled: true)
      expect(DataRetention.anonymize_message_delivery!(delivery)).to be(true)

      expect(http).not_to receive(:request)
      expect { EmailService.send_delivery_payload(stale) }
        .to raise_error(MessageWirePayload::Unavailable, /privacy_redacted/)
      expect { EmailService.send_order_confirmation(order, delivery: stale) }
        .to raise_error(MessageWirePayload::Unavailable, /privacy_redacted/)

      # Stale lease token after another worker took over cannot send or clear the new worker's lease.
      delivery2 = create(:message_delivery, order: order, event: order.event, template: "order_confirmation",
        recipient: "live-takeover@example.test", provider: "resend")
      payload2 = EmailService.prepare_delivery_payload(delivery2)
      attrs2 = MessageWirePayload.prepare(delivery2, payload2, encrypted: false)
      delivery2.update!(**attrs2, payload_digest: MessageWirePayload.payload_digest_for(payload2),
        transport_context_digest: EmailService.transport_context_digest, attempts: 1, status: :queued,
        provider_attempted_at: 1.minute.ago, provider_outcome_unknown: true,
        send_lease_token: "old-lease", send_lease_expires_at: 3.minutes.from_now)
      stale2 = MessageDelivery.find(delivery2.id)
      delivery2.update!(send_lease_token: "new-worker-lease", send_lease_expires_at: 4.minutes.from_now)

      expect { EmailService.send_delivery_payload(stale2) }
        .to raise_error(MessageWirePayload::Unavailable, /durable active send attempt/)
      expect(delivery2.reload.send_lease_token).to eq("new-worker-lease")

      # Closed custom live gate on direct send cancels and clears lease without hitting Resend.
      MessageDeliveryJob.register_template_eligibility("direct_gate_fixture") do |_row, phase:|
        phase == :dispatch ? { allowed: false, status: :cancelled, reason: "Direct gate closed" } : { allowed: true }
      end
      delivery3 = create(:message_delivery, order: order, event: order.event, template: "direct_gate_fixture",
        recipient: "direct-gate@example.test", provider: "resend")
      wire3 = JSON.generate({ "from" => "tickets@example.test", "to" => delivery3.recipient, "subject" => "Hi", "html" => "<p>Hi</p>" })
      delivery3.update!(outbound_payload: JSON.parse(wire3), outbound_wire_body: wire3,
        wire_body_digest: Digest::SHA256.hexdigest(wire3),
        payload_digest: MessageWirePayload.payload_digest_for(JSON.parse(wire3)),
        transport_context_digest: EmailService.transport_context_digest, attempts: 1, status: :queued,
        provider_attempted_at: 1.minute.ago, provider_outcome_unknown: true,
        send_lease_token: "direct-gate-lease", send_lease_expires_at: 3.minutes.from_now)

      expect { EmailService.send_delivery_payload(delivery3.reload) }
        .to raise_error(EmailService::DispatchBlocked, /Direct gate closed/)
      expect(delivery3.reload).to have_attributes(status: "cancelled", provider_outcome_unknown: true, send_lease_token: nil)
    end

    it "aborts campaign dispatch when lease is lost before organization reauthorization reload" do
      event = create(:event, :published)
      organization = event.organization
      organization.update!(marketing_mailing_address: "123 Marine Drive, Hagåtña, GU 96910",
        marketing_address_certified_at: Time.current)
      order = create(:order, event: event, marketing_opt_in: true)
      sender = create(:user)
      create(:organization_membership, organization: organization, user: sender, role: :marketer)
      campaign = create(:communication_campaign, event: event, status: :sending, sent_by_user: sender)
      message = create(:message_delivery, event: event, order: order, communication_campaign: campaign,
        requested_by: sender, template: "communication_campaign", recipient: order.buyer_email, provider: "resend",
        metadata: { subject: campaign.subject, body: campaign.body,
          mailing_address: organization.marketing_mailing_address, organizer_name: organization.name })

      job = MessageDeliveryJob.new
      allow(job).to receive(:dispatch_with_campaign_authorization).and_wrap_original do |original, row, prev_unknown, &block|
        row.update_columns(send_lease_token: "other-worker-lease", send_lease_expires_at: 5.minutes.from_now)
        original.call(row, prev_unknown, &block)
      end

      expect(http).not_to receive(:request)
      expect { job.perform(message.id) }.to raise_error(MessageDeliveryJob::UnknownProviderResult, /lease changed/)
      expect(message.reload.send_lease_token).to eq("other-worker-lease")
    end
  end
end
