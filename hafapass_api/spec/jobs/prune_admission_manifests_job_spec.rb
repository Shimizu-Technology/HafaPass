# frozen_string_literal: true

require "rails_helper"

RSpec.describe PruneAdmissionManifestsJob do
  it "is scheduled daily in config/recurring.yml for production and test" do
    schedule = YAML.safe_load(Rails.root.join("config/recurring.yml").read, aliases: true)

    %w[production test].each do |env_name|
      entry = schedule.fetch(env_name).fetch("admission_manifest_retention")
      expect(entry.fetch("class")).to eq("PruneAdmissionManifestsJob")
      expect(entry.fetch("schedule")).to eq("every day at 17:30 UTC")
    end
  end

  it "prunes eligible superseded manifests and logs counts without PII" do
    now = Time.zone.parse("2026-10-25 03:30:00 UTC")
    ended_at = now - 10.days
    profile = create(:organizer_profile)
    event = create(
      :event,
      :published,
      organization: profile.organization,
      organizer_profile: profile,
      title: "Secret Tournament Title",
      starts_at: ended_at - 4.hours,
      ends_at: ended_at
    )
    create(
      :admission_manifest,
      organization: profile.organization,
      event: event,
      version: 1,
      generated_at: ended_at - 2.hours,
      expires_at: ended_at + 12.hours
    )
    latest = create(
      :admission_manifest,
      organization: profile.organization,
      event: event,
      version: 2,
      generated_at: ended_at - 1.hour,
      expires_at: ended_at + 12.hours
    )

    logged = []
    allow(Rails.logger).to receive(:info) { |msg| logged << msg }

    result = described_class.perform_now(at: now)

    expect(result).to have_attributes(deleted: 1, events_checked: 1, batches: 1, reached_limit: false)
    expect(event.admission_manifests.pluck(:id)).to eq([latest.id])
    summary = logged.find { |line| line.to_s.include?("[AdmissionManifestRetention]") }
    expect(summary).to include("deleted=1", "events_checked=1", "batches=1", "reached_limit=false")
    expect(summary).not_to include(event.title, latest.digest)
  end
end
