# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Organization policy capabilities in API config", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:profile) { create(:organizer_profile) }
  let(:organization) { profile.organization }
  let(:other_organization) { create(:organization) }
  let(:organizer) { profile.user }
  let(:organizer_headers) { auth_headers(organizer) }
  let(:org_header) { { "X-Organization-Id" => organization.id.to_s } }
  let(:switches) { %w[age_no_refund_disclosure sponsor_public_claims captain_entered_player_lists] }
  let(:all_on) { switches.index_with(true) }
  let(:all_off) { switches.index_with(false) }

  around do |example|
    keys = %w[HAFAPASS_LAUNCH_SCOPE HAFAPASS_LAUNCH_CAPABILITIES PUBLIC_WEB_URL]
    keys += switches.flat_map { |name| ["HAFAPASS_ALLOWLIST_#{name.upcase}", "HAFAPASS_POLICY_REVISION_#{name.upcase}"] }
    original = ENV.to_h.slice(*keys)
    keys.each { |key| ENV.delete(key) }
    ENV["HAFAPASS_LAUNCH_SCOPE"] = "full"
    ENV["PUBLIC_WEB_URL"] = "https://example.test"
    freeze_time { example.run }
  ensure
    keys.each { |key| ENV[key] = original[key] }
  end

  before do
    switches.each { |name| ENV["HAFAPASS_ALLOWLIST_#{name.upcase}"] = organization.id.to_s }
  end

  def fetch_config(**options)
    get "/api/v1/config", **options
    expect(response).to have_http_status(:ok)
    expect(response.headers["Cache-Control"].split(",").map(&:strip)).to contain_exactly("private", "no-store")
    response.parsed_body
  end

  def measure_policy_approval
    counts = { lookups: 0, digests: 0 }
    allow(PolicyRegistry).to receive(:registry_digest).and_wrap_original do |original, **options|
      counts[:digests] += 1
      original.call(**options)
    end
    count_queries = lambda do |_name, _start, _finish, _id, payload|
      # Count cached SQL events too, since they still trigger approval evaluation.
      counts[:lookups] += 1 if payload.fetch(:sql).include?('FROM "platform_capability_reviews"')
    end
    ActiveSupport::Notifications.subscribed(count_queries, "sql.active_record") { yield }
    counts
  end

  it "gives a member only the selected organization's effective values alongside the unchanged global fields" do
    create(:organization_membership, organization: other_organization, user: organizer, role: :manager)
    global = fetch_config
    expect(global.fetch("launch_capabilities")).to include(all_off)
    expect(global.fetch("launch_capabilities")).to include("ticket_transfers" => true)
    expect(global).not_to have_key("organization_capabilities")

    allowlisted = fetch_config(headers: organizer_headers, params: { organization_id: organization.id })
    expect(allowlisted.except("organization_capabilities")).to eq(global)
    expect(allowlisted.fetch("organization_capabilities")).to eq(
      "organization_id" => organization.id, "capabilities" => global.fetch("launch_capabilities").merge(all_on)
    )

    flags_off = fetch_config(headers: organizer_headers.merge("X-Organization-Id" => other_organization.id.to_s),
      params: { organization_id: organization.id })
    expect(flags_off.except("organization_capabilities")).to eq(global)
    expect(flags_off.fetch("organization_capabilities")).to eq(
      "organization_id" => other_organization.id, "capabilities" => global.fetch("launch_capabilities")
    )
  end

  it "returns the global response for anonymous, unauthorized and platform-admin requests and absent org selection" do
    global = fetch_config
    expect(fetch_config(headers: org_header)).to eq(global)
    expect(fetch_config(params: { organization_id: organization.id })).to eq(global)
    expect(fetch_config(headers: organizer_headers)).to eq(global)
    expect(fetch_config(headers: auth_headers(create(:user)).merge(org_header))).to eq(global)
    expect(fetch_config(headers: auth_headers(create(:user, :admin)).merge(org_header))).to eq(global)

    allow(ClerkAuthenticator).to receive(:verify).with("invalid").and_return(nil)
    expect(fetch_config(headers: org_header.merge("Authorization" => "Bearer invalid"))).to eq(global)
  end

  it "returns the same global response for unknown IDs and malformed selectors, including an invalid header over a valid query" do
    global = fetch_config
    unknown_id = other_organization.id
    other_organization.destroy!
    expect(fetch_config(headers: organizer_headers, params: { organization_id: unknown_id })).to eq(global)

    ["#{organization.id}junk", "0", "-1", "1.0", "+1", "9223372036854775808", ["#{organization.id}"], { id: organization.id }].each do |invalid|
      expect(fetch_config(headers: organizer_headers, params: { organization_id: invalid })).to eq(global)
    end
    ["", "invalid", unknown_id.to_s].each do |header|
      expect(fetch_config(headers: organizer_headers.merge("X-Organization-Id" => header),
        params: { organization_id: organization.id })).to eq(global)
    end
  end

  it "loses the override on the next request after membership is revoked or removed" do
    global = fetch_config
    member = create(:user)
    membership = create(:organization_membership, organization: organization, user: member, role: :manager)
    headers = auth_headers(member).merge(org_header)
    expect(fetch_config(headers: headers).dig("organization_capabilities", "capabilities")).to include(all_on)

    membership.update!(status: :revoked)
    expect(fetch_config(headers: headers)).to eq(global)
    membership.destroy!
    expect(fetch_config(headers: headers)).to eq(global)
  end

  it "does not treat a current scanner-link redemption as an organization membership" do
    global = fetch_config
    event = create(:event, :published, organizer_profile: profile, organization: organization)
    scanner = create(:user)

    post "/api/v1/organizer/events/#{event.id}/scanner_invite_links", headers: organizer_headers.merge(org_header)
    expect(response).to have_http_status(:created)
    token = response.parsed_body.fetch("token")
    post "/api/v1/scanner_invites/join", params: { token: token }, headers: auth_headers(scanner)
    expect(response).to have_http_status(:ok)
    expect(scanner.event_scanner_invite_redemptions.effective.where(organization: organization)).to exist
    expect(scanner.organization_memberships).not_to exist
    expect(fetch_config(headers: auth_headers(scanner).merge(org_header))).to eq(global)
  end

  it "matches the ordinary organizer show and switcher JSON for both organizations" do
    create(:organization_membership, organization: other_organization, user: organizer, role: :manager)
    [organization, other_organization].each do |org|
      headers = organizer_headers.merge("X-Organization-Id" => org.id.to_s)
      capabilities = fetch_config(headers: headers).fetch("organization_capabilities").fetch("capabilities")
      get "/api/v1/organizer/organization", headers: headers
      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"].split(",").map(&:strip)).to contain_exactly("private", "no-store")
      expect(response.parsed_body).to include("id" => org.id, "name" => org.name, "launch_capabilities" => capabilities)
      expect(capabilities).to include(org == organization ? all_on : all_off)
    end

    get "/api/v1/organizer/organizations", headers: organizer_headers
    expect(response).to have_http_status(:ok)
    capabilities_by_org = response.parsed_body.to_h { |row| [row.fetch("id"), row.fetch("launch_capabilities").slice(*switches)] }
    expect(capabilities_by_org).to eq(organization.id => all_on, other_organization.id => all_off)
  end

  it "keeps an organizer admin view without membership at global values" do
    headers = auth_headers(create(:user, :admin)).merge(org_header)
    get "/api/v1/organizer/organization", headers: headers
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body).to include("id" => organization.id, "admin_view" => true)
    expect(response.parsed_body.fetch("launch_capabilities")).to include(all_off)
  end

  it "resolves staging allowlists without querying for register approval" do
    allow(Rails).to receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new("staging"))
    create(:organization_membership, organization: other_organization, user: organizer, role: :manager)
    headers = organizer_headers

    expect(measure_policy_approval do
      config = fetch_config(headers: headers.merge(org_header))
      expect(config.fetch("launch_capabilities")).to include(all_off)
      expect(config.dig("organization_capabilities", "capabilities")).to include(all_on)

      get "/api/v1/organizer/organizations", headers: headers
      expect(response).to have_http_status(:ok)
      capabilities = response.parsed_body.to_h { |row| [row.fetch("id"), row.fetch("launch_capabilities").slice(*switches)] }
      expect(capabilities).to eq(organization.id => all_on, other_organization.id => all_off)
    end).to eq(lookups: 0, digests: 0)
  end

  context "with all three production revisions configured" do
    let(:switch_revisions) { switches.each_with_index.to_h { |name, index| [name, "fixture-revision-#{index + 1}"] } }
    let(:promoted_register) do
      YAML.safe_load_file(PolicyRegistry::DOCUMENT_PATH).merge(
        "version" => "register-fixture", "effective_date" => "2020-01-01", "policy_switch_revisions" => switch_revisions
      )
    end
    let(:admin) { create(:user, :admin) }
    let(:member_headers) do
      create(:organization_membership, organization: other_organization, user: organizer, role: :manager)
      organizer_headers.merge("X-Organization-Id" => other_organization.id.to_s)
    end

    before do
      allow(Rails).to receive(:env).and_return(ActiveSupport::EnvironmentInquirer.new("production"))
      allow(PolicyRegistry).to receive(:registry).and_return(promoted_register)
      switch_revisions.each { |name, revision| ENV["HAFAPASS_POLICY_REVISION_#{name.upcase}"] = revision }
    end

    def approve_register
      PlatformCapabilityReviews::Manager.quick_approve!(capability: "policy_register", actor: admin)
    end

    it "checks approval once for anonymous config" do
      approve_register

      expect(measure_policy_approval do
        expect(fetch_config.fetch("launch_capabilities")).to include(all_on)
      end).to eq(lookups: 1, digests: 1)
    end

    it "shares one approval lookup across global and member config" do
      approve_register
      headers = member_headers

      expect(measure_policy_approval do
        config = fetch_config(headers: headers)
        expect(config.fetch("launch_capabilities")).to include(all_on)
        expect(config.dig("organization_capabilities", "capabilities")).to include(all_on)
      end).to eq(lookups: 1, digests: 1)
    end

    it "shares one approval lookup with the payout terms in config" do
      payouts = promoted_register.dig("documents", "organizer-agreement", "sections").find { |section| section["heading"] == "Payouts" }
      payouts["payout_terms"] = "bank_transfer_with_reserve"
      approve_register

      expect(measure_policy_approval do
        config = fetch_config
        expect(config.fetch("launch_capabilities")).to include(all_on)
        expect(config.fetch("organizer_payout_terms")).to eq("bank_transfer_with_reserve")
      end).to eq(lookups: 1, digests: 1)
    end

    it "checks approval once for ten switcher memberships" do
      approve_register
      member = create(:user)
      organizations = create_list(:organization, 10)
      organizations.each { |org| create(:organization_membership, organization: org, user: member, role: :manager) }
      headers = auth_headers(member)

      expect(measure_policy_approval do
        get "/api/v1/organizer/organizations", headers: headers
        expect(response).to have_http_status(:ok)
        capabilities = response.parsed_body.to_h { |row| [row.fetch("id"), row.fetch("launch_capabilities").slice(*switches)] }
        expect(capabilities).to eq(organizations.to_h { |org| [org.id, all_on] })
      end).to eq(lookups: 1, digests: 1)
    end

    it "digests the deployed register once when four historical approvals do not match" do
      approvals = Array.new(4) do |index|
        allow(PolicyRegistry).to receive(:registry).and_return(promoted_register.merge("version" => "history-#{index}"))
        approval = approve_register
        travel 1.second
        approval
      end
      allow(PolicyRegistry).to receive(:registry).and_return(promoted_register)
      headers = member_headers

      expect(measure_policy_approval do
        config = fetch_config(headers: headers)
        expect(config.fetch("launch_capabilities")).to include(all_off)
        expect(config.dig("organization_capabilities", "capabilities")).to include(all_off)
      end).to eq(lookups: 1, digests: 1)

      oldest_register = promoted_register.merge("version" => "history-0")
      allow(PolicyRegistry).to receive(:registry).and_return(oldest_register)
      config = fetch_config(headers: headers)
      expect(config.dig("organization_capabilities", "capabilities")).to include(all_on)
      expect(PlatformCapabilities.active_approval("policy_register")).to eq(approvals.first)

      revised_switches = switch_revisions.merge("sponsor_public_claims" => "replacement-sponsor-revision")
      ENV["HAFAPASS_POLICY_REVISION_SPONSOR_PUBLIC_CLAIMS"] = revised_switches.fetch("sponsor_public_claims")
      allow(PolicyRegistry).to receive(:registry).and_return(oldest_register.merge("policy_switch_revisions" => revised_switches))
      expect(fetch_config(headers: headers).dig("organization_capabilities", "capabilities")).to include(all_off)
    end

    it "rechecks approval after revocation, replacement and expiry between requests" do
      headers = member_headers
      approval = approve_register
      expect(fetch_config(headers: headers).dig("organization_capabilities", "capabilities")).to include(all_on)

      PlatformCapabilityReviews::Manager.revoke!(approval: approval, actor: admin, reason: "Fixture approval withdrawn")
      expect(fetch_config(headers: headers).dig("organization_capabilities", "capabilities")).to include(all_off)

      replacement = approve_register
      expect(fetch_config(headers: headers).dig("organization_capabilities", "capabilities")).to include(all_on)

      travel_to(replacement.expires_at, with_usec: true)
      expect(fetch_config(headers: headers).dig("organization_capabilities", "capabilities")).to include(all_off)
    end
  end
end
