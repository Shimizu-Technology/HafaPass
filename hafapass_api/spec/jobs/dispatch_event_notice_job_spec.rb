# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe DispatchEventNoticeJob, :non_transactional do
  include ActiveJob::TestHelper
  self.use_transactional_tests = false

  before { clean_data }
  after { clean_data }

  def clean_data
    raise "Isolated test database required" unless Rails.env.test? && Event.connection_db_config.database.end_with?("_test")

    Event.connection.execute("TRUNCATE TABLE audit_logs, events, users, organizations RESTART IDENTITY CASCADE")
  end

  it "queues only after commit and allows another connection to write the event during fanout" do
    event = create(:event, :published)
    create(:order, :completed, event: event)
    fanout_entered = Queue.new
    release_fanout = Queue.new
    actions = Queue.new
    allow(EmailService).to receive(:send_event_change_notifications_async).and_wrap_original do |original, change|
      fanout_entered << Event.connection.select_value("SELECT pg_backend_pid()")
      Timeout.timeout(8) { release_fanout.pop }
      original.call(change)
    end

    change = nil
    Event.transaction do
      event.lock!("FOR NO KEY UPDATE")
      change = event.event_changes.create!(change_type: "postponed", urgent: true, occurred_at: Time.current,
        before_data: { status: "published" }, after_data: { status: "postponed" })
      change.dispatch_notice!
      expect(DispatchEventNoticeJob).not_to have_been_enqueued
    end

    dispatch_id = change.notice_dispatch.id
    expect(DispatchEventNoticeJob).to have_been_enqueued.with(dispatch_id)
    thread = Thread.new do
      Event.connection_pool.with_connection { described_class.perform_now(dispatch_id) }
    rescue StandardError => error
      actions << error
    end
    worker_pid = Timeout.timeout(8) { fanout_entered.pop }
    expect(Event.connection.select_value("SELECT pg_backend_pid()")).not_to eq(worker_pid)

    Event.transaction do
      Event.connection.execute("SET LOCAL lock_timeout = '1s'")
      current = Event.lock("FOR NO KEY UPDATE").find(event.id)
      current.update!(short_description: "Updated while notice fanout was paused")
    end

    release_fanout << true
    Timeout.timeout(8) { thread.join }
    raise actions.pop unless actions.empty?

    expect(EventNoticeDispatch.find(dispatch_id).dispatched_at).to be_present
    expect(MessageDelivery.where(event: event, template: "event_change").count).to eq(1)
  ensure
    release_fanout << true if thread&.alive?
    thread&.join(9)
  end
end
