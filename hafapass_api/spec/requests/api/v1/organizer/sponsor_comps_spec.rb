# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"

RSpec.describe "Organizer named sponsor comps (p1.17)", type: :request, webmock: true do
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
  let(:path) { "/api/v1/organizer/sponsor_packages/#{package.id}" }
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

  def comps(recipients, key: "comp-request-1", as: headers)
    post "#{path}/comps", headers: as.merge("Idempotency-Key" => key), params: { recipients: recipients }, as: :json
  end

  def recipient(name, email, quantity = 1)
    { name: name, email: email, lines: [{ allocation_id: hold.id, quantity: quantity }] }
  end

  def guest_headers(order)
    { "X-Guest-Order-Token" => GuestOrderAccess.credential_for(order.reload) }
  end

  it "issues, replays and conflicts through the organizer endpoint without returning any credential" do
    expect do
      comps([recipient("Ana Cruz", "ana@example.test", 2), recipient("Ben Reyes", "ben@example.test")])
    end.to have_enqueued_job(MessageDeliveryJob).exactly(2).times
    expect(response).to have_http_status(:created)
    expect(response.headers["Cache-Control"]).to eq("no-store")
    body = response.parsed_body
    expect(body).to include("replayed" => false, "issued_order_count" => 2)
    expect(body.fetch("orders").map { |order| order.slice("recipient_name", "ticket_count", "face_value_cents") })
      .to eq([{ "recipient_name" => "Ana Cruz", "ticket_count" => 2, "face_value_cents" => 8000 },
        { "recipient_name" => "Ben Reyes", "ticket_count" => 1, "face_value_cents" => 4000 }])
    expect(response.body).not_to match(/token|credential|qr_code/i)

    expect do
      comps([recipient("Ana Cruz", "ana@example.test", 2), recipient("Ben Reyes", "ben@example.test")])
    end.not_to have_enqueued_job(MessageDeliveryJob)
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("replayed" => true)
    expect(response.parsed_body.fetch("orders").map { |order| order["id"] }).to eq(body.fetch("orders").map { |order| order["id"] })

    comps([recipient("Ana Cruz", "ana@example.test")])
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("recovery_required" => false)
    expect(hold.reload.issued_quantity).to eq(3)

    get path, headers: headers
    expect(response.parsed_body).to include("comp_issuance_enabled" => true)
    expect(response.parsed_body.fetch("lines").sole).to include("issued_quantity" => 3, "remaining_quantity" => 1)
  end

  it "tells the client whether a 409 keeps or replaces its key" do
    comps([recipient("Ana", "ana@example.test", 5)], key: "fenced")
    expect(response).to have_http_status(:unprocessable_entity)
    comps([recipient("Ana", "ana@example.test", 5)], key: "fenced")
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("recovery_required" => false)

    allow(Sponsors::CompIssuer).to receive(:call)
      .and_raise(CheckoutAttempt::InProgress, "Checkout is still in progress; retry the original checkout request")
    comps([recipient("Ana", "ana@example.test")], key: "busy")
    expect(response).to have_http_status(:conflict)
    expect(response.parsed_body).to include("recovery_required" => true)
  end

  it "refuses a request with a non-object recipient or ticket line instead of issuing the rest" do
    valid = recipient("Ana Cruz", "ana@example.test")
    mixed_lines = valid.merge(lines: [{ allocation_id: hold.id, quantity: 1 }, "invalid"])

    { "recipients" => [valid, "invalid"], "lines" => [mixed_lines], "string lines" => [valid.merge(lines: "invalid")],
      "recipients object" => valid }.each do |label, recipients|
      expect { comps(recipients, key: "mixed-#{label}") }.not_to have_enqueued_job(MessageDeliveryJob)
      expect(response).to have_http_status(:unprocessable_entity), label
    end
    expect(Order.where(source: "sponsor_comp").count).to eq(0)
    expect(hold.reload.issued_quantity).to eq(0)
  end

  it "hides another organization's package and refuses roles without inventory and attendee authority" do
    other = create(:event, :published)
    foreign = other.organization.sponsor_packages.create!(sponsor: other.organization.sponsors.create!(name: "Outside"),
      name: "Outside", event: other, claim_deadline_at: 1.day.from_now)
    post "/api/v1/organizer/sponsor_packages/#{foreign.id}/comps", headers: headers.merge("Idempotency-Key" => "foreign"),
      params: { recipients: [recipient("Ana", "ana@example.test")] }, as: :json
    expect(response).to have_http_status(:not_found)

    allow(ClerkIdentity).to receive(:verified_email_addresses).and_return([])
    %w[marketer box_office scanner].each do |role|
      member = create(:user)
      create(:organization_membership, organization: organization, user: member, role: role)
      create(:event_staff_assignment, event: event, user: member, role: role) unless role == "marketer"
      comps([recipient("Ana", "ana@example.test")], key: "role-#{role}",
        as: auth_headers(member).merge("X-Organization-Id" => organization.id.to_s))
      expect(response).to have_http_status(:forbidden), role
    end
    expect(hold.reload.issued_quantity).to eq(0)
    expect(CheckoutAttempt.count).to eq(0)
  end

  it "refuses unauthorized, closed and switched-off issuance" do
    finance = create(:user)
    create(:organization_membership, organization: organization, user: finance, role: :finance)
    comps([recipient("Ana", "ana@example.test")], as: auth_headers(finance).merge("X-Organization-Id" => organization.id.to_s))
    expect(response).to have_http_status(:forbidden)

    comps([recipient("Ana", "ana@example.test", 5)], key: "too-many")
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to match(/not enough unassigned tickets/)

    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(false)
    comps([recipient("Ana", "ana@example.test")], key: "flag-off")
    expect(response).to have_http_status(:unprocessable_entity)
    get path, headers: headers
    expect(response.parsed_body).to include("comp_issuance_enabled" => false)

    allow(Sponsors::PackageManager).to receive(:linking_enabled?).and_return(true)
    post "#{path}/close", headers: headers
    comps([recipient("Ana", "ana@example.test")], key: "closed")
    expect(response).to have_http_status(:unprocessable_entity)
    expect(response.parsed_body["error"]).to match(/closed to new comps/)
    expect(hold.reload.issued_quantity).to eq(0)
    expect(Order.where(source: "sponsor_comp")).to be_empty
  end

  it "keeps order, ticket, PDF, email and waiver access per recipient with the shared age disclosure" do
    create(:event_waiver, event: event, title: "Lounge waiver", required: true, active: true)
    comps([recipient("Ana Cruz", "ana@example.test"), recipient("Ben Reyes", "ben@example.test")])
    ana, ben = Order.where(source: "sponsor_comp").order(:id).to_a
    expect(ana).to have_attributes(age_acknowledgement_status: "exempt", age_acknowledged_at: nil)
    expect(ana.age_acknowledgement_scope).to contain_exactly(include("admission_event_id" => event.id, "min_age" => 21))

    get "/api/v1/orders/#{ana.id}", headers: guest_headers(ana)
    expect(response).to have_http_status(:ok)
    order_json = response.parsed_body
    expect(order_json.dig("age_disclosure", "summary_badge")).to eq("21+ · photo ID required")
    expect(order_json.to_json).not_to include("ben@example.test", "Ben Reyes")
    ticket = order_json.fetch("tickets").sole
    expect(ticket["age_disclosure"]).to include("min_age" => 21, "badge" => "21+ · photo ID required")

    get "/api/v1/tickets/#{ticket.fetch('display_credential')}/download", headers: guest_headers(ana)
    expect(response).to have_http_status(:ok)
    expect(PDF::Reader.new(StringIO.new(response.body)).pages.map(&:text).join("\n")).to include("21+ · photo ID required")

    get "/api/v1/orders/#{ben.id}", headers: guest_headers(ana)
    expect(response).to have_http_status(:not_found)

    delivery = MessageDelivery.find_by!(order: ana, template: "order_confirmation")
    html = EmailService.prepare_delivery_payload(delivery).fetch("html")
    expect(html).to include("21+ · photo ID required")
    expect(html).not_to include("Ben Reyes", "ben@example.test")
    expect(WaiverSigningLink.where(order: ana).pluck(:recipient_email)).to eq(["ana@example.test"])
    expect(WaiverSigningLink.where(order: ben).pluck(:recipient_email)).to eq(["ben@example.test"])
  end

  it "still issues an exempt comp while checkout age enforcement is on" do
    ENV["HAFAPASS_ENFORCE_AGE_ACKNOWLEDGEMENT"] = "true"
    expect(AgeRestrictions::Resolver.enforcement_enabled?).to be(true)

    comps([recipient("Ana Cruz", "ana@example.test")])

    expect(response).to have_http_status(:created)
    order = Order.find_by!(source: "sponsor_comp")
    expect(order).to have_attributes(age_acknowledgement_status: "exempt", age_acknowledged_at: nil)
    expect(order.age_acknowledgement_scope).to contain_exactly(include("admission_event_id" => event.id, "min_age" => 21))
  end

  it "discloses each restricted night of a multi-night pass comp across order, tickets, PDF and email" do
    pass_event = create(:event, :published, organizer_profile: profile, organization: organization, title: "Weekend",
      age_restriction: :all_ages, timezone: "Pacific/Guam")
    night_one = create(:event, :published, organizer_profile: profile, organization: organization, title: "Night 1: Family",
      age_restriction: :all_ages, starts_at: 3.days.from_now, ends_at: 3.days.from_now + 3.hours)
    night_two = create(:event, :published, organizer_profile: profile, organization: organization, title: "Night 2: Lounge",
      age_restriction: :twenty_one_plus, starts_at: 4.days.from_now, ends_at: 4.days.from_now + 3.hours)
    pass = create(:ticket_type, event: pass_event, name: "Weekend Pass", price_cents: 9000, is_pass: true, quantity_available: 10)
    TicketTypeIncludedEvent.create!(ticket_type: pass, included_event: night_one, position: 0)
    TicketTypeIncludedEvent.create!(ticket_type: pass, included_event: night_two, position: 1)
    pass_hold = pass.inventory_allocations.build
    InventoryAllocationManager.new(pass_hold).save!(name: "Pass block", purpose: "sponsor", quantity: 2)
    pass_package = organization.sponsor_packages.create!(name: "Weekend", sponsor: sponsor, event: pass_event,
      claim_deadline_at: 2.days.from_now)
    Sponsors::PackageManager.new(pass_package, actor: user).link!(pass_hold)
    Sponsors::PackageManager.new(pass_package.reload, actor: user).open!

    post "/api/v1/organizer/sponsor_packages/#{pass_package.id}/comps", headers: headers.merge("Idempotency-Key" => "pass"),
      params: { recipients: [{ name: "Ana Cruz", email: "ana@example.test", lines: [{ allocation_id: pass_hold.id, quantity: 1 }] }] },
      as: :json
    expect(response).to have_http_status(:created)
    order = Order.find_by!(source: "sponsor_comp", event: pass_event)
    expect(order).to have_attributes(age_acknowledgement_status: "exempt")
    expect(order.age_acknowledgement_scope).to contain_exactly(include("admission_event_id" => night_two.id, "min_age" => 21))

    get "/api/v1/orders/#{order.id}", headers: guest_headers(order)
    expect(response).to have_http_status(:ok)
    parent = response.parsed_body.fetch("tickets").sole
    children = parent.fetch("child_tickets")
    restricted = children.find { |child| child.dig("event", "id") == night_two.id }
    family = children.find { |child| child.dig("event", "id") == night_one.id }
    expect(restricted["age_disclosure"]).to include("min_age" => 21, "badge" => "21+ · photo ID required")
    expect(family["age_disclosure"]).to be_nil

    child_ticket = order.tickets.find_by!(event: night_two)
    pdf = PDF::Reader.new(StringIO.new(TicketPdfGenerator.new(child_ticket).generate)).pages.map(&:text).join("\n")
    expect(pdf).to include("21+ · photo ID required")
    html = EmailService.prepare_delivery_payload(MessageDelivery.find_by!(order: order, template: "order_confirmation")).fetch("html")
    expect(html).to include("Weekend Pass — Night 2: Lounge (21+ · photo ID required)")
    expect(html).not_to include("Night 1: Family (21+")
  end

  describe "p1.03 encrypted delivery and p1.04 purge" do
    let(:http) { instance_double(Net::HTTP) }

    before do
      allow(EmailService).to receive(:configured?).and_return(true)
      allow(Resend).to receive(:api_key).and_return("re_synthetic_p117_key")
      allow(HTTParty::ConnectionAdapter).to receive(:call).and_return(http)
    end

    def provider_response(status, body)
      response = Net::HTTPResponse::CODE_TO_OBJ.fetch(status.to_s).new("1.1", status.to_s, "Fixture")
      response["content-type"] = "application/json"
      response.body = body
      response.instance_variable_set(:@read, true)
      response
    end

    it "stores the comp confirmation as ciphertext, replays an ambiguous send byte-identically and purges after finalization" do
      ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"] = "true"
      comps([recipient("Ana Cruz", "ana@example.test")])
      order = Order.find_by!(source: "sponsor_comp")
      delivery = MessageDelivery.find_by!(order: order, template: "order_confirmation")
      queued = MessageDeliveryJob.queue_adapter.enqueued_jobs.select do |entry|
        entry["job_class"] == "MessageDeliveryJob" && entry["arguments"].first == delivery.id
      end
      expect(queued.size).to eq(1)
      # The worker picks up the job enqueued after the issuance committed.
      MessageDeliveryJob.queue_adapter.enqueued_jobs.delete(queued.first)

      requests = []
      allow(http).to receive(:request) do |request|
        requests << [request.body.dup, request["Idempotency-Key"]]
        raise IOError, "synthetic response lost after provider acceptance" if requests.one?

        provider_response(200, '{"id":"p117_comp_msg"}')
      end
      expect { MessageDeliveryJob.new.perform(delivery.id) }.to raise_error(IOError)
      expect(delivery.reload).to have_attributes(provider_outcome_unknown: true, content_format: :encrypted)
      raw = ActiveRecord::Base.connection.select_one(
        "SELECT outbound_wire_body, encrypted_outbound_wire_body FROM message_deliveries WHERE id = #{Integer(delivery.id)}"
      )
      expect(raw["outbound_wire_body"]).to be_nil
      expect(raw["encrypted_outbound_wire_body"]).to be_present
      expect(raw["encrypted_outbound_wire_body"]).not_to include("ana@example.test")

      order.update_columns(buyer_name: "Changed After Prepare")
      allow(EmailService).to receive(:prepare_delivery_payload).and_raise("Must never regenerate a prepared request")
      MessageDeliveryJob.new.perform(delivery.id)

      expect(requests.size).to eq(2)
      expect(requests.last).to eq(requests.first)
      expect(JSON.parse(requests.first.first).fetch("html")).to include("21+ · photo ID required")
      expect(delivery.reload).to have_attributes(status: "sent", provider_id: "p117_comp_msg")
      MessageProviderEventProcessor.call(provider_event_id: "evt_p117_delivered", event: {
        "type" => "email.delivered", "created_at" => Time.current.iso8601, "data" => { "email_id" => "p117_comp_msg" }
      })
      expect(delivery.reload.content_finalized_at).to be_present

      allow(ENV).to receive(:[]).and_call_original
      allow(ENV).to receive(:[]).with("DATA_RETENTION_DESTRUCTIVE_ENABLED").and_return("true")
      SiteSetting.instance.update_columns(retention_purge_enabled: true)
      travel_to(delivery.content_finalized_at + 31.days) do
        expect(DataRetention.purge_delivery_content!(delivery.reload)).to be(true)
      end
      expect(delivery.reload.content_purged_at).to be_present
      expect(order.reload).to have_attributes(status: "completed", total_cents: 0)
      expect(order.tickets.sole).to have_attributes(status: "issued", face_value_cents: 4000)
    end
  end
end
