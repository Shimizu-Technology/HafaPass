# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Sponsor claim migrations schema" do
  let(:connection) { ActiveRecord::Base.connection }

  it "sponsor_claim_links table exists with expected columns" do
    expect(connection.table_exists?(:sponsor_claim_links)).to be(true)

    columns = connection.columns(:sponsor_claim_links).map(&:name)
    %w[id sponsor_package_id token_digest token_salt secret_version generation
       expires_at revoked_at created_by_user_id created_at updated_at].each do |col|
      expect(columns).to include(col), "Missing column: #{col}"
    end
  end

  it "sponsor_claims table exists with expected columns" do
    expect(connection.table_exists?(:sponsor_claims)).to be(true)

    columns = connection.columns(:sponsor_claims).map(&:name)
    %w[id sponsor_package_id sponsor_claim_link_id claim_key_digest request_digest
       status lease_owner_digest lease_expires_at recipient_count blind_receipt
       created_at updated_at].each do |col|
      expect(columns).to include(col), "Missing column: #{col}"
    end
  end

  it "orders table has sponsor_claim_id and ordinal columns" do
    columns = connection.columns(:orders).map(&:name)
    expect(columns).to include("sponsor_claim_id")
    expect(columns).to include("sponsor_claim_recipient_ordinal")
  end

  it "sponsor_claim_links has unique index on token_digest" do
    indexes = connection.indexes(:sponsor_claim_links)
    digest_index = indexes.find { |idx| idx.columns == ["token_digest"] }
    expect(digest_index).to be_present
    expect(digest_index.unique).to be(true)
  end

  it "sponsor_claims has unique index on package + key digest" do
    indexes = connection.indexes(:sponsor_claims)
    key_index = indexes.find { |idx| idx.columns.sort == %w[claim_key_digest sponsor_package_id] }
    expect(key_index).to be_present
    expect(key_index.unique).to be(true)
  end

  it "schema.rb matches migrations (no pending diff)" do
    pending_migrations = ActiveRecord::MigrationContext.new(
      Rails.root.join("db/migrate")
    ).open.pending_migrations
    expect(pending_migrations).to be_empty, "#{pending_migrations.map(&:version).join(', ')} pending"
  end
end
