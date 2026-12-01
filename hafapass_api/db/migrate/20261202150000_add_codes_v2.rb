# frozen_string_literal: true

# Codes v2: hidden ticket types unlocked by access codes, and promo codes that
# can target ticket types, cap each buyer, discount per ticket, and count uses
# in tickets. Every default keeps an existing ticket type public and an
# existing promo code's behaviour unchanged (one discount per order on the
# whole ticket subtotal, uses counted in orders). Additive and safe for a
# rolling deploy: the previous release ignores the new columns and table.
# The check constraints are validated in 20261202150100.
class AddCodesV2 < ActiveRecord::Migration[8.1]
  def change
    add_column :ticket_types, :visibility, :string, null: false, default: "public"
    add_check_constraint :ticket_types, "visibility IN ('public', 'hidden', 'off')", name: "ticket_types_visibility_valid", validate: false

    add_column :promo_codes, :kind, :string, null: false, default: "promo"
    add_column :promo_codes, :discount_scope, :string, null: false, default: "order"
    add_column :promo_codes, :usage_unit, :string, null: false, default: "orders"
    add_column :promo_codes, :max_per_buyer, :integer
    add_column :promo_codes, :batch_id, :string
    add_check_constraint :promo_codes, "kind IN ('promo', 'access')", name: "promo_codes_kind_valid", validate: false
    add_check_constraint :promo_codes, "discount_scope IN ('order', 'ticket')", name: "promo_codes_discount_scope_valid", validate: false
    add_check_constraint :promo_codes, "usage_unit IN ('orders', 'tickets')", name: "promo_codes_usage_unit_valid", validate: false
    add_check_constraint :promo_codes, "max_per_buyer IS NULL OR max_per_buyer > 0", name: "promo_codes_max_per_buyer_positive", validate: false
    add_check_constraint :promo_codes, "discount_value >= 0", name: "promo_codes_discount_nonnegative", validate: false

    create_table :promo_code_ticket_types do |t|
      t.references :promo_code, null: false, foreign_key: true, index: false
      t.references :ticket_type, null: false, foreign_key: true
      t.timestamps
    end
    add_index :promo_code_ticket_types, [:promo_code_id, :ticket_type_id], unique: true,
      name: "index_promo_code_ticket_types_on_code_and_type"

    # Units the redemption consumed in its code's usage unit (1 per order, or
    # the order's eligible ticket count) and the eligible tickets themselves.
    add_column :promo_redemptions, :units, :integer, null: false, default: 1
    add_column :promo_redemptions, :ticket_quantity, :integer, null: false, default: 0
    add_check_constraint :promo_redemptions, "units > 0", name: "promo_redemptions_units_positive", validate: false
    add_check_constraint :promo_redemptions, "ticket_quantity >= 0", name: "promo_redemptions_ticket_quantity_nonnegative", validate: false
  end
end
