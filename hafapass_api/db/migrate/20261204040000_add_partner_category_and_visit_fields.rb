# frozen_string_literal: true

# Expands promoters with optional category and marketplace_funnel_events with
# server-validated partner landing columns. Both up and down alter promoters
# before marketplace_funnel_events to match OrderCreator's lock order
# (promoters -> marketplace_funnel_events), preventing rollback deadlocks with
# concurrent free checkouts. Uses ON DELETE SET NULL so an older API controller
# can still delete a promoter with recorded visits (when no orders/commissions
# exist) while retaining anonymous landing evidence.
class AddPartnerCategoryAndVisitFields < ActiveRecord::Migration[8.1]
  def up
    add_column :promoters, :category, :string, limit: 32
    add_check_constraint :promoters,
      "category IS NULL OR category IN ('bar', 'gym', 'business', 'promoter', 'other')",
      name: "promoters_category_valid",
      validate: false

    add_column :marketplace_funnel_events, :promoter_id, :bigint
    add_column :marketplace_funnel_events, :event_local_date, :date
    add_foreign_key :marketplace_funnel_events, :promoters, on_delete: :nullify, validate: false
    add_check_constraint :marketplace_funnel_events,
      "promoter_id IS NULL OR stage <> 0 OR (event_local_date IS NOT NULL AND btrim(visitor_hash) <> '')",
      name: "marketplace_funnel_events_promoter_landing_fields",
      validate: false
    add_check_constraint :marketplace_funnel_events,
      "promoter_id IS NULL OR (distribution_link_id IS NULL AND event_referral_id IS NULL)",
      name: "marketplace_funnel_events_promoter_exclusive",
      validate: false
  end

  def down
    # Acquire promoters before marketplace_funnel_events to match the checkout
    # lock order (promoters -> marketplace_funnel_events). Holding promoters
    # first also keeps DROP CONSTRAINT on the FK from inverting lock order.
    remove_check_constraint :promoters, name: "promoters_category_valid", if_exists: true
    remove_column :promoters, :category, if_exists: true

    remove_check_constraint :marketplace_funnel_events, name: "marketplace_funnel_events_promoter_exclusive", if_exists: true
    remove_check_constraint :marketplace_funnel_events, name: "marketplace_funnel_events_promoter_landing_fields", if_exists: true
    remove_foreign_key :marketplace_funnel_events, :promoters if foreign_key_exists?(:marketplace_funnel_events, :promoters)
    remove_column :marketplace_funnel_events, :event_local_date, if_exists: true
    remove_column :marketplace_funnel_events, :promoter_id, if_exists: true
  end
end
