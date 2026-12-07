# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Waivers v2 end-to-end", type: :request do
  let(:profile) { create(:organizer_profile) }
  let(:organization) { profile.organization }
  let(:owner) { profile.user }
  let(:event) { create(:event, :published, organizer_profile: profile, organization: organization, starts_at: 48.hours.from_now, ends_at: 54.hours.from_now) }
  let(:player_type) { create(:ticket_type, event: event, name: "Player Entry", price_cents: 0, quantity_available: 50, attendee_info_mode: "name_and_email") }
  let(:spectator_type) { create(:ticket_type, event: event, name: "Spectator", price_cents: 0, quantity_available: 50, attendee_info_mode: "none") }
  let(:waiver) do
    create(:event_waiver,
      event: event,
      title: "FD Alumni Basketball Liability Waiver",
      version: "2.0",
      body: "I assume all risks associated with playing in the tournament.",
      required: true,
      active: true,
      ticket_type_ids: [player_type.id],
      collect_minor_age_mode: "none")
  end
  let(:owner_headers) { auth_headers(owner).merge("X-Organization-Id" => organization.id.to_s) }
  let(:buyer_terms_version) { PolicyRegistry.buyer_terms[:version] }

  before do
    SiteSetting.instance.update!(payment_mode: "simulate")
    waiver
  end

  describe "checkout with per-ticket waivers" do
    it "records per-ticket acceptance with signature/IP/UA/digest for ticket 1 and emails a sign-later link for ticket 2" do
      post "/api/v1/orders", params: {
        event_id: event.id,
        buyer_name: "Juan Cruz",
        buyer_email: "juan@example.test",
        terms_accepted: true,
        terms_version: buyer_terms_version,
        expected_total_cents: 0,
        line_items: [{ ticket_type_id: player_type.id, quantity: 2 }],
        attendee_assignments: [
          { ticket_type_id: player_type.id, index: 0, attendee_name: "Juan Cruz", attendee_email: "juan@example.test" },
          { ticket_type_id: player_type.id, index: 1, attendee_name: "Maria Santos", attendee_email: "maria@example.test" }
        ],
        waiver_acceptances: [
          {
            event_waiver_id: waiver.id,
            version: "2.0",
            ticket_type_id: player_type.id,
            index: 0,
            mode: "sign_now",
            participant_name: "Juan Cruz",
            signed_name: "Juan Cruz",
            is_minor: false
          },
          {
            event_waiver_id: waiver.id,
            version: "2.0",
            ticket_type_id: player_type.id,
            index: 1,
            mode: "sign_later",
            participant_name: "Maria Santos",
            participant_email: "maria@example.test"
          }
        ]
      }, headers: { "User-Agent" => "WaiversV2SpecBrowser/1.0" }, as: :json

      expect(response).to have_http_status(:created)
      order = Order.find(response.parsed_body.fetch("id"))
      tickets = order.tickets.order(:id).to_a
      expect(tickets.size).to eq(2)

      # Ticket 1 signed at checkout
      acceptance = tickets[0].waiver_acceptances.sole
      expect(acceptance).to have_attributes(
        order_id: order.id,
        event_waiver_id: waiver.id,
        version: "2.0",
        content_digest: waiver.content_digest,
        participant_name: "Juan Cruz",
        signed_name: "Juan Cruz",
        is_minor: false,
        signing_method: "checkout",
        user_agent: "WaiversV2SpecBrowser/1.0"
      )
      expect(acceptance.ip_address).to be_present
      expect(acceptance.accepted_at).to be_present
      expect(Waivers::TicketStatus.for(tickets[0]).status).to eq("signed")

      # Ticket 2 received a sign-later link (digest-only in DB) and queued email
      expect(tickets[1].waiver_acceptances).to be_empty
      expect(Waivers::TicketStatus.for(tickets[1]).status).to eq("pending")
      link = tickets[1].waiver_signing_links.sole
      expect(link.recipient_email).to eq("maria@example.test")
      expect(link.token_digest).to eq(WaiverSigningLink.digest_token(link.raw_token))
      expect(link.attributes.keys).not_to include("token", "raw_token")
      expect(link.signing_url).to include("/waivers/sign#token=")

      delivery = MessageDelivery.find_by!(ticket: tickets[1], template: "waiver_sign_link")
      expect(delivery.recipient).to eq("maria@example.test")
      expect(delivery.metadata.to_json).not_to include(link.raw_token)
      payload = EmailService.prepare_delivery_payload(delivery)
      expect(payload["html"]).to include("/waivers/sign#token=#{link.raw_token}")
    end

    it "falls back to the buyer email when sign-later participant email is omitted" do
      player_type.update!(attendee_info_mode: "name_only")
      post "/api/v1/orders", params: {
        event_id: event.id,
        buyer_name: "Coach Ben",
        buyer_email: "coach@example.test",
        terms_accepted: true,
        terms_version: buyer_terms_version,
        expected_total_cents: 0,
        line_items: [{ ticket_type_id: player_type.id, quantity: 1 }],
        attendee_assignments: [{ ticket_type_id: player_type.id, index: 0, attendee_name: "Player One" }],
        waiver_acceptances: [
          { event_waiver_id: waiver.id, version: "2.0", ticket_type_id: player_type.id, index: 0, mode: "sign_later", participant_name: "Player One" }
        ]
      }, as: :json

      expect(response).to have_http_status(:created)
      order = Order.find(response.parsed_body.fetch("id"))
      link = order.tickets.sole.waiver_signing_links.sole
      expect(link.recipient_email).to eq("coach@example.test")
    end

    it "does not require a player-scoped waiver when purchasing a spectator ticket" do
      post "/api/v1/orders", params: {
        event_id: event.id,
        buyer_name: "Spectator Fan",
        buyer_email: "fan@example.test",
        terms_accepted: true,
        terms_version: buyer_terms_version,
        expected_total_cents: 0,
        line_items: [{ ticket_type_id: spectator_type.id, quantity: 1 }],
        waiver_acceptances: []
      }, as: :json

      expect(response).to have_http_status(:created)
      ticket = Order.find(response.parsed_body.fetch("id")).tickets.sole
      status = Waivers::TicketStatus.for(ticket)
      expect(status.waiver_required?).to be(false)
      expect(status.waiver_signed?).to be(true)
    end

    it "carries waiver_version_mismatch through OrderCreator for sign_now, sign_later, and legacy version mismatches" do
      player_type.update!(attendee_info_mode: "none")
      base_params = {
        event_id: event.id,
        buyer_name: "Elena Cruz",
        buyer_email: "elena@example.test",
        terms_accepted: true,
        terms_version: buyer_terms_version,
        expected_total_cents: 0,
        line_items: [{ ticket_type_id: player_type.id, quantity: 1 }]
      }
      base_entry = {
        event_waiver_id: waiver.id,
        version: "2.0",
        ticket_type_id: player_type.id,
        index: 0,
        mode: "sign_now",
        participant_name: "Elena Cruz",
        signed_name: "Elena Cruz",
        is_minor: false
      }

      [
        [base_entry.merge(version: "1.0")],
        [base_entry.slice(:event_waiver_id, :ticket_type_id, :index).merge(mode: "sign_later", version: "1.0", participant_name: "Elena Cruz")],
        [{ event_waiver_id: waiver.id, version: "1.0" }]
      ].each do |acceptances|
        post "/api/v1/orders", params: base_params.merge(checkout_key: SecureRandom.hex(32), waiver_acceptances: acceptances), as: :json
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body).to eq(
          "error" => "You must accept the current version of #{waiver.title}",
          "code" => "waiver_version_mismatch",
          "checkout_recovery_required" => false
        )
      end
    end

    it "classifies missing or blank acceptance version as waiver_validation_failed in shared validator sign_now checkout" do
      player_type.update!(attendee_info_mode: "none")
      base_params = {
        event_id: event.id,
        buyer_name: "Elena Cruz",
        buyer_email: "elena@example.test",
        terms_accepted: true,
        terms_version: buyer_terms_version,
        expected_total_cents: 0,
        line_items: [{ ticket_type_id: player_type.id, quantity: 1 }]
      }
      base_entry = {
        event_waiver_id: waiver.id,
        version: "2.0",
        ticket_type_id: player_type.id,
        index: 0,
        mode: "sign_now",
        participant_name: "Elena Cruz",
        signed_name: "Elena Cruz",
        is_minor: false
      }

      [
        [base_entry.except(:version)],
        [base_entry.merge(version: "")],
        [base_entry.merge(version: "   ")]
      ].each do |acceptances|
        post "/api/v1/orders", params: base_params.merge(checkout_key: SecureRandom.hex(32), waiver_acceptances: acceptances), as: :json
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body).to eq(
          "error" => "You must accept the current version of #{waiver.title}",
          "code" => "waiver_validation_failed",
          "checkout_recovery_required" => false
        )
      end
    end

    it "classifies missing or blank acceptance version as waiver_validation_failed in legacy checkout" do
      player_type.update!(attendee_info_mode: "none")
      base_params = {
        event_id: event.id,
        buyer_name: "Elena Cruz",
        buyer_email: "elena@example.test",
        terms_accepted: true,
        terms_version: buyer_terms_version,
        expected_total_cents: 0,
        line_items: [{ ticket_type_id: player_type.id, quantity: 1 }]
      }

      [
        [{ event_waiver_id: waiver.id }],
        [{ event_waiver_id: waiver.id, version: "" }],
        [{ event_waiver_id: waiver.id, version: "   " }]
      ].each do |acceptances|
        post "/api/v1/orders", params: base_params.merge(checkout_key: SecureRandom.hex(32), waiver_acceptances: acceptances), as: :json
        expect(response).to have_http_status(:unprocessable_content)
        expect(response.parsed_body).to eq(
          "error" => "You must accept the current version of #{waiver.title}",
          "code" => "waiver_validation_failed",
          "checkout_recovery_required" => false
        )
      end
    end

    it "carries SignatureValidator minor age, minor DOB, and incomplete-signature codes through OrderCreator" do
      player_type.update!(attendee_info_mode: "none")
      base_params = {
        event_id: event.id,
        buyer_name: "Elena Cruz",
        buyer_email: "elena@example.test",
        terms_accepted: true,
        terms_version: buyer_terms_version,
        expected_total_cents: 0,
        line_items: [{ ticket_type_id: player_type.id, quantity: 1 }]
      }
      base_entry = {
        event_waiver_id: waiver.id,
        version: "2.0",
        ticket_type_id: player_type.id,
        index: 0,
        mode: "sign_now",
        participant_name: "Elena Cruz",
        signed_name: "Elena Cruz",
        is_minor: false
      }

      waiver.update!(collect_minor_age_mode: "age")
      post "/api/v1/orders", params: base_params.merge(
        waiver_acceptances: [base_entry.merge(
          is_minor: true,
          minor_age: 18,
          guardian_name: "Elena Cruz",
          guardian_relationship: "Mother",
          guardian_signed_name: "Elena Cruz"
        )]
      ), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq(
        "error" => "Enter the minor's age (0 to 17) for #{waiver.title}",
        "code" => "waiver_minor_age_invalid"
      )

      waiver.update!(collect_minor_age_mode: "dob")
      post "/api/v1/orders", params: base_params.merge(
        waiver_acceptances: [base_entry.merge(
          is_minor: true,
          minor_date_of_birth: "2000-01-01",
          guardian_name: "Elena Cruz",
          guardian_relationship: "Mother",
          guardian_signed_name: "Elena Cruz"
        )]
      ), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq(
        "error" => "Date of birth must be under 18 for #{waiver.title}",
        "code" => "waiver_minor_dob_invalid"
      )
      waiver.update!(collect_minor_age_mode: "none")

      post "/api/v1/orders", params: base_params.merge(
        waiver_acceptances: [base_entry.merge(signed_name: "")]
      ), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq(
        "error" => "Type the participant's full name to sign #{waiver.title}",
        "code" => "waiver_validation_failed"
      )
    end

    it "uses waiver_version_mismatch for obsolete checkout waiver IDs and preserves incomplete-form and non-waiver checkout responses" do
      player_type.update!(attendee_info_mode: "none")
      base_params = {
        event_id: event.id,
        buyer_name: "Elena Cruz",
        buyer_email: "elena@example.test",
        terms_accepted: true,
        terms_version: buyer_terms_version,
        expected_total_cents: 0,
        line_items: [{ ticket_type_id: player_type.id, quantity: 1 }]
      }
      base_entry = {
        event_waiver_id: waiver.id,
        version: "2.0",
        ticket_type_id: player_type.id,
        index: 0,
        mode: "sign_now",
        participant_name: "Elena Cruz",
        signed_name: "Elena Cruz",
        is_minor: false
      }

      # Ordinary missing required waiver without obsolete waiver ID or stale snapshot preserves waiver_validation_failed
      post "/api/v1/orders", params: base_params.merge(waiver_acceptances: []), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq(
        "error" => "You must accept the current version of #{waiver.title}",
        "code" => "waiver_validation_failed"
      )

      # Non-waiver CheckoutError payload and status remain unchanged (no added code)
      post "/api/v1/orders", params: base_params.merge(
        checkout_key: SecureRandom.hex(32),
        line_items: [{ ticket_type_id: player_type.id, quantity: 0 }],
        waiver_acceptances: [base_entry]
      ), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq(
        "error" => "Quantity must be greater than 0",
        "checkout_recovery_required" => false
      )
      expect(response.parsed_body).not_to have_key("code")

      # Obsolete waiver ID from replaced/deactivated required waiver set returns waiver_version_mismatch
      replacement = create(:event_waiver,
        event: event,
        title: "Updated Player Liability Waiver",
        version: "3.0",
        body: "Updated terms.",
        required: true,
        active: true,
        ticket_type_ids: [player_type.id])
      waiver.update!(active: false)

      post "/api/v1/orders", params: base_params.merge(
        waiver_acceptances: [base_entry]
      ), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq(
        "error" => "You must accept the current version of #{replacement.title}",
        "code" => "waiver_version_mismatch"
      )

      # Extra obsolete waiver ID alongside valid current waiver returns waiver_version_mismatch
      post "/api/v1/orders", params: base_params.merge(
        waiver_acceptances: [
          base_entry,
          base_entry.merge(event_waiver_id: replacement.id, version: replacement.version)
        ]
      ), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq(
        "error" => "Waiver details do not match the tickets in this order",
        "code" => "waiver_version_mismatch"
      )

      # Unknown/foreign extra waiver ID keeps uncoded mismatch payload (no disclosure)
      other_event = create(:event, :published, organizer_profile: profile, organization: organization)
      other_waiver = create(:event_waiver, event: other_event, title: "Other Event Waiver", version: "1.0", required: true, active: true)
      post "/api/v1/orders", params: base_params.merge(
        waiver_acceptances: [
          base_entry.merge(event_waiver_id: other_waiver.id, version: "1.0"),
          base_entry.merge(event_waiver_id: replacement.id, version: replacement.version)
        ]
      ), as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq(
        "error" => "Waiver details do not match the tickets in this order"
      )
      expect(response.parsed_body).not_to have_key("code")
    end

    it "uses form-load required-waiver set evidence for newly added checkout waivers while preserving incomplete classification and retry recovery" do
      player_type.update!(attendee_info_mode: "none")
      base_params = {
        event_id: event.id,
        buyer_name: "Elena Cruz",
        buyer_email: "elena@example.test",
        terms_accepted: true,
        terms_version: buyer_terms_version,
        expected_total_cents: 0,
        line_items: [{ ticket_type_id: player_type.id, quantity: 1 }]
      }
      base_entry = {
        event_waiver_id: waiver.id,
        version: "2.0",
        ticket_type_id: player_type.id,
        index: 0,
        mode: "sign_now",
        participant_name: "Elena Cruz",
        signed_name: "Elena Cruz",
        is_minor: false
      }

      # 0 required waivers at load ([]) -> newly required waiver added before submit -> waiver_version_mismatch (still rejected)
      expect do
        post "/api/v1/orders", params: base_params.merge(
          checkout_key: SecureRandom.hex(32),
          waiver_acceptances: [],
          required_waiver_ids: []
        ), as: :json
      end.not_to change(Order, :count)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq(
        "error" => "You must accept the current version of #{waiver.title}",
        "code" => "waiver_version_mismatch",
        "checkout_recovery_required" => false
      )

      # Newly required second waiver added after checkout loaded waiver A:
      # buyer submits valid signature for A with form-load set [A] -> waiver_version_mismatch (still rejected)
      added_during_checkout = create(:event_waiver,
        event: event,
        title: "Added Safety Waiver",
        version: "1.0",
        body: "Safety terms.",
        required: true,
        active: true,
        ticket_type_ids: [player_type.id])

      expect do
        post "/api/v1/orders", params: base_params.merge(
          checkout_key: SecureRandom.hex(32),
          waiver_acceptances: [base_entry],
          required_waiver_ids: [waiver.id]
        ), as: :json
      end.not_to change(Order, :count)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq(
        "error" => "You must accept the current version of #{added_during_checkout.title}",
        "code" => "waiver_version_mismatch",
        "checkout_recovery_required" => false
      )

      # Same-revision incomplete current checkout form (buyer loaded [A, B], omitted B) -> waiver_validation_failed
      expect do
        post "/api/v1/orders", params: base_params.merge(
          checkout_key: SecureRandom.hex(32),
          waiver_acceptances: [base_entry],
          required_waiver_ids: [waiver.id, added_during_checkout.id]
        ), as: :json
      end.not_to change(Order, :count)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq(
        "error" => "You must accept the current version of #{added_during_checkout.title}",
        "code" => "waiver_validation_failed",
        "checkout_recovery_required" => false
      )

      # Same-attempt checkout recovery digest is unaffected by optional advisory required_waiver_ids
      retry_key = SecureRandom.hex(32)
      complete_acceptances = [
        base_entry,
        base_entry.merge(event_waiver_id: added_during_checkout.id, version: added_during_checkout.version)
      ]
      post "/api/v1/orders", params: base_params.merge(
        checkout_key: retry_key,
        waiver_acceptances: complete_acceptances,
        required_waiver_ids: [waiver.id, added_during_checkout.id]
      ), as: :json
      expect(response).to have_http_status(:created)
      first_order_id = response.parsed_body.fetch("id")

      post "/api/v1/orders", params: base_params.merge(
        checkout_key: retry_key,
        waiver_acceptances: complete_acceptances
      ), as: :json
      expect(response).to have_http_status(:created)
      expect(response.parsed_body.fetch("id")).to eq(first_order_id)
    end
  end

  describe "waiver links unavailable" do
    it "refuses a waiver checkout before any order or charge when sign-later links could not be created" do
      allow(WaiverSigningLink).to receive(:configured?).and_return(false)

      expect do
        post "/api/v1/orders", params: {
          event_id: event.id, buyer_name: "Juan Cruz", buyer_email: "juan@example.test",
          terms_accepted: true, terms_version: buyer_terms_version, expected_total_cents: 0,
          line_items: [{ ticket_type_id: player_type.id, quantity: 1 }],
          attendee_assignments: [{ ticket_type_id: player_type.id, index: 0, attendee_name: "Juan Cruz",
            attendee_email: "juan@example.test" }],
          waiver_acceptances: [{ event_waiver_id: waiver.id, version: "2.0", ticket_type_id: player_type.id, index: 0,
            mode: "sign_later", participant_name: "Juan Cruz", participant_email: "juan@example.test" }]
        }, as: :json
      end.not_to change(Order, :count)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body["error"]).to include("Waivers for this event are temporarily unavailable")
    end
  end

  describe "guardian step and minimal minor data" do
    it "records guardian details without storing age or DOB when collect_minor_age_mode is none" do
      player_type.update!(attendee_info_mode: "none")
      post "/api/v1/orders", params: {
        event_id: event.id,
        buyer_name: "Elena Cruz",
        buyer_email: "elena@example.test",
        terms_accepted: true,
        terms_version: buyer_terms_version,
        expected_total_cents: 0,
        line_items: [{ ticket_type_id: player_type.id, quantity: 1 }],
        waiver_acceptances: [
          {
            event_waiver_id: waiver.id,
            version: "2.0",
            ticket_type_id: player_type.id,
            index: 0,
            mode: "sign_now",
            participant_name: "Junior Cruz",
            is_minor: true,
            minor_age: 15,
            minor_date_of_birth: "2011-05-10",
            guardian_name: "Elena Cruz",
            guardian_relationship: "Mother",
            guardian_signed_name: "Elena Cruz"
          }
        ]
      }, as: :json

      expect(response).to have_http_status(:created)
      acceptance = Order.find(response.parsed_body.fetch("id")).waiver_acceptances.sole
      expect(acceptance).to have_attributes(
        is_minor: true,
        guardian_name: "Elena Cruz",
        guardian_signed_name: "Elena Cruz",
        guardian_relationship: "Mother",
        minor_age: nil,
        minor_date_of_birth: nil
      )
      expect(Waivers::TicketStatus.for(acceptance.ticket).status).to eq("guardian_signed")
    end

    it "enforces minor DOB when collect_minor_age_mode is dob and rejects adults" do
      waiver.update!(collect_minor_age_mode: "dob")
      player_type.update!(attendee_info_mode: "none")

      post "/api/v1/orders", params: {
        event_id: event.id,
        buyer_name: "Elena Cruz",
        buyer_email: "elena@example.test",
        terms_accepted: true,
        terms_version: buyer_terms_version,
        expected_total_cents: 0,
        line_items: [{ ticket_type_id: player_type.id, quantity: 1 }],
        waiver_acceptances: [
          {
            event_waiver_id: waiver.id,
            version: "2.0",
            ticket_type_id: player_type.id,
            index: 0,
            mode: "sign_now",
            participant_name: "Adult Person",
            is_minor: true,
            minor_date_of_birth: "2000-01-01",
            guardian_name: "Elena Cruz",
            guardian_relationship: "Parent",
            guardian_signed_name: "Elena Cruz"
          }
        ]
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to match(/under 18/i)

      post "/api/v1/orders", params: {
        event_id: event.id,
        buyer_name: "Elena Cruz",
        buyer_email: "elena@example.test",
        terms_accepted: true,
        terms_version: buyer_terms_version,
        expected_total_cents: 0,
        line_items: [{ ticket_type_id: player_type.id, quantity: 1 }],
        waiver_acceptances: [
          {
            event_waiver_id: waiver.id,
            version: "2.0",
            ticket_type_id: player_type.id,
            index: 0,
            mode: "sign_now",
            participant_name: "Junior Cruz",
            is_minor: true,
            minor_date_of_birth: 15.years.ago.to_date.iso8601,
            guardian_name: "Elena Cruz",
            guardian_relationship: "Parent",
            guardian_signed_name: "Elena Cruz"
          }
        ]
      }, as: :json
      expect(response).to have_http_status(:created)
      acceptance = Order.find(response.parsed_body.fetch("id")).waiver_acceptances.sole
      expect(acceptance.minor_date_of_birth).to eq(15.years.ago.to_date)
    end
  end

  describe "public sign-later link lookup, signing and rate limiting" do
    let(:order) { create(:order, event: event, buyer_name: "Buyer", buyer_email: "buyer@example.test") }
    let(:ticket) { create(:ticket, event: event, order: order, ticket_type: player_type, attendee_name: "Alex Borja", attendee_email: "alex@example.test") }
    let(:link) { Waivers::SigningLinks.issue!(ticket: ticket, send_email: false)[:link] }

    it "allows lookup and signing without an account, marks link used, and stores IP and UA" do
      post "/api/v1/waiver_signing_links/lookup", params: { token: link.raw_token }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("status" => "pending", "all_signed" => false)
      expect(response.parsed_body.dig("waivers", 0, "body")).to eq(waiver.body)

      post "/api/v1/waiver_signing_links/sign", params: {
        token: link.raw_token,
        waivers: [{
          event_waiver_id: waiver.id,
          version: "2.0",
          participant_name: "Alex Borja",
          signed_name: "Alex Borja",
          is_minor: false
        }]
      }, headers: { "User-Agent" => "MobileSafari/390" }, as: :json

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("status" => "signed", "all_signed" => true)
      expect(link.reload.used_at).to be_present
      acceptance = ticket.waiver_acceptances.sole
      expect(acceptance).to have_attributes(
        signing_method: "sign_later_link",
        participant_name: "Alex Borja",
        signed_name: "Alex Borja",
        user_agent: "MobileSafari/390",
        content_digest: waiver.content_digest
      )
      expect(acceptance.ip_address).to be_present
    end

    it "rate limits repeated sign-later lookups via Rack::Attack" do
      Rack::Attack.enabled = true
      Rack::Attack.reset!
      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("RACK_ATTACK_WAIVER_SIGN_PER_IP_10M").and_return("2")

      2.times do
        post "/api/v1/waiver_signing_links/lookup", params: { token: "nonexistent" }, as: :json
        expect(response).to have_http_status(:not_found)
      end

      post "/api/v1/waiver_signing_links/lookup", params: { token: "nonexistent" }, as: :json
      expect(response).to have_http_status(:too_many_requests)
    ensure
      Rack::Attack.reset!
    end

    it "returns stable additive error codes while preserving status and English detail for actionable failures" do
      valid_waiver_entry = {
        event_waiver_id: waiver.id,
        version: "2.0",
        participant_name: "Alex Borja",
        signed_name: "Alex Borja",
        is_minor: false
      }

      # Unknown token on lookup and sign (no existence disclosure)
      post "/api/v1/waiver_signing_links/lookup", params: { token: "nonexistent" }, as: :json
      expect(response).to have_http_status(:not_found)
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(response.parsed_body).to eq(
        "error" => "This waiver link is invalid or no longer available",
        "code" => "waiver_link_not_found"
      )

      post "/api/v1/waiver_signing_links/sign", params: { token: "nonexistent", waivers: [valid_waiver_entry] }, as: :json
      expect(response).to have_http_status(:not_found)
      expect(response.parsed_body).to eq(
        "error" => "This waiver link is invalid or no longer available",
        "code" => "waiver_link_not_found"
      )

      # Version mismatch (provided stale version -> refresh)
      post "/api/v1/waiver_signing_links/sign", params: {
        token: link.raw_token,
        waivers: [valid_waiver_entry.merge(version: "1.0")]
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to eq(
        "error" => "You must accept the current version of #{waiver.title}",
        "code" => "waiver_version_mismatch"
      )

      # Missing or blank version is incomplete validation (still rejected), not refresh
      [
        valid_waiver_entry.except(:version),
        valid_waiver_entry.merge(version: ""),
        valid_waiver_entry.merge(version: "   ")
      ].each do |entry_without_version|
        post "/api/v1/waiver_signing_links/sign", params: {
          token: link.raw_token,
          waivers: [entry_without_version]
        }, as: :json
        expect(response).to have_http_status(:unprocessable_entity)
        expect(response.parsed_body).to eq(
          "error" => "You must accept the current version of #{waiver.title}",
          "code" => "waiver_validation_failed"
        )
      end

      # Invalid minor age and DOB
      waiver.update!(collect_minor_age_mode: "age")
      post "/api/v1/waiver_signing_links/sign", params: {
        token: link.raw_token,
        waivers: [{
          event_waiver_id: waiver.id,
          version: "2.0",
          participant_name: "Junior Borja",
          is_minor: true,
          minor_age: 18,
          guardian_name: "Elena Borja",
          guardian_relationship: "Mother",
          guardian_signed_name: "Elena Borja"
        }]
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("waiver_minor_age_invalid")
      expect(response.parsed_body["error"]).to eq("Enter the minor's age (0 to 17) for #{waiver.title}")

      waiver.update!(collect_minor_age_mode: "dob")
      post "/api/v1/waiver_signing_links/sign", params: {
        token: link.raw_token,
        waivers: [{
          event_waiver_id: waiver.id,
          version: "2.0",
          participant_name: "Adult Borja",
          is_minor: true,
          minor_date_of_birth: "2000-01-01",
          guardian_name: "Elena Borja",
          guardian_relationship: "Mother",
          guardian_signed_name: "Elena Borja"
        }]
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("waiver_minor_dob_invalid")
      expect(response.parsed_body["error"]).to eq("Date of birth must be under 18 for #{waiver.title}")

      waiver.update!(collect_minor_age_mode: "none")

      # Generic validation failure (missing signature)
      post "/api/v1/waiver_signing_links/sign", params: {
        token: link.raw_token,
        waivers: [valid_waiver_entry.merge(signed_name: "")]
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("waiver_validation_failed")
      expect(response.parsed_body["error"]).to eq("Type the participant's full name to sign #{waiver.title}")

      # Concurrent pass update during signing
      allow(Waivers::SignViaLink).to receive(:with_signing_lock).and_raise(Passes::Locking::LockSetChanged)
      post "/api/v1/waiver_signing_links/sign", params: {
        token: link.raw_token,
        waivers: [valid_waiver_entry]
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to eq(
        "error" => "This pass was updated while signing. Please try again.",
        "code" => "waiver_pass_updated"
      )
      allow(Waivers::SignViaLink).to receive(:with_signing_lock).and_call_original

      # Expired link
      expired_ticket = create(:ticket, event: event, order: order, ticket_type: player_type, attendee_name: "Expired Player")
      expired_link = Waivers::SigningLinks.issue!(ticket: expired_ticket, send_email: false)[:link]
      expired_link.update!(expires_at: 1.hour.ago)
      post "/api/v1/waiver_signing_links/sign", params: {
        token: expired_link.raw_token,
        waivers: [valid_waiver_entry]
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to eq(
        "error" => "This waiver link has expired. Contact the event organizer for a new link.",
        "code" => "waiver_expired"
      )

      # Revoked link
      revoked_ticket = create(:ticket, event: event, order: order, ticket_type: player_type, attendee_name: "Revoked Player")
      revoked_link = Waivers::SigningLinks.issue!(ticket: revoked_ticket, send_email: false)[:link]
      revoked_link.revoke!
      post "/api/v1/waiver_signing_links/sign", params: {
        token: revoked_link.raw_token,
        waivers: [valid_waiver_entry]
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to eq(
        "error" => "This waiver link is no longer valid",
        "code" => "waiver_revoked"
      )

      # Cancelled ticket
      cancelled_ticket = create(:ticket, event: event, order: order, ticket_type: player_type, attendee_name: "Cancelled Player")
      cancelled_link = Waivers::SigningLinks.issue!(ticket: cancelled_ticket, send_email: false)[:link]
      cancelled_ticket.update!(status: :cancelled)
      post "/api/v1/waiver_signing_links/sign", params: {
        token: cancelled_link.raw_token,
        waivers: [valid_waiver_entry]
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to eq(
        "error" => "This ticket has been cancelled and no longer needs a waiver",
        "code" => "waiver_cancelled"
      )

      # Already signed (second submit on same link)
      post "/api/v1/waiver_signing_links/sign", params: {
        token: link.raw_token,
        waivers: [valid_waiver_entry]
      }, as: :json
      expect(response).to have_http_status(:ok)

      post "/api/v1/waiver_signing_links/sign", params: {
        token: link.raw_token,
        waivers: [valid_waiver_entry]
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body).to eq(
        "error" => "This waiver has already been signed",
        "code" => "waiver_already_signed"
      )

      # Concurrent unique-constraint collision via ActiveRecord::RecordInvalid (:taken)
      raced_ticket = create(:ticket, event: event, order: order, ticket_type: player_type, attendee_name: "Raced Player")
      raced_link = Waivers::SigningLinks.issue!(ticket: raced_ticket, send_email: false)[:link]
      duplicate_record = WaiverAcceptance.new(event_waiver: waiver)
      duplicate_record.errors.add(:event_waiver_id, :taken)
      allow_any_instance_of(ActiveRecord::Associations::CollectionProxy)
        .to receive(:create!).and_raise(ActiveRecord::RecordInvalid.new(duplicate_record))

      post "/api/v1/waiver_signing_links/sign", params: {
        token: raced_link.raw_token,
        waivers: [valid_waiver_entry]
      }, as: :json
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["code"]).to eq("waiver_already_signed")
      expect(response.parsed_body["error"]).to be_present
      expect(raced_link.reload.used_at).to be_nil
    end

    it "rescues ActiveRecord::RecordNotUnique on persistence collision with waiver_already_signed without marking the link used" do
      unique_raced_ticket = create(:ticket, event: event, order: order, ticket_type: player_type, attendee_name: "Unique Raced Player")
      unique_raced_link = Waivers::SigningLinks.issue!(ticket: unique_raced_ticket, send_email: false)[:link]
      allow_any_instance_of(ActiveRecord::Associations::CollectionProxy)
        .to receive(:create!).and_raise(ActiveRecord::RecordNotUnique.new("duplicate key value violates unique constraint"))

      post "/api/v1/waiver_signing_links/sign", params: {
        token: unique_raced_link.raw_token,
        waivers: [{
          event_waiver_id: waiver.id,
          version: "2.0",
          participant_name: "Alex Borja",
          signed_name: "Alex Borja",
          is_minor: false
        }]
      }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq(
        "error" => "This waiver has already been signed",
        "code" => "waiver_already_signed"
      )
      expect(unique_raced_link.reload.used_at).to be_nil
    end

    it "classifies stale vs incomplete link submissions from form-load required-waiver set evidence while remaining backward compatible" do
      valid_entry = {
        event_waiver_id: waiver.id,
        version: waiver.version,
        participant_name: "Alex Borja",
        signed_name: "Alex Borja",
        is_minor: false
      }

      # Link created first; organizer adds/updates a second required waiver BEFORE the participant opens the link.
      incomplete_ticket = create(:ticket, event: event, order: order, ticket_type: player_type, attendee_name: "Incomplete Player")
      incomplete_link = Waivers::SigningLinks.issue!(ticket: incomplete_ticket, send_email: false)[:link]
      existing_second = create(:event_waiver,
        event: event,
        title: "Code of Conduct",
        version: "2.1",
        body: "Follow event rules.",
        required: true,
        active: true,
        ticket_type_ids: [player_type.id])
      existing_second.update_columns(updated_at: incomplete_link.created_at + 30.seconds)

      # Lookup returns both required waivers; form-load required set is [waiver.id, existing_second.id].
      post "/api/v1/waiver_signing_links/lookup", params: { token: incomplete_link.raw_token }, as: :json
      expect(response).to have_http_status(:ok)
      loaded_required_ids = response.parsed_body.fetch("waivers").select { |w| w["required"] }.map { |w| w["id"] }
      expect(loaded_required_ids).to contain_exactly(waiver.id, existing_second.id)

      # Incomplete current form omitting existing_second stays waiver_validation_failed even though updated_at > link.created_at
      expect do
        post "/api/v1/waiver_signing_links/sign", params: {
          token: incomplete_link.raw_token,
          waivers: [valid_entry],
          required_waiver_ids: loaded_required_ids
        }, as: :json
      end.not_to change(WaiverAcceptance, :count)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq(
        "error" => "You must sign #{existing_second.title} before continuing",
        "code" => "waiver_validation_failed"
      )
      expect(incomplete_link.reload.used_at).to be_nil

      # Pre-existing link client (no required_waiver_ids sent): omitting required waiver stays waiver_validation_failed
      post "/api/v1/waiver_signing_links/sign", params: {
        token: incomplete_link.raw_token,
        waivers: [valid_entry]
      }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq(
        "error" => "You must sign #{existing_second.title} before continuing",
        "code" => "waiver_validation_failed"
      )

      # Malformed required_waiver_ids is ignored safely -> falls back to waiver_validation_failed
      post "/api/v1/waiver_signing_links/sign", params: {
        token: incomplete_link.raw_token,
        waivers: [valid_entry],
        required_waiver_ids: ["not-an-id"]
      }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq(
        "error" => "You must sign #{existing_second.title} before continuing",
        "code" => "waiver_validation_failed"
      )

      # Unknown or cross-event waiver ID preserves waiver_validation_failed without disclosing other events
      other_event = create(:event, :published, organizer_profile: profile, organization: organization)
      other_waiver = create(:event_waiver, event: other_event, title: "Other Event Waiver", version: "1.0", required: true, active: true)
      post "/api/v1/waiver_signing_links/sign", params: {
        token: incomplete_link.raw_token,
        waivers: [valid_entry.merge(event_waiver_id: other_waiver.id)],
        required_waiver_ids: loaded_required_ids
      }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq(
        "error" => "Waiver not found for this ticket",
        "code" => "waiver_validation_failed"
      )

      # Newly required waiver added AFTER form load (even with an older timestamp):
      # submitting the form-load set [waiver, existing_second] classifies as waiver_version_mismatch and rejects cleanly
      added_after_load = create(:event_waiver,
        event: event,
        title: "Medical Release",
        version: "2.2",
        body: "Emergency medical consent.",
        required: true,
        active: true,
        ticket_type_ids: [player_type.id])
      added_after_load.update_columns(created_at: incomplete_link.created_at - 60.seconds, updated_at: incomplete_link.created_at - 60.seconds)

      expect do
        post "/api/v1/waiver_signing_links/sign", params: {
          token: incomplete_link.raw_token,
          waivers: [
            valid_entry,
            valid_entry.merge(event_waiver_id: existing_second.id, version: existing_second.version)
          ],
          required_waiver_ids: loaded_required_ids
        }, as: :json
      end.not_to change(WaiverAcceptance, :count)
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq(
        "error" => "You must sign #{added_after_load.title} before continuing",
        "code" => "waiver_version_mismatch"
      )
      expect(incomplete_link.reload.used_at).to be_nil

      # Zero required waivers at form load (required_waiver_ids: []) -> newly required waiver -> waiver_version_mismatch
      post "/api/v1/waiver_signing_links/sign", params: {
        token: incomplete_link.raw_token,
        waivers: [valid_entry],
        required_waiver_ids: []
      }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq(
        "error" => "You must sign #{existing_second.title} before continuing",
        "code" => "waiver_version_mismatch"
      )

      # Pre-existing link client without required_waiver_ids still succeeds when all current required waivers are signed
      legacy_ticket = create(:ticket, event: event, order: order, ticket_type: player_type, attendee_name: "Legacy Client Player")
      legacy_link = Waivers::SigningLinks.issue!(ticket: legacy_ticket, send_email: false)[:link]
      post "/api/v1/waiver_signing_links/sign", params: {
        token: legacy_link.raw_token,
        waivers: [
          valid_entry,
          valid_entry.merge(event_waiver_id: existing_second.id, version: existing_second.version),
          valid_entry.merge(event_waiver_id: added_after_load.id, version: added_after_load.version)
        ]
      }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("status" => "signed", "all_signed" => true)
      expect(legacy_link.reload.used_at).to be_present

      # Deactivated/obsolete waiver ID belonging to this event establishes staleness -> waiver_version_mismatch
      waiver.update!(active: false)
      post "/api/v1/waiver_signing_links/sign", params: {
        token: incomplete_link.raw_token,
        waivers: [valid_entry]
      }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to eq(
        "error" => "Waiver not found for this ticket",
        "code" => "waiver_version_mismatch"
      )
    end
  end

  describe "reminder job (72h and 24h, idempotent)" do
    it "sends 72h and 24h reminders once per unsigned ticket and skips signed tickets" do
      order = create(:order, event: event, buyer_email: "buyer@example.test")
      unsigned_ticket = create(:ticket, event: event, order: order, ticket_type: player_type, attendee_name: "Unsigned Player", attendee_email: "unsigned@example.test")
      signed_ticket = create(:ticket, event: event, order: order, ticket_type: player_type, attendee_name: "Signed Player", attendee_email: "signed@example.test")
      order.waiver_acceptances.create!(
        ticket: signed_ticket, event_waiver: waiver, version: waiver.version, content_digest: waiver.content_digest,
        participant_name: "Signed Player", signed_name: "Signed Player", signing_method: "checkout", accepted_at: Time.current
      )

      at_72h = event.starts_at - 50.hours
      first_72 = SendWaiverRemindersJob.perform_now(at: at_72h)
      expect(first_72).to eq({ reminder_72h: 1, reminder_24h: 0 })
      expect(MessageDelivery.where(ticket: unsigned_ticket, template: "waiver_reminder").count).to eq(1)
      expect(MessageDelivery.where(ticket: signed_ticket, template: "waiver_reminder").count).to eq(0)

      # Idempotent re-run in the same 72h window
      second_72 = SendWaiverRemindersJob.perform_now(at: at_72h + 1.hour)
      expect(second_72).to eq({ reminder_72h: 0, reminder_24h: 0 })

      # 24h window sends the 24h reminder once
      at_24h = event.starts_at - 12.hours
      first_24 = SendWaiverRemindersJob.perform_now(at: at_24h)
      expect(first_24).to eq({ reminder_72h: 0, reminder_24h: 1 })
      expect(MessageDelivery.where(ticket: unsigned_ticket, template: "waiver_reminder").count).to eq(2)

      second_24 = SendWaiverRemindersJob.perform_now(at: at_24h + 1.hour)
      expect(second_24).to eq({ reminder_72h: 0, reminder_24h: 0 })
    end

    it "skips email-less walk-in placeholder orders without failing reminders for real recipients" do
      walkin_order = create(:order, event: event, source: "box_office", payment_method: "door_cash",
        buyer_name: "Walk-in", buyer_email: "walkin-abc123@boxoffice.local")
      walkin_ticket = create(:ticket, event: event, order: walkin_order, ticket_type: player_type,
        attendee_name: "Walk-in", attendee_email: walkin_order.buyer_email)

      real_order = create(:order, event: event, buyer_email: "buyer@example.test")
      real_ticket = create(:ticket, event: event, order: real_order, ticket_type: player_type,
        attendee_name: "Real Player", attendee_email: "real-player@example.test")

      at_72h = event.starts_at - 50.hours
      counts = SendWaiverRemindersJob.perform_now(at: at_72h)
      expect(counts).to eq({ reminder_72h: 1, reminder_24h: 0 })
      expect(walkin_ticket.waiver_signing_links).to be_empty
      expect(MessageDelivery.where(ticket: walkin_ticket, template: "waiver_reminder")).to be_empty
      expect(MessageDelivery.where(ticket: real_ticket, template: "waiver_reminder").count).to eq(1)
    end
  end

  describe "organizer view, resend, CSV export, per-participant PDF, and legacy compatibility" do
    let!(:order) { create(:order, event: event, buyer_name: "Buyer", buyer_email: "buyer@example.test") }
    let!(:legacy_order) { create(:order, event: event, buyer_name: "Legacy Buyer", buyer_email: "legacy@example.test") }
    let!(:signed_ticket) { create(:ticket, event: event, order: order, ticket_type: player_type, attendee_name: "Signed Adult", attendee_email: "adult@example.test") }
    let!(:minor_ticket) { create(:ticket, event: event, order: order, ticket_type: player_type, attendee_name: "Minor Player", attendee_email: "parent@example.test") }
    let!(:pending_ticket) { create(:ticket, event: event, order: order, ticket_type: player_type, attendee_name: "Pending Player", attendee_email: "pending@example.test") }
    let!(:legacy_ticket) { create(:ticket, event: event, order: legacy_order, ticket_type: player_type, attendee_name: "Legacy Player", attendee_email: "legacy@example.test") }

    let!(:adult_acceptance) do
      order.waiver_acceptances.create!(
        ticket: signed_ticket, event_waiver: waiver, version: waiver.version, content_digest: waiver.content_digest,
        participant_name: "Signed Adult", signed_name: "Signed Adult", signing_method: "checkout",
        ip_address: "203.0.113.10", user_agent: "TestUA/1", accepted_at: Time.current
      )
    end
    let!(:guardian_acceptance) do
      order.waiver_acceptances.create!(
        ticket: minor_ticket, event_waiver: waiver, version: waiver.version, content_digest: waiver.content_digest,
        participant_name: "Minor Player", signed_name: "Parent Guardian", is_minor: true,
        guardian_name: "Parent Guardian", guardian_signed_name: "Parent Guardian", guardian_relationship: "Father",
        signing_method: "sign_later_link", ip_address: "203.0.113.11", user_agent: "TestUA/2", accepted_at: Time.current
      )
    end
    let!(:legacy_acceptance) do
      legacy_order.waiver_acceptances.create!(
        event_waiver: waiver, version: waiver.version, content_digest: waiver.content_digest,
        signing_method: "legacy_order", accepted_at: 1.day.ago
      )
    end

    it "shows waiver statuses in the attendee list including legacy order acceptances" do
      get "/api/v1/organizer/events/#{event.id}/attendees", headers: owner_headers
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["has_waivers"]).to be(true)

      rows = response.parsed_body.fetch("attendees").index_by { |r| r["id"] }
      expect(rows[signed_ticket.id]["waiver_status"]).to eq("signed")
      expect(rows[signed_ticket.id]["waiver_acceptance_ids"]).to eq([adult_acceptance.id])
      expect(rows[minor_ticket.id]["waiver_status"]).to eq("guardian_signed")
      expect(rows[pending_ticket.id]["waiver_status"]).to eq("pending")
      expect(rows[legacy_ticket.id]["waiver_status"]).to eq("signed")
    end

    it "resends a sign-later link from the attendee view and enforces cooldown" do
      post "/api/v1/organizer/events/#{event.id}/attendees/#{pending_ticket.id}/resend_waiver", headers: owner_headers
      expect(response).to have_http_status(:accepted)
      expect(response.parsed_body["recipient"]).to eq("pending@example.test")
      expect(AuditLog.where(action: "waiver.link_resent")).to exist

      post "/api/v1/organizer/events/#{event.id}/attendees/#{pending_ticket.id}/resend_waiver", headers: owner_headers
      expect(response).to have_http_status(:too_many_requests)
    end

    it "exports all acceptances as CSV and generates a signed PDF per participant" do
      get "/api/v1/organizer/events/#{event.id}/waiver_acceptances/export", headers: owner_headers
      expect(response).to have_http_status(:ok)
      expect(response.content_type).to include("text/csv")
      expect(response.body).to include("Signed Adult")
      expect(response.body).to include("Parent Guardian")
      expect(response.body).to include("Legacy order")
      expect(AuditLog.where(action: "waiver.acceptances_exported")).to exist

      get "/api/v1/organizer/events/#{event.id}/waiver_acceptances/#{guardian_acceptance.id}/pdf", headers: owner_headers
      expect(response).to have_http_status(:ok)
      expect(response.content_type).to include("application/pdf")
      expect(response.body).to start_with("%PDF-")
      expect(AuditLog.where(action: "waiver.acceptance_pdf_downloaded")).to exist
    end

    it "blocks finance-only members from exporting waivers or viewing waiver PDFs" do
      finance_user = create(:user)
      create(:organization_membership, organization: organization, user: finance_user, role: :finance)
      finance_headers = auth_headers(finance_user).merge("X-Organization-Id" => organization.id.to_s)

      get "/api/v1/organizer/events/#{event.id}/waiver_acceptances/export", headers: finance_headers
      expect(response).to have_http_status(:forbidden)

      get "/api/v1/organizer/events/#{event.id}/waiver_acceptances/#{adult_acceptance.id}/pdf", headers: finance_headers
      expect(response).to have_http_status(:forbidden)
    end
  end
end
