# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Organizer partner stats links", type: :request do
  let(:profile) { create(:organizer_profile) }
  let(:organization) { profile.organization }
  let(:event) { create(:event, :published, organizer_profile: profile) }
  let!(:promoter) { create(:promoter, event: event, name: "Alpha", code: "ALPHA", commission_bps: 1000) }

  def member(role)
    create(:organization_membership, organization: organization, user: create(:user), role: role).user
  end

  def headers_for(user)
    auth_headers(user).merge("X-Organization-Id" => organization.id.to_s)
  end

  let(:owner) { profile.user }
  let(:finance_user) { member(:finance) }
  let(:marketer) { member(:marketer) }
  let(:manager) { member(:manager) }

  before { allow(ClerkIdentity).to receive(:verified_email_addresses).and_return([]) }

  describe "POST create" do
    it "creates a link for finance user" do
      post "/api/v1/organizer/events/#{event.id}/partner_stats_links",
        params: { promoter_id: promoter.id }, headers: headers_for(finance_user)
      expect(response).to have_http_status(:created)
      body = response.parsed_body
      expect(body["promoter_id"]).to eq(promoter.id)
      expect(body["event_id"]).to eq(event.id)
      expect(body["active"]).to be true
    end

    it "creates a link for owner" do
      post "/api/v1/organizer/events/#{event.id}/partner_stats_links",
        params: { promoter_id: promoter.id }, headers: headers_for(owner)
      expect(response).to have_http_status(:created)
    end

    it "creates a link for manager" do
      post "/api/v1/organizer/events/#{event.id}/partner_stats_links",
        params: { promoter_id: promoter.id }, headers: headers_for(manager)
      expect(response).to have_http_status(:created)
    end

    it "rejects marketing-only user" do
      post "/api/v1/organizer/events/#{event.id}/partner_stats_links",
        params: { promoter_id: promoter.id }, headers: headers_for(marketer)
      expect(response).to have_http_status(:forbidden)
    end

    it "rejects duplicate active link" do
      create(:partner_stats_link, promoter: promoter, event: event)
      post "/api/v1/organizer/events/#{event.id}/partner_stats_links",
        params: { promoter_id: promoter.id }, headers: headers_for(finance_user)
      expect(response).to have_http_status(:unprocessable_entity)
    end

    it "creates successfully when an expired unrevoked link exists" do
      expired = create(:partner_stats_link, promoter: promoter, event: event)
      expired.update_columns(expires_at: 1.day.ago)
      post "/api/v1/organizer/events/#{event.id}/partner_stats_links",
        params: { promoter_id: promoter.id }, headers: headers_for(finance_user)
      expect(response).to have_http_status(:created)
      expect(expired.reload.revoked_at).to be_present
      expect(PartnerStatsLink.active.where(promoter_id: promoter.id, event_id: event.id).count).to eq(1)
    end

    it "rejects cross-event promoter" do
      other_event = create(:event, :published, organizer_profile: profile)
      other_promoter = create(:promoter, event: other_event)
      post "/api/v1/organizer/events/#{event.id}/partner_stats_links",
        params: { promoter_id: other_promoter.id }, headers: headers_for(finance_user)
      expect(response).to have_http_status(:not_found)
    end

    it "rejects cross-org event" do
      other_event = create(:event, :published)
      post "/api/v1/organizer/events/#{other_event.id}/partner_stats_links",
        params: { promoter_id: promoter.id }, headers: headers_for(finance_user)
      expect(response).to have_http_status(:not_found)
    end

    it "sets expires_at from event effective_ends_at + 90 days" do
      post "/api/v1/organizer/events/#{event.id}/partner_stats_links",
        params: { promoter_id: promoter.id }, headers: headers_for(finance_user)
      link = PartnerStatsLink.last
      expect(link.expires_at).to be_within(1.second).of(event.effective_ends_at + 90.days)
    end

    it "records an audit log" do
      expect {
        post "/api/v1/organizer/events/#{event.id}/partner_stats_links",
          params: { promoter_id: promoter.id }, headers: headers_for(finance_user)
      }.to change { AuditLog.where(action: "partner_stats_link.created").count }.by(1)
    end

    it "rejects create when the 90-day sharing window has ended without mutating rows" do
      allow_any_instance_of(Event).to receive(:effective_ends_at).and_return(91.days.ago)
      post "/api/v1/organizer/events/#{event.id}/partner_stats_links",
        params: { promoter_id: promoter.id }, headers: headers_for(finance_user)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("sharing window")
      expect(PartnerStatsLink.where(promoter_id: promoter.id, event_id: event.id).count).to eq(0)
    end
  end

  describe "GET show" do
    it "returns active link" do
      link = create(:partner_stats_link, promoter: promoter, event: event)
      get "/api/v1/organizer/events/#{event.id}/partner_stats_links",
        params: { promoter_id: promoter.id }, headers: headers_for(finance_user)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["id"]).to eq(link.id)
    end

    it "returns null when no active link" do
      get "/api/v1/organizer/events/#{event.id}/partner_stats_links",
        params: { promoter_id: promoter.id }, headers: headers_for(finance_user)
      expect(response).to have_http_status(:ok)
      expect(response.parsed_body["link"]).to be_nil
    end

    it "sets no-store cache header" do
      get "/api/v1/organizer/events/#{event.id}/partner_stats_links",
        params: { promoter_id: promoter.id }, headers: headers_for(finance_user)
      expect(response.headers["Cache-Control"]).to include("no-store")
    end
  end

  describe "POST reveal" do
    let!(:link) { create(:partner_stats_link, promoter: promoter, event: event) }

    it "returns the raw token for finance user" do
      post "/api/v1/organizer/events/#{event.id}/partner_stats_links/reveal",
        params: { promoter_id: promoter.id }, headers: headers_for(finance_user)
      expect(response).to have_http_status(:ok)
      fragment = response.parsed_body["fragment_url"]
      expect(fragment).to be_present
      expect(PartnerStatsLink.find_by_raw_token(fragment)).to eq(link)
    end

    it "rejects marketing-only user even with an existing link" do
      post "/api/v1/organizer/events/#{event.id}/partner_stats_links/reveal",
        params: { promoter_id: promoter.id }, headers: headers_for(marketer)
      expect(response).to have_http_status(:forbidden)
      expect(response.body).not_to include(link.raw_token)
    end

    it "records an audit log" do
      expect {
        post "/api/v1/organizer/events/#{event.id}/partner_stats_links/reveal",
          params: { promoter_id: promoter.id }, headers: headers_for(finance_user)
      }.to change { AuditLog.where(action: "partner_stats_link.revealed").count }.by(1)
    end
  end

  describe "POST rotate" do
    let!(:original_link) { create(:partner_stats_link, promoter: promoter, event: event) }
    let(:original_token) { original_link.raw_token }

    it "revokes old link and creates new one atomically" do
      post "/api/v1/organizer/events/#{event.id}/partner_stats_links/rotate",
        params: { promoter_id: promoter.id }, headers: headers_for(finance_user)
      expect(response).to have_http_status(:ok)
      body = response.parsed_body
      expect(body["id"]).not_to eq(original_link.id)
      expect(body["active"]).to be true
      expect(original_link.reload.revoked_at).to be_present
    end

    it "rejects the old credential immediately after rotation" do
      old_token = original_token
      post "/api/v1/organizer/events/#{event.id}/partner_stats_links/rotate",
        params: { promoter_id: promoter.id }, headers: headers_for(finance_user)
      found = PartnerStatsLink.find_by_raw_token(old_token)
      expect(found).to be_present
      expect(found.active?).to be false
    end

    it "rejects marketing-only user" do
      post "/api/v1/organizer/events/#{event.id}/partner_stats_links/rotate",
        params: { promoter_id: promoter.id }, headers: headers_for(marketer)
      expect(response).to have_http_status(:forbidden)
    end

    it "rotates successfully when an expired unrevoked link exists" do
      original_link.update_columns(expires_at: 1.day.ago)
      post "/api/v1/organizer/events/#{event.id}/partner_stats_links/rotate",
        params: { promoter_id: promoter.id }, headers: headers_for(finance_user)
      expect(response).to have_http_status(:ok)
      expect(original_link.reload.revoked_at).to be_present
      expect(PartnerStatsLink.active.where(promoter_id: promoter.id, event_id: event.id).count).to eq(1)
    end

    it "rejects rotate when the 90-day sharing window has ended without mutating rows" do
      allow_any_instance_of(Event).to receive(:effective_ends_at).and_return(91.days.ago)
      post "/api/v1/organizer/events/#{event.id}/partner_stats_links/rotate",
        params: { promoter_id: promoter.id }, headers: headers_for(finance_user)
      expect(response).to have_http_status(:unprocessable_entity)
      expect(response.parsed_body["error"]).to include("sharing window")
      expect(original_link.reload.revoked_at).to be_nil
    end
  end

  describe "POST revoke" do
    let!(:link) { create(:partner_stats_link, promoter: promoter, event: event) }

    it "revokes the active link for finance user" do
      post "/api/v1/organizer/events/#{event.id}/partner_stats_links/revoke",
        params: { promoter_id: promoter.id }, headers: headers_for(finance_user)
      expect(response).to have_http_status(:ok)
      expect(link.reload.revoked_at).to be_present
      expect(response.parsed_body["active"]).to be false
    end

    it "rejects marketing-only user" do
      post "/api/v1/organizer/events/#{event.id}/partner_stats_links/revoke",
        params: { promoter_id: promoter.id }, headers: headers_for(marketer)
      expect(response).to have_http_status(:forbidden)
    end

    it "returns 404 when no active link" do
      link.revoke!(user: finance_user)
      post "/api/v1/organizer/events/#{event.id}/partner_stats_links/revoke",
        params: { promoter_id: promoter.id }, headers: headers_for(finance_user)
      expect(response).to have_http_status(:not_found)
    end
  end
end
