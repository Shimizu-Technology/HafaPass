# frozen_string_literal: true

require "rails_helper"
require "timeout"

RSpec.describe "Catalog-only checkout concurrency and lock ordering", :non_transactional do
  self.use_transactional_tests = false

  def clean_test_data
    unless Rails.env.test? && ActiveRecord::Base.connection_db_config.database.end_with?("_test")
      raise "Isolated test database required"
    end

    ActiveRecord::Base.connection.execute(<<~SQL)
      TRUNCATE TABLE audit_logs, audit_write_failures, organizations, users, organizer_profiles, events, site_settings,
        webhook_events, checkout_attempts
      RESTART IDENTITY CASCADE
    SQL
  end

  before { clean_test_data }
  after { clean_test_data }

  it "prevents overselling limited-stock merch across two concurrent catalog-only checkouts" do
    event = create(:event, :published)
    merch = create(:catalog_item, event: event, name: "Last Polo", kind: :merchandise, price_cents: 3000, inventory_quantity: 1)

    barrier = Queue.new
    go = Queue.new
    threads = 2.times.map do |idx|
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          barrier << idx
          Timeout.timeout(10) { go.pop }
          Commerce::OrderCreator.call(
            event: event,
            line_items: [],
            catalog_items: [{ catalog_item_id: merch.id, quantity: 1 }],
            buyer_email: "buyer#{idx}@example.com",
            buyer_name: "Buyer #{idx}",
            payment_required: false
          )
          :ok
        rescue Commerce::OrderCreator::CheckoutError => error
          [:error, error.message]
        end
      end
    end

    2.times { Timeout.timeout(5) { barrier.pop } }
    2.times { go << true }
    results = threads.map { |t| Timeout.timeout(15) { t.value } }

    expect(results.count(:ok)).to eq(1)
    expect(results.select { |r| r.is_a?(Array) && r.first == :error }.map(&:last))
      .to contain_exactly(a_string_including("Only 0 remain for Last Polo"))
    expect(merch.reload.quantity_sold).to eq(1)
    expect(merch.available_quantity).to eq(0)
  end

  it "locks multiple catalog items in ascending ID order during checkout and payment completion" do
    event = create(:event, :published)
    item_a = create(:catalog_item, event: event, name: "Hat", kind: :merchandise, price_cents: 1500, inventory_quantity: 5)
    item_b = create(:catalog_item, event: event, name: "Shirt", kind: :merchandise, price_cents: 2500, inventory_quantity: 5)
    allow(StripeService).to receive(:create_payment_intent).and_return(double(id: "pi_cat_order", client_secret: "secret"))

    # Pass items in reverse ID order ([item_b, item_a]) and verify ascending lock order.
    checkout_lock_ids = []
    extract_id = lambda do |payload|
      next unless payload[:sql].include?('"catalog_items"') && payload[:sql].include?("FOR UPDATE")

      bind = Array(payload[:binds]).find { |b| b.respond_to?(:name) && b.name == "id" }
      bind ? bind.value.to_i : payload[:sql][/id" = (\d+)/, 1].to_i
    end
    cb = ->(*args) { id = extract_id.call(args.last); checkout_lock_ids << id if id }
    result = ActiveSupport::Notifications.subscribed(cb, "sql.active_record") do
      Commerce::OrderCreator.call(
        event: event,
        line_items: [],
        catalog_items: [
          { catalog_item_id: item_b.id, quantity: 1 },
          { catalog_item_id: item_a.id, quantity: 1 }
        ],
        buyer_email: "multi@example.com",
        buyer_name: "Multi Buyer",
        payment_required: true
      )
    end
    expect(checkout_lock_ids).to eq([item_a.id, item_b.id])

    # Complete the pending order and verify OrderLifecycle also locks catalog_items in ascending ID order.
    order = result.order
    payment = order.payments.sole
    complete_lock_ids = []
    cb2 = ->(*args) { id = extract_id.call(args.last); complete_lock_ids << id if id }
    ActiveSupport::Notifications.subscribed(cb2, "sql.active_record") do
      Commerce::OrderLifecycle.complete!(order, payment: payment, provider_amount_cents: payment.amount_cents, provider_currency: payment.currency)
    end
    expect(complete_lock_ids).to eq([item_a.id, item_b.id])
    expect(order.reload).to be_completed
    expect(item_a.reload.quantity_sold).to eq(1)
    expect(item_b.reload.quantity_sold).to eq(1)
  end
end
