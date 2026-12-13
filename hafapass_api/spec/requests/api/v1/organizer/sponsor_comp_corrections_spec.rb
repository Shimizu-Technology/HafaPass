# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Organizer sponsor comp corrections (p1.17c)", type: :request, webmock: true do
  include ActiveSupport::Testing::TimeHelpers

  let(:user) { create(:user, :organizer) }
  let(:profile) { create(:organizer_profile, user: user) }
  let(:event) do
    create(:event, :published, organizer_profile: profile, max_capacity: 10, title: "Late Lounge",
      age_restriction: :twenty_one_plus, timezone: "Pacific/Guam")
  end
  let(:type) { create(:ticket_type, event: event, name: "Courtside", price_cents: 4000, quantity_available: 10) }
  let(:organization) { event.organization }
  let(:headers) { auth_headers(user).merge("X-Organization-Id" => organization.id.to_s) }
  let(:sponsor) { organization.sponsors.create!(name: "Island Sponsor") }
  let(:package) do
    organization.sponsor_packages.create!(name: "Courtside package", sponsor: sponsor, event: event,
      claim_deadline_at: 2.days.from_now.change(usec: 0))
  end
  let(:hold) do
    allocation = type.inventory_allocations.build
    InventoryAllocationManager.new(allocation).save!(name: "Sponsor block", purpose: "sponsor", quantity: 4)
    allocation
  end

  around do |example|
    keys = %w[HAFAPASS_ENCRYPTED_DELIVERY_WRITES HAFAPASS_ENFORCE_AGE_ACKNOWLEDGEMENT]
    original = ENV.to_h.slice(*keys)
    keys.each { |key| ENV.delete(key) }
    example.run
  ensure
    keys.each { |key| original.key?(key) ? ENV[key] = original[key] : ENV.delete(key) }
  end

  before do
    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)
    manager = Sponsors::PackageManager.new(package, actor: user)
    manager.link!(hold)
    Sponsors::PackageManager.new(package.reload, actor: user).open!
  end

  def issue_comps!(count)
    post "/api/v1/organizer/sponsor_packages/#{package.id}/comps",
      headers: headers.merge("Idempotency-Key" => "issue-#{count}"),
      params: { recipients: count.times.map { |i|
        { name: "Guest #{i + 1}", email: "guest#{i + 1}@example.test",
          lines: [{ allocation_id: hold.id, quantity: 1 }] }
      } }, as: :json
    expect(response).to have_http_status(:created)
    response.parsed_body["orders"]
  end

  def correct!(ticket_id, key: "correct-1", **recipient)
    post "/api/v1/organizer/sponsor_packages/#{package.id}/comps/#{ticket_id}/correct",
      headers: headers.merge("Idempotency-Key" => key),
      params: { name: "New Guest", email: "new@example.test" }.merge(recipient), as: :json
  end

  it "corrects, replays and conflicts through the endpoint" do
    orders = issue_comps!(1)
    ticket_id = Order.find(orders.first["id"]).tickets.where(parent_ticket_id: nil).sole.id

    correct!(ticket_id)
    expect(response).to have_http_status(:created)
    body = response.parsed_body
    expect(body["replayed"]).to be false
    expect(body["correction_id"]).to be_present
    expect(body["old_ticket_id"]).to eq(ticket_id)
    expect(body["replacement_order"]["recipient_name"]).to eq("New Guest")
    expect(response.headers["Cache-Control"]).to eq("no-store")
    expect(response.body).not_to match(/token|credential|qr_code/i)

    correct!(ticket_id)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["replayed"]).to be true

    correct!(ticket_id, key: "correct-1", name: "Different")
    expect(response).to have_http_status(:conflict)
  end

  it "refuses correction by a scanner (insufficient permissions)" do
    scanner = create(:user)
    create(:organization_membership, organization: organization, user: scanner, role: :scanner)
    create(:event_staff_assignment, event: event, user: scanner, role: :scanner)
    scanner_headers = auth_headers(scanner).merge("X-Organization-Id" => organization.id.to_s)

    orders = issue_comps!(1)
    ticket_id = Order.find(orders.first["id"]).tickets.where(parent_ticket_id: nil).sole.id

    post "/api/v1/organizer/sponsor_packages/#{package.id}/comps/#{ticket_id}/correct",
      headers: scanner_headers.merge("Idempotency-Key" => "scanner-correct"),
      params: { name: "New", email: "new@example.test" }, as: :json
    expect(response).to have_http_status(:forbidden)
  end

  it "fully issues four units, corrects one, and verifies report counters" do
    issue_comps!(4)
    ticket_id = Order.find(response.parsed_body["orders"].first["id"])
      .tickets.where(parent_ticket_id: nil).sole.id

    correct!(ticket_id, key: "correct-four")
    expect(response).to have_http_status(:created)

    get "/api/v1/organizer/sponsor_packages/#{package.id}", headers: headers
    expect(response).to have_http_status(:ok)
    line = response.parsed_body["lines"].sole

    # Preserved — correction reuses the slot
    expect(line["issued_quantity"]).to eq(4)
    expect(line["released_quantity"]).to eq(0)
    expect(line["corrected_quantity"]).to eq(1)
    # remaining = quantity(4) - issued_quantity(4) - released(0) - pending(0) - guests(0) - offline(0) = 0
    expect(line["remaining_quantity"]).to eq(0)
    # 1 correction recorded
    expect(SponsorCompCorrection.count).to eq(1)
    # No return — only the comp_corrected cancellation
    expect(Ticket.where(inventory_allocation_id: hold.id, cancellation_reason: "comp_corrected").count).to eq(1)
    # Normal returns should be 0
    normal_returns = Ticket.where(inventory_allocation_id: hold.id).cancelled
      .where.not(cancellation_reason: "comp_corrected").count
    expect(normal_returns).to eq(0)
  end

  it "includes issued_comp_tickets with correctable eligibility and comp_correction_enabled capability" do
    orders = issue_comps!(2)
    first_ticket = Order.find(orders.first["id"]).tickets.where(parent_ticket_id: nil).sole
    second_ticket = Order.find(orders.second["id"]).tickets.where(parent_ticket_id: nil).sole

    # Admit and then undo admission on the second ticket so it is no longer checked_in
    # but still has admission history.
    event.update!(age_restriction: :all_ages, doors_open_at: 2.hours.ago, starts_at: 1.hour.ago, ends_at: 5.hours.from_now)
    device = Admissions::DeviceRegistrar.call(event: event, user: user, identifier: "g-elig", name: "Gate")
    manifest = Admissions::ManifestBuilder.call(event: event, actor: user)
    admit = Admissions::Reconciler.call(device: device, actor: user, actions: [{
      action_uuid: SecureRandom.uuid, sequence: 1, kind: "admit", source: "online",
      ticket_id: second_ticket.id, credential_hash: Digest::SHA256.hexdigest(second_ticket.scan_credential),
      manifest_version: manifest.version, occurred_at: Time.current.iso8601
    }]).sole.action
    expect(admit).to be_result_accepted
    reverse = Admissions::Reconciler.call(device: device, actor: user, actions: [{
      action_uuid: SecureRandom.uuid, sequence: 2, kind: "reverse", source: "online",
      ticket_id: second_ticket.id, credential_hash: Digest::SHA256.hexdigest(second_ticket.scan_credential),
      manifest_version: manifest.version, occurred_at: Time.current.iso8601,
      reverses_action_uuid: admit.action_uuid
    }]).sole.action
    expect(reverse).to be_result_accepted
    expect(second_ticket.reload).not_to be_checked_in

    get "/api/v1/organizer/sponsor_packages/#{package.id}", headers: headers
    expect(response).to have_http_status(:ok)
    body = response.parsed_body
    expect(body["comp_correction_enabled"]).to be true

    tickets_by_id = body["lines"].sole["issued_comp_tickets"].index_by { |t| t["id"] }
    expect(tickets_by_id[first_ticket.id]).to include("attendee_name", "order_reference", "correctable" => true)
    expect(tickets_by_id[second_ticket.id]).to include("correctable" => false)

    # After cutoff, comp_correction_enabled stays true while comp_issuance_enabled becomes false
    travel_to(3.days.from_now) do
      get "/api/v1/organizer/sponsor_packages/#{package.id}", headers: headers
      expect(response.parsed_body["comp_issuance_enabled"]).to be false
      expect(response.parsed_body["comp_correction_enabled"]).to be true
    end

    # When linking feature flag is off, comp_correction_enabled becomes false
    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(false)
    get "/api/v1/organizer/sponsor_packages/#{package.id}", headers: headers
    expect(response.parsed_body["comp_correction_enabled"]).to be false

    # When the event is cancelled, tickets are not correctable
    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)
    event.update!(status: :cancelled)
    get "/api/v1/organizer/sponsor_packages/#{package.id}", headers: headers
    tickets_by_id = response.parsed_body["lines"].sole["issued_comp_tickets"].index_by { |t| t["id"] }
    expect(tickets_by_id[first_ticket.id]["correctable"]).to be false
  end

  it "allows committed correction replay after the hold is unlinked while rejecting fresh corrections" do
    orders = issue_comps!(4)
    first_ticket_id = Order.find(orders.first["id"]).tickets.where(parent_ticket_id: nil).sole.id
    second_ticket_id = Order.find(orders.second["id"]).tickets.where(parent_ticket_id: nil).sole.id

    correct!(first_ticket_id, key: "replay-after-unlink")
    expect(response).to have_http_status(:created)
    original_correction_id = response.parsed_body["correction_id"]

    # Closing and attempting to unlink a hold with issued/corrected history is rejected
    Sponsors::PackageManager.new(package.reload, actor: user).close!
    expect do
      Sponsors::PackageManager.new(package.reload, actor: user).unlink!(hold.reload)
    end.to raise_error(Sponsors::PackageManager::Invalid)

    # Simulate a legacy unlinked hold to verify committed correction replay still succeeds while fresh corrections 404
    package.lines.where(inventory_allocation_id: hold.id).delete_all
    hold.update_columns(sponsor_package_id: nil, auto_release_at: nil)

    # Identical replay succeeds after unlink
    correct!(first_ticket_id, key: "replay-after-unlink")
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["replayed"]).to be true
    expect(response.parsed_body["correction_id"]).to eq(original_correction_id)

    # Replay with conflicting payload returns 409
    correct!(first_ticket_id, key: "replay-after-unlink", name: "Tampered")
    expect(response).to have_http_status(:conflict)

    # Fresh correction on unlinked hold returns 404
    correct!(second_ticket_id, key: "fresh-after-unlink")
    expect(response).to have_http_status(:not_found)
  end

  it "marks surviving comps non-correctable and rejects fresh correction after cancel -> archive while allowing replay" do
    orders = issue_comps!(2)
    committed_id = Order.find(orders.first["id"]).tickets.where(parent_ticket_id: nil).sole.id
    surviving_id = Order.find(orders.second["id"]).tickets.where(parent_ticket_id: nil).sole.id

    correct!(committed_id, key: "req-archive-replay")
    expect(response).to have_http_status(:created)
    original_correction_id = response.parsed_body["correction_id"]

    EventLifecycle.call(event: event, action: :cancel, actor: user, reason: "Storm")
    event.event_cancellation_refund_run&.update!(status: :completed, completed_at: Time.current)
    Settlements::Finalizer.call(event: event.reload, actor: user)
    EventLifecycle.call(event: event.reload, action: :archive, actor: user)

    get "/api/v1/organizer/sponsor_packages/#{package.id}", headers: headers
    expect(response).to have_http_status(:ok)
    tickets_by_id = response.parsed_body["lines"].sole["issued_comp_tickets"].index_by { |t| t["id"] }
    expect(tickets_by_id[surviving_id]["correctable"]).to be false

    correct!(surviving_id, key: "req-archive-fresh")
    expect(response).to have_http_status(:unprocessable_entity)

    correct!(committed_id, key: "req-archive-replay")
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body["replayed"]).to be true
    expect(response.parsed_body["correction_id"]).to eq(original_correction_id)
  end

  it "marks pass comps with zero active eligible nights non-correctable and rejects correction" do
    pass_type = create(:ticket_type, event: event, name: "Multi Night", price_cents: 8000,
      quantity_available: 10, is_pass: true)
    night_a = create(:event, :published, organizer_profile: profile, organization: organization,
      starts_at: 1.day.from_now, ends_at: 1.day.from_now + 3.hours, max_capacity: 10)
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night_a)

    pass_hold = pass_type.inventory_allocations.build
    InventoryAllocationManager.new(pass_hold).save!(name: "Pass hold", purpose: "sponsor", quantity: 1)
    Sponsors::PackageManager.new(package.reload, actor: user).link!(pass_hold)

    post "/api/v1/organizer/sponsor_packages/#{package.id}/comps",
      headers: headers.merge("Idempotency-Key" => "req-pass-issue"),
      params: { recipients: [{ name: "Pass Guest", email: "pass@example.test",
        lines: [{ allocation_id: pass_hold.id, quantity: 1 }] }] }, as: :json
    expect(response).to have_http_status(:created)
    pass_root = Order.find(response.parsed_body["orders"].sole["id"]).tickets.where(parent_ticket_id: nil).sole

    # State (a): all included nights cancelled
    night_a.update!(status: :cancelled)
    pass_root.child_tickets.update_all(status: :cancelled, cancelled_at: Time.current, cancellation_reason: "event_cancelled")

    get "/api/v1/organizer/sponsor_packages/#{package.id}", headers: headers
    expect(response).to have_http_status(:ok)
    pass_line = response.parsed_body["lines"].find { |l| l["id"] == pass_hold.id }
    expect(pass_line["issued_comp_tickets"].sole["correctable"]).to be false

    correct!(pass_root.id, key: "req-pass-empty-a")
    expect(response).to have_http_status(:unprocessable_entity)

    # State (b): an unsynced eligible night B is added while original pass still has zero active children
    night_b = create(:event, :published, organizer_profile: profile, organization: organization,
      starts_at: 2.days.from_now, ends_at: 2.days.from_now + 3.hours, max_capacity: 10)
    TicketTypeIncludedEvent.create!(ticket_type: pass_type, included_event: night_b)

    get "/api/v1/organizer/sponsor_packages/#{package.id}", headers: headers
    expect(response).to have_http_status(:ok)
    pass_line = response.parsed_body["lines"].find { |l| l["id"] == pass_hold.id }
    expect(pass_line["issued_comp_tickets"].sole["correctable"]).to be false

    correct!(pass_root.id, key: "req-pass-empty-b")
    expect(response).to have_http_status(:unprocessable_entity)
  end
end
