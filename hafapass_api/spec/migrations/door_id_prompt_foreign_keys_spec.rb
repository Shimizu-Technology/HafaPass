# frozen_string_literal: true

require "rails_helper"
require "timeout"

%w[
  20261204031000_add_admission_id_evidence
  20261204031010_add_door_id_prompt_event_foreign_key
  20261204031020_add_door_id_prompt_scanner_device_foreign_key
  20261204031030_add_door_id_prompt_ticket_foreign_key
  20261204031040_add_door_id_prompt_admission_action_foreign_key
  20261204031200_validate_admission_id_evidence
  20261204031300_remove_previous_admission_kind_constraint
].each { |migration| require Rails.root.join("db/migrate", migration) }

RSpec.describe "Door ID prompt foreign keys" do
  self.use_transactional_tests = false

  let(:foreign_keys) do
    [AddDoorIdPromptEventForeignKey, AddDoorIdPromptScannerDeviceForeignKey, AddDoorIdPromptTicketForeignKey,
      AddDoorIdPromptAdmissionActionForeignKey]
  end

  def connection
    ActiveRecord::Base.connection
  end

  def fixture
    event = create(:event, :published, starts_at: 3.days.from_now)
    night = create(:event, :published, organizer_profile: event.organizer_profile, starts_at: 4.days.from_now)
    type = create(:ticket_type, event: event, pass_transfer_cap: 1)
    TicketTypeIncludedEvent.create!(ticket_type: type, included_event: night, position: 0)
    order = create(:order, event: event)
    parent = create(:ticket, event: event, order: order, ticket_type: type)
    child = Passes::Issuance.call(order: order, parent_ticket: parent).sole
    recipient = create(:user)
    allow(ClerkIdentity).to receive(:email_matches?).with(user: recipient, email: recipient.email).and_return(true)
    allow(EmailService).to receive(:send_ticket_transfer_async)
    transfer = TicketTransfers::Manager.create!(ticket: parent, recipient_email: recipient.email)
    [night, child, recipient, transfer]
  end

  def create_prompt_table
    connection.transaction { AddAdmissionIdEvidence.new.send(:create_prompts) }
  end

  def install_separate_foreign_keys
    foreign_keys.each { |migration| connection.transaction { migration.new.migrate(:up) } }
  end

  def create_with_original_inline_references
    connection.create_table(:door_id_prompts) do |table|
      table.references :event, null: false, foreign_key: true
      table.references :scanner_device, null: false, foreign_key: true
      table.references :ticket, null: false, foreign_key: true
      table.references :admission_action, foreign_key: true, index: { unique: true }
    end
  end

  def observe_ticket_lock_wait(waiting, holder)
    Timeout.timeout(6) do
      loop do
        break if connection.select_value("SELECT #{holder} = ANY(pg_blocking_pids(#{waiting}))")

        sleep 0.01
      end
    end
    connection.select_rows(<<~SQL)
      SELECT relation::regclass::text, mode, granted FROM pg_locks
      WHERE pid = #{waiting} AND relation IN ('events'::regclass, 'tickets'::regclass)
    SQL
  end

  def race_transfer_against_ddl(inline:)
    night, child, recipient, transfer = fixture
    generation = night.reload.admission_manifest_generation
    pid_queue = Queue.new
    trace = []
    ddl_thread = nil
    ddl_wait = nil
    transfer_error = nil
    connection.drop_table(:door_id_prompts)
    subscriber = lambda do |*, payload|
      next unless Thread.current == Thread.main

      sql = payload.fetch(:sql)
      trace << sql
      next if ddl_thread || !sql.match?(/UPDATE "tickets".*"scan_credential_version"/)

      transfer_pid = connection.select_value("SELECT pg_backend_pid()").to_i
      ddl_thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          pid_queue << connection.select_value("SELECT pg_backend_pid()").to_i
          connection.execute("SET lock_timeout = '5s'")
          if inline
            create_with_original_inline_references
          else
            create_prompt_table
            install_separate_foreign_keys
          end
        ensure
          connection.execute("RESET lock_timeout")
        end
        :committed
      rescue ActiveRecord::Deadlocked => e
        e
      end
      ddl_wait = observe_ticket_lock_wait(Timeout.timeout(6) { pid_queue.pop }, transfer_pid)
    end

    begin
      ActiveSupport::Notifications.subscribed(subscriber, "sql.active_record") do
        TicketTransfers::Manager.accept!(token: TicketTransferCredential.issue(transfer), user: recipient)
      end
    rescue ActiveRecord::Deadlocked => e
      transfer_error = e
    end
    ddl_result = Timeout.timeout(8) { ddl_thread.value }
    event_lock = trace.index { |sql| sql.match?(/FROM "events".*FOR NO KEY UPDATE/) }
    ticket_lock = trace.index { |sql| sql.match?(/FROM "tickets".*FOR UPDATE/) }
    ticket_write = trace.index { |sql| sql.match?(/UPDATE "tickets".*"scan_credential_version"/) }
    event_write = trace.index { |sql| sql.match?(/UPDATE "events".*admission_manifest_generation/) }
    expect([event_lock, ticket_lock, ticket_write, event_write]).to all(be_a(Integer))
    expect([event_lock, ticket_lock, ticket_write, event_write]).to eq([event_lock, ticket_lock, ticket_write, event_write].sort)
    expect(ddl_wait).to include(["tickets", "ShareRowExclusiveLock", false])

    if inline
      expect(ddl_wait).to include(["events", "ShareRowExclusiveLock", true])
      expect([transfer_error, ddl_result].grep(ActiveRecord::Deadlocked).sole.cause).to be_a(PG::TRDeadlockDetected)
    else
      expect(ddl_wait).not_to include(["events", "ShareRowExclusiveLock", true])
      expect(transfer_error).to be_nil
      expect(ddl_result).to eq(:committed)
      expect(child.reload.holder_user).to eq(recipient)
      expect(night.reload.admission_manifest_generation).to be > generation
      expect(transfer.reload).to be_accepted
      expect(connection.foreign_keys(:door_id_prompts)).to all(satisfy { |fk| !fk.validate? })
    end
  ensure
    if ddl_thread&.alive?
      ddl_thread.kill
      ddl_thread.join
    end
    connection.drop_table(:door_id_prompts, if_exists: true)
    create_prompt_table
    install_separate_foreign_keys
    connection.transaction { ValidateAdmissionIdEvidence.new.migrate(:up) }
  end

  it "observes the original inline DDL deadlocking the outgoing pass transfer" do
    race_transfer_against_ddl(inline: true)
  end

  it "commits the four independent FK transactions and the outgoing pass transfer" do
    race_transfer_against_ddl(inline: false)
  end

  it "refuses to start rollback both during an in-flight write and with committed evidence" do
    ticket = create(:ticket)
    uuid = SecureRandom.uuid
    written, finish = Queue.new, Queue.new
    writer = Thread.new do
      ActiveRecord::Base.connection_pool.with_connection do
        AdmissionAction.transaction do
          AdmissionAction.create!(event: ticket.event, organization: ticket.event.organization, ticket: ticket,
            action_uuid: uuid, kind: :admit, source: :manual, result: :accepted,
            reason_code: "admitted", occurred_at: Time.current, received_at: Time.current,
            occupancy_day: Time.zone.today, credential_hash: "a" * 64, id_check_outcome: "ok",
            id_check_min_age: 18, id_check_rule_version: 1, id_check_service_day: Time.zone.today)
          written << true
          Timeout.timeout(6) { finish.pop }
        end
      end
    end
    Timeout.timeout(6) { written.pop }
    rollback = -> { connection.transaction { RemovePreviousAdmissionKindConstraint.new.migrate(:down) } }
    expect(&rollback).to raise_error(ActiveRecord::LockWaitTimeout)
    finish << true
    Timeout.timeout(6) { writer.value }
    expect(&rollback).to raise_error(ActiveRecord::IrreversibleMigration, /evidence and issued prompts must be preserved/)
    expect(AdmissionAction.find_by!(action_uuid: uuid)).to have_attributes(id_check_outcome: "ok", credential_hash: "a" * 64)
    expect(connection.foreign_keys(:door_id_prompts).size).to eq(4)
    expect(connection.index_exists?(:admission_actions, [:ticket_id, :occupancy_day, :received_at],
      name: "index_admission_actions_on_ticket_day_id_evidence")).to be(true)
  ensure
    writer&.kill if writer&.alive?
    writer&.join
  end
end
