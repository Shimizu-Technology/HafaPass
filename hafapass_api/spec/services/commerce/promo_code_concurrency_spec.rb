# frozen_string_literal: true

require "rails_helper"
require "timeout"

# docs/LOCKING.md rank 6: checkouts lock the code row after the event and
# every inventory row. A separate connection holds the code row so both
# checkouts are provably queued (one on the code row while holding the event,
# the other on the event) before either decides; releasing it lets exactly
# one take the last use.
RSpec.describe "Promo and access code caps under concurrent checkout", :non_transactional do
  self.use_transactional_tests = false

  before do
    clean_test_data
    SiteSetting.instance.update!(payment_mode: "simulate")
  end

  after { clean_test_data }

  # The rush-time 400 ms event-lock budget would turn the second waiter into a
  # retryable checkout_busy; widen it so both reach their cap decision. The
  # last example keeps the default budget.
  around do |example|
    previous = ENV["HAFAPASS_CHECKOUT_LOCK_TIMEOUT_MS"]
    ENV["HAFAPASS_CHECKOUT_LOCK_TIMEOUT_MS"] = example.metadata[:default_lock_budget] ? nil : "10000"
    example.run
  ensure
    ENV["HAFAPASS_CHECKOUT_LOCK_TIMEOUT_MS"] = previous
  end

  let(:event) { create(:event, :published, max_capacity: 200, starts_at: 3.days.from_now) }
  let(:vip) { create(:ticket_type, event: event, name: "VIP", price_cents: 5_000, visibility: "hidden", max_per_order: 10) }

  def access_code(**attributes)
    code = PromoCode.new({ event: event, code: "VIP", kind: "access", discount_type: "percentage", discount_value: 10 }.merge(attributes))
    code.promo_code_ticket_types.build(ticket_type: vip)
    code.save!
    code
  end

  def checkout(email:, quantity:, network:)
    Commerce::OrderCreator.call(event: Event.find(event.id), line_items: [{ ticket_type_id: vip.id, quantity: quantity }],
      buyer_name: "Racing Buyer", buyer_email: email, promo_code: "VIP",
      checkout_ip_digest: network * 64, enforce_buyer_limits: true)
  end

  def race(code, buyers, wait_for: buyers.length)
    holder = ActiveRecord::Base.connection_pool.checkout
    holder.execute("BEGIN")
    holder.execute("SELECT id FROM promo_codes WHERE id = #{code.id} FOR UPDATE")
    results = Queue.new
    threads = buyers.map do |buyer|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          results << checkout(**buyer).order
        rescue Commerce::OrderCreator::CheckoutError => e
          results << e.message
        rescue Commerce::CheckoutLock::Busy
          results << :busy
        end
      end
    end
    Timeout.timeout(15) do
      # Both are waiting: one on the code row behind the holder, one on the event.
      sleep 0.02 until waiting_backends >= wait_for
      holder.execute("COMMIT")
      threads.each(&:join)
    end
    buyers.length.times.map { results.pop }
  ensure
    holder&.execute("ROLLBACK") if holder&.transaction_open? || holder&.raw_connection&.transaction_status == PG::PQTRANS_INTRANS
    ActiveRecord::Base.connection_pool.checkin(holder) if holder
    threads&.each { |thread| thread.kill if thread.alive? }
  end

  def waiting_backends
    ActiveRecord::Base.connection.select_value(<<~SQL).to_i
      SELECT COUNT(*) FROM pg_stat_activity
      WHERE datname = current_database() AND wait_event_type = 'Lock' AND cardinality(pg_blocking_pids(pid)) > 0
    SQL
  end

  it "sells the last order-counted use to exactly one buyer" do
    code = access_code(max_uses: 1)
    outcomes = race(code, [{ email: "a@example.com", quantity: 1, network: "a" }, { email: "b@example.com", quantity: 1, network: "b" }])

    expect(outcomes.grep(Order).length).to eq(1)
    expect(outcomes.grep(String)).to eq(["Code VIP is no longer available: it has reached its usage limit"])
    expect(code.reload.current_uses).to eq(1)
    expect(code.promo_redemptions.capacity_consuming.sum(:units)).to eq(1)
  end

  it "never lets two buyers overrun a ticket-counted cap" do
    code = access_code(max_uses: 3, usage_unit: "tickets")
    outcomes = race(code, [{ email: "a@example.com", quantity: 2, network: "a" }, { email: "b@example.com", quantity: 2, network: "b" }])

    expect(outcomes.grep(Order).length).to eq(1)
    expect(outcomes.grep(String)).to eq(["Only 1 ticket left with code VIP"])
    expect(code.reload.current_uses).to eq(2)
    expect(vip.reload.quantity_sold).to eq(2)
  end

  it "holds one buyer to the per-buyer cap across simultaneous checkouts with differently written emails" do
    code = access_code(max_per_buyer: 1)
    outcomes = race(code, [{ email: "Fan@Example.com", quantity: 1, network: "a" }, { email: " fan@example.COM", quantity: 1, network: "b" }])

    expect(outcomes.grep(Order).length).to eq(1)
    expect(outcomes.grep(String)).to eq(["Code VIP allows 1 order per buyer"])
    expect(code.reload.current_uses).to eq(1)
  end

  it "reserves nothing for a checkout refused as busy, and its retry sees the cap", :default_lock_budget do
    code = access_code(max_uses: 1)
    outcomes = race(code, [{ email: "a@example.com", quantity: 1, network: "a" }, { email: "b@example.com", quantity: 1, network: "b" }],
      wait_for: 1)
    expect(outcomes.grep(Order).length).to eq(1)
    expect(outcomes - outcomes.grep(Order)).to all(eq(:busy).or(start_with("Code VIP is no longer available")))
    expect(code.promo_redemptions.count).to eq(1)

    expect { checkout(email: "b@example.com", quantity: 1, network: "b") }
      .to raise_error(Commerce::OrderCreator::CheckoutError, "Code VIP is no longer available: it has reached its usage limit")
  end

  # The code is read before checkout waits for the event lock. One that
  # closes during that wait must not let the refusal name the hidden type or
  # its stock: here 5 are asked for and only 2 exist.
  { "expires" => ["UPDATE promo_codes SET expires_at = NOW() - INTERVAL '1 second' WHERE id = %d", "Promo code is no longer available"],
    "is used up" => ["UPDATE promo_codes SET current_uses = max_uses WHERE id = %d",
      "Code VIP is no longer available: it has reached its usage limit"],
    "is renamed" => ["UPDATE promo_codes SET code = 'VIP2' WHERE id = %d", "Promo code is no longer available"],
    "drops the hidden type" => ["DELETE FROM promo_code_ticket_types WHERE promo_code_id = %d",
      ->(vip) { "Ticket type #{vip.id} not found for this event" }] }.each do |change, (sql, message)|
    it "refuses the hidden type with the code's own message when the code #{change} while checkout waits for the event lock" do
      vip.update!(quantity_available: 2)
      code = access_code(max_uses: 10)
      holder = ActiveRecord::Base.connection_pool.checkout
      holder.execute("BEGIN")
      holder.execute("SELECT id FROM events WHERE id = #{event.id} FOR NO KEY UPDATE")
      outcome = Queue.new
      thread = Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          outcome << checkout(email: "a@example.com", quantity: 5, network: "a").order
        rescue Commerce::OrderCreator::CheckoutError => e
          outcome << e.message
        end
      end
      Timeout.timeout(15) do
        sleep 0.02 until waiting_backends >= 1
        holder.execute(format(sql, code.id))
        holder.execute("COMMIT")
        thread.join
      end

      result = outcome.pop
      expect(result).to eq(message.respond_to?(:call) ? message.call(vip) : message)
      expect(result).not_to include("tickets available for VIP")
      expect(code.promo_redemptions.count).to eq(0)
    ensure
      holder&.execute("ROLLBACK") if holder&.raw_connection&.transaction_status == PG::PQTRANS_INTRANS
      ActiveRecord::Base.connection_pool.checkin(holder) if holder
      thread&.kill if thread&.alive?
    end
  end

  def clean_test_data
    raise "Isolated test database required" unless ActiveRecord::Base.connection_db_config.database.end_with?("_test")

    ActiveRecord::Base.connection.execute(<<~SQL)
      TRUNCATE TABLE audit_logs, audit_write_failures, users, organizer_profiles, events, site_settings,
        checkout_attempts, public_cache_generations RESTART IDENTITY CASCADE
    SQL
  end
end
