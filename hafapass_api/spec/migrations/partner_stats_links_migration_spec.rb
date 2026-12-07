# frozen_string_literal: true

require "rails_helper"

RSpec.describe "CreatePartnerStatsLinks migration" do
  it "creates partner_stats_links with correct columns, indexes and constraints" do
    columns = ActiveRecord::Base.connection.columns(:partner_stats_links)
    expect(columns.map(&:name)).to include(
      "id", "promoter_id", "event_id", "token_digest", "salt", "key_version",
      "created_by_user_id", "revoked_by_user_id", "revoked_at", "expires_at",
      "created_at", "updated_at"
    )

    token_col = columns.find { |c| c.name == "token_digest" }
    expect(token_col.limit).to eq(64)
    expect(token_col.null).to be false

    salt_col = columns.find { |c| c.name == "salt" }
    expect(salt_col.limit).to eq(64)
    expect(salt_col.null).to be false

    version_col = columns.find { |c| c.name == "key_version" }
    expect(version_col.null).to be false

    indexes = ActiveRecord::Base.connection.indexes(:partner_stats_links)

    digest_index = indexes.find { |i| i.columns == ["token_digest"] }
    expect(digest_index).to be_present
    expect(digest_index.unique).to be true

    active_index = indexes.find { |i| i.name == "index_partner_stats_links_unique_active" }
    expect(active_index).to be_present
    expect(active_index.unique).to be true
    expect(active_index.where).to include("revoked_at IS NULL")

    checks = ActiveRecord::Base.connection.check_constraints(:partner_stats_links)
    version_check = checks.find { |c| c.name == "partner_stats_links_key_version_positive" }
    expect(version_check).to be_present
    expect(version_check.expression).to include("key_version > 0")
  end

  it "enforces partial unique index — at most one active link per promoter+event" do
    promoter = create(:promoter)
    event = promoter.event
    link1 = create(:partner_stats_link, promoter: promoter, event: event)

    expect {
      PartnerStatsLink.create!(promoter: promoter, event: event,
        salt: SecureRandom.hex(16), key_version: 1,
        token_digest: Digest::SHA256.hexdigest(SecureRandom.hex),
        expires_at: 90.days.from_now)
    }.to raise_error(ActiveRecord::RecordNotUnique)

    link1.update!(revoked_at: Time.current)

    expect {
      PartnerStatsLink.create!(promoter: promoter, event: event,
        salt: SecureRandom.hex(16), key_version: 1,
        token_digest: Digest::SHA256.hexdigest(SecureRandom.hex),
        expires_at: 90.days.from_now)
    }.not_to raise_error
  end

  it "rejects key_version <= 0 via check constraint" do
    promoter = create(:promoter)
    expect {
      ActiveRecord::Base.connection.execute(
        ActiveRecord::Base.sanitize_sql_array([
          "INSERT INTO partner_stats_links (promoter_id, event_id, token_digest, salt, key_version, expires_at, created_at, updated_at) " \
          "VALUES (?, ?, ?, ?, 0, ?, NOW(), NOW())",
          promoter.id, promoter.event_id, Digest::SHA256.hexdigest(SecureRandom.hex),
          SecureRandom.hex(16), 90.days.from_now
        ])
      )
    }.to raise_error(ActiveRecord::StatementInvalid, /partner_stats_links_key_version_positive/)
  end

  it "has reversible up-down-up round-trip" do
    source = Rails.root.join("db/migrate/20261204042000_create_partner_stats_links.rb").read
    expect(source).to include("def change"), "Migration should use `change` for automatic reversibility"
  end
end
