# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Box office restricted sale concurrency", type: :model do
  self.use_transactional_tests = false

  let(:profile) { create(:organizer_profile) }
  let(:organization) { profile.organization }
  let(:event) { create(:event, :published, organizer_profile: profile, age_restriction: :eighteen_plus, starts_at: 1.hour.ago, ends_at: 5.hours.from_now) }
  let(:ticket_type) { create(:ticket_type, event: event, door_check_mode: "instant", quantity_available: 20) }
  let(:seller) { create(:user) }

  before do
    create(:organization_membership, organization: organization, user: seller, role: :manager)
    create(:event_staff_assignment, event: event, user: seller, role: :box_office)
    create(:event_staff_assignment, event: event, user: seller, role: :scanner)
    ticket_type
    SiteSetting.instance
  end

  after do
    tables = ActiveRecord::Base.connection.tables - %w[schema_migrations ar_internal_metadata solid_queue_processes
      solid_queue_ready_executions solid_queue_scheduled_executions solid_queue_blocked_executions
      solid_queue_claimed_executions solid_queue_semaphores solid_queue_pauses solid_queue_recurring_tasks
      solid_queue_recurring_executions]
    ActiveRecord::Base.connection.execute("TRUNCATE #{tables.join(', ')} CASCADE") if tables.any?
  end

  def build_id_check_scope(type, adm_event, at: Time.current)
    min_age = AgeRestrictions::Resolver.effective_min_age(event: adm_event, ticket_type: type)
    [{
      "ticket_type_id" => type.id,
      "admission_event_id" => adm_event.id,
      "outcome" => "ok",
      "min_age" => min_age,
      "rule_version" => adm_event.age_rule_version,
      "service_day" => adm_event.occupancy_day_for(at).iso8601
    }]
  end

  def cash_params(type, quantity: 1, admit: true, capable: false, scope: nil, outcome: nil, count: nil)
    params = {
      "line_items" => [{ "ticket_type_id" => type.id, "quantity" => quantity }],
      "payment_method" => "door_cash",
      "sales_location" => "Door"
    }
    params["admit_now"] = true if admit
    if capable
      params["id_check_capable"] = true
      params["id_check_outcome"] = outcome || "ok"
      params["id_check_count"] = count || quantity
      params["id_check_scope"] = scope if scope
    end
    params
  end

  describe "capable cash sell-and-admit with valid ID checks" do
    it "admits a single restricted ticket with checked ID" do
      scope = build_id_check_scope(ticket_type, event)
      result = Commerce::CashSaleCreator.call(
        event: event, user: seller,
        parameters: cash_params(ticket_type, capable: true, scope: scope, count: 1),
        idempotency_key: SecureRandom.uuid
      )
      expect(result.order).to be_completed
      expect(result.scan_now_directive).to be_nil
      expect(result.order.tickets.all?(&:checked_in?)).to be true
      actions = AdmissionAction.where(event: event)
      expect(actions.count).to eq(1)
      expect(actions.first.id_check_outcome).to eq("ok")
      expect(actions.first.id_check_min_age).to eq(18)
    end

    it "admits multiple tickets of the same restricted type" do
      scope = build_id_check_scope(ticket_type, event)
      result = Commerce::CashSaleCreator.call(
        event: event, user: seller,
        parameters: cash_params(ticket_type, quantity: 3, capable: true, scope: scope, count: 3),
        idempotency_key: SecureRandom.uuid
      )
      expect(result.order).to be_completed
      expect(result.scan_now_directive).to be_nil
      expect(result.order.tickets.all?(&:checked_in?)).to be true
      expect(AdmissionAction.where(event: event).count).to eq(3)
    end
  end

  describe "stale or wrong id_check completes unadmitted" do
    it "returns scan_now when id_check_count is wrong" do
      scope = build_id_check_scope(ticket_type, event)
      result = Commerce::CashSaleCreator.call(
        event: event, user: seller,
        parameters: cash_params(ticket_type, quantity: 2, capable: true, scope: scope, count: 1),
        idempotency_key: SecureRandom.uuid
      )
      expect(result.order).to be_completed
      expect(result.order.tickets.none?(&:checked_in?)).to be true
      expect(result.scan_now_directive).to be_present
      expect(result.scan_now_directive[:message]).to eq("Scan now · check ID")
    end

    it "returns scan_now when id_check_scope is missing" do
      result = Commerce::CashSaleCreator.call(
        event: event, user: seller,
        parameters: cash_params(ticket_type, capable: true, scope: nil, count: 0),
        idempotency_key: SecureRandom.uuid
      )
      expect(result.order).to be_completed
      expect(result.order.tickets.none?(&:checked_in?)).to be true
      expect(result.scan_now_directive).to be_present
    end
  end

  describe "stored verify always blocks even with id_check_capable" do
    it "raises 422 for stored verify type with id_check_capable" do
      verify_type = create(:ticket_type, event: event, door_check_mode: "verify", quantity_available: 10)
      scope = build_id_check_scope(verify_type, event)
      expect {
        Commerce::CashSaleCreator.call(
          event: event, user: seller,
          parameters: cash_params(verify_type, capable: true, scope: scope),
          idempotency_key: SecureRandom.uuid
        )
      }.to raise_error(Commerce::OrderCreator::CheckoutError, /door verification/)
    end
  end

  describe "real two-connection race: capable cash vs age tightening" do
    it "completes unadmitted when the locked rule is stale" do
      scope = build_id_check_scope(ticket_type, event)
      original_version = event.age_rule_version

      latch = Queue.new
      done = Queue.new

      t1 = Thread.new do
        conn = ActiveRecord::Base.connection_pool.checkout
        begin
          conn.execute("BEGIN")
          conn.execute("SET LOCAL lock_timeout = '5s'")
          conn.execute("SELECT id FROM events WHERE id = #{event.id} FOR NO KEY UPDATE")
          conn.execute("UPDATE events SET age_restriction = 2, age_rule_version = #{original_version + 1} WHERE id = #{event.id}")
          latch.push(:locked)
          done.pop
          conn.execute("COMMIT")
        ensure
          ActiveRecord::Base.connection_pool.checkin(conn)
        end
      end

      latch.pop

      result_holder = []
      t2 = Thread.new do
        begin
          r = Commerce::CashSaleCreator.call(
            event: event.reload, user: seller,
            parameters: cash_params(ticket_type, capable: true, scope: scope, count: 1),
            idempotency_key: SecureRandom.uuid
          )
          result_holder << r
        rescue => e
          result_holder << e
        end
      end

      blocked = []
      Timeout.timeout(5) do
        loop do
          blocked = ActiveRecord::Base.connection.execute(
            "SELECT pid, pg_blocking_pids(pid) AS blockers FROM pg_stat_activity " \
            "WHERE state = 'active' AND pid != pg_backend_pid() AND wait_event_type = 'Lock'"
          ).to_a
          break if blocked.any?
          sleep 0.05
        end
      end
      expect(blocked).not_to be_empty

      done.push(:go)
      t1.join(10)
      t2.join(10)

      result = result_holder.first
      expect(result).to be_a(Commerce::CashSaleCreator::Result)
      expect(result.order).to be_completed
      expect(result.order.tickets.none?(&:checked_in?)).to be true
      expect(result.scan_now_directive).to be_present
      expect(result.scan_now_directive[:message]).to eq("Scan now · check ID")
    end
  end

  describe "idempotency replay" do
    it "replays the original order for the same key and payload" do
      key = SecureRandom.uuid
      params = cash_params(ticket_type, admit: false)
      r1 = Commerce::CashSaleCreator.call(event: event, user: seller, parameters: params, idempotency_key: key)
      expect(r1.replayed).to be false

      r2 = Commerce::CashSaleCreator.call(event: event, user: seller, parameters: params, idempotency_key: key)
      expect(r2.replayed).to be true
      expect(r2.order.id).to eq(r1.order.id)
    end

    it "rejects a different payload for the same key" do
      key = SecureRandom.uuid
      Commerce::CashSaleCreator.call(
        event: event, user: seller,
        parameters: cash_params(ticket_type, quantity: 1, admit: false),
        idempotency_key: key
      )
      expect {
        Commerce::CashSaleCreator.call(
          event: event, user: seller,
          parameters: cash_params(ticket_type, quantity: 2, admit: false),
          idempotency_key: key
        )
      }.to raise_error(Commerce::CashSaleCreator::Conflict)
    end

    it "preserves scan_now_directive on unadmitted restricted replay" do
      key = SecureRandom.uuid
      scope = build_id_check_scope(ticket_type, event)
      params = cash_params(ticket_type, capable: true, scope: scope, count: 0)
      r1 = Commerce::CashSaleCreator.call(event: event, user: seller, parameters: params, idempotency_key: key)
      expect(r1.scan_now_directive).to be_present

      r2 = Commerce::CashSaleCreator.call(event: event, user: seller, parameters: params, idempotency_key: key)
      expect(r2.replayed).to be true
      expect(r2.scan_now_directive).to be_present
      expect(r2.scan_now_directive[:message]).to eq("Scan now · check ID")
    end

    it "legacy digest without id_check_capable replays cleanly" do
      key = SecureRandom.uuid
      params = cash_params(ticket_type, admit: false)
      r1 = Commerce::CashSaleCreator.call(event: event, user: seller, parameters: params, idempotency_key: key)

      r2 = Commerce::CashSaleCreator.call(event: event, user: seller, parameters: params, idempotency_key: key)
      expect(r2.replayed).to be true
      expect(r2.order.id).to eq(r1.order.id)
    end
  end
end
