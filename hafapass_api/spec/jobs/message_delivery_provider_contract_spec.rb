require "rails_helper"

RSpec.describe MessageDeliveryJob do
  include ActiveSupport::Testing::TimeHelpers
  let(:order) { create(:order, user: nil) }
  let(:delivery) { create(:message_delivery, order: order, template: "order_recovery", provider: "resend") }

  before do
    allow(EmailService).to receive(:configured?).and_return(true)
    allow(Resend::Emails).to receive(:send).and_return({ id: "email_contract" })
  end

  ["credential", "revision", "endpoint"].each do |change|
    it "requires reconciliation after an uncertain send and a #{change} change" do
      allow(Resend).to receive(:api_key).and_return("synthetic-original-key")
      allow(Resend::Emails).to receive(:send) do
        expect(MessageDelivery.find(delivery.id).transport_context_digest).to eq(EmailService.transport_context_digest)
        raise IOError, "response lost after acceptance"
      end
      expect { described_class.new.perform(delivery.id) }.to raise_error(IOError)
      previous = delivery.reload.attributes.slice("provider", "attempts", "outbound_payload", "idempotency_key",
        "provider_attempted_at", "provider_outcome_unknown", "transport_context_digest")
      case change
      when "credential" then allow(Resend).to receive(:api_key).and_return("synthetic-different-account-key")
      when "revision"
        allow(ENV).to receive(:[]).and_call_original
        allow(ENV).to receive(:[]).with("PROVIDER_CONFIGURATION_REVISION").and_return("changed")
      when "endpoint" then stub_const("Resend::Request::BASE_URL", "https://different.example.test/")
      end
      expect { described_class.new.perform(delivery.id) }.to raise_error(EmailService::TransportContextChanged)
      expect(Resend::Emails).to have_received(:send).once
      expect(delivery.reload.attributes.slice(*previous.keys)).to eq(previous)
      expect(delivery.provider_outcome_unknown?).to be(true)
    end
  end

  it "blocks legacy attempted mail with no original transport context" do
    delivery.update!(attempts: 1, status: :failed, provider_outcome_unknown: true, provider_attempted_at: 1.hour.ago)
    expect { described_class.new.perform(delivery.id) }.to raise_error(EmailService::TransportContextChanged)
    expect(Resend::Emails).not_to have_received(:send)
    expect(delivery.reload).to have_attributes(attempts: 1, transport_context_digest: nil, provider_outcome_unknown: true)
  end

  it "keeps lost Resend acceptance uncertain when staging transport is disabled" do
    allow(Rails).to receive(:env).and_return(ActiveSupport::StringInquirer.new("staging"))
    allow(ENV).to receive(:[]).and_call_original
    allow(ENV).to receive(:[]).with("FRONTEND_URL").and_return("https://staging.hafapass.example")
    allow(ENV).to receive(:[]).with("MAILER_FROM_EMAIL").and_return("tickets@staging.hafapass.example")
    allow(ProviderRehearsal).to receive(:email_payload_allowed?).and_return(true)
    requests = []
    allow(Resend::Emails).to receive(:send) do |params, options:|
      requests << [params.deep_dup, options.deep_dup]
      raise IOError, "response lost after acceptance"
    end
    expect { described_class.new.perform(delivery.id) }.to raise_error(IOError)
    previous = delivery.reload.attributes.slice("provider", "attempts", "outbound_payload", "idempotency_key",
      "provider_attempted_at", "provider_outcome_unknown")
    allow(EmailService).to receive(:configured?).and_return(false)
    expect { described_class.new.perform(delivery.id) }.to raise_error(EmailService::ProviderDisabled)
    expect(requests.length).to eq(1)
    expect(delivery.reload.attributes.slice(*previous.keys)).to eq(previous)
    expect(delivery.provider_outcome_unknown?).to be(true)
  end

  it "does not promote a frozen simulated request when real transport becomes available" do
    allow(Rails).to receive(:env).and_return(ActiveSupport::StringInquirer.new("staging"))
    frozen_payload = { "to" => order.buyer_email, "subject" => "Original rehearsal", "html" => "Synthetic" }
    simulated = create(:message_delivery, order: order, provider: "simulated", status: :failed,
      attempts: 1, outbound_payload: frozen_payload, idempotency_key: "frozen-simulation")
    described_class.new.perform(simulated.id)
    expect(Resend::Emails).not_to have_received(:send)
    expect(simulated.reload).to have_attributes(provider: "simulated", outbound_payload: frozen_payload,
      idempotency_key: "frozen-simulation", provider_outcome_unknown: false)
  end

  it "retries a lost response with identical HTML, original recipient, and provider key" do
    requests = []
    allow(Resend::Emails).to receive(:send) do |params, options:|
      requests << [params.deep_dup, options.deep_dup]
      raise IOError, "response lost" if requests.one?

      { id: "email_contract" }
    end
    expect { described_class.new.perform(delivery.id) }.to raise_error(IOError)
    first_marker = delivery.reload.provider_attempted_at
    order.update!(buyer_email: "changed@example.com", buyer_name: "Changed buyer")
    order.event.update!(title: "Changed event")
    travel 1.hour do
      described_class.new.perform(delivery.id)
    end

    expect(requests.length).to eq(2)
    expect(requests.last).to eq(requests.first)
    expect(requests.first[0].fetch("to")).to eq(delivery.recipient)
    expect(delivery.reload).to have_attributes(provider_attempted_at: first_marker, provider_outcome_unknown: false,
      provider_id: "email_contract", attempts: 2)
  end

  it "does not turn cancellation of one reminder into recipient-wide suppression" do
    create(:message_delivery, order: order, recipient: delivery.recipient, status: :cancelled)
    described_class.new.perform(delivery.id)
    expect(delivery.reload).to be_sent
    expect(Resend::Emails).to have_received(:send).once
  end

  it "does not treat a historical local suppression as provider evidence" do
    create(:message_delivery, order: order, recipient: delivery.recipient, status: :suppressed,
      last_error: "Recipient has a prior bounce, complaint, or suppression")
    described_class.new.perform(delivery.id)
    expect(delivery.reload).to be_sent
  end

  it "defers duplicate jobs while a live send lease owns the request" do
    delivery.update!(send_lease_token: "another-worker", send_lease_expires_at: 1.minute.from_now)
    expect { described_class.new.perform(delivery.id) }
      .to have_enqueued_job(described_class).with(delivery.id)
    expect(Resend::Emails).not_to have_received(:send)
    expect(delivery.reload.attempts).to eq(0)
  end

  it "clears uncertainty when the first attempt fails before entering transport" do
    job = described_class.new
    allow(job).to receive(:evaluate_dispatch_gate).and_raise(IOError, "Gate recheck failed")

    expect { job.perform(delivery.id) }.to raise_error(IOError, "Gate recheck failed")

    expect(Resend::Emails).not_to have_received(:send)
    expect(delivery.reload).to have_attributes(status: "failed", provider_outcome_unknown: false,
      send_lease_token: nil, send_lease_expires_at: nil)
    expect(delivery).not_to be_unconfirmed_provider_result
  end

  it "preserves an older ambiguous attempt when a retry fails before entering transport" do
    allow(Resend::Emails).to receive(:send).and_raise(IOError, "Response lost")
    expect { described_class.new.perform(delivery.id) }.to raise_error(IOError, "Response lost")
    first_attempted_at = delivery.reload.provider_attempted_at
    job = described_class.new
    allow(job).to receive(:evaluate_dispatch_gate).and_raise(IOError, "Gate recheck failed")

    expect { job.perform(delivery.id) }.to raise_error(IOError, "Gate recheck failed")

    expect(Resend::Emails).to have_received(:send).once
    expect(delivery.reload).to have_attributes(status: "failed", provider_outcome_unknown: true,
      provider_attempted_at: first_attempted_at)
  end

  it "bounds stalled requests and keeps their acceptance unknown" do
    stub_const("MessageDeliveryJob::PROVIDER_TIMEOUT", 0.01)
    allow(Timeout).to receive(:timeout).and_call_original
    allow(Resend::Emails).to receive(:send) { sleep 0.1 }
    expect { described_class.new.perform(delivery.id) }.to raise_error(Timeout::Error)
    expect(Resend::Emails).to have_received(:send).once
    expect(Timeout).to have_received(:timeout).with(0.01).once
    expect(delivery.reload).to have_attributes(status: "failed", provider_outcome_unknown: true,
      send_lease_token: nil, send_lease_expires_at: nil)
    expect(delivery.provider_attempted_at).to be_present
  end

  it "refuses a provider deadline that can outlive its send lease" do
    stub_const("MessageDeliveryJob::PROVIDER_TIMEOUT", described_class::SEND_LEASE + 1.second)
    expect { described_class.new.perform(delivery.id) }.to raise_error(ArgumentError, /shorter than the send lease/)
    expect(Resend::Emails).not_to have_received(:send)
    expect(delivery.reload.attempts).to eq(0)
  end

  it "does not permanently suppress a mailbox after an explicitly transient bounce" do
    prior = create(:message_delivery, order: order, recipient: delivery.recipient,
      provider: "resend", provider_id: "soft_bounce", status: :sent)
    MessageProviderEventProcessor.call(provider_event_id: "transient", event: {
      "type" => "email.bounced", "created_at" => Time.current.iso8601,
      "data" => { "email_id" => prior.provider_id, "bounce" => { "type" => "Transient", "subType" => "MailboxFull" } }
    })
    described_class.new.perform(delivery.id)
    expect(delivery.reload).to be_sent
  end

  it "suppresses a recipient with an unclassified pending bounce at the transient bounce timestamp" do
    previous = create(:message_delivery, recipient: delivery.recipient, provider: "resend",
      provider_id: "mixed_bounce", status: :bounced, last_event_at: 1.minute.ago,
      metadata: { "bounce_classification" => "transient" })
    MessageProviderEvent.create!(provider: "resend", provider_event_id: "pending_unknown_bounce",
      provider_message_id: previous.provider_id, message_delivery: previous, event_type: "email.bounced",
      occurred_at: previous.last_event_at, received_at: Time.current, payload: {})

    described_class.new.perform(delivery.id)

    expect(delivery.reload).to be_suppressed
    expect(Resend::Emails).not_to have_received(:send)
  end

  it "keeps a hard bounce suppressing when a transient bounce has the same provider timestamp" do
    prior = create(:message_delivery, order: order, recipient: delivery.recipient,
      provider: "resend", provider_id: "mixed_bounce", status: :sent)
    timestamp = Time.current.change(usec: 0).iso8601
    %w[Transient Permanent].each_with_index do |type, index|
      MessageProviderEventProcessor.call(provider_event_id: "mixed-bounce-#{index}", event: {
        "type" => "email.bounced", "created_at" => timestamp,
        "data" => { "email_id" => prior.provider_id, "bounce" => { "type" => type } }
      })
    end
    described_class.new.perform(delivery.id)
    expect(delivery.reload).to be_suppressed
    expect(Resend::Emails).not_to have_received(:send)
  end

  it "does not let another recipient's transient bounce erase a hard bounce" do
    timestamp = Time.current.change(usec: 0).iso8601
    [[delivery.recipient, "Permanent"], ["another@example.invalid", "Transient"]].each_with_index do |(recipient, type), index|
      prior = create(:message_delivery, order: order, recipient: recipient,
        provider: "resend", provider_id: "recipient-bounce-#{index}", status: :sent)
      MessageProviderEventProcessor.call(provider_event_id: "recipient-bounce-#{index}", event: {
        "type" => "email.bounced", "created_at" => timestamp,
        "data" => { "email_id" => prior.provider_id, "bounce" => { "type" => type } }
      })
    end
    described_class.new.perform(delivery.id)
    expect(delivery.reload).to be_suppressed
    expect(Resend::Emails).not_to have_received(:send)
  end

  it "keeps genuine provider suppression effective" do
    create(:message_delivery, order: order, recipient: delivery.recipient, status: :suppressed, provider_id: "suppression_event")
    described_class.new.perform(delivery.id)
    expect(delivery.reload).to be_suppressed
    expect(Resend::Emails).not_to have_received(:send)
  end

  it "requires a real provider message ID and retains uncertainty" do
    allow(Resend::Emails).to receive(:send).and_return({})
    expect { described_class.new.perform(delivery.id) }.to raise_error(described_class::UnknownProviderResult)
    expect(delivery.reload).to have_attributes(status: "failed", provider_id: nil, provider_outcome_unknown: true,
      attempts: 1)
  end

  it "blocks unknown acceptance beyond the provider replay window" do
    delivery.update!(status: :failed, attempts: 1, provider_attempted_at: 24.hours.ago,
      provider_outcome_unknown: true)
    expect(delivery).not_to be_retryable
    expect { described_class.new.perform(delivery.id) }.to raise_error(described_class::ReplayExpired)
    expect(Resend::Emails).not_to have_received(:send)
  end

  it "blocks legacy attempted rows whose acceptance may have been lost" do
    delivery.update!(status: :failed, attempts: 1, created_at: 2.days.ago)
    expect { described_class.new.perform(delivery.id) }.to raise_error(described_class::ReplayExpired)
    expect(Resend::Emails).not_to have_received(:send)
  end

  it "allows a definite rejection to retry later without inventing acceptance" do
    allow(Resend::Emails).to receive(:send).and_raise(Resend::Error::RateLimitExceededError.new("limited", 429))
    expect { described_class.new.perform(delivery.id) }.to raise_error(Resend::Error::RateLimitExceededError)
    expect(delivery.reload.provider_outcome_unknown).to be(false)
    travel 25.hours do
      allow(Resend::Emails).to receive(:send).and_return({ id: "email_contract" })
      described_class.new.perform(delivery.id)
    end
    expect(delivery.reload).to be_sent
  end

  it "treats a Resend not-found response as a definite rejection" do
    allow(Resend::Emails).to receive(:send).and_raise(Resend::Error::NotFoundError.new("missing", 404))
    expect { described_class.new.perform(delivery.id) }.to raise_error(Resend::Error::NotFoundError)
    expect(delivery.reload.provider_outcome_unknown).to be(false)
  end

  it "does not let a later authentication rejection erase an earlier unknown outcome" do
    allow(Resend::Emails).to receive(:send).and_raise(IOError, "response lost")
    expect { described_class.new.perform(delivery.id) }.to raise_error(IOError)
    allow(Resend::Emails).to receive(:send).and_raise(Resend::Error::InvalidRequestError.new("unauthorized", 401))
    expect { described_class.new.perform(delivery.id) }.to raise_error(Resend::Error::InvalidRequestError)
    expect(delivery.reload.provider_outcome_unknown).to be(true)
    travel 25.hours do
      expect { described_class.new.perform(delivery.id) }.to raise_error(described_class::ReplayExpired)
    end
  end

  it "binds previously disabled mail to Resend so early webhooks reconcile" do
    delivery.update!(provider: "disabled", status: :failed, attempts: 5, created_at: 2.days.ago)
    allow(Resend::Emails).to receive(:send) do
      MessageProviderEventProcessor.call(provider_event_id: "early", event: {
        "type" => "email.delivered", "created_at" => Time.current.iso8601,
        "data" => { "email_id" => "email_contract" }
      })
      { id: "email_contract" }
    end
    described_class.new.perform(delivery.id)
    expect(delivery.reload).to have_attributes(provider: "resend", status: "delivered")
  end

  it "does not redispatch accepted mail after a delayed or failed webhook" do
    delivery.update!(status: :delayed, provider_id: "email_contract")
    described_class.new.perform(delivery.id)
    delivery.update!(status: :failed)
    described_class.new.perform(delivery.id)
    expect(Resend::Emails).not_to have_received(:send)
  end

  it "rejects edits to the prepared provider request and recipient" do
    described_class.new.perform(delivery.id)
    expect(delivery.reload.update(recipient: "different@example.com")).to be(false)
    delivery.reload
    expect(delivery.update(outbound_payload: delivery.outbound_payload.merge("html" => "Changed"))).to be(false)
    delivery.reload
    expect(delivery.update(idempotency_key: "new-key")).to be(false)
    delivery.reload
    expect(delivery.update(transport_context_digest: "different-context")).to be(false)
  end

  it "does not send a simulated prepared request when configuration later changes" do
    delivery.update!(provider: "simulated", outbound_payload: { "to" => delivery.recipient, "html" => "test" })
    expect(EmailService.send_delivery_payload(delivery)).to eq(simulated: true)
    expect(Resend::Emails).not_to have_received(:send)
  end

  it "retains production disablement without contacting Resend" do
    allow(Rails.env).to receive(:production?).and_return(true)
    allow(EmailService).to receive(:configured?).and_return(false)
    expect { described_class.new.perform(delivery.id) }.to raise_error(EmailService::ProviderDisabled)
    expect(delivery.reload.provider_attempted_at).to be_nil
    expect(Resend::Emails).not_to have_received(:send)
  end
end
