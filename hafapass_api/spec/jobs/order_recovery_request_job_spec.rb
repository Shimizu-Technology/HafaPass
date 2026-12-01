# frozen_string_literal: true

require "rails_helper"
require "stringio"

RSpec.describe OrderRecoveryRequestJob, type: :job do
  include ActiveSupport::Testing::TimeHelpers

  it "uses the emails queue, disables argument logging, and caps email-only recovery at 100 orders" do
    expect(described_class.queue_name).to eq("emails")
    expect(described_class.log_arguments).to be(false)
    expect(described_class::MAX_RECOVERY_ORDERS).to eq(100)
  end

  it "does not write buyer email or order reference to ActiveJob logs" do
    secret_email = "private-buyer@example.com"
    secret_reference = "HP-PRIV9988"
    io = StringIO.new
    logger = ActiveSupport::Logger.new(io)
    original_logger = ActiveJob::Base.logger
    ActiveJob::Base.logger = logger

    begin
      described_class.perform_later(email: secret_email, reference: secret_reference, request_id: "req-no-log")
      described_class.perform_now(email: secret_email, reference: secret_reference, request_id: "req-no-log")
    ensure
      ActiveJob::Base.logger = original_logger
    end

    expect(io.string).to include("OrderRecoveryRequestJob")
    expect(io.string).not_to include(secret_email)
    expect(io.string).not_to include(secret_reference)
  end

  it "filters buyer_email and reference in Rails parameter logging" do
    filter = ActiveSupport::ParameterFilter.new(Rails.application.config.filter_parameters)
    filtered = filter.filter("buyer_email" => "private@example.com", "reference" => "HP-AB12CD34")

    expect(filtered["buyer_email"]).to eq("[FILTERED]")
    expect(filtered["reference"]).to eq("[FILTERED]")
  end

  it "counts every non-failed MessageDelivery status toward the cooldown and allows retry after definite failure" do
    order = create(:order, user: nil, buyer_email: "states@example.com")
    allow(EmailService).to receive(:send_order_recovery_async)

    MessageDelivery.statuses.each_key do |status|
      next if status == "failed"

      delivery = create(:message_delivery, order: order, event: order.event, template: "order_recovery",
        recipient: "states@example.com", status: status)

      described_class.perform_now(email: "states@example.com", request_id: "req-#{status}")
      expect(EmailService).not_to have_received(:send_order_recovery_async),
        "expected status #{status.inspect} to enforce cooldown"
      delivery.destroy!
    end

    create(:message_delivery, order: order, event: order.event, template: "order_recovery",
      recipient: "states@example.com", status: :failed, provider_outcome_unknown: false, attempts: 0)

    described_class.perform_now(email: "states@example.com", request_id: "req-after-definite-fail")
    expect(EmailService).to have_received(:send_order_recovery_async).once
      .with(order, idempotency_key: "order-recovery/req-after-definite-fail")
  end

  it "does not create a second delivery when the same request_id is replayed after the cooldown" do
    order = create(:order, user: nil, buyer_email: "replay@example.com")
    request_id = SecureRandom.uuid

    described_class.perform_now(email: "replay@example.com", request_id: request_id)
    delivery = MessageDelivery.find_by!(idempotency_key: "order-recovery/#{request_id}")
    delivery.update!(status: :delivered, delivered_at: Time.current, created_at: 10.minutes.ago)

    expect {
      described_class.perform_now(email: "replay@example.com", request_id: request_id)
    }.not_to change(MessageDelivery, :count)
  end

  it "treats a failed delivery with an ambiguous provider outcome as active for cooldown while retryable" do
    order = create(:order, user: nil, buyer_email: "ambiguous@example.com")
    allow(EmailService).to receive(:send_order_recovery_async)

    # Ambiguous failure within cooldown (provider_outcome_unknown: true)
    ambiguous = create(:message_delivery,
      order: order,
      event: order.event,
      template: "order_recovery",
      recipient: "ambiguous@example.com",
      status: :failed,
      provider: "resend",
      provider_outcome_unknown: true,
      attempts: 1,
      provider_attempted_at: 30.seconds.ago,
      created_at: 30.seconds.ago)

    described_class.perform_now(email: "ambiguous@example.com", request_id: "req-within-cooldown")
    expect(EmailService).not_to have_received(:send_order_recovery_async)

    # Still blocked after the 2-minute cooldown while within the 23h provider replay window
    ambiguous.update_columns(created_at: 10.minutes.ago, provider_attempted_at: 10.minutes.ago)
    described_class.perform_now(email: "ambiguous@example.com", request_id: "req-after-cooldown-retryable")
    expect(EmailService).not_to have_received(:send_order_recovery_async)

    # Legacy Resend ambiguous shape (attempts > 0, provider_attempted_at: nil, provider_id: nil)
    ambiguous.update_columns(provider_outcome_unknown: false, provider_attempted_at: nil, created_at: 10.minutes.ago)
    described_class.perform_now(email: "ambiguous@example.com", request_id: "req-legacy-ambiguous")
    expect(EmailService).not_to have_received(:send_order_recovery_async)

    # Once past the 23h provider replay window, recovery is allowed again
    ambiguous.update_columns(
      provider_outcome_unknown: true,
      provider_attempted_at: 24.hours.ago,
      created_at: 24.hours.ago
    )
    described_class.perform_now(email: "ambiguous@example.com", request_id: "req-after-replay-window")
    expect(EmailService).to have_received(:send_order_recovery_async).once
      .with(order, idempotency_key: "order-recovery/req-after-replay-window")
  end

  it "skips an order that was claimed by a user before the order lock was acquired" do
    user = create(:user)
    order = create(:order, user: nil, buyer_email: "claimed@example.com")
    allow(EmailService).to receive(:send_order_recovery_async)

    allow_any_instance_of(described_class).to receive(:find_recoverable_orders).and_wrap_original do |original, **kwargs|
      result = original.call(**kwargs)
      Order.where(id: order.id).update_all(user_id: user.id)
      result
    end

    described_class.perform_now(email: "claimed@example.com")

    expect(EmailService).not_to have_received(:send_order_recovery_async)
  end
end

RSpec.describe OrderRecoveryRequestJob, "stranded delivery replay recovery", :non_transactional do
  self.use_transactional_tests = false

  def clean_test_data
    unless Rails.env.test? && ActiveRecord::Base.connection_db_config.database.end_with?("_test")
      raise "Isolated test database required"
    end

    ActiveRecord::Base.connection.execute(<<~SQL)
      TRUNCATE TABLE audit_logs, audit_write_failures, solid_queue_jobs, runtime_executions, message_deliveries, orders, events, organizer_profiles, organizations, users, site_settings
      RESTART IDENTITY CASCADE
    SQL
  end

  around do |example|
    previous_profile = ENV["HAFAPASS_RUNTIME"]
    previous_adapter = ActiveJob::Base.queue_adapter
    ENV["HAFAPASS_RUNTIME"] = "embedded"
    ActiveJob::Base.queue_adapter = :solid_queue
    clean_test_data
    example.run
  ensure
    clean_test_data
    ENV["HAFAPASS_RUNTIME"] = previous_profile
    ActiveJob::Base.queue_adapter = previous_adapter
  end

  it "re-enqueues a committed queued delivery once on replay when the initial post-commit enqueue raised" do
    order = create(:order, user: nil, buyer_email: "stranded@example.com")
    request_id = SecureRandom.uuid

    # Let Order.transaction commit the MessageDelivery, then fail the post-commit SolidQueue enqueue.
    allow(SolidQueue::Job).to receive(:enqueue).and_raise(RuntimeError, "queue temporarily unavailable")

    expect {
      described_class.perform_now(email: order.buyer_email, request_id: request_id)
    }.to raise_error(RuntimeError, "queue temporarily unavailable")

    delivery = MessageDelivery.find_by!(idempotency_key: "order-recovery/#{request_id}")
    expect(delivery).to be_queued
    expect(SolidQueue::Job.where(class_name: "MessageDeliveryJob")).to be_empty

    # Queue recovers; replaying the same request_id re-enqueues MessageDeliveryJob once without creating a second delivery.
    allow(SolidQueue::Job).to receive(:enqueue).and_call_original

    expect {
      described_class.perform_now(email: order.buyer_email, request_id: request_id)
    }.not_to change(MessageDelivery, :count)

    jobs = SolidQueue::Job.where(class_name: "MessageDeliveryJob")
    expect(jobs.count).to eq(1)
    expect(jobs.first.arguments["arguments"]).to eq([delivery.id])

    # A second replay while that MessageDeliveryJob is still pending does not enqueue a duplicate.
    expect {
      described_class.perform_now(email: order.buyer_email, request_id: request_id)
    }.not_to change { SolidQueue::Job.where(class_name: "MessageDeliveryJob").count }
  end

  it "re-enqueues a retryable failed delivery once on replay when no MessageDeliveryJob is pending" do
    order = create(:order, user: nil, buyer_email: "retryable-fail@example.com")
    request_id = SecureRandom.uuid
    delivery = create(:message_delivery,
      order: order,
      event: order.event,
      template: "order_recovery",
      recipient: order.buyer_email,
      status: :failed,
      provider: "simulated",
      attempts: 0,
      idempotency_key: "order-recovery/#{request_id}")

    expect {
      described_class.perform_now(email: order.buyer_email, request_id: request_id)
    }.not_to change(MessageDelivery, :count)

    jobs = SolidQueue::Job.where(class_name: "MessageDeliveryJob")
    expect(jobs.count).to eq(1)
    expect(jobs.first.arguments["arguments"]).to eq([delivery.id])

    expect {
      described_class.perform_now(email: order.buyer_email, request_id: request_id)
    }.not_to change { SolidQueue::Job.where(class_name: "MessageDeliveryJob").count }
  end

  it "also recovers a stranded committed recovery delivery during the RuntimeRecoveryJob sweep" do
    order = create(:order, user: nil, buyer_email: "sweep-stranded@example.com")
    request_id = SecureRandom.uuid

    allow(SolidQueue::Job).to receive(:enqueue).and_raise(RuntimeError, "queue temporarily unavailable")
    expect {
      described_class.perform_now(email: order.buyer_email, request_id: request_id)
    }.to raise_error(RuntimeError, "queue temporarily unavailable")

    delivery = MessageDelivery.find_by!(idempotency_key: "order-recovery/#{request_id}")
    expect(delivery).to be_queued
    expect(SolidQueue::Job.where(class_name: "MessageDeliveryJob")).to be_empty

    allow(SolidQueue::Job).to receive(:enqueue).and_call_original
    RuntimeRecoveryJob.perform_now

    jobs = SolidQueue::Job.where(class_name: "MessageDeliveryJob")
    expect(jobs.count).to eq(1)
    expect(jobs.first.arguments["arguments"]).to eq([delivery.id])

    # A second sweep does not duplicate the pending job.
    expect {
      RuntimeRecoveryJob.perform_now
    }.not_to change { SolidQueue::Job.where(class_name: "MessageDeliveryJob").count }
  end
end
