# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Waivers v2 round-2 hardening", type: :request, post_rollout_scan_access: true do
  include ActiveSupport::Testing::TimeHelpers

  let(:profile) { create(:organizer_profile) }
  let(:organization) { profile.organization }
  let(:owner) { profile.user }
  let(:owner_headers) { auth_headers(owner).merge("X-Organization-Id" => organization.id.to_s) }
  let(:buyer_terms_version) { PolicyRegistry.buyer_terms[:version] }

  def headers_for_role(role, event:)
    user = create(:user)
    case role
    when :event_manager
      create(:organization_membership, organization: organization, user: user, role: :scanner)
      create(:event_staff_assignment, organization: organization, event: event, user: user, role: :manager)
    when :box_office, :scanner
      create(:organization_membership, organization: organization, user: user, role: role)
      create(:event_staff_assignment, organization: organization, event: event, user: user, role: role)
    else
      create(:organization_membership, organization: organization, user: user, role: role)
    end
    auth_headers(user).merge("X-Organization-Id" => organization.id.to_s)
  end

  describe "Item 1: legacy order-level waiver payload never invents signatures" do
    it "creates 0 signed acceptances and 3 pending sign-later links for 3 tickets" do
      event = create(:event, :published, organizer_profile: profile, organization: organization, starts_at: 5.days.from_now)
      player_type = create(:ticket_type, event: event, name: "Player", price_cents: 0, quantity_available: 20, attendee_info_mode: "none")
      waiver = create(:event_waiver, event: event, title: "Player Waiver", version: "2.0", required: true, active: true)

      post "/api/v1/orders", params: {
        event_id: event.id,
        buyer_name: "Coach Ben",
        buyer_email: "coach@example.test",
        terms_accepted: true,
        terms_version: buyer_terms_version,
        expected_total_cents: 0,
        line_items: [{ ticket_type_id: player_type.id, quantity: 3 }],
        waiver_acceptances: [{ event_waiver_id: waiver.id, version: "2.0" }]
      }, as: :json

      expect(response).to have_http_status(:created), response.body
      order = Order.find(response.parsed_body.fetch("id"))
      expect(order.tickets.count).to eq(3)
      expect(order.waiver_acceptances.count).to eq(0)
      expect(order.waiver_signing_links.active_links.count).to eq(3)
      order.tickets.each do |ticket|
        status = Waivers::TicketStatus.for(ticket, include_active_link: true)
        expect(status.status).to eq("pending")
        expect(status.waiver_signed?).to be(false)
        expect(status.active_link.recipient_email).to eq("coach@example.test")
      end
    end
  end

  describe "Item 2: 3-night pass with required night waiver uses parent pass signing everywhere" do
    let!(:pass_event) { create(:event, :published, organizer_profile: profile, organization: organization, title: "3-Night Tournament Pass", starts_at: 20.hours.from_now, ends_at: 4.days.from_now) }
    let!(:nights) do
      [
        create(:event, :published, organizer_profile: profile, organization: organization, title: "Night 1", starts_at: 20.hours.from_now, ends_at: 24.hours.from_now),
        create(:event, :published, organizer_profile: profile, organization: organization, title: "Night 2", starts_at: 44.hours.from_now, ends_at: 48.hours.from_now),
        create(:event, :published, organizer_profile: profile, organization: organization, title: "Night 3", starts_at: 68.hours.from_now, ends_at: 72.hours.from_now)
      ]
    end
    let!(:pass_type) do
      tt = create(:ticket_type, event: pass_event, name: "All-Access Player Pass", price_cents: 0, quantity_available: 20, is_pass: true)
      nights.each { |night| TicketTypeIncludedEvent.create!(ticket_type: tt, included_event: night) }
      tt
    end
    let!(:night_waivers) do
      nights.map.with_index(1) do |night, idx|
        create(:event_waiver, event: night, title: "Night #{idx} Liability Waiver", version: "1.0", required: true, active: true)
      end
    end

    it "shows pending on every night before signing, clears every night after signing once on the parent link, and sends one reminder series" do
      order = Commerce::OrderCreator.call(
        event: pass_event,
        line_items: [{ ticket_type_id: pass_type.id, quantity: 1 }],
        buyer_name: "Pass Player",
        buyer_email: "pass-player@example.test",
        payment_required: false
      ).order

      parent_ticket = order.tickets.find_by!(parent_ticket_id: nil)
      child_tickets = order.tickets.where(parent_ticket_id: parent_ticket.id).index_by(&:event_id)
      expect(child_tickets.size).to eq(3)

      # One signing link issued on the parent pass ticket (not on child nights)
      expect(WaiverSigningLink.where(order: order).count).to eq(1)
      parent_link = parent_ticket.waiver_signing_links.sole

      # Before signing: manifest and online scan preview both show pending/verification_required for EVERY night
      devices = nights.map { |night| create(:scanner_device, event: night, organization: organization, user: owner) }
      v1_digests = {}
      nights.each_with_index do |night, idx|
        device = devices[idx]
        child = child_tickets.fetch(night.id)
        get "/api/v1/organizer/events/#{night.id}/scanner_devices/#{device.id}/manifest", headers: owner_headers
        expect(response).to have_http_status(:ok)
        manifest = response.parsed_body
        v1_digests[night.id] = manifest.fetch("digest")
        entry = manifest.dig("payload", "tickets").find { |t| t["ticket_id"] == child.id }
        expect(entry["waiver_signed"]).to be(false)

        post "/api/v1/organizer/events/#{night.id}/scanner_devices/#{device.id}/scan",
          params: {
            ticket_id: child.id,
            credential_hash: Digest::SHA256.hexdigest(child.scan_credential),
            manifest_version: manifest.dig("payload", "version")
          },
          headers: owner_headers,
          as: :json
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body["status"]).to eq("verification_required")
        expect(response.parsed_body.dig("ticket", "waiver_signed")).to be(false)
      end

      # Exactly ONE reminder series sent across all 3 nights (not 3 separate reminders)
      reminder_result = SendWaiverRemindersJob.perform_now(at: Time.current)
      expect(reminder_result.values.sum).to eq(1)
      expect(MessageDelivery.where(template: "waiver_reminder", order: order).count).to eq(1)

      # Re-running immediately sends 0 more
      expect(SendWaiverRemindersJob.perform_now(at: Time.current)).to eq(reminder_72h: 0, reminder_24h: 0)

      # Sign ONCE via the parent pass ticket's link covering all night waivers
      post "/api/v1/waiver_signing_links/lookup", params: { token: parent_link.raw_token }, as: :json
      expect(response).to have_http_status(:ok)
      lookup_waiver_ids = response.parsed_body.fetch("waivers").map { |w| w["id"] }
      expect(lookup_waiver_ids).to match_array(night_waivers.map(&:id))

      post "/api/v1/waiver_signing_links/sign", params: {
        token: parent_link.raw_token,
        waivers: night_waivers.map { |w|
          { event_waiver_id: w.id, version: w.version, participant_name: "Pass Player", signed_name: "Pass Player" }
        }
      }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["all_signed"]).to be(true)

      # Acceptances live on the parent pass ticket and carry link audit trail (Item 11)
      expect(parent_ticket.waiver_acceptances.count).to eq(3)
      parent_ticket.waiver_acceptances.each do |acc|
        expect(acc.waiver_signing_link_id).to eq(parent_link.id)
        expect(acc.signing_link_recipient_email).to eq("pass-player@example.test")
      end

      # After signing: refreshed manifest AND online scan show signed/ready for EVERY night!
      nights.each_with_index do |night, idx|
        device = devices[idx]
        child = child_tickets.fetch(night.id)
        get "/api/v1/organizer/events/#{night.id}/scanner_devices/#{device.id}/manifest",
          params: { background: "1", known_digest: v1_digests.fetch(night.id) },
          headers: owner_headers
        expect(response).to have_http_status(:ok)
        manifest = response.parsed_body
        expect(manifest["unchanged"]).not_to be(true)
        entry = manifest.dig("payload", "tickets").find { |t| t["ticket_id"] == child.id }
        expect(entry["waiver_signed"]).to be(true)

        post "/api/v1/organizer/events/#{night.id}/scanner_devices/#{device.id}/scan",
          params: {
            ticket_id: child.id,
            credential_hash: Digest::SHA256.hexdigest(child.scan_credential),
            manifest_version: manifest.dig("payload", "version")
          },
          headers: owner_headers,
          as: :json
        expect(response).to have_http_status(:ok)
        expect(response.parsed_body["status"]).to eq("ready")
        expect(response.parsed_body.dig("ticket", "waiver_signed")).to be(true)
      end
    end
  end

  describe "Item 3: ManifestBuilder query count stays constant" do
    def count_queries
      queries = []
      callback = lambda do |_name, _start, _finish, _id, payload|
        next if %w[SCHEMA TRANSACTION].include?(payload[:name])
        next if payload[:sql].match?(/\A\s*(?:BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE)/i)

        queries << payload[:sql]
      end
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
      queries.size
    end

    it "does not grow per pass child on a pass night event with no waivers" do
      pass_event = create(:event, :published, organizer_profile: profile, organization: organization)
      night = create(:event, :published, organizer_profile: profile, organization: organization)
      pass_type = create(:ticket_type, event: pass_event, is_pass: true, price_cents: 0, quantity_available: 20)
      TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night)

      create_pass_child = lambda do |idx|
        order = create(:order, event: pass_event, buyer_email: "p#{idx}@example.test")
        parent = create(:ticket, event: pass_event, order: order, ticket_type: pass_type)
        create(:ticket, event: night, order: order, ticket_type: pass_type, parent_ticket: parent)
      end

      create_pass_child.call(1)
      # Warm one-time schema/metadata caches and measure fresh manifest builds
      Admissions::ManifestBuilder.call(event: night, actor: owner)
      AdmissionManifest.where(event: night).delete_all
      queries_for_1 = count_queries { Admissions::ManifestBuilder.call(event: night, actor: owner) }

      (2..5).each { |i| create_pass_child.call(i) }
      AdmissionManifest.where(event: night).delete_all
      queries_for_5 = count_queries { Admissions::ManifestBuilder.call(event: night, actor: owner) }

      expect(queries_for_5).to eq(queries_for_1)
    end

    it "does not grow per unsigned ticket on a waiver-required event" do
      event = create(:event, :published, organizer_profile: profile, organization: organization)
      tt = create(:ticket_type, event: event, price_cents: 0, quantity_available: 20)
      create(:event_waiver, event: event, required: true, active: true, version: "1.0")
      order = create(:order, event: event)

      create(:ticket, event: event, order: order, ticket_type: tt)
      Admissions::ManifestBuilder.call(event: event, actor: owner)
      AdmissionManifest.where(event: event).delete_all
      queries_for_1 = count_queries { Admissions::ManifestBuilder.call(event: event, actor: owner) }

      4.times { create(:ticket, event: event, order: order, ticket_type: tt) }
      AdmissionManifest.where(event: event).delete_all
      queries_for_5 = count_queries { Admissions::ManifestBuilder.call(event: event, actor: owner) }

      expect(queries_for_5).to eq(queries_for_1)
    end
  end

  describe "PR #279 integration: 2-admission family pass across 2 nights keys waivers per admission" do
    it "marks admission 1 signed on both nights while admission 2 stays pending, issues one link per admission, and rotates all admissions on transfer" do
      pass_event = create(:event, :published, organizer_profile: profile, organization: organization, starts_at: 3.days.from_now, transfers_enabled: true)
      night1 = create(:event, :published, organizer_profile: profile, organization: organization, title: "Family Night 1", starts_at: 20.hours.from_now, ends_at: 23.hours.from_now, transfers_enabled: true)
      night2 = create(:event, :published, organizer_profile: profile, organization: organization, title: "Family Night 2", starts_at: 44.hours.from_now, ends_at: 47.hours.from_now, transfers_enabled: true)
      pass_type = create(:ticket_type, event: pass_event, name: "Family Pass (2)", is_pass: true, admissions_per_night: 2, pass_transfer_cap: 2, price_cents: 0, quantity_available: 10)
      TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night1)
      TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night2)
      w1 = create(:event_waiver, event: night1, title: "Night 1 Family Waiver", version: "1.0", required: true, active: true)
      w2 = create(:event_waiver, event: night2, title: "Night 2 Family Waiver", version: "1.0", required: true, active: true)

      buyer = create(:user, email: "family-buyer@example.test")
      recipient = create(:user, email: "family-recipient@example.test")
      allow(ClerkIdentity).to receive(:email_matches?).and_return(true)

      order = Commerce::OrderCreator.call(
        event: pass_event,
        user: buyer,
        line_items: [{ ticket_type_id: pass_type.id, quantity: 1 }],
        buyer_name: "Family Buyer",
        buyer_email: buyer.email,
        payment_required: false
      ).order

      parent = order.tickets.find_by!(parent_ticket_id: nil)
      children = order.tickets.where(parent_ticket_id: parent.id).order(:event_id, :pass_admission_number).to_a
      expect(children.size).to eq(4)

      # One signing link per admission on the parent pass ticket (2 total)
      links = parent.waiver_signing_links.order(:pass_admission_number).to_a
      expect(links.size).to eq(2)
      expect(links.map(&:pass_admission_number)).to eq([1, 2])

      devices = [night1, night2].index_with { |n| create(:scanner_device, event: n, organization: organization, user: owner) }

      # Before signing: both admissions pending on both nights
      [night1, night2].each do |night|
        get "/api/v1/organizer/events/#{night.id}/scanner_devices/#{devices[night].id}/manifest", headers: owner_headers
        expect(response).to have_http_status(:ok)
        entries = response.parsed_body.dig("payload", "tickets").index_by { |t| t["ticket_id"] }
        children.select { |c| c.event_id == night.id }.each do |child|
          expect(entries.fetch(child.id)["waiver_signed"]).to be(false)
        end
      end

      # Admission 1 signs via Admission 1's link
      post "/api/v1/waiver_signing_links/sign", params: {
        token: links[0].raw_token,
        waivers: [w1, w2].map { |w| { event_waiver_id: w.id, version: w.version, participant_name: "Parent One", signed_name: "Parent One" } }
      }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["all_signed"]).to be(true)

      # Admission 1 is signed on BOTH nights; Admission 2 is STILL pending on BOTH nights (manifest + online scan!)
      [night1, night2].each do |night|
        get "/api/v1/organizer/events/#{night.id}/scanner_devices/#{devices[night].id}/manifest", headers: owner_headers
        expect(response).to have_http_status(:ok)
        manifest = response.parsed_body
        entries = manifest.dig("payload", "tickets").index_by { |t| t["ticket_id"] }

        adm1 = children.find { |c| c.event_id == night.id && c.pass_admission_number == 1 }
        adm2 = children.find { |c| c.event_id == night.id && c.pass_admission_number == 2 }
        expect(entries.fetch(adm1.id)["waiver_signed"]).to be(true)
        expect(entries.fetch(adm2.id)["waiver_signed"]).to be(false)

        post "/api/v1/organizer/events/#{night.id}/scanner_devices/#{devices[night].id}/scan",
          params: { ticket_id: adm1.id, credential_hash: Digest::SHA256.hexdigest(adm1.scan_credential), manifest_version: manifest.dig("payload", "version") },
          headers: owner_headers, as: :json
        expect(response.parsed_body["status"]).to eq("ready")

        post "/api/v1/organizer/events/#{night.id}/scanner_devices/#{devices[night].id}/scan",
          params: { ticket_id: adm2.id, credential_hash: Digest::SHA256.hexdigest(adm2.scan_credential), manifest_version: manifest.dig("payload", "version") },
          headers: owner_headers, as: :json
        expect(response.parsed_body["status"]).to eq("verification_required")
      end

      # Reminders send exactly 1 reminder (only for Admission 2, not Admission 1)
      reminder_result = SendWaiverRemindersJob.perform_now(at: Time.current)
      expect(reminder_result.values.sum).to eq(1)

      # Whole-pass transfer bumps waiver_generation on parent AND all 4 children, revokes old links,
      # and issues 2 fresh links (one per admission) for the new holder
      transfer = TicketTransfers::Manager.create!(ticket: parent, recipient_email: recipient.email, initiated_by: buyer)
      TicketTransfers::Manager.accept!(token: TicketTransferCredential.issue(transfer), user: recipient)

      expect(parent.reload.waiver_generation).to eq(1)
      children.each { |child| expect(child.reload.waiver_generation).to eq(1) }
      expect(links[1].reload.revoked_at).to be_present
      new_links = parent.waiver_signing_links.active_links.where(holder_generation: 1).order(:pass_admission_number).to_a
      expect(new_links.map(&:pass_admission_number)).to eq([1, 2])
      expect(new_links.map(&:recipient_email)).to eq([recipient.email, recipient.email])

      # Both admissions are now pending again on both nights for the new holder
      children.each do |child|
        expect(Waivers::TicketStatus.for(child).waiver_signed?).to be(false)
      end
    end
  end

  describe "Item 5: buyer erasure retains signed waivers under legal-claims exemption while 7-year purge still anonymizes" do
    before do
      ENV["DATA_RETENTION_DESTRUCTIVE_ENABLED"] = "true"
      ENV["DATA_RETENTION_DRY_RUN"] = "false"
      SiteSetting.instance.update!(retention_purge_enabled: true)
    end

    after do
      ENV.delete("DATA_RETENTION_DESTRUCTIVE_ENABLED")
      ENV.delete("DATA_RETENTION_DRY_RUN")
      SiteSetting.instance.update!(retention_purge_enabled: false)
    end

    it "keeps signed waiver details on buyer erasure, records the exemption, and anonymizes them on 7-year purge" do
      admin = create(:user, role: :admin)
      buyer = create(:user, email: "erasure-buyer@example.test", first_name: "Ana", last_name: "Santos")
      event = create(:event, :published, organizer_profile: profile, organization: organization,
        starts_at: 3.days.ago, ends_at: 2.days.ago)
      tt = create(:ticket_type, event: event, price_cents: 0)
      waiver = create(:event_waiver, event: event, required: true, active: true, version: "1.0")
      order = create(:order, event: event, user: buyer, buyer_name: "Ana Santos", buyer_email: buyer.email, status: :completed)
      ticket = create(:ticket, event: event, order: order, ticket_type: tt, attendee_name: "Junior Santos",
        attendee_email: buyer.email, holder_user: buyer, holder_email: buyer.email)
      link = Waivers::SigningLinks.issue!(ticket: ticket, recipient_email: buyer.email, send_email: false)[:link]
      acceptance = order.waiver_acceptances.create!(
        ticket: ticket,
        event_waiver: waiver,
        waiver_signing_link: link,
        signing_link_recipient_email: "erasure-buyer@example.test",
        version: "1.0",
        content_digest: waiver.content_digest,
        participant_name: "Junior Santos",
        signed_name: "Ana Santos",
        is_minor: true,
        guardian_name: "Ana Santos",
        guardian_signed_name: "Ana Santos",
        guardian_relationship: "Mother",
        ip_address: "203.0.113.42",
        user_agent: "MobileSafari/18.0",
        signing_method: "sign_later_link",
        accepted_at: 3.days.ago
      )

      privacy_request = PrivacyRequest.create!(
        kind: "deletion",
        user: buyer,
        order: order,
        requester_email: buyer.email,
        verified_emails: [buyer.email],
        verified_at: Time.current,
        status: "verified"
      )

      preview = PrivacyRequestProcessor.new(privacy_request).preview
      waiver_preview = preview.fetch(:retained).find { |row| row[:table] == "signed waiver records" }
      expect(waiver_preview).to include(count: 1, action: "keep")

      allow(ClerkIdentity).to receive(:delete_user).and_return(true)
      PrivacyRequestProcessor.new(privacy_request).execute!(actor: admin)

      # Buyer and ticket PII are erased as today
      expect(order.reload.buyer_name).to eq("Deleted buyer")
      expect(ticket.reload.attendee_name).to be_nil

      # Signed waiver record stays completely intact under legal-claims exemption
      expect(acceptance.reload).to have_attributes(
        participant_name: "Junior Santos",
        signed_name: "Ana Santos",
        guardian_name: "Ana Santos",
        guardian_signed_name: "Ana Santos",
        guardian_relationship: "Mother",
        ip_address: "203.0.113.42",
        user_agent: "MobileSafari/18.0",
        signing_link_recipient_email: "erasure-buyer@example.test",
        retention_anonymized_at: nil
      )

      # Exemption is durably recorded in audit logs
      exemption_audit = AuditLog.find_by!(action: "waiver.erasure_exemption_applied", auditable: order)
      expect(exemption_audit.metadata).to include(
        "reason" => "legal_claims_retention",
        "retention_period" => "7_years_after_year_end",
        "waiver_acceptance_count" => 1,
        "waiver_acceptance_ids" => [acceptance.id]
      )

      # 7-year scheduled purge DOES anonymize signed waiver PII once past cutoff
      acceptance.update_columns(accepted_at: 8.years.ago)
      DataRetentionPurgeJob.perform_now
      expect(acceptance.reload).to have_attributes(
        participant_name: nil,
        signed_name: nil,
        guardian_name: nil,
        guardian_signed_name: nil,
        guardian_relationship: nil,
        ip_address: nil,
        user_agent: nil,
        signing_link_recipient_email: nil
      )
      expect(acceptance.retention_anonymized_at).to be_present
    end
  end

  describe "Items 7, 8, 10, 11, 12: keys, throttles, inactive lookup scrub, dead-link emails, audit trail, and role matrix" do
    let(:event) { create(:event, :published, organizer_profile: profile, organization: organization, starts_at: 3.days.from_now) }
    let(:tt) { create(:ticket_type, event: event, price_cents: 0) }
    let!(:waiver) { create(:event_waiver, event: event, required: true, active: true, version: "1.0") }
    let(:order) { create(:order, event: event, buyer_email: "buyer@example.test") }
    let(:ticket) { create(:ticket, event: event, order: order, ticket_type: tt, attendee_name: "Pat Cruz") }

    it "Item 7: uses dedicated versioned WAIVER_LINK_SECRET independent of secret_key_base and rate-limits per token digest" do
      orig_v1 = ENV["WAIVER_LINK_SECRET"]
      orig_v2 = ENV["WAIVER_LINK_SECRET_V2"]
      orig_ver = ENV["WAIVER_LINK_SECRET_VERSION"]
      begin
        ENV["WAIVER_LINK_SECRET"] = "dedicated-waiver-secret-v1-test-32bytes-min"
        ENV.delete("WAIVER_LINK_SECRET_VERSION")
        link_v1 = Waivers::SigningLinks.issue!(ticket: ticket, recipient_email: "pat@example.test", send_email: false)[:link]
        token_v1 = link_v1.raw_token
        expect(link_v1.token_version).to eq(1)

        # Rotating SECRET_KEY_BASE does not break v1 link
        allow(Rails.application).to receive(:key_generator).and_raise("should not touch secret_key_base")
        expect(WaiverSigningLink.find_by_raw_token(token_v1)).to eq(link_v1)

        # Rotating to WAIVER_LINK_SECRET_V2 keeps v1 valid while minting v2 for new links
        ENV["WAIVER_LINK_SECRET_V2"] = "dedicated-waiver-secret-v2-test-32bytes-min"
        ENV["WAIVER_LINK_SECRET_VERSION"] = "2"
        ticket2 = create(:ticket, event: event, order: order, ticket_type: tt, attendee_name: "Second Player")
        link_v2 = Waivers::SigningLinks.issue!(ticket: ticket2, recipient_email: "two@example.test", send_email: false)[:link]
        expect(link_v2.token_version).to eq(2)
        expect(WaiverSigningLink.find_by_raw_token(token_v1)).to eq(link_v1)
        expect(WaiverSigningLink.find_by_raw_token(link_v2.raw_token)).to eq(link_v2)

        # Per-token-digest throttle triggers 429 on 21st request while a second token on same IP still succeeds
        20.times do
          post "/api/v1/waiver_signing_links/lookup", params: { token: token_v1 }, as: :json
          expect(response).to have_http_status(:ok)
        end
        post "/api/v1/waiver_signing_links/lookup", params: { token: token_v1 }, as: :json
        expect(response).to have_http_status(:too_many_requests)

        post "/api/v1/waiver_signing_links/lookup", params: { token: link_v2.raw_token }, as: :json
        expect(response).to have_http_status(:ok)
      ensure
        orig_v1.nil? ? ENV.delete("WAIVER_LINK_SECRET") : ENV["WAIVER_LINK_SECRET"] = orig_v1
        orig_v2.nil? ? ENV.delete("WAIVER_LINK_SECRET_V2") : ENV["WAIVER_LINK_SECRET_V2"] = orig_v2
        orig_ver.nil? ? ENV.delete("WAIVER_LINK_SECRET_VERSION") : ENV["WAIVER_LINK_SECRET_VERSION"] = orig_ver
      end
    end

    it "Item 8 & 11: scrubs PII from inactive link lookups and records link ID + recipient email on link-signed acceptances" do
      link = Waivers::SigningLinks.issue!(ticket: ticket, recipient_email: "parent@example.test", send_email: false)[:link]
      raw = link.raw_token

      post "/api/v1/waiver_signing_links/sign", params: {
        token: raw,
        waivers: [{
          event_waiver_id: waiver.id,
          version: "1.0",
          participant_name: "Minor Pat",
          is_minor: true,
          guardian_name: "Maria Cruz",
          guardian_relationship: "Mother",
          guardian_signed_name: "Maria Cruz"
        }]
      }, as: :json
      expect(response).to have_http_status(:ok)

      acceptance = ticket.waiver_acceptances.sole
      expect(acceptance.waiver_signing_link_id).to eq(link.id)
      expect(acceptance.signing_link_recipient_email).to eq("parent@example.test")

      # Used/signed link lookup leaks ZERO participant, guardian, or relationship details
      post "/api/v1/waiver_signing_links/lookup", params: { token: raw }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("status" => "signed", "all_signed" => true)
      expect(response.parsed_body.keys).not_to include("participant_name", "ticket", "waivers")
      expect(response.body).not_to include("Minor Pat", "Maria Cruz", "Mother", "parent@example.test")

      # Revoked and expired link lookups also leak ZERO PII
      ticket2 = create(:ticket, event: event, order: order, ticket_type: tt, attendee_name: "Secret Name")
      revoked_link = Waivers::SigningLinks.issue!(ticket: ticket2, recipient_email: "secret@example.test", send_email: false)[:link]
      revoked_link.revoke!
      post "/api/v1/waiver_signing_links/lookup", params: { token: revoked_link.raw_token }, as: :json
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include("status" => "revoked", "all_signed" => false)
      expect(response.body).not_to include("Secret Name", "secret@example.test")

      # CSV export includes signing link ID and recipient email
      get "/api/v1/organizer/events/#{event.id}/waiver_acceptances/export", headers: owner_headers
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Signing link ID", "Signing link recipient", link.id.to_s, "parent@example.test")
    end

    it "Item 10: drops queued waiver emails without sending if the link became inactive before delivery" do
      issued = Waivers::SigningLinks.issue!(ticket: ticket, recipient_email: "pat@example.test", send_email: true)
      link = issued[:link]
      delivery = issued[:delivery]

      link.revoke!
      allow(EmailService).to receive(:prepare_delivery_payload)
      MessageDeliveryJob.perform_now(delivery.id)

      expect(delivery.reload).to be_cancelled
      expect(delivery.last_error).to include("no longer active")
      expect(EmailService).not_to have_received(:prepare_delivery_payload)
    end

    it "Item 12: requires manage_events for waiver CSV/PDF export while letting box office see waiver status only" do
      acceptance = order.waiver_acceptances.create!(
        ticket: ticket, event_waiver: waiver, version: "1.0", content_digest: waiver.content_digest,
        participant_name: "Pat Cruz", signed_name: "Pat Cruz", ip_address: "198.51.100.7",
        user_agent: "TestBrowser/1.0", signing_method: "checkout", accepted_at: Time.current
      )

      %i[owner manager event_manager].each do |role|
        headers = role == :owner ? owner_headers : headers_for_role(role, event: event)
        get "/api/v1/organizer/events/#{event.id}/waiver_acceptances/export", headers: headers
        expect(response).to have_http_status(:ok), "expected #{role} to export CSV"

        get "/api/v1/organizer/events/#{event.id}/waiver_acceptances/#{acceptance.id}/pdf", headers: headers
        expect(response).to have_http_status(:ok), "expected #{role} to download PDF"
      end

      %i[box_office finance marketer scanner].each do |role|
        headers = headers_for_role(role, event: event)
        get "/api/v1/organizer/events/#{event.id}/waiver_acceptances/export", headers: headers
        expect(response).to have_http_status(:forbidden), "expected #{role} to be forbidden from CSV"

        get "/api/v1/organizer/events/#{event.id}/waiver_acceptances/#{acceptance.id}/pdf", headers: headers
        expect(response).to have_http_status(:forbidden), "expected #{role} to be forbidden from PDF"
      end

      # Box office still sees the waiver status column in the attendee list, with no acceptance IDs for PDF download
      box_headers = headers_for_role(:box_office, event: event)
      get "/api/v1/organizer/events/#{event.id}/attendees", headers: box_headers
      expect(response).to have_http_status(:ok)
      row = response.parsed_body.fetch("attendees").sole
      expect(row["waiver_status"]).to eq("signed")
      expect(row["waiver_acceptance_ids"]).to eq([])
    end
  end
end
