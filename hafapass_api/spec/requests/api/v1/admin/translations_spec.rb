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

    it "returns the serving process rollout posture and exact allowlist tokens with invalid count to platform admins" do
      use_configured_switches
      allow(ApplicationRevision).to receive(:current).and_return("A" * 40)
      stub_const("ENV", ENV.to_h.merge(
        "HAFAPASS_ENABLED_LOCALES" => "en,ja,ko,zh,zh-Hant,tl,pt",
        "HAFAPASS_LOCALE_PREVIEW_LOCALES" => "ko,pt,fil",
        "HAFAPASS_MACHINE_TRANSLATION" => "true",
        "HAFAPASS_MACHINE_TRANSLATION_EVENT_IDS" => "405, 12, 405, 0, -3, nope, 88",
        "HAFAPASS_ROLLOUT_ID" => "rollout-2027-02-01-preview"
      ))

      get "/api/v1/admin/translations/rollout_status", headers: auth_headers(admin)

      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(response.parsed_body).to eq(
        "revision" => "a" * 40,
        "enabled_locales" => %w[en ko ja zh-Hant zh tl pt],
        "preview_locales" => %w[ko tl pt],
        "machine_translation" => true,
        "machine_translation_allowlist_scope" => "allowlist",
        "machine_translation_allowlist_event_ids" => %w[12 88 405 -3 0 nope],
        "machine_translation_allowlist_count" => 6,
        "machine_translation_allowlist_invalid_count" => 3,
        "rollout_id" => "rollout-2027-02-01-preview"
      )
    end

    it "distinguishes junk-only allowlist tokens from a blank all-events allowlist" do
      use_configured_switches
      allow(ApplicationRevision).to receive(:current).and_return("b" * 40)
      stub_const("ENV", ENV.to_h.merge(
        "HAFAPASS_MACHINE_TRANSLATION" => "true",
        "HAFAPASS_MACHINE_TRANSLATION_EVENT_IDS" => "abc"
      ))

      get "/api/v1/admin/translations/rollout_status", headers: auth_headers(admin)

      expect(response).to have_http_status(:ok)
      expect(response.parsed_body).to include(
        "machine_translation_allowlist_scope" => "allowlist",
        "machine_translation_allowlist_event_ids" => ["abc"],
        "machine_translation_allowlist_count" => 1,
        "machine_translation_allowlist_invalid_count" => 1
      )
    end

    it "defaults to English-only flags-off posture with allowlist scope 'all' when env vars are unset" do
      use_configured_switches
      allow(ApplicationRevision).to receive(:current).and_return("c" * 40)
      stub_const("ENV", ENV.to_h.except(
        "HAFAPASS_ENABLED_LOCALES",
        "HAFAPASS_LOCALE_PREVIEW_LOCALES",
        "HAFAPASS_MACHINE_TRANSLATION",
        "HAFAPASS_MACHINE_TRANSLATION_EVENT_IDS",
        "HAFAPASS_TRANSLATION_ALLOWLIST_EVENT_IDS",
        "HAFAPASS_ROLLOUT_ID"
      ))

      get "/api/v1/admin/translations/rollout_status", headers: auth_headers(admin)

      expect(response).to have_http_status(:ok)
      expect(response.headers["Cache-Control"]).to eq("private, no-store")
      expect(response.parsed_body).to eq(
        "revision" => "c" * 40,
        "enabled_locales" => ["en"],
        "preview_locales" => [],
        "machine_translation" => false,
        "machine_translation_allowlist_scope" => "all",
        "machine_translation_allowlist_event_ids" => [],
        "machine_translation_allowlist_count" => 0,
        "machine_translation_allowlist_invalid_count" => 0,
        "rollout_id" => nil
      )
    end
  end
end
