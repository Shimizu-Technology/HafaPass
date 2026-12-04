# frozen_string_literal: true

# Expands promoters with optional category and marketplace_funnel_events with
# server-validated partner landing columns. Alters promoters before
# marketplace_funnel_events to match OrderCreator's lock order (promoters ->
# marketplace_funnel_events) and adds checks/FK unvalidated for separate
# validation in 20261204040200.
class AddPartnerCategoryAndVisitFields < ActiveRecord::Migration[8.1]
  def change
    add_column :promoters, :category, :string, limit: 32
    add_check_constraint :promoters,
      "category IS NULL OR category IN ('bar', 'gym', 'business', 'promoter', 'other')",
      name: "promoters_category_valid",
      validate: false

    add_column :marketplace_funnel_events, :promoter_id, :bigint
    add_column :marketplace_funnel_events, :event_local_date, :date
    add_foreign_key :marketplace_funnel_events, :promoters, on_delete: :restrict, validate: false
    add_check_constraint :marketplace_funnel_events,
      "promoter_id IS NULL OR stage <> 0 OR (event_local_date IS NOT NULL AND btrim(visitor_hash) <> '')",
      name: "marketplace_funnel_events_promoter_landing_fields",
      validate: false
    add_check_constraint :marketplace_funnel_events,
      "promoter_id IS NULL OR (distribution_link_id IS NULL AND event_referral_id IS NULL)",
      name: "marketplace_funnel_events_promoter_exclusive",
      validate: false
  end
end
