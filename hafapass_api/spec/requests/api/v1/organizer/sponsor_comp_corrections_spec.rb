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
    # remaining = quantity(4) - issued(5) - released(0) - pending(0) - guests(0) - offline(0) => capped at 0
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

  it "includes issued_comp_tickets in the package show for correction UI" do
    issue_comps!(2)
    get "/api/v1/organizer/sponsor_packages/#{package.id}", headers: headers
    line = response.parsed_body["lines"].sole
    expect(line["issued_comp_tickets"].size).to eq(2)
    expect(line["issued_comp_tickets"].first).to include("id", "attendee_name", "order_reference")
  end
end
