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
    expect(hold.reload.issued_quantity).to eq(3)

    get path, headers: headers
    expect(response.parsed_body).to include("comp_issuance_enabled" => true)
    expect(response.parsed_body.fetch("lines").sole).to include("issued_quantity" => 3, "remaining_quantity" => 1)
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
    expect(response).to have_http_status(:not_found).or have_http_status(:forbidden).or have_http_status(:unauthorized)

    delivery = MessageDelivery.find_by!(order: ana, template: "order_confirmation")
    html = EmailService.prepare_delivery_payload(delivery).fetch("html")
    expect(html).to include("21+ · photo ID required")
    expect(html).not_to include("Ben Reyes", "ben@example.test")
    expect(WaiverSigningLink.where(order: ana).pluck(:recipient_email)).to eq(["ana@example.test"])
    expect(WaiverSigningLink.where(order: ben).pluck(:recipient_email)).to eq(["ben@example.test"])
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
