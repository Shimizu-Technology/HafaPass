# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Api::V1::Admin::Translations", type: :request do
  let(:admin) { create(:user, :admin) }
  let(:organizer) { create(:user) }

  describe "GET /api/v1/admin/translations/rollout_status" do
    it "rejects unauthenticated and non-admin callers" do
      get "/api/v1/admin/translations/rollout_status"
      expect(response).to have_http_status(:unauthorized)

      get "/api/v1/admin/translations/rollout_status", headers: auth_headers(organizer)
      expect(response).to have_http_status(:forbidden)
    end

    it "returns the serving process rollout posture and sorted allowlist event IDs to platform admins" do
      use_configured_switches
      allow(ApplicationRevision).to receive(:current).and_return("A" * 40)
      stub_const("ENV", ENV.to_h.merge(
        "HAFAPASS_ENABLED_LOCALES" => "en,ja",
        "HAFAPASS_PREVIEW_LOCALES" => "ko,pt",
        "HAFAPASS_MACHINE_TRANSLATION" => "true",
        "HAFAPASS_MACHINE_TRANSLATION_EVENT_IDS" => "405, 12, 405, 0, -3, nope, 88",
        "HAFAPASS_ROLLOUT_ID" => "rollout-2027-02-01-preview"
      ))

      get "/api/v1/admin/translations/rollout_status", headers: auth_headers(admin)

      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(response.parsed_body).to eq(
        "revision" => "a" * 40,
        "enabled_locales" => %w[en ja],
        "preview_locales" => %w[ko pt],
        "machine_translation" => true,
        "machine_translation_allowlist_event_ids" => [12, 88, 405],
        "machine_translation_allowlist_count" => 3,
        "rollout_id" => "rollout-2027-02-01-preview"
      )
    end

    it "defaults to English-only flags-off posture when env vars are unset" do
      allow(ApplicationRevision).to receive(:current).and_return("c" * 40)

      get "/api/v1/admin/translations/rollout_status", headers: auth_headers(admin)

      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(response.parsed_body).to eq(
        "revision" => "c" * 40,
        "enabled_locales" => ["en"],
        "preview_locales" => [],
        "machine_translation" => false,
        "machine_translation_allowlist_event_ids" => [],
        "machine_translation_allowlist_count" => 0,
        "rollout_id" => nil
      )
    end
  end
end
