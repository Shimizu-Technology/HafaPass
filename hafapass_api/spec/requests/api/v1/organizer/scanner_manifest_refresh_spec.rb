# frozen_string_literal: true

require "rails_helper"

# Door phones poll their signed ticket list in the background. Those polls must
# stay cheap at large events, while setup, Sync now and unknown-code checks
# remain exact rebuilds under the event lock.
RSpec.describe "Scanner manifest background refresh", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:profile) { create(:organizer_profile) }
  let(:organization) { profile.organization }
  let(:owner) { profile.user }
  let(:event) { create(:event, :published, organizer_profile: profile) }
  let(:ticket_type) { create(:ticket_type, event: event) }
  let(:order) { create(:order, event: event, buyer_name: "Mina Cruz") }
  let!(:ticket) { create(:ticket, event: event, order: order, ticket_type: ticket_type) }
  let(:headers) { auth_headers(owner).merge("X-Organization-Id" => organization.id.to_s) }
  let(:cache) { ActiveSupport::Cache::MemoryStore.new }

  before { allow(Rails).to receive(:cache).and_return(cache) }

  def register(identifier)
    post "/api/v1/organizer/events/#{event.id}/scanner_devices", params: { identifier: identifier, name: identifier },
      headers: headers
    response.parsed_body.fetch("id")
  end

  def manifest_path(device_id)
    "/api/v1/organizer/events/#{event.id}/scanner_devices/#{device_id}/manifest"
  end

  def download_audits(device_id)
    AuditLog.where(auditable_type: "ScannerDevice", auditable_id: device_id, action: "scanner_device.manifest_downloaded")
  end

  it "answers an unchanged background poll without locks, rebuilds or writes" do
    device_id = register("north")
    get manifest_path(device_id), headers: headers
    digest = response.parsed_body.fetch("digest")
    device = ScannerDevice.find(device_id)
    downloaded_at = device.manifest_downloaded_at

    expect(Admissions::ManifestBuilder).not_to receive(:call)
    expect_any_instance_of(ScannerDevice).not_to receive(:with_manifest_lock)
    expect_any_instance_of(Event).not_to receive(:lock!)
    expect do
      get manifest_path(device_id), params: { background: 1, known_digest: digest }, headers: headers
    end.not_to change { [AdmissionManifest.count, AuditLog.count] }

    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("unchanged" => true, "digest" => digest, "version" => 1,
      "server_now" => a_string_matching(/Z\z/))
    expect(device.reload.manifest_downloaded_at).to eq(downloaded_at)
  end

  %i[all_ages eighteen_plus].each do |rule|
    it "rebuilds a warm pre-upgrade schema-2 list for an outgoing scanner at a #{rule} event" do
      event.update!(age_restriction: rule)
      id = register("old-bundle")
      old = Admissions::ManifestBuilder.call(event: event, actor: owner)
      payload = old.payload.except("age_rule_format", "age_rule_revision")
      payload["tickets"].each { |row| row.except!("id_check", "id_check_scope", "stored_door_check_mode", "stored_door_alert_label") }
      digest = Digest::SHA256.hexdigest(Admissions::ManifestBuilder.canonical_json(payload))
      AdmissionManifest.where(id: old.id).update_all(payload: payload, digest: digest, signature: Admissions::ManifestSigner.sign(digest), source_digest: "d" * 64)
      ScannerDevice.find(id).update_columns(last_manifest_version: old.version, last_manifest_digest: digest)
      cache.write("admissions/manifest_confirmed/#{event.id}/#{event.admission_manifest_generation}",
        { "digest" => digest, "version" => old.version })
      cache.write("admissions/manifest_confirmed/#{event.id}/#{event.admission_manifest_generation}/age-1-#{event.age_rule_version}",
        { "digest" => digest, "version" => old.version })

      get manifest_path(id), params: { background: 1, known_digest: digest }, headers: headers
      expect(response.parsed_body.fetch("payload")).to include("schema_version" => 2, "age_rule_format" => 1,
        "age_rule_revision" => event.age_rule_version, "version" => old.version + 1)
      new_digest = response.parsed_body.fetch("digest")
      expect(response.parsed_body.dig("payload", "tickets", 0, "door_check_mode")).to eq(rule == :all_ages ? "instant" : "verify")
      get manifest_path(id), params: { background: 1, known_digest: new_digest }, headers: headers
      expect(response.parsed_body.fetch("unchanged")).to be(true)
    end
  end

  it "forces a full recheck when a typed phone omits its markers or reports a stale revision" do
    id = register("typed")
    get manifest_path(id), headers: headers
    digest = response.parsed_body.fetch("digest")
    expect(Admissions::ManifestBuilder).to receive(:call).twice.and_call_original
    [{}, { age_rule_format: 1, age_rule_revision: event.age_rule_version + 1 }].each do |markers|
      get manifest_path(id), params: { background: 1, known_digest: digest, id_check_capable: true }.merge(markers), headers: headers
      expect(response.parsed_body.fetch("payload")).to include("age_rule_format" => 1, "age_rule_revision" => event.age_rule_version)
    end
  end

  it "reads only list metadata, never the signed payload, for an unchanged background poll" do
    device_id = register("north")
    get manifest_path(device_id), headers: headers
    digest = response.parsed_body.fetch("digest")

    queries = []
    collect = ->(*, payload) { queries << payload[:sql] if payload[:sql].include?("admission_manifests") }
    ActiveSupport::Notifications.subscribed(collect, "sql.active_record") do
      get manifest_path(device_id), params: { background: 1, known_digest: digest }, headers: headers
    end

    expect(response.parsed_body).to include("unchanged" => true)
    expect(queries).not_to be_empty
    expect(queries).to all(satisfy { |sql| !sql.include?("payload") && !sql.include?('"admission_manifests".*') })
  end

  it "hands a phone the freshly confirmed stored list without rebuilding it" do
    first = register("north")
    second = register("south")
    get manifest_path(first), headers: headers
    envelope = response.parsed_body

    expect(Admissions::ManifestBuilder).not_to receive(:call)
    expect do
      get manifest_path(second), params: { background: 1, known_digest: "stale" }, headers: headers
    end.not_to change(AdmissionManifest, :count)

    expect(response.parsed_body).to include("digest" => envelope.fetch("digest"), "signature" => envelope.fetch("signature"))
    expect(response.parsed_body.fetch("payload")).to eq(envelope.fetch("payload"))
    expect(ScannerDevice.find(second)).to have_attributes(last_manifest_digest: envelope.fetch("digest"), last_manifest_version: 1)
    # Journal recovery relies on a download record for every list a phone held.
    expect(download_audits(second).sole.after_data).to include("manifest_version" => 1)
  end

  it "rebuilds a background poll once the confirmation is older than the reuse window" do
    device_id = register("north")
    get manifest_path(device_id), headers: headers
    digest = response.parsed_body.fetch("digest")
    ticket.update!(attendee_name: "Changed Guest")

    travel(Api::V1::Organizer::ScannerDevicesController::MANIFEST_REUSE_WINDOW + 1.second) do
      get manifest_path(device_id), params: { background: 1, known_digest: digest }, headers: headers
    end

    expect(response.parsed_body.dig("payload", "version")).to eq(2)
    expect(response.parsed_body.dig("payload", "tickets", 0, "attendee_name")).to eq("Changed Guest")
  end

  it "keeps Sync now and unknown-code refreshes exact inside the reuse window" do
    device_id = register("north")
    get manifest_path(device_id), headers: headers
    digest = response.parsed_body.fetch("digest")
    walk_up = create(:ticket, event: event, order: create(:order, event: event), ticket_type: ticket_type)

    get manifest_path(device_id), params: { background: 1, known_digest: digest }, headers: headers
    expect(response.parsed_body).to include("unchanged" => true)

    expect(Admissions::ManifestBuilder).to receive(:call).and_call_original
    get manifest_path(device_id), headers: headers
    expect(response.parsed_body.dig("payload", "version")).to eq(2)
    expect(response.parsed_body.dig("payload", "tickets").pluck("ticket_id")).to include(walk_up.id)
  end

  it "reports an unchanged rebuilt list without resending it, and records the confirmation" do
    device_id = register("north")
    get manifest_path(device_id), headers: headers
    digest = response.parsed_body.fetch("digest")

    travel(Api::V1::Organizer::ScannerDevicesController::MANIFEST_REUSE_WINDOW + 1.second) do
      expect(Admissions::ManifestBuilder).to receive(:call).and_call_original
      expect do
        get manifest_path(device_id), params: { background: 1, known_digest: digest }, headers: headers
      end.not_to change(AdmissionManifest, :count)
      expect(response.parsed_body).to include("unchanged" => true, "digest" => digest, "version" => 1,
      "server_now" => a_string_matching(/Z\z/))
      expect(download_audits(device_id).count).to eq(2)
    end
  end

  it "refreshes a warm background manifest immediately after a whole-pass transfer" do
    transfer_owner = create(:user)
    recipient = create(:user)
    sale_event = create(:event, :published, organizer_profile: profile, transfers_enabled: true)
    pass_type = create(:ticket_type, event: sale_event, admissions_per_night: 2, pass_transfer_cap: 1, price_cents: 0)
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: event, position: 0)
    sale = Commerce::OrderCreator.call(event: sale_event, user: transfer_owner, buyer_name: "Original Holder",
      buyer_email: transfer_owner.email, payment_required: false,
      line_items: [{ ticket_type_id: pass_type.id, quantity: 1 }]).order
    parent = sale.tickets.find_by!(parent_ticket_id: nil)

    device_id = register("family-pass-refresh")
    get manifest_path(device_id), headers: headers
    before = response.parsed_body.fetch("payload").fetch("tickets").select { |entry| entry["pass_admission_number"] }
    expect(before.pluck("pass_admission_number")).to contain_exactly(1, 2)
    digest = response.parsed_body.fetch("digest")

    allow(ClerkIdentity).to receive(:verified_email_addresses).with(recipient.clerk_id).and_return([recipient.email])
    transfer = TicketTransfers::Manager.create!(ticket: parent, recipient_email: recipient.email,
      recipient_name: "New Holder", initiated_by: transfer_owner)
    TicketTransfers::Manager.accept!(token: TicketTransferCredential.issue(transfer), user: recipient)

    get manifest_path(device_id), params: { background: 1, known_digest: digest }, headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("digest")).not_to eq(digest)
    after = response.parsed_body.fetch("payload").fetch("tickets").select { |entry| entry["pass_admission_number"] }
    expect(after.pluck("attendee_name")).to eq(["New Holder", "New Holder"])
    expect(after.pluck("credential_hash") & before.pluck("credential_hash")).to be_empty
  end

  it "refuses a revoked phone before the cheap path" do
    device_id = register("north")
    get manifest_path(device_id), headers: headers
    digest = response.parsed_body.fetch("digest")
    ScannerDevice.find(device_id).revoke!

    get manifest_path(device_id), params: { background: 1, known_digest: digest }, headers: headers
    expect(response).to have_http_status(:forbidden)
  end

  context "sponsor label cache invalidation (p1.20)" do
    around do |ex|
      keys = %w[HAFAPASS_ENCRYPTED_DELIVERY_WRITES HAFAPASS_ENFORCE_AGE_ACKNOWLEDGEMENT]
      original = ENV.to_h.slice(*keys)
      keys.each { |key| ENV.delete(key) }
      ex.run
    ensure
      keys.each { |key| original.key?(key) ? ENV[key] = original[key] : ENV.delete(key) }
    end

    let(:sponsor) { organization.sponsors.create!(name: "Neon Sponsor", contact_email: "neon@example.test") }
    let(:package) do
      organization.sponsor_packages.create!(name: "Neon pkg", sponsor: sponsor, event: event,
        claim_deadline_at: 2.days.from_now.change(usec: 0))
    end
    let(:allocation) do
      a = ticket_type.inventory_allocations.build
      InventoryAllocationManager.new(a).save!(name: "Neon hold", purpose: "sponsor", quantity: 4)
      a
    end

    before do
      allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)
      Sponsors::PackageManager.new(package, actor: owner).link!(allocation)
      Sponsors::PackageManager.new(package.reload, actor: owner).open!
      ticket.update!(inventory_allocation: allocation.reload)
    end

    it "invalidates a warm manifest for a direct-ticket event when the sponsor display name changes" do
      device_id = register("sponsor-rename-direct")
      get manifest_path(device_id), headers: headers
      digest = response.parsed_body.fetch("digest")
      expect(response.parsed_body.dig("payload", "tickets", 0, "sponsor_comp_label")).to eq("Sponsor comp · Neon Sponsor")
      gen_before = event.reload.admission_manifest_generation

      patch "/api/v1/organizer/sponsors/#{sponsor.id}",
        headers: headers, params: { name: "Renamed Sponsor" }, as: :json
      expect(response).to have_http_status(:ok)
      expect(event.reload.admission_manifest_generation).to eq(gen_before + 1)

      expect(Admissions::ManifestBuilder).to receive(:call).and_call_original
      get manifest_path(device_id), params: { background: 1, known_digest: digest }, headers: headers
      expect(response.parsed_body).not_to include("unchanged" => true)
      expect(response.parsed_body.dig("payload", "tickets", 0, "sponsor_comp_label")).to eq("Sponsor comp · Renamed Sponsor")
    end

    it "invalidates a warm manifest for a pass-child event when the sponsor display name changes" do
      sale_event = create(:event, :published, organizer_profile: profile)
      pass_type = create(:ticket_type, event: sale_event, admissions_per_night: 1, price_cents: 0)
      TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: event, position: 0)
      pass_hold = pass_type.inventory_allocations.build
      InventoryAllocationManager.new(pass_hold).save!(name: "Pass hold", purpose: "sponsor", quantity: 4)
      pass_pkg = organization.sponsor_packages.create!(name: "Pass pkg", sponsor: sponsor, event: sale_event,
        claim_deadline_at: 2.days.from_now.change(usec: 0))
      allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)
      Sponsors::PackageManager.new(pass_pkg, actor: owner).link!(pass_hold)

      device_id = register("sponsor-pass-child")
      get manifest_path(device_id), headers: headers
      digest = response.parsed_body.fetch("digest")
      gen_before = event.reload.admission_manifest_generation

      patch "/api/v1/organizer/sponsors/#{sponsor.id}",
        headers: headers, params: { name: "New Pass Name" }, as: :json
      expect(response).to have_http_status(:ok)
      # pass_type is linked via TicketTypeIncludedEvent to event; the bump covers event
      expect(event.reload.admission_manifest_generation).to be >= gen_before + 1

      get manifest_path(device_id), params: { background: 1, known_digest: digest }, headers: headers
      expect(response.parsed_body).not_to include("unchanged" => true)
    end

    it "invalidates warm reuse when a hold is unlinked" do
      device_id = register("link-unlink")
      get manifest_path(device_id), headers: headers
      digest = response.parsed_body.fetch("digest")
      gen_before = event.reload.admission_manifest_generation

      # close, release all unreserved stock, then unlink
      mgr = Sponsors::PackageManager.new(package.reload, actor: owner)
      mgr.close!
      allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)
      Sponsors::PackageManager.new(package.reload, actor: owner).release!(allocation.reload,
        quantity: allocation.reload.quantity)
      Sponsors::PackageManager.new(package.reload, actor: owner).unlink!(allocation.reload)
      expect(event.reload.admission_manifest_generation).to eq(gen_before + 1)

      expect(Admissions::ManifestBuilder).to receive(:call).and_call_original
      get manifest_path(device_id), params: { background: 1, known_digest: digest }, headers: headers
      expect(response.parsed_body).not_to include("unchanged" => true)
    end

    it "rejects a warm pre-p1.20 confirmation cache key lacking the /sponsor-N segment" do
      device_id = register("pre-p120")
      get manifest_path(device_id), headers: headers
      digest = response.parsed_body.fetch("digest")
      rev = event.age_rule_version
      gen = event.reload.admission_manifest_generation

      # Add a walk-up ticket so the rebuilt manifest has a different digest,
      # then clear the warm cache and write only the stale (pre-p1.20) key.
      # The controller reads the NEW key (with /sponsor-N); the stale key should
      # not certify → builder runs → content changed → response is not unchanged.
      walk_up = create(:ticket, event: event, order: create(:order, event: event), ticket_type: ticket_type)
      cache.clear
      stale_key = "admissions/manifest_confirmed/#{event.id}/#{gen}/age-#{Admissions::IdEvidence::FORMAT}-#{rev}"
      cache.write(stale_key, { "digest" => digest, "version" => 1,
        "age_rule_format" => Admissions::IdEvidence::FORMAT, "age_rule_revision" => rev,
        "service_day_ends_at" => 1.day.from_now.iso8601(6) })

      expect(Admissions::ManifestBuilder).to receive(:call).and_call_original
      get manifest_path(device_id), params: { background: 1, known_digest: digest }, headers: headers
      expect(response.parsed_body).not_to include("unchanged" => true)
      expect(response.parsed_body.dig("payload", "tickets").pluck("ticket_id")).to include(walk_up.id)
    end
  end
end
