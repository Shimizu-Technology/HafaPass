require "rails_helper"

RSpec.describe TicketTransfers::Manager do
  include ActiveSupport::Testing::TimeHelpers

  let(:owner) { create(:user, email: "owner@example.com") }
  let(:recipient) { create(:user, email: "recipient@example.com") }
  let(:event) { create(:event, :published, starts_at: 2.days.from_now) }
  let(:order) { create(:order, event: event, user: owner, buyer_email: owner.email) }
  let(:ticket_type) { create(:ticket_type, event: event) }
  let(:item) { create(:order_item, order: order, ticket_type: ticket_type) }
  let(:ticket) { create(:ticket, order: order, event: event, ticket_type: ticket_type, order_item: item) }

  before do
    allow(ClerkIdentity).to receive(:verified_email_addresses).and_return([])
    allow(ClerkIdentity).to receive(:verified_email_addresses).with(recipient.clerk_id).and_return([recipient.email])
  end

  it "accepts only as the invited user and rotates both credentials" do
    old_display = ticket.display_credential
    old_scan = ticket.scan_credential
    transfer = described_class.create!(ticket: ticket, recipient_email: recipient.email, initiated_by: owner)
    token = TicketTransferCredential.issue(transfer)

    expect { described_class.accept!(token: token, user: owner) }
      .to raise_error(described_class::TransferError, /email address that received/)
    described_class.accept!(token: token, user: recipient)

    expect(ticket.reload.holder_user).to eq(recipient)
    expect(TicketCredential.find_display(old_display)).to be_nil
    expect(TicketCredential.find_scan(old_scan)).to be_nil
    expect(TicketTransferCredential.find(token)).to be_nil
    expect(OrderPresenter.call(order.reload, include_tickets: true)[:tickets].first)
      .to include(status: "transferred", display_credential: nil, scan_credential: nil)
  end

  it "rejects contact spoofing and accepts independent verified ownership" do
    transfer = described_class.create!(ticket: ticket, recipient_email: recipient.email)
    token = TicketTransferCredential.issue(transfer)
    attacker = create(:user, email: recipient.email)
    expect { described_class.accept!(token: token, user: attacker) }
      .to raise_error(described_class::TransferError, /email address that received/)
    expect(transfer.reload).to be_pending

    recipient.update!(email: "different-contact@example.com")
    expect(described_class.accept!(token: token, user: recipient)).to be_accepted
  end

  it "prevents two active transfers for one ticket" do
    described_class.create!(ticket: ticket, recipient_email: recipient.email)
    expect { described_class.create!(ticket: ticket, recipient_email: "other@example.com") }
      .to raise_error(described_class::TransferError, /already has a pending transfer/)
  end

  it "audits retries once and attributes acceptance and credential rotation to the recipient" do
    transfer = described_class.create!(ticket: ticket, recipient_email: recipient.email, initiated_by: owner)
    expect(described_class.create!(ticket: ticket, recipient_email: recipient.email, initiated_by: owner).id).to eq(transfer.id)
    initiated = AuditLog.where(action: "ticket_transfer.created", auditable: transfer).sole
    expect(initiated.actor_user).to eq(owner)

    described_class.accept!(token: TicketTransferCredential.issue(transfer), user: recipient)
    accepted = AuditLog.where(action: "ticket_transfer.accepted", auditable: transfer).sole
    rotated = AuditLog.where(action: "ticket.scan_credential_rotated", auditable: ticket).sole
    expect(accepted.actor_user).to eq(recipient)
    expect(rotated.actor_user).to eq(recipient)
    expect(accepted.attributes.to_json).not_to include(recipient.email)
    expect(rotated.after_data.keys).to contain_exactly("scan_credential_version", "display_credential_version")
  end

  it "records the time used to validate acceptance even if the doors open before the write" do
    night = create(:event, :published, organizer_profile: event.organizer_profile, starts_at: 1.day.from_now)
    ticket_type.update!(pass_transfer_cap: 1)
    TicketTypeIncludedEvent.create!(ticket_type: ticket_type, included_event: night, position: 0)
    Passes::Issuance.call(order: order, parent_ticket: ticket)
    transfer = described_class.create!(ticket: ticket, recipient_email: recipient.email, initiated_by: owner)
    token = TicketTransferCredential.issue(transfer)
    before_doors = night.doors_open_at.change(usec: 0) - 1.second

    travel_to(before_doors)
    allow(Passes::Transfer).to receive(:block_reason).and_wrap_original do |original, *args, **kwargs|
      original.call(*args, **kwargs).tap { travel_to(night.doors_open_at + 1.second) }
    end

    expect(described_class.accept!(token: token, user: recipient).reload.accepted_at).to eq(before_doors)
  ensure
    travel_back
  end

  it "counts accepted transfers of a pass and lets an organizer disable future transfers" do
    night = create(:event, :published, organizer_profile: event.organizer_profile, starts_at: 1.day.from_now)
    TicketTypeIncludedEvent.create!(ticket_type: ticket_type, included_event: night, position: 0)
    parent = ticket
    Passes::Issuance.call(order: order, parent_ticket: parent)
    child = parent.child_tickets.sole
    display = child.display_credential
    scan = child.scan_credential

    expect(ticket_type.pass_transfer_cap).to eq(0)
    expect do
      described_class.create!(ticket: parent, recipient_email: recipient.email, initiated_by: owner)
    end.to raise_error(described_class::TransferError, /transfer limit/)

    ticket_type.update!(pass_transfer_cap: 1)
    first = described_class.create!(ticket: parent, recipient_email: recipient.email, initiated_by: owner)
    described_class.cancel!(first, initiated_by: owner)
    second = described_class.create!(ticket: parent, recipient_email: recipient.email, initiated_by: owner)
    expect(second.expires_at).to be_within(1.second).of(night.doors_open_at)
    described_class.accept!(token: TicketTransferCredential.issue(second), user: recipient)
    expect(child.reload).to have_attributes(holder_user: recipient, attendee_email: recipient.email)
    expect(TicketCredential.find_display(display)).to be_nil
    expect(TicketCredential.find_scan(scan)).to be_nil
    expect do
      described_class.create!(ticket: parent.reload, recipient_email: owner.email, initiated_by: recipient)
    end.to raise_error(described_class::TransferError, /transfer limit/)
  end
end
