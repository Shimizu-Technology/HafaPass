require "rails_helper"

RSpec.describe "OG Meta Endpoints", type: :request do
  let(:organizer_profile) { create(:organizer_profile, :verified) }
  let(:event) do
    create(:event,
      title: "Beach Party 2026",
      slug: "beach-party-2026",
      description: "Join us for the biggest beach party on Guam!",
      cover_image_url: nil,
      status: :published,
      organizer_profile: organizer_profile
    )
  end

  before do
    url = "https://storage.invalid/uploads/beach.jpg"
    ImageUploadReceipt.create!(user: organizer_profile.user, organization: organizer_profile.organization,
      source_key: "pending/beach", final_key: "uploads/beach.jpg", public_url: url, completed_at: Time.current)
    event.update!(cover_image_url: url)
  end

  describe "GET /og/events/:slug" do
    it "returns HTML with OG meta tags for a published event" do
      create(:ticket_type, event: event, price_cents: 2500)
      get "/og/events/#{event.slug}"

      expect(response).to have_http_status(:ok)
      expect(response.content_type).to include("text/html")

      body = response.body
      expect(body).to include('og:title')
      expect(body).to include(event.title)
      expect(body).to include('og:description')
      expect(body).to include('og:image')
      expect(body).to include(event.cover_image_url)
      expect(body).to include('twitter:card')
      expect(body).to include('summary_large_image')
      expect(body).to include('Beach Party 2026 · From $27.25 (includes fees)')
      expect(body.scan('From $27.25 (includes fees)').length).to be >= 4
      expect(body).to include("#{PublicSiteUrl.base}/events/#{event.slug}")
    end

    %w[postponed cancelled].each do |status|
      it "describes a previously published #{status} event without a sale price" do
        event.update!(status: status, published_at: 1.day.ago)
        create(:ticket_type, event: event, price_cents: 2500)
        get "/og/events/#{event.slug}"

        expect(response).to have_http_status(:ok)
        expect(response.body).to include(%(property="og:title" content="#{status.capitalize}: #{event.title}"))
        expect(response.body).not_to include("From $")
      end
    end

    it "keeps unpublished cancellations hidden" do
      event.update!(status: :cancelled, published_at: nil)
      get "/og/events/#{event.slug}"
      expect(response).to have_http_status(:not_found)
    end

    it "uses public event verification rules when the verification gate is enabled or disabled" do
      event.update!(status: :postponed, published_at: 1.day.ago)
      organizer_profile.update!(verification_status: :unverified)
      allow(OrganizerProfile).to receive(:verification_gate_enabled?).and_return(true)
      get "/og/events/#{event.slug}"
      expect(response).to have_http_status(:not_found)
      allow(OrganizerProfile).to receive(:verification_gate_enabled?).and_return(false)
      get "/og/events/#{event.slug}"
      expect(response).to have_http_status(:ok)
      expect(response.body).to include("Postponed: #{event.title}")
    end

    it "returns 404 for non-existent event" do
      get "/og/events/nonexistent-event"

      expect(response).to have_http_status(:not_found)
    end

    it "returns 404 for draft events" do
      draft_event = create(:event, status: :draft, organizer_profile: organizer_profile)

      get "/og/events/#{draft_event.slug}"

      expect(response).to have_http_status(:not_found)
    end

    it "uses default OG image when event has no cover image" do
      event.update!(cover_image_url: nil)

      get "/og/events/#{event.slug}"

      expect(response).to have_http_status(:ok)
      expect(response.body).to include("og-default.jpg")
    end

    it "truncates description to 160 characters" do
      long_description = "A" * 300
      event.update!(description: long_description)

      get "/og/events/#{event.slug}"

      expect(response).to have_http_status(:ok)
      # The truncated description should be in the HTML
      expect(response.body).not_to include("A" * 300)
    end
  end
end
