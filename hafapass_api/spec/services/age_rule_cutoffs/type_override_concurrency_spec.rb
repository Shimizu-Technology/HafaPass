# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "p1.08 type override tightening concurrency", :non_transactional do
  self.use_transactional_tests = false

  around do |example|
    previous = ENV["HAFAPASS_CHECKOUT_LOCK_TIMEOUT_MS"]
    ENV["HAFAPASS_CHECKOUT_LOCK_TIMEOUT_MS"] = "8000"
    example.run
  ensure
    ENV["HAFAPASS_CHECKOUT_LOCK_TIMEOUT_MS"] = previous
  end

  after do
    connection = ApplicationRecord.connection
    database = connection.pool.db_config.database
    raise "Isolated test database required (got #{database})" unless database.match?(/\Ahafapass_(?:p108|api)_test\z/)

    connection.execute("TRUNCATE TABLE audit_logs, age_rule_cutoffs, event_changes, event_notice_dispatches, users, organizer_profiles, events, site_settings, checkout_attempts CASCADE")
  end

  let(:organizer) { create(:organizer_profile) }
  let(:organization) { organizer.organization }
  let(:actor) { organizer.user }
  let(:event) { create(:event, :published, organizer_profile: organizer, age_restriction: :all_ages, starts_at: 2.hours.from_now, ends_at: 6.hours.from_now) }
  let(:ticket_type) { create(:ticket_type, event: event) }

  def while_blocked(lock, contender)
    pids = Queue.new
    worker = nil
    ApplicationRecord.transaction do
      lock.call
      db = ApplicationRecord.connection
      owner_pid = db.select_value("SELECT pg_backend_pid()")
      worker = Thread.new do
        ApplicationRecord.connection_pool.with_connection do |connection|
          pids << connection.select_value("SELECT pg_backend_pid()")
          contender.call
        end
      end
      worker_pid = Timeout.timeout(3) { pids.pop }
      expect(worker_pid).not_to eq(owner_pid)
      Timeout.timeout(5) do
        until db.select_value(ApplicationRecord.sanitize_sql_array(
            ["SELECT ? = ANY(pg_blocking_pids(?))", owner_pid, worker_pid]))
          raise "Contender did not wait for the first transaction" unless worker.alive?

          Thread.pass
        end
      end
      yield if block_given?
    end
    Timeout.timeout(10) { worker.value }
  ensure
    worker&.join(10)
  end

  it "concurrent type update blocks on the ticket type lock then commits its override" do
    lock = -> {
      organization.lock!("FOR KEY SHARE")
      event.lock!("FOR NO KEY UPDATE")
      ticket_type.lock!
    }

    org_id = organization.id
    event_id = event.id
    type_id = ticket_type.id

    contender = -> {
      ActiveRecord::Base.transaction do
        Organization.lock("FOR KEY SHARE").find(org_id)
        Event.lock("FOR NO KEY UPDATE").find(event_id)
        tt = TicketType.lock.find(type_id)
        tt.update!(age_restriction_override: 1)
      end
    }

    while_blocked(lock, contender)

    expect(ticket_type.reload.age_restriction_override).to eq(1)
  end

  it "pass type tightening blocks on event lock and commits cutoffs" do
    night = create(:event, :published, organizer_profile: organizer, starts_at: 2.hours.from_now, ends_at: 6.hours.from_now)
    pass_type = create(:ticket_type, event: event, is_pass: true)
    pass_type.ticket_type_included_events.create!(included_event: night, position: 0)

    lock = -> {
      organization.lock!("FOR KEY SHARE")
      Passes::Locking.lock_events!([event, night])
      pass_type.lock!
    }

    org_id = organization.id
    event_id = event.id
    night_id = night.id
    pass_id = pass_type.id

    contender = -> {
      ActiveRecord::Base.transaction do
        Organization.lock("FOR KEY SHARE").find(org_id)
        Passes::Locking.lock_events!([Event.find(event_id), Event.find(night_id)])
        tt = TicketType.lock.find(pass_id)
        tt.update!(age_restriction_override: 2)
        AgeRuleCutoffs::TypeOverrideTightening.call(
          ticket_type: tt.reload,
          previous_override: nil,
          new_override: 2,
          actor: actor
        )
      end
    }

    while_blocked(lock, contender)

    expect(pass_type.reload.age_restriction_override).to eq(2)
    expect(AgeRuleCutoff.where(selling_ticket_type_id: pass_type.id).count).to eq(1)
  end
end
