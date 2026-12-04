# frozen_string_literal: true

class ValidatePartnerCategoryAndVisitConstraints < ActiveRecord::Migration[8.1]
  def up
    validate_check_constraint :promoters, name: "promoters_category_valid"
    validate_check_constraint :marketplace_funnel_events, name: "marketplace_funnel_events_promoter_landing_fields"
    validate_check_constraint :marketplace_funnel_events, name: "marketplace_funnel_events_promoter_exclusive"
    validate_foreign_key :marketplace_funnel_events, :promoters
  end

  def down
    # Validation adds no schema objects. 20261204040000 removes the checks and FK.
  end
end
