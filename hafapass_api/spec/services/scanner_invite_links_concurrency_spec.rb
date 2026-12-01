# frozen_string_literal: true

require "rails_helper"

# Two-connection PostgreSQL concurrency specs for volunteer scanner invite links
# (docs/LOCKING.md). Verifies that concurrent joins hitting max_uses serialize
# cleanly under user -> organization -> event -> link locks with zero deadlocks
# and zero over-redemption.
RSpec.describe "Scanner invite link concurrency", :non_transactional do
  self.use_transactional_tests = false

  def clean_test_data
    unless Rails.env.test? && ActiveRecord::Base.connection_db_config.database.end_with?("_test")
      raise "Isolated test database required"
    end

    ActiveRecord::Base.connection.execute(<<~SQL)
      TRUNCATE TABLE event_scanner_invite_redemptions, event_scanner_invite_links, event_staff_assignments,
        scanner_devices, audit_logs, audit_write_failures, organizations, users, organizer_profiles, events,
        organization_invitation_dispatches, site_settings
      RESTART IDENTITY CASCADE
    SQL
  end

  before do
    raise "Concurrency fixtures require test" unless Rails.env.test?

    clean_test_data
  end

  after do
    clean_test_data
    expect(ActiveRecord::Base.connection_pool.stat[:busy]).to be <= 1
  end

  def run_concurrently(count)
    ready = Queue.new
    go = Queue.new
    results = Array.new(count)
    threads = count.times.map do |idx|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do |conn|
          conn.execute("SET lock_timeout = '5s'")
          ready << idx
          go.pop
          results[idx] = begin
            [:ok, yield(idx)]
          rescue StandardError => e
            [:error, e]
          ensure
            conn.execute("RESET lock_timeout")
          end
        end
      end
    end

    count.times { ready.pop }
    count.times { go << true }
    threads.each(&:join)
    results
  end

  let(:owner) { create(:user) }
  let(:profile) { create(:organizer_profile, :verified, user: owner) }
  let(:organization) { profile.organization }
  let(:event) do
    create(:event, :published,
      organization: organization,
      organizer_profile: profile,
      starts_at: 1.hour.from_now,
      ends_at: 6.hours.from_now)
  end

  it "admits exactly one volunteer when two connections concurrently race on a max_uses: 1 link" do
    link, raw_token = ScannerInvites::Manager.create!(event: event, actor: owner, label: "Single slot", max_uses: 1)
    volunteers = [create(:user), create(:user)]

    outcomes = run_concurrently(2) do |idx|
      ScannerInvites::Manager.join!(token: raw_token, user: User.find(volunteers[idx].id))
    end

    successes = outcomes.select { |kind, _| kind == :ok }
    failures = outcomes.select { |kind, _| kind == :error }

    expect(successes.size).to eq(1)
    expect(failures.size).to eq(1)
    expect(failures.first.last).to be_a(ScannerInvites::Manager::UnprocessableError)
    expect(failures.first.last.message).to include("volunteer limit")

    expect(link.reload.uses_count).to eq(1)
    expect(link.redemptions.count).to eq(1)
    expect(event.event_staff_assignments.where(role: :scanner).count).to eq(1)
  end

  it "admits exactly two volunteers when three connections race on a max_uses: 2 link" do
    link, raw_token = ScannerInvites::Manager.create!(event: event, actor: owner, label: "Two slots", max_uses: 2)
    volunteers = 3.times.map { create(:user) }

    outcomes = run_concurrently(3) do |idx|
      ScannerInvites::Manager.join!(token: raw_token, user: User.find(volunteers[idx].id))
    end

    expect(outcomes.count { |kind, _| kind == :ok }).to eq(2)
    expect(outcomes.count { |kind, _| kind == :error }).to eq(1)
    expect(link.reload.uses_count).to eq(2)
    expect(link.redemptions.count).to eq(2)
  end

  it "keeps concurrent double-taps by the same volunteer idempotent with one redemption" do
    link, raw_token = ScannerInvites::Manager.create!(event: event, actor: owner, label: "Double tap", max_uses: 1)
    volunteer = create(:user)

    outcomes = run_concurrently(2) do |_idx|
      ScannerInvites::Manager.join!(token: raw_token, user: User.find(volunteer.id))
    end

    expect(outcomes.map(&:first)).to eq([:ok, :ok])
    expect(outcomes.map { |_, res| res.fetch(:already_joined) }).to contain_exactly(false, true)
    expect(link.reload.uses_count).to eq(1)
    expect(link.redemptions.count).to eq(1)
    expect(event.event_staff_assignments.where(user: volunteer, role: :scanner).count).to eq(1)
  end

  it "serializes a volunteer join racing against organizer link revocation without deadlocking" do
    link, raw_token = ScannerInvites::Manager.create!(event: event, actor: owner, label: "Race revoke", max_uses: 5)
    volunteer = create(:user)

    outcomes = run_concurrently(2) do |idx|
      if idx == 0
        ScannerInvites::Manager.join!(token: raw_token, user: User.find(volunteer.id))
      else
        ScannerInvites::Manager.revoke_link!(link: EventScannerInviteLink.find(link.id), actor: User.find(owner.id))
      end
    end

    join_outcome, revoke_outcome = outcomes
    expect(revoke_outcome.first).to eq(:ok)
    expect(link.reload.status).to eq("revoked")

    if join_outcome.first == :ok
      expect(link.uses_count).to eq(1)
      expect(link.redemptions.count).to eq(1)
    else
      expect(join_outcome.last).to be_a(ScannerInvites::Manager::UnprocessableError)
      expect(link.uses_count).to eq(0)
      expect(link.redemptions.count).to eq(0)
    end
  end
end
