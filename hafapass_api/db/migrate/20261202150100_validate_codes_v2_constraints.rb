# frozen_string_literal: true

# Validates the Codes v2 check constraints added unvalidated in
# 20261202150000, so existing rows are checked without blocking writes.
class ValidateCodesV2Constraints < ActiveRecord::Migration[8.1]
  CONSTRAINTS = {
    ticket_types: %w[ticket_types_visibility_valid],
    promo_codes: %w[promo_codes_kind_valid promo_codes_discount_scope_valid promo_codes_usage_unit_valid
      promo_codes_max_per_buyer_positive promo_codes_discount_nonnegative],
    promo_redemptions: %w[promo_redemptions_units_positive promo_redemptions_ticket_quantity_nonnegative]
  }.freeze

  def up
    CONSTRAINTS.each do |table, names|
      names.each { |name| validate_check_constraint table, name: name }
    end
  end

  def down
    # Validation cannot be undone; the constraints stay until 20261202150000 rolls back.
  end
end
