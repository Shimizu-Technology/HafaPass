# frozen_string_literal: true

require "rails_helper"
require Rails.root.join("script/rush_test/scanner_provisioner")

RSpec.describe RushTest::ClerkDevClient do
  let(:calls) { [] }
  let(:test_secret) { "sk_test_0123456789abcdef" }

  def build_client(&responder)
    described_class.new(
      secret_key: test_secret,
      http_requester: lambda do |method:, uri:, headers:, body:|
        calls << { method: method, path: uri.path, headers: headers, body: body && JSON.parse(body) }
        responder.call(method, uri.path, body && JSON.parse(body))
      end
    )
  end

  describe "key safety" do
    it "refuses sk_live_ secret keys before any network call" do
      expect { described_class.new(secret_key: "sk_live_secret123") }
        .to raise_error(described_class::RefusedError, /sk_live_/)
    end

    it "refuses pk_live_ publishable keys" do
      expect { described_class.new(secret_key: test_secret, publishable_key: "pk_live_pub123") }
        .to raise_error(described_class::RefusedError, /pk_live_/)
    end

    it "refuses missing or malformed secret keys" do
      expect { described_class.new(secret_key: "") }.to raise_error(described_class::RefusedError, /required/)
      expect { described_class.new(secret_key: "not_a_clerk_key") }.to raise_error(described_class::RefusedError, /sk_test_/)
    end
  end

  describe "#create_user" do
    it "refuses non-synthetic email addresses" do
      client = build_client { [200, "{}"] }
      expect { client.create_user(email: "real@gmail.com", first_name: "A", last_name: "B", run_tag: "t1") }
        .to raise_error(described_class::RefusedError, /non-synthetic email/)
      expect(calls).to be_empty
    end

    it "falls back to a generated password when the Clerk instance requires passwords" do
      attempt = 0
      client = build_client do |_method, _path, _body|
        attempt += 1
        if attempt == 1
          [422, JSON.generate(errors: [{ code: "form_param_missing", message: "password is required" }])]
        else
          [200, JSON.generate(id: "user_fallback_1")]
        end
      end

      user = client.create_user(email: "load-scanner-r1-1+clerk_test@example.com", first_name: "Load", last_name: "Scanner 1", run_tag: "r1")
      expect(user["id"]).to eq("user_fallback_1")
      expect(calls.size).to eq(2)
      expect(calls[0][:body]).to include("skip_password_requirement" => true)
      expect(calls[1][:body]).to include("skip_password_checks" => true)
      expect(calls[1][:body]["password"]).to start_with("RushTest!")
    end
  end

  describe "#delete_test_user" do
    it "refuses to delete a user that lacks the synthetic load-scanner marker" do
      client = build_client do |method, _path, _body|
        expect(method).to eq(:get)
        [200, JSON.generate(
          id: "user_real_1",
          email_addresses: [{ email_address: "admin@shimizu-technology.com" }],
          public_metadata: {}
        )]
      end

      expect { client.delete_test_user(user_id: "user_real_1") }
        .to raise_error(described_class::RefusedError, /missing load-scanner synthetic marker/)
      expect(calls.map { |call| call[:method] }).to eq([:get])
    end

    it "deletes a marked synthetic scanner user" do
      client = build_client do |method, _path, _body|
        if method == :get
          [200, JSON.generate(
            id: "user_syn_1",
            email_addresses: [{ email_address: "load-scanner-r1-1+clerk_test@example.com" }],
            public_metadata: { hafapass_rush_test: true, rush_run_tag: "r1" }
          )]
        else
          [200, JSON.generate(id: "user_syn_1", deleted: true)]
        end
      end

      result = client.delete_test_user(user_id: "user_syn_1")
      expect(result).to eq({ user_id: "user_syn_1", deleted: true })
      expect(calls.map { |call| call[:method] }).to eq([:get, :delete])
    end

    it "treats a missing Clerk user (404) as already deleted" do
      client = build_client { [404, "{}"] }
      expect(client.delete_test_user(user_id: "user_gone")).to eq({ user_id: "user_gone", deleted: false, reason: "not_found" })
    end
  end
end

RSpec.describe RushTest::ScannerProvisioner do
  let(:profile) { create(:organizer_profile) }
  let(:org) { profile.organization }
  let!(:event) { create(:event, :published, organizer_profile: profile, title: "[LOAD TEST] Copa Rush Free r1", re_entry_mode: "exit_scan") }

  def stub_clerk_client(store: {}, fail_on_user: nil)
    seq = 0
    RushTest::ClerkDevClient.new(
      secret_key: "sk_test_0123456789abcdef",
      http_requester: lambda do |method:, uri:, headers:, body:|
        parsed = body ? JSON.parse(body) : nil
        case [method, uri.path]
        when [:post, "/v1/users"]
          seq += 1
          return [500, JSON.generate(message: "injected Clerk failure")] if fail_on_user && seq == fail_on_user

          uid = "user_load_#{seq}"
          store[uid] = {
            "id" => uid,
            "email_addresses" => parsed["email_address"].map { |addr| { "email_address" => addr } },
            "public_metadata" => parsed["public_metadata"]
          }
          [200, JSON.generate(store[uid])]
        when [:post, "/v1/sessions"]
          sid = "sess_load_#{parsed['user_id']}"
          [200, JSON.generate(id: sid, user_id: parsed["user_id"], status: "active")]
        else
          if method == :post && uri.path.match?(%r{\A/v1/sessions/[^/]+/tokens\z})
            [200, JSON.generate(jwt: "eyJhbGciOiJSUzI1NiJ9.stub.sig")]
          elsif method == :get && uri.path.start_with?("/v1/users/")
            uid = uri.path.delete_prefix("/v1/users/")
            store.key?(uid) ? [200, JSON.generate(store[uid])] : [404, "{}"]
          elsif method == :delete && uri.path.start_with?("/v1/users/")
            uid = uri.path.delete_prefix("/v1/users/")
            store.delete(uid) ? [200, JSON.generate(id: uid, deleted: true)] : [404, "{}"]
          else
            [404, "{}"]
          end
        end
      end
    )
  end

  it "creates N scanner staff users with scan permission on the [LOAD TEST] event and tears them down cleanly" do
    store = {}
    provisioner = described_class.new(clerk_client: stub_clerk_client(store: store))

    result = provisioner.seed!(count: 3, event_ids: [event.id], run_tag: "copa1")

    expect(result[:scanners].size).to eq(3)
    expect(result[:k6_env][:SCANNER_VUS]).to eq("3")
    expect(result[:k6_env][:SCANNER_EVENT_SLUG]).to eq(event.slug)
    expect(result[:k6_env][:SCANNER_SESSIONS].split(",").size).to eq(3)
    expect(store.keys.size).to eq(3)

    result[:scanners].each do |entry|
      user = User.find(entry[:user_id])
      expect(user.role).to eq("attendee")
      expect(OrganizationAuthorization.allowed?(user: user, organization: org, permission: :scan, event: event)).to be(true)
      expect(OrganizationAuthorization.allowed?(user: user, organization: org, permission: :manage_finance, event: event)).to be(false)
    end

    teardown = provisioner.teardown!(clerk_user_ids: result[:teardown_env][:CLERK_USER_IDS].split(","))
    expect(teardown[:deleted].size).to eq(3)
    expect(teardown[:refused]).to be_empty
    expect(store).to be_empty

    result[:scanners].each do |entry|
      user = User.find(entry[:user_id])
      expect(OrganizationAuthorization.allowed?(user: user, organization: org, permission: :scan, event: event)).to be(false)
    end
  end

  it "refuses to assign scanners to a non-[LOAD TEST] event" do
    real_event = create(:event, :published, organizer_profile: profile, title: "Real Tournament")
    provisioner = described_class.new(clerk_client: stub_clerk_client)

    expect { provisioner.seed!(count: 1, event_ids: [real_event.id], run_tag: "bad") }
      .to raise_error(described_class::ProvisionError, /non-\[LOAD TEST\]/)
  end

  it "rolls back already-created Clerk test users if seeding fails partway through" do
    store = {}
    provisioner = described_class.new(clerk_client: stub_clerk_client(store: store, fail_on_user: 3))

    expect { provisioner.seed!(count: 3, event_ids: [event.id], run_tag: "partial") }
      .to raise_error(RushTest::ClerkDevClient::ApiError, /injected Clerk failure/)
    expect(store).to be_empty
    expect(User.where("email LIKE ?", "load-scanner-partial-%")).to be_empty
  end

  it "escapes underscore wildcards in run_tag during teardown so copa_1 does not delete copa-1" do
    store = {}
    provisioner = described_class.new(clerk_client: stub_clerk_client(store: store))

    under = provisioner.seed!(count: 1, event_ids: [event.id], run_tag: "copa_1")
    dash = provisioner.seed!(count: 1, event_ids: [event.id], run_tag: "copa-1")

    teardown = provisioner.teardown!(run_tag: "copa_1")

    expect(teardown[:deleted]).to eq([under[:scanners][0][:clerk_user_id]])
    expect(teardown[:errors]).to be_empty
    expect(store.keys).to eq([dash[:scanners][0][:clerk_user_id]])

    under_user = User.find(under[:scanners][0][:user_id])
    dash_user = User.find(dash[:scanners][0][:user_id])
    expect(OrganizationAuthorization.allowed?(user: under_user, organization: org, permission: :scan, event: event)).to be(false)
    expect(OrganizationAuthorization.allowed?(user: dash_user, organization: org, permission: :scan, event: event)).to be(true)
  end

  it "matches the full run tag during teardown so copa does not delete copa-east" do
    store = {}
    provisioner = described_class.new(clerk_client: stub_clerk_client(store: store))

    copa = provisioner.seed!(count: 1, event_ids: [event.id], run_tag: "copa")
    east = provisioner.seed!(count: 1, event_ids: [event.id], run_tag: "copa-east")

    teardown = provisioner.teardown!(run_tag: "copa")

    expect(teardown[:deleted]).to eq([copa[:scanners][0][:clerk_user_id]])
    expect(store.keys).to eq([east[:scanners][0][:clerk_user_id]])
    east_user = User.find(east[:scanners][0][:user_id])
    expect(OrganizationAuthorization.allowed?(user: east_user, organization: org, permission: :scan, event: event)).to be(true)
  end

  it "continues teardown after a Clerk API error and still revokes access for confirmed deletions" do
    store = {}
    provisioner = described_class.new(clerk_client: stub_clerk_client(store: store))
    seeded = provisioner.seed!(count: 3, event_ids: [event.id], run_tag: "partialtd")
    uids = seeded[:scanners].map { |entry| entry[:clerk_user_id] }
    failing_uid = uids[1]

    flaky_client = RushTest::ClerkDevClient.new(
      secret_key: "sk_test_0123456789abcdef",
      http_requester: lambda do |method:, uri:, headers:, body:|
        uid = uri.path.delete_prefix("/v1/users/")
        if method == :delete && uid == failing_uid
          [503, JSON.generate(message: "service unavailable")]
        elsif method == :get
          store.key?(uid) ? [200, JSON.generate(store[uid])] : [404, "{}"]
        elsif method == :delete
          store.delete(uid) ? [200, JSON.generate(id: uid, deleted: true)] : [404, "{}"]
        else
          [404, "{}"]
        end
      end
    )

    flaky_provisioner = described_class.new(clerk_client: flaky_client)
    teardown = flaky_provisioner.teardown!(clerk_user_ids: uids)

    expect(teardown[:deleted]).to eq([uids[0], uids[2]])
    expect(teardown[:refused]).to be_empty
    expect(teardown[:errors].size).to eq(1)
    expect(teardown[:errors][0][:clerk_user_id]).to eq(failing_uid)
    expect(teardown[:errors][0][:error]).to include("HTTP 503")
    expect(teardown[:revoked_db_users]).to eq(2)

    expect(OrganizationAuthorization.allowed?(user: User.find(seeded[:scanners][0][:user_id]), organization: org, permission: :scan, event: event)).to be(false)
    expect(OrganizationAuthorization.allowed?(user: User.find(seeded[:scanners][1][:user_id]), organization: org, permission: :scan, event: event)).to be(true)
    expect(OrganizationAuthorization.allowed?(user: User.find(seeded[:scanners][2][:user_id]), organization: org, permission: :scan, event: event)).to be(false)
  end
end
