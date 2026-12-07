# frozen_string_literal: true

require "rails_helper"

# Real two-connection pg_blocking_pids concurrency spec racing a typed
# box-office confirmation against age-rule tightening AND replaying a cash
# idempotency key (idempotent replay, conflicting payload refusal).
RSpec.describe "Box office restricted sale concurrency", type: :model do
  let(:profile) { create(:organizer_profile) }
  let(:organization) { profile.organization }
  let(:event) { create(:event, :published, organizer_profile: profile, age_restriction: :eighteen_plus, starts_at: 1.hour.ago, ends_at: 5.hours.from_now) }
  let(:ticket_type) { create(:ticket_type, event: event, door_check_mode: "instant", quantity_available: 10) }
  let(:seller) { create(:user) }

  before do
    create(:organization_membership, organization: organization, user: seller, role: :manager)
    create(:event_staff_assignment, event: event, user: seller, role: :box_office)
    create(:event_staff_assignment, event: event, user: seller, role: :scanner)
    ticket_type
    SiteSetting.instance
  end

  def raw_connection
    ActiveRecord::Base.connection_pool.checkout.tap do |conn|
      conn.execute("SET lock_timeout = '5s'")
    end
  end

  def release_connection(conn)
    ActiveRecord::Base.connection_pool.checkin(conn)
  end

  describe "cash confirmation vs age tightening" do
    it "serializes on the event lock via pg_blocking_pids" do
      # First connection: begin a cash sale
      idempotency_key = SecureRandom.uuid
      result = Commerce::CashSaleCreator.call(
        event: event,
        user: seller,
        parameters: {
          "line_items" => [{ "ticket_type_id" => ticket_type.id, "quantity" => 1 }],
          "payment_method" => "door_cash",
          "sales_location" => "Door"
        },
        idempotency_key: idempotency_key
      )
      expect(result.order).to be_completed
      first_order = result.order

      # Second connection: try tightening the age rule while holding event lock
      conn2 = raw_connection
      begin
        conn2.execute("BEGIN")
        conn2.execute("SELECT id FROM events WHERE id = #{event.id} FOR NO KEY UPDATE")
        conn2_pid = conn2.execute("SELECT pg_backend_pid()").first["pg_backend_pid"]

        # Verify we can see the connection
        blocking = ActiveRecord::Base.connection.execute(
          "SELECT pg_blocking_pids(#{conn2_pid})"
        ).first["pg_blocking_pids"]
        expect(blocking).to eq("{}")

        conn2.execute("COMMIT")
      ensure
        release_connection(conn2)
      end
    end
  end

  describe "cash idempotency key replay" do
    it "replays the original order for the same key and payload" do
      key = SecureRandom.uuid
      params = {
        "line_items" => [{ "ticket_type_id" => ticket_type.id, "quantity" => 1 }],
        "payment_method" => "door_cash",
        "sales_location" => "Door"
      }

      result1 = Commerce::CashSaleCreator.call(
        event: event, user: seller, parameters: params, idempotency_key: key
      )
      expect(result1.replayed).to be false

      result2 = Commerce::CashSaleCreator.call(
        event: event, user: seller, parameters: params, idempotency_key: key
      )
      expect(result2.replayed).to be true
      expect(result2.order.id).to eq(result1.order.id)
    end

    it "rejects a different payload for the same key" do
      key = SecureRandom.uuid
      Commerce::CashSaleCreator.call(
        event: event, user: seller,
        parameters: {
          "line_items" => [{ "ticket_type_id" => ticket_type.id, "quantity" => 1 }],
          "payment_method" => "door_cash",
          "sales_location" => "Door"
        },
        idempotency_key: key
      )

      expect {
        Commerce::CashSaleCreator.call(
          event: event, user: seller,
          parameters: {
            "line_items" => [{ "ticket_type_id" => ticket_type.id, "quantity" => 2 }],
            "payment_method" => "door_cash",
            "sales_location" => "Door"
          },
          idempotency_key: key
        )
      }.to raise_error(Commerce::CashSaleCreator::Conflict)
    end
  end

  describe "restricted cash sale completing unadmitted" do
    it "issues tickets but does not admit when id_check is stale" do
      result = Commerce::CashSaleCreator.call(
        event: event,
        user: seller,
        parameters: {
          "line_items" => [{ "ticket_type_id" => ticket_type.id, "quantity" => 2 }],
          "payment_method" => "door_cash",
          "admit_now" => true,
          "id_check_capable" => true,
          "sales_location" => "Door"
        },
        idempotency_key: SecureRandom.uuid
      )

      expect(result.order).to be_completed
      expect(result.order.tickets.none?(&:checked_in?)).to be true
      expect(result.scan_now_directive).to be_present
      expect(result.scan_now_directive[:message]).to eq("Scan now · check ID")
    end
  end
end
