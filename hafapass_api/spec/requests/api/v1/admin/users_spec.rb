require "rails_helper"

RSpec.describe "Api::V1::Admin::Users", type: :request do
  include ActiveSupport::Testing::TimeHelpers

  let(:admin) { create(:user, :admin) }
  let(:user) { create(:user, role: :attendee) }
  let(:headers) { auth_headers(admin) }

  describe "PATCH /api/v1/admin/users/:id" do
    it "allows an admin to assign a supported role" do
      patch "/api/v1/admin/users/#{user.id}", params: { role: "support" }, headers: headers

      expect(response).to have_http_status(:ok)
      expect(user.reload).to be_support
      expect(AuditLog.where(auditable: user, actor_user: admin, action: "user.role_updated")).to exist
    end

    it "rejects an unsupported role without changing the user" do
      patch "/api/v1/admin/users/#{user.id}", params: { role: "super_admin" }, headers: headers

      expect(response).to have_http_status(:unprocessable_content)
      expect(response.parsed_body).to include("error" => "Invalid role")
      expect(user.reload).to be_attendee
    end

    it "sets admin_since on promotion, clears it on demotion, and resets it on re-promotion" do
      start_time = Time.current.change(usec: 0) - 1.hour
      travel_to(start_time) do
        patch "/api/v1/admin/users/#{user.id}", params: { role: "admin" }, headers: headers
        expect(response).to have_http_status(:ok)
        expect(user.reload).to be_admin
        expect(user.admin_since).to eq(start_time)

        travel_to(start_time + 20.minutes)
        patch "/api/v1/admin/users/#{user.id}", params: { role: "attendee" }, headers: headers
        expect(response).to have_http_status(:ok)
        expect(user.reload).to be_attendee
        expect(user.admin_since).to be_nil

        travel_to(start_time + 40.minutes)
        patch "/api/v1/admin/users/#{user.id}", params: { role: "admin" }, headers: headers
        expect(response).to have_http_status(:ok)
        expect(user.reload).to be_admin
        expect(user.admin_since).to eq(start_time + 40.minutes)
      end
    end
  end
end


RSpec.describe "Api::V1::Admin::OrganizerProfiles", type: :request do
  let(:admin) { create(:user, :admin) }
  let(:profile) { create(:organizer_profile) }

  it "lets an admin record organizer verification without bypassing payout evidence" do
    patch "/api/v1/admin/organizer_profiles/#{profile.id}", params: {
      verification_status: "verified", payout_ready: true
    }, headers: auth_headers(admin)

    expect(response).to have_http_status(:ok)
    expect(profile.reload).to be_verification_status_verified
    expect(profile.organization).not_to be_payout_ready
    expect(profile.verified_by_user).to eq(admin)
    expect(AuditLog.where(auditable: profile, action: "organizer.verification_updated")).to exist
  end
end
