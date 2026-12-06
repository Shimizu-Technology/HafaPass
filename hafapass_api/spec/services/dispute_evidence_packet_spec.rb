# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe DisputeEvidencePacket do
  let(:profile) { create(:organizer_profile, :verified, business_name: "GuamTime Events") }
  let(:organization) { profile.organization }
  let(:event) do
    create(
      :event,
      :published,
      organizer_profile: profile,
      title: "Copa Guam Championship 夏祭り",
      age_restriction: :twenty_one_plus,
      age_rule_version: 2,
      venue_name: "Tumon Arena",
      venue_city: "Tamuning"
    )
  end
  let(:ticket_type) { create(:ticket_type, event: event, name: "VIP Floor", price_cents: 5000, quantity_available: 100) }
  let(:buyer_ip_digest) { Digest::SHA256.hexdigest("203.0.113.42:salt") }
  let(:terms_digest) { Digest::SHA256.hexdigest("buyer-terms-canonical") }
  let(:order) do
    create(
      :order,
      event: event,
      status: :completed,
      buyer_name: "Ana Cruz",
      buyer_email: "ana.cruz@example.com",
      buyer_phone: "+16715550100",
      subtotal_cents: 5000,
      service_fee_cents: 350,
      discount_cents: 0,
      total_cents: 5350,
      completed_at: Time.utc(2026, 10, 1, 2, 15, 0),
      source: "web",
      payment_method: "stripe",
      buyer_terms_version: PolicyRegistry.version,
      buyer_terms_digest: terms_digest,
      buyer_terms_accepted_at: Time.utc(2026, 10, 1, 2, 14, 0),
      checkout_ip_digest: buyer_ip_digest,
      age_acknowledgement_status: "acknowledged",
      age_acknowledged_at: Time.utc(2026, 10, 1, 2, 14, 5),
      age_acknowledgement_scope: [
        {
          "selling_ticket_type_id" => ticket_type.id,
          "admission_event_id" => event.id,
          "min_age" => 21,
          "rule_version" => 2,
          "disclosure_version" => "age-photo-id-v1",
          "no_refund_disclosed" => true,
          "timezone" => "Pacific/Guam"
        }
      ]
    )
  end
  let!(:order_item) do
    create(
      :order_item,
      order: order,
      ticket_type: ticket_type,
      name: "VIP Floor",
      quantity: 1,
      unit_price_cents: 5000,
      subtotal_cents: 5000,
      fee_cents: 350,
      organizer_proceeds_cents: 5000
    )
  end
  let!(:payment) do
    create(
      :payment,
      order: order,
      status: :succeeded,
      amount_cents: 5350,
      provider_payment_id: "pi_dispute_test_1",
      provider_environment: "live",
      succeeded_at: Time.utc(2026, 10, 1, 2, 15, 0),
      stripe_checkout_url: "https://checkout.stripe.com/c/pay/cs_secret_checkout_token_999",
      provider_payload: {
        "card_brand" => "Visa",
        "card_last4" => "4242",
        "client_secret" => "pi_secret_should_never_leak"
      }
    )
  end
  let!(:ticket) do
    create(
      :ticket,
      order: order,
      order_item: order_item,
      event: event,
      ticket_type: ticket_type,
      attendee_name: "Ana Cruz",
      attendee_email: "ana.cruz@example.com",
      status: :checked_in,
      checked_in_at: Time.utc(2026, 10, 15, 9, 30, 0),
      first_admitted_at: Time.utc(2026, 10, 15, 9, 30, 0)
    )
  end
  let(:dispute) do
    Dispute.create!(
      order: order,
      payment: payment,
      provider: "stripe",
      provider_dispute_id: "dp_evidence_123",
      amount_cents: 5350,
      currency: "usd",
      status: :open,
      reason: "fraudulent",
      opened_at: Time.utc(2026, 10, 20, 4, 0, 0),
      provider_payload: {
        "status" => "needs_response",
        "evidence_details" => { "due_by" => Time.utc(2026, 10, 27, 23, 59, 59).to_i }
      }
    )
  end

  def pdf_text(pdf_bytes)
    PDF::Reader.new(StringIO.new(pdf_bytes)).pages.map(&:text).join("\n")
  end

  describe "full packet compilation and negative-leakage guarantees" do
    let(:staff_user) { create(:user, first_name: "Mateo", last_name: "Santos") }
    let(:scanner_device) do
      ScannerDevice.create!(
        organization: organization,
        event: event,
        user: staff_user,
        identifier: "scanner-dev-secret-ident-001",
        name: "North Gate iPad 2",
        authorization_expires_at: 2.days.from_now
      )
    end
    let!(:guest_token) { GuestOrderAccess.issue!(order) }
    let!(:wire_body) do
      JSON.generate(
        "to" => "ana.cruz@example.com",
        "subject" => "Your tickets",
        "html" => "<a href='https://hafapass.com/orders/#{order.id}?token=#{guest_token}'>Open order</a> SECRET_WIRE_HTML_BODY"
      )
    end
    let!(:delivery) do
      MessageDelivery.create!(
        order: order,
        event: event,
        channel: "email",
        template: "order_confirmation",
        recipient: "ana.cruz@example.com",
        provider: "resend",
        provider_id: "re_msg_proof_001",
        status: :delivered,
        attempts: 1,
        sent_at: Time.utc(2026, 10, 1, 2, 15, 10),
        delivered_at: Time.utc(2026, 10, 1, 2, 15, 22),
        send_lease_token: "lease_secret_token_abc",
        outbound_payload: JSON.parse(wire_body),
        outbound_wire_body: wire_body,
        wire_body_digest: Digest::SHA256.hexdigest(wire_body)
      )
    end
    let!(:provider_event) do
      MessageProviderEvent.create!(
        message_delivery: delivery,
        provider: "resend",
        provider_event_id: "svix_evt_001",
        provider_message_id: "re_msg_proof_001",
        event_type: "email.delivered",
        occurred_at: Time.utc(2026, 10, 1, 2, 15, 22),
        received_at: Time.utc(2026, 10, 1, 2, 15, 23),
        payload: { "raw_secret_header" => "RESEND_RAW_PAYLOAD_SECRET" }
      )
    end
    let!(:admission_admit) do
      AdmissionAction.create!(
        organization: organization,
        event: event,
        ticket: ticket,
        scanner_device: scanner_device,
        actor_user: staff_user,
        action_uuid: SecureRandom.uuid,
        kind: :admit,
        source: :online,
        result: :accepted,
        reason_code: "admitted",
        credential_hash: "cred_hash_secret_xyz_123",
        sequence: 1,
        occurred_at: Time.utc(2026, 10, 15, 9, 30, 0),
        received_at: Time.utc(2026, 10, 15, 9, 30, 1),
        occupancy_day: Date.new(2026, 10, 15),
        metadata: { "gate_name" => "North Gate iPad 2", "internal_token" => "ADMISSION_META_SECRET" }
      )
    end
    let!(:admission_denial) do
      AdmissionAction.create!(
        organization: organization,
        event: event,
        ticket: ticket,
        scanner_device: scanner_device,
        actor_user: staff_user,
        action_uuid: SecureRandom.uuid,
        kind: :admit,
        source: :online,
        result: :rejected,
        reason_code: "verification_required",
        credential_hash: "cred_hash_secret_xyz_456",
        sequence: 2,
        occurred_at: Time.utc(2026, 10, 15, 9, 35, 0),
        received_at: Time.utc(2026, 10, 15, 9, 35, 1),
        occupancy_day: Date.new(2026, 10, 15)
      )
    end
    let(:event_waiver) do
      EventWaiver.create!(
        event: event,
        title: "Event Liability Release",
        version: "1.0",
        body: "Participant assumes all risk.",
        content_digest: Digest::SHA256.hexdigest("Participant assumes all risk."),
        active: true,
        required: true
      )
    end
    let!(:waiver_acceptance) do
      WaiverAcceptance.create!(
        order: order,
        ticket: ticket,
        event_waiver: event_waiver,
        version: "1.0",
        content_digest: event_waiver.content_digest,
        accepted_at: Time.utc(2026, 10, 1, 2, 14, 30),
        participant_name: "Ana Cruz",
        signed_name: "Ana Cruz",
        signing_method: "checkout",
        ip_address: "198.51.100.77",
        user_agent: "SecretBrowserUA/9.9"
      )
    end

    # Other buyer's records on the same event must NEVER appear in Ana's packet
    let!(:other_order) do
      create(
        :order,
        event: event,
        status: :completed,
        buyer_name: "Other Buyer Private",
        buyer_email: "other.buyer.private@example.com",
        checkout_ip_digest: Digest::SHA256.hexdigest("other-ip")
      )
    end
    let!(:other_ticket) do
      create(
        :ticket,
        order: other_order,
        event: event,
        ticket_type: ticket_type,
        attendee_name: "Other Buyer Private",
        attendee_email: "other.buyer.private@example.com"
      )
    end
    let!(:other_delivery) do
      MessageDelivery.create!(
        order: other_order,
        event: event,
        channel: "email",
        template: "order_confirmation",
        recipient: "other.buyer.private@example.com",
        provider: "resend",
        provider_id: "re_other_buyer_msg",
        status: :delivered
      )
    end

    it "compiles deterministic JSON and PDF with all authoritative sections and zero secret or cross-buyer leakage" do
      fixed_now = Time.utc(2026, 10, 21, 12, 0, 0)
      packet_a = described_class.new(dispute, generated_at: fixed_now).to_h
      packet_b = described_class.new(dispute, generated_at: fixed_now).to_h

      expect(JSON.generate(packet_a)).to eq(JSON.generate(packet_b))

      expect(packet_a["schema_version"]).to eq("1.0")
      expect(packet_a["generated_at"]).to eq("2026-10-21T12:00:00Z")
      expect(packet_a["dispute"]).to include(
        "provider_dispute_id" => "dp_evidence_123",
        "status" => "open",
        "provider_status" => "needs_response",
        "reason" => "fraudulent",
        "amount_cents" => 5350,
        "evidence_due_at" => "2026-10-27T23:59:59Z",
        "provider_payment_id" => "pi_dispute_test_1"
      )
      expect(packet_a["order"]).to include(
        "id" => order.id,
        "reference" => order.reference,
        "status" => "completed"
      )
      expect(packet_a["order"]["buyer"]).to include("name" => "Ana Cruz", "email" => "ana.cruz@example.com")
      expect(packet_a["order"]["totals"]).to include("subtotal_cents" => 5000, "service_fee_cents" => 350, "total_cents" => 5350)
      expect(packet_a["order"]["payments"].sole).to include("provider_payment_id" => "pi_dispute_test_1", "card_brand" => "Visa", "card_last4" => "4242")
      expect(packet_a["order"]["line_items"].sole).to include("name" => "VIP Floor", "quantity" => 1, "subtotal_cents" => 5000)
      expect(packet_a["order"]["tickets"].sole).to include("reference" => "HP-T#{ticket.id}", "status" => "checked_in")
      expect(packet_a["buyer_terms"]).to include(
        "accepted" => true,
        "version" => PolicyRegistry.version,
        "digest" => terms_digest,
        "accepted_at" => "2026-10-01T02:14:00Z",
        "checkout_ip_digest" => buyer_ip_digest
      )
      expect(packet_a["checkout_ip_digest"]).to eq(buyer_ip_digest)
      expect(packet_a["age_acknowledgement"]).to include(
        "status" => "acknowledged",
        "acknowledged" => true,
        "acknowledged_at" => "2026-10-01T02:14:05Z",
        "event_age_restriction" => "twenty_one_plus",
        "event_age_rule_version" => 2,
        "no_refund_disclosed" => true
      )
      expect(packet_a["age_acknowledgement"]["scope"].sole).to include(
        "selling_ticket_type_id" => ticket_type.id,
        "selling_ticket_type_name" => "VIP Floor",
        "min_age" => 21,
        "disclosure_version" => "age-photo-id-v1",
        "no_refund_disclosed" => true
      )
      expect(packet_a["refund_policy"]).to include(
        "policy_version" => PolicyRegistry.version,
        "title" => "Refund & Cancellation Policy",
        "event_status" => "published"
      )
      expect(packet_a["message_deliveries"].sole).to include(
        "template" => "order_confirmation",
        "provider" => "resend",
        "provider_message_id" => "re_msg_proof_001",
        "status" => "delivered",
        "recipient_masked" => "an***@example.com",
        "recipient_matches_buyer" => true,
        "wire_body_digest" => delivery.wire_body_digest
      )
      expect(packet_a["message_deliveries"].sole["provider_events"].sole).to include(
        "event_type" => "email.delivered",
        "provider_event_id" => "svix_evt_001"
      )
      expect(packet_a["admission_actions"].map { |a| [a["kind"], a["result"], a["reason_code"], a["gate_label"], a["staff_name"]] }).to eq([
        ["admit", "accepted", "admitted", "North Gate iPad 2", "Mateo Santos"],
        ["admit", "rejected", "verification_required", "North Gate iPad 2", "Mateo Santos"]
      ])
      expect(packet_a["waiver_acceptances"].sole).to include(
        "waiver_title" => "Event Liability Release",
        "version" => "1.0",
        "content_digest" => event_waiver.content_digest,
        "participant_name" => "Ana Cruz",
        "signed_name" => "Ana Cruz",
        "signing_method" => "checkout"
      )

      pdf_bytes = described_class.new(dispute, generated_at: fixed_now).to_pdf
      expect(pdf_bytes).to start_with("%PDF")
      rendered_text = pdf_text(pdf_bytes)
      expect(rendered_text).to include(
        "dp_evidence_123",
        order.reference,
        "Copa Guam Championship 夏祭り",
        "Ana Cruz",
        terms_digest,
        buyer_ip_digest,
        "re_msg_proof_001",
        "North Gate iPad 2",
        "Mateo Santos",
        "Event Liability Release"
      )

      forbidden_values = [
        ticket.qr_code,
        ticket.scan_credential,
        ticket.display_credential,
        guest_token,
        "SECRET_WIRE_HTML_BODY",
        "lease_secret_token_abc",
        "RESEND_RAW_PAYLOAD_SECRET",
        "cred_hash_secret_xyz_123",
        "cred_hash_secret_xyz_456",
        "ADMISSION_META_SECRET",
        "198.51.100.77",
        "SecretBrowserUA/9.9",
        "cs_secret_checkout_token_999",
        "pi_secret_should_never_leak",
        "Other Buyer Private",
        "other.buyer.private@example.com",
        "re_other_buyer_msg",
        other_order.reference
      ].compact

      serialized_json = JSON.generate(packet_a)
      forbidden_values.each do |secret|
        expect(serialized_json).not_to include(secret), "JSON leaked forbidden value: #{secret}"
        expect(rendered_text).not_to include(secret), "PDF leaked forbidden value: #{secret}"
      end
    end

    it "extracts evidence_due_at from a matching Stripe WebhookEvent when absent from dispute.provider_payload" do
      dispute.update!(provider_payload: { "status" => "needs_response" })
      due_epoch = Time.utc(2026, 10, 30, 18, 0, 0).to_i
      WebhookEvent.create!(
        provider: "stripe",
        provider_event_id: "evt_dispute_due_1",
        provider_object_id: dispute.provider_dispute_id,
        event_type: "charge.dispute.created",
        provider_created_at: Time.utc(2026, 10, 20, 4, 0, 0),
        payload: {
          "data" => { "object" => { "id" => dispute.provider_dispute_id, "evidence_details" => { "due_by" => due_epoch } } }
        }
      )

      packet = described_class.new(dispute).to_h
      expect(packet.dig("dispute", "evidence_due_at")).to eq("2026-10-30T18:00:00Z")
    end

    it "omits new holder PII on tickets transferred away from the disputing buyer" do
      recipient_user = create(:user, first_name: "New", last_name: "Holder", email: "new.holder@example.com")
      ticket.update!(
        holder_user: recipient_user,
        holder_email: "new.holder@example.com",
        attendee_name: "New Holder Private",
        attendee_email: "new.holder@example.com"
      )

      packet = described_class.new(dispute).to_h
      ticket_json = packet.dig("order", "tickets").sole
      expect(ticket_json["transferred"]).to be(true)
      expect(ticket_json["attendee_name"]).to be_nil
      expect(ticket_json["attendee_email"]).to be_nil
      expect(JSON.generate(packet)).not_to include("New Holder Private", "new.holder@example.com")
    end

    it "excludes transfer-recipient waiver acceptances (including minor guardian PII) in JSON and PDF while preserving the buyer's pre-transfer waiver" do
      buyer_user = create(:user, first_name: "Ana", last_name: "Cruz", email: "ana.cruz@example.com")
      order.update!(user: buyer_user)
      ticket.update!(status: :issued, checked_in_at: nil, holder_user: buyer_user, holder_email: "ana.cruz@example.com")

      recipient_user = create(:user, first_name: "Carlos", last_name: "Mendez", email: "carlos.recipient@thirdparty.example")
      transfer = TicketTransfer.create!(
        ticket: ticket,
        initiated_by_user: buyer_user,
        accepted_by_user: recipient_user,
        recipient_email: "carlos.recipient@thirdparty.example",
        recipient_name: "Carlos Mendez",
        status: :accepted,
        expires_at: 2.days.from_now,
        accepted_at: Time.utc(2026, 10, 5, 10, 0, 0)
      )
      ticket.update!(
        holder_user: recipient_user,
        holder_email: transfer.recipient_email,
        attendee_name: "Carlos Mendez",
        attendee_email: transfer.recipient_email,
        waiver_generation: ticket.waiver_generation + 1
      )

      issued = Waivers::SigningLinks.issue!(
        ticket: ticket,
        recipient_email: transfer.recipient_email,
        participant_name: "Minor Recipient Child",
        send_email: false
      )
      Waivers::SignViaLink.sign!(
        token: issued[:link].raw_token,
        waivers_payload: [
          {
            event_waiver_id: event_waiver.id,
            version: event_waiver.version,
            participant_name: "Minor Recipient Child",
            is_minor: true,
            guardian_name: "Elena Guardian Secret",
            guardian_relationship: "Legal Custodian",
            guardian_signed_name: "Elena Guardian Signed"
          }
        ]
      )

      recipient_acceptance = order.waiver_acceptances.find_by!(holder_generation: 1)
      expect(recipient_acceptance.participant_name).to eq("Minor Recipient Child")
      expect(recipient_acceptance.guardian_name).to eq("Elena Guardian Secret")

      # Even if the ticket is later transferred back to the original buyer (generation 2),
      # the intermediate recipient's generation-1 waiver must remain excluded.
      ticket.update!(
        holder_user: buyer_user,
        holder_email: buyer_user.email,
        attendee_name: "Ana Cruz",
        attendee_email: buyer_user.email,
        waiver_generation: ticket.waiver_generation + 1
      )

      packet_service = described_class.new(dispute, generated_at: Time.utc(2026, 10, 21, 12, 0, 0))
      packet = packet_service.to_h
      rendered_text = pdf_text(packet_service.to_pdf)
      serialized_json = JSON.generate(packet)

      expect(packet["waiver_acceptances"].size).to eq(1)
      expect(packet["waiver_acceptances"].sole).to include(
        "id" => waiver_acceptance.id,
        "participant_name" => "Ana Cruz",
        "signed_name" => "Ana Cruz"
      )
      expect(rendered_text).to include("Ana Cruz", "Event Liability Release")

      recipient_pii = [
        "Minor Recipient Child",
        "Elena Guardian Secret",
        "Legal Custodian",
        "Elena Guardian Signed",
        "Carlos Mendez",
        "carlos.recipient@thirdparty.example"
      ]
      recipient_pii.each do |pii|
        expect(serialized_json).not_to include(pii), "JSON leaked transfer recipient waiver PII: #{pii}"
        expect(rendered_text).not_to include(pii), "PDF leaked transfer recipient waiver PII: #{pii}"
      end
    end

    it "redacts recipient_masked on third-party message deliveries so transfer recipients' email prefixes and domains never leak" do
      transfer_delivery = MessageDelivery.create!(
        order: order,
        ticket: ticket,
        event: event,
        channel: "email",
        template: "ticket_transfer",
        recipient: "bob.recipient@secret-thirdparty.org",
        provider: "resend",
        provider_id: "re_transfer_msg_001",
        status: :delivered,
        sent_at: Time.utc(2026, 10, 5, 9, 0, 0),
        delivered_at: Time.utc(2026, 10, 5, 9, 0, 12)
      )
      waiver_link_delivery = MessageDelivery.create!(
        order: order,
        ticket: ticket,
        event: event,
        channel: "email",
        template: "waiver_sign_link",
        recipient: "bob.recipient@secret-thirdparty.org",
        provider: "resend",
        provider_id: "re_transfer_waiver_link_001",
        status: :delivered,
        sent_at: Time.utc(2026, 10, 5, 10, 0, 5),
        delivered_at: Time.utc(2026, 10, 5, 10, 0, 15)
      )

      packet_service = described_class.new(dispute, generated_at: Time.utc(2026, 10, 21, 12, 0, 0))
      packet = packet_service.to_h
      rendered_text = pdf_text(packet_service.to_pdf)
      serialized_json = JSON.generate(packet)

      deliveries_by_id = packet["message_deliveries"].index_by { |d| d["id"] }
      expect(deliveries_by_id.fetch(delivery.id)).to include(
        "recipient_masked" => "an***@example.com",
        "recipient_matches_buyer" => true
      )
      [transfer_delivery, waiver_link_delivery].each do |third_party|
        expect(deliveries_by_id.fetch(third_party.id)).to include(
          "recipient_masked" => nil,
          "recipient_matches_buyer" => false
        )
      end

      ["bob.recipient@secret-thirdparty.org", "bo***@secret-thirdparty.org", "secret-thirdparty.org"].each do |leaked|
        expect(serialized_json).not_to include(leaked), "JSON leaked third-party email fragment: #{leaked}"
        expect(rendered_text).not_to include(leaked), "PDF leaked third-party email fragment: #{leaked}"
      end
    end
  end

  describe "accepted policy version that differs from the current registry" do
    let(:current_clause) { "Chargebacks: Please contact us before disputing a charge with your bank." }

    it "marks the accepted document unavailable and omits current refund clauses in JSON and PDF" do
      order.update!(buyer_terms_version: "2000-01-legacy-terms")

      packet = described_class.new(dispute, generated_at: Time.utc(2026, 10, 21, 12, 0, 0))
      refund_policy = packet.to_h.fetch("refund_policy")

      expect(refund_policy).to include(
        "policy_version" => "2000-01-legacy-terms",
        "current_registry_version" => PolicyRegistry.version,
        "matches_current_registry" => false,
        "accepted_document_available" => false,
        "title" => nil,
        "summary" => nil,
        "default_rule" => nil,
        "chargeback_clause" => nil,
        "event_status" => "published"
      )
      expect(refund_policy["accepted_document_note"]).to include("2000-01-legacy-terms", "unavailable")
      expect(JSON.generate(packet.to_h)).not_to include("Each event's organizer sets its refund rules", "Please contact us before disputing a charge")

      text = pdf_text(packet.to_pdf).gsub(/\s+/, " ")
      expect(text).to include(
        "Order Terms Version: 2000-01-legacy-terms",
        "Accepted Version Matches Registry: No",
        "Accepted Policy Document: Unavailable for the accepted version"
      )
      expect(text).not_to include("Each event's organizer sets its refund rules", "Please contact us before disputing a charge")
    end

    it "treats an order without a recorded terms version as unavailable" do
      order.update!(buyer_terms_version: nil)

      refund_policy = described_class.new(dispute).to_h.fetch("refund_policy")

      expect(refund_policy).to include("matches_current_registry" => false, "accepted_document_available" => false, "title" => nil, "default_rule" => nil)
      expect(refund_policy["accepted_document_note"]).to include("No accepted policy version")
    end

    it "keeps current clauses and states the match when the accepted version is current" do
      packet = described_class.new(dispute)
      refund_policy = packet.to_h.fetch("refund_policy")

      expect(refund_policy).to include("matches_current_registry" => true, "accepted_document_available" => true, "accepted_document_note" => nil)
      expect(refund_policy["default_rule"]).to be_present
      text = pdf_text(packet.to_pdf).gsub(/\s+/, " ")
      expect(text).to include("Accepted Version Matches Registry: Yes", "Each event's organizer sets its refund rules")
    end
  end

  describe "graceful handling when optional records are absent" do
    it "compiles JSON and renders PDF without error for a minimal disputed order" do
      minimal_order = create(
        :order,
        event: event,
        status: :completed,
        buyer_name: "Minimal Buyer \u{10FFFF}",
        buyer_email: "minimal@example.com",
        buyer_phone: nil,
        buyer_terms_version: nil,
        buyer_terms_digest: nil,
        buyer_terms_accepted_at: nil,
        checkout_ip_digest: nil,
        age_acknowledgement_status: nil,
        age_acknowledged_at: nil,
        age_acknowledgement_scope: []
      )
      minimal_dispute = Dispute.create!(
        order: minimal_order,
        payment: nil,
        provider: "stripe",
        provider_dispute_id: "dp_minimal_001",
        amount_cents: 1000,
        currency: "usd",
        status: :open,
        reason: nil,
        opened_at: Time.utc(2026, 10, 20, 0, 0, 0),
        provider_payload: {}
      )

      packet = described_class.new(minimal_dispute)
      data = packet.to_h

      expect(data.dig("dispute", "evidence_due_at")).to be_nil
      expect(data.dig("buyer_terms", "accepted")).to be(false)
      expect(data.dig("age_acknowledgement", "acknowledged")).to be(false)
      expect(data["message_deliveries"]).to eq([])
      expect(data["admission_actions"]).to eq([])
      expect(data["waiver_acceptances"]).to eq([])
      expect(data["checkout_ip_digest"]).to be_nil

      pdf = packet.to_pdf
      expect(pdf).to start_with("%PDF")
      text = pdf_text(pdf)
      expect(text).to include("dp_minimal_001", "Minimal Buyer ?", "No email deliveries recorded", "No door scan", "No signed event waivers")
    end
  end
end
