# This file is auto-generated from the current state of the database. Instead
# of editing this file, please use the migrations feature of Active Record to
# incrementally modify your database, and then regenerate this schema definition.
#
# This file is the source Rails uses to define your schema when running `bin/rails
# db:schema:load`. When creating a new database, `bin/rails db:schema:load` tends to
# be faster and is potentially less error prone than running all of your
# migrations from scratch. Old migrations may fail to apply correctly if those
# migrations use external dependencies or application code.
#
# It's strongly recommended that you check this file into your version control system.

ActiveRecord::Schema[8.1].define(version: 2026_12_07_120200) do
  # These are extensions that must be enabled in order to support this database
  enable_extension "pg_catalog.plpgsql"

  create_table "accessible_seat_releases", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "event_seat_id", null: false
    t.jsonb "evidence", default: {}, null: false
    t.string "reason", null: false
    t.string "release_scope", null: false
    t.datetime "released_at", null: false
    t.bigint "released_by_user_id", null: false
    t.datetime "updated_at", null: false
    t.index ["event_seat_id"], name: "index_accessible_seat_releases_on_event_seat_id", unique: true
    t.index ["released_by_user_id"], name: "index_accessible_seat_releases_on_released_by_user_id"
  end

  create_table "acquisition_attributions", force: :cascade do |t|
    t.datetime "attributed_at", null: false
    t.string "campaign"
    t.datetime "created_at", null: false
    t.bigint "distribution_link_id"
    t.bigint "event_referral_id"
    t.string "medium"
    t.bigint "order_id", null: false
    t.string "source"
    t.datetime "updated_at", null: false
    t.string "visitor_hash", null: false
    t.index ["distribution_link_id"], name: "index_acquisition_attributions_on_distribution_link_id"
    t.index ["event_referral_id"], name: "index_acquisition_attributions_on_event_referral_id"
    t.index ["order_id"], name: "index_acquisition_attributions_on_order_id", unique: true
  end

  create_table "admission_actions", force: :cascade do |t|
    t.string "action_uuid", null: false
    t.bigint "actor_user_id"
    t.jsonb "attendee_snapshot", default: {}, null: false
    t.datetime "created_at", null: false
    t.string "credential_hash"
    t.bigint "event_id", null: false
    t.integer "kind", null: false
    t.integer "manifest_version"
    t.jsonb "metadata", default: {}, null: false
    t.datetime "occurred_at", null: false
    t.bigint "organization_id", null: false
    t.string "reason_code", null: false
    t.datetime "received_at", null: false
    t.integer "result", null: false
    t.bigint "reverses_action_id"
    t.bigint "scanner_device_id"
    t.integer "sequence"
    t.integer "source", null: false
    t.bigint "ticket_id"
    t.datetime "updated_at", null: false
    t.datetime "retention_anonymized_at"
    t.date "occupancy_day"
    t.string "id_check_outcome", limit: 32
    t.integer "id_check_min_age"
    t.integer "id_check_rule_version"
    t.date "id_check_service_day"
    t.index ["action_uuid"], name: "index_admission_actions_on_action_uuid", unique: true
    t.index ["actor_user_id"], name: "index_admission_actions_on_actor_user_id"
    t.index ["event_id", "manifest_version"], name: "index_admission_actions_on_event_id_and_manifest_version", where: "(manifest_version IS NOT NULL)"
    t.index ["event_id", "occupancy_day", "kind", "result", "id_check_outcome"], name: "index_admission_actions_on_event_day_id_check_outcome", where: "(id_check_outcome IS NOT NULL)"
    t.index ["event_id", "occupancy_day", "occurred_at"], name: "index_admission_actions_on_event_day_occurred_at"
    t.index ["event_id", "occurred_at"], name: "index_admission_actions_on_event_id_and_occurred_at"
    t.index ["event_id", "result"], name: "index_admission_actions_on_event_id_and_result"
    t.index ["event_id"], name: "index_admission_actions_on_event_id"
    t.index ["organization_id"], name: "index_admission_actions_on_organization_id"
    t.index ["retention_anonymized_at"], name: "index_admission_actions_on_retention_anonymized_at"
    t.index ["reverses_action_id"], name: "idx_admission_single_reversal", unique: true, where: "((reverses_action_id IS NOT NULL) AND (result = 0))"
    t.index ["reverses_action_id"], name: "index_admission_actions_on_reverses_action_id"
    t.index ["scanner_device_id", "sequence"], name: "idx_admission_device_sequence", unique: true, where: "((scanner_device_id IS NOT NULL) AND (sequence IS NOT NULL))"
    t.index ["scanner_device_id"], name: "index_admission_actions_on_scanner_device_id"
    t.index ["ticket_id", "occupancy_day", "received_at"], name: "index_admission_actions_on_ticket_day_id_evidence", order: { received_at: :desc }, where: "(id_check_outcome IS NOT NULL)"
    t.index ["ticket_id"], name: "index_admission_actions_on_ticket_id"
    t.check_constraint "(kind <> 4 OR id_check_outcome IS NOT NULL AND id_check_outcome::text = 'denied'::text AND result = 0) AND (id_check_outcome::text IS DISTINCT FROM 'denied'::text OR kind = 4) AND ((id_check_outcome IS NULL OR id_check_outcome::text = 'id_check_not_recorded'::text) AND id_check_min_age IS NULL AND id_check_rule_version IS NULL AND id_check_service_day IS NULL OR id_check_outcome IS NOT NULL AND (id_check_outcome::text = ANY (ARRAY['ok'::character varying::text, 'denied'::character varying::text, 'legacy_verify'::character varying::text])) AND id_check_min_age IS NOT NULL AND (id_check_min_age = ANY (ARRAY[18, 21])) AND id_check_rule_version IS NOT NULL AND id_check_rule_version > 0 AND id_check_service_day IS NOT NULL AND (retention_anonymized_at IS NOT NULL OR credential_hash IS NOT NULL AND credential_hash::text ~ '^[0-9a-f]{64}$'::text))", name: "admission_actions_id_evidence_valid"
    t.check_constraint "kind = ANY (ARRAY[0, 1, 2, 3, 4])", name: "admission_actions_kind_valid_id_evidence"
    t.check_constraint "manifest_version IS NULL OR manifest_version > 0", name: "admission_actions_manifest_version_positive"
    t.check_constraint "result = ANY (ARRAY[0, 1, 2])", name: "admission_actions_result_valid"
    t.check_constraint "sequence IS NULL OR sequence > 0", name: "admission_actions_sequence_positive"
    t.check_constraint "source = ANY (ARRAY[0, 1, 2])", name: "admission_actions_source_valid"
  end

  create_table "admission_manifests", force: :cascade do |t|
    t.string "algorithm", default: "PS256", null: false
    t.datetime "created_at", null: false
    t.string "digest", null: false
    t.bigint "event_id", null: false
    t.datetime "expires_at", null: false
    t.datetime "generated_at", null: false
    t.bigint "generated_by_user_id"
    t.string "key_id", null: false
    t.bigint "organization_id", null: false
    t.jsonb "payload", default: {}, null: false
    t.text "signature", null: false
    t.string "source_digest", null: false
    t.integer "ticket_count", default: 0, null: false
    t.datetime "updated_at", null: false
    t.integer "version", null: false
    t.datetime "retention_anonymized_at"
    t.index ["digest"], name: "index_admission_manifests_on_digest", unique: true
    t.index ["event_id", "source_digest"], name: "index_admission_manifests_on_event_id_and_source_digest"
    t.index ["event_id", "version"], name: "index_admission_manifests_on_event_id_and_version", unique: true
    t.index ["event_id"], name: "index_admission_manifests_on_event_id"
    t.index ["expires_at", "event_id"], name: "index_admission_manifests_on_expires_at_and_event_id"
    t.index ["generated_by_user_id"], name: "index_admission_manifests_on_generated_by_user_id"
    t.index ["organization_id"], name: "index_admission_manifests_on_organization_id"
    t.index ["retention_anonymized_at"], name: "index_admission_manifests_on_retention_anonymized_at"
    t.check_constraint "ticket_count >= 0", name: "admission_manifests_ticket_count_nonnegative"
    t.check_constraint "version > 0", name: "admission_manifests_version_positive"
  end

  create_table "age_rule_cutoffs", force: :cascade do |t|
    t.bigint "admission_event_id", null: false
    t.bigint "selling_ticket_type_id", null: false
    t.integer "revision", null: false
    t.integer "previous_min_age", null: false
    t.integer "current_min_age", null: false
    t.datetime "effective_at"
    t.datetime "observed_at", null: false
    t.string "provenance", limit: 40, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["admission_event_id", "selling_ticket_type_id", "effective_at"], name: "index_age_rule_cutoffs_on_pair_ordered_history"
    t.index ["admission_event_id", "selling_ticket_type_id", "revision"], name: "index_age_rule_cutoffs_on_pair_revision", unique: true
    t.check_constraint "revision > 0 AND (previous_min_age = ANY (ARRAY[0, 18, 21])) AND (current_min_age = ANY (ARRAY[0, 18, 21])) AND (provenance::text = ANY (ARRAY['locked_edit'::character varying::text, 'historical_evidence'::character varying::text, 'preexisting_unknown'::character varying::text])) AND (provenance::text = 'preexisting_unknown'::text AND effective_at IS NULL AND current_min_age > 0 OR provenance::text <> 'preexisting_unknown'::text AND effective_at IS NOT NULL AND previous_min_age <> current_min_age)", name: "age_rule_cutoffs_shape_valid"
  end

  create_table "annual_tax_report_settings", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.integer "year", null: false
    t.string "form_type", default: "review_required", null: false
    t.string "jurisdiction", default: "irs", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "payee_key", default: "all", null: false
    t.index ["organization_id", "year", "payee_key"], name: "idx_annual_tax_settings_on_payee_year", unique: true
    t.index ["organization_id"], name: "index_annual_tax_report_settings_on_organization_id"
    t.check_constraint "form_type::text = ANY (ARRAY['review_required'::character varying::text, '1099-nec'::character varying::text, '1099-misc'::character varying::text, '1099-k'::character varying::text, 'none'::character varying::text])", name: "annual_tax_report_form_valid"
    t.check_constraint "jurisdiction::text = ANY (ARRAY['irs'::character varying::text, 'guam_drt'::character varying::text])", name: "annual_tax_report_jurisdiction_valid"
  end

  create_table "annual_tax_thresholds", force: :cascade do |t|
    t.integer "year", null: false
    t.string "form_type", null: false
    t.integer "amount_cents", null: false
    t.integer "transaction_count"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["year", "form_type"], name: "index_annual_tax_thresholds_on_year_and_form_type", unique: true
  end

  create_table "apple_wallet_registrations", force: :cascade do |t|
    t.bigint "wallet_pass_id", null: false
    t.string "device_library_identifier", null: false
    t.string "push_token", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["device_library_identifier", "wallet_pass_id"], name: "index_apple_wallet_registrations_on_device_and_pass", unique: true
    t.index ["wallet_pass_id"], name: "index_apple_wallet_registrations_on_wallet_pass_id"
  end

  create_table "audience_mailings", force: :cascade do |t|
    t.bigint "organization_id"
    t.bigint "created_by_id", null: false
    t.string "subject", null: false
    t.text "body", null: false
    t.string "audience", null: false
    t.string "status", default: "draft", null: false
    t.datetime "scheduled_at"
    t.bigint "cursor", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.jsonb "recipient_emails", default: [], null: false
    t.jsonb "filters", default: {}, null: false
    t.integer "recipient_count", default: 0, null: false
    t.string "blocked_reason"
    t.index ["created_by_id"], name: "index_audience_mailings_on_created_by_id"
    t.index ["organization_id"], name: "index_audience_mailings_on_organization_id"
  end

  create_table "audit_logs", force: :cascade do |t|
    t.string "action", null: false
    t.bigint "actor_user_id"
    t.jsonb "after_data", default: {}, null: false
    t.bigint "auditable_id", null: false
    t.string "auditable_type", null: false
    t.jsonb "before_data", default: {}, null: false
    t.datetime "created_at", null: false
    t.inet "ip_address"
    t.jsonb "metadata", default: {}, null: false
    t.datetime "occurred_at", null: false
    t.bigint "organization_id"
    t.string "request_id"
    t.datetime "updated_at", null: false
    t.datetime "retention_anonymized_at"
    t.bigint "event_id"
    t.string "source"
    t.string "outcome"
    t.string "deduplication_key"
    t.index ["action", "deduplication_key"], name: "idx_audit_logs_retry_key", unique: true, where: "(deduplication_key IS NOT NULL)"
    t.index ["actor_user_id"], name: "index_audit_logs_on_actor_user_id"
    t.index ["auditable_type", "auditable_id", "occurred_at"], name: "idx_audit_logs_auditable_time"
    t.index ["event_id", "occurred_at"], name: "index_audit_logs_on_event_id_and_occurred_at"
    t.index ["organization_id", "occurred_at"], name: "index_audit_logs_on_organization_id_and_occurred_at"
    t.index ["organization_id"], name: "index_audit_logs_on_organization_id"
    t.index ["retention_anonymized_at"], name: "index_audit_logs_on_retention_anonymized_at"
    t.check_constraint "outcome IS NULL OR (outcome::text = ANY (ARRAY['requested'::character varying::text, 'succeeded'::character varying::text, 'failed'::character varying::text, 'unknown'::character varying::text]))", name: "audit_logs_outcome"
    t.check_constraint "source IS NULL OR (source::text = ANY (ARRAY['user'::character varying::text, 'system'::character varying::text, 'provider'::character varying::text, 'admin'::character varying::text]))", name: "audit_logs_source"
  end

  create_table "audit_write_failures", force: :cascade do |t|
    t.string "action", null: false
    t.string "auditable_type", null: false
    t.bigint "auditable_id", null: false
    t.bigint "organization_id"
    t.bigint "event_id"
    t.bigint "actor_user_id"
    t.string "source", null: false
    t.string "failure_class", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
  end

  create_table "balance_adjustments", force: :cascade do |t|
    t.integer "amount_cents", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_user_id"
    t.string "currency", default: "usd", null: false
    t.bigint "dispute_id"
    t.datetime "effective_at", null: false
    t.bigint "event_id"
    t.string "kind", null: false
    t.bigint "order_id"
    t.bigint "organization_id", null: false
    t.text "reason", null: false
    t.bigint "reversal_of_id"
    t.bigint "reversed_by_user_id"
    t.integer "status", default: 0, null: false
    t.datetime "updated_at", null: false
    t.date "reserve_release_on"
    t.index ["created_by_user_id"], name: "index_balance_adjustments_on_created_by_user_id"
    t.index ["dispute_id"], name: "index_balance_adjustments_on_dispute_id"
    t.index ["event_id"], name: "index_balance_adjustments_on_event_id"
    t.index ["order_id"], name: "index_balance_adjustments_on_order_id"
    t.index ["organization_id"], name: "index_balance_adjustments_on_organization_id"
    t.index ["reversal_of_id"], name: "idx_balance_adjustments_one_reversal", unique: true, where: "(reversal_of_id IS NOT NULL)"
    t.index ["reversal_of_id"], name: "index_balance_adjustments_on_reversal_of_id"
    t.index ["reversed_by_user_id"], name: "index_balance_adjustments_on_reversed_by_user_id"
    t.check_constraint "amount_cents <> 0", name: "balance_adjustments_amount_nonzero"
    t.check_constraint "char_length(currency::text) = 3", name: "balance_adjustments_currency_length"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2])", name: "balance_adjustments_status_valid"
  end

  create_table "buyer_return_postings", force: :cascade do |t|
    t.bigint "never_fulfilled_capture_id", null: false
    t.integer "sequence", null: false
    t.string "kind", null: false
    t.string "source_type", null: false
    t.bigint "source_id", null: false
    t.bigint "reverses_posting_id"
    t.integer "gross_cents", null: false
    t.integer "applied_cents", null: false
    t.integer "excess_cents", null: false
    t.integer "proceeds_cents", null: false
    t.integer "fee_cents", null: false
    t.integer "organizer_fee_cents", null: false
    t.integer "tax_cents", null: false
    t.datetime "recorded_at", null: false
    t.string "recording_source", null: false
    t.datetime "capture_recorded_at", null: false
    t.datetime "recognized_at", null: false
    t.string "recognition_state", default: "recognized", null: false
    t.string "allocation_policy", null: false
    t.string "policy_version", null: false
    t.string "allocation_method", null: false
    t.jsonb "evidence", default: {}, null: false
    t.text "note"
    t.datetime "posted_at", default: -> { "timezone('UTC'::text, clock_timestamp())" }, null: false
    t.index ["kind", "source_type", "source_id"], name: "index_buyer_return_postings_on_movement", unique: true
    t.index ["never_fulfilled_capture_id", "sequence"], name: "index_buyer_return_postings_on_capture_sequence", unique: true
    t.index ["recognized_at"], name: "index_buyer_return_postings_on_recognized_at"
    t.index ["reverses_posting_id"], name: "index_buyer_return_postings_on_reverses_posting_id", unique: true
    t.check_constraint "(applied_cents + excess_cents) = gross_cents", name: "buyer_return_postings_gross_identity"
    t.check_constraint "(kind::text = ANY (ARRAY['refund'::character varying::text, 'dispute_loss'::character varying::text])) AND reverses_posting_id IS NULL AND gross_cents > 0 AND applied_cents >= 0 AND excess_cents >= 0 AND proceeds_cents >= 0 AND fee_cents >= 0 AND organizer_fee_cents >= 0 AND tax_cents >= 0 OR (kind::text = ANY (ARRAY['dispute_loss_reversal'::character varying::text, 'refund_reversal'::character varying::text])) AND reverses_posting_id IS NOT NULL AND gross_cents < 0", name: "buyer_return_postings_direction"
    t.check_constraint "(kind::text = ANY (ARRAY['refund'::character varying::text, 'refund_reversal'::character varying::text])) AND source_type::text = 'Refund'::text OR (kind::text = ANY (ARRAY['dispute_loss'::character varying::text, 'dispute_loss_reversal'::character varying::text])) AND source_type::text = 'Dispute'::text", name: "buyer_return_postings_source_matches_kind"
    t.check_constraint "(proceeds_cents + fee_cents + organizer_fee_cents + tax_cents) = applied_cents", name: "buyer_return_postings_components_sum"
    t.check_constraint "allocation_method::text = ANY (ARRAY['refund_items'::character varying::text, 'bounded'::character varying::text, 'cumulative_pro_rata'::character varying::text, 'recomputed'::character varying::text])", name: "buyer_return_postings_allocation_method_valid"
    t.check_constraint "kind::text = ANY (ARRAY['refund'::character varying::text, 'dispute_loss'::character varying::text, 'dispute_loss_reversal'::character varying::text, 'refund_reversal'::character varying::text])", name: "buyer_return_postings_kind_valid"
    t.check_constraint "recognition_state::text = ANY (ARRAY['recognized'::character varying::text, 'pending_correction'::character varying::text])", name: "buyer_return_postings_recognition_state_valid"
    t.check_constraint "recognized_at = GREATEST(recorded_at, capture_recorded_at)", name: "buyer_return_postings_recognition"
    t.check_constraint "recording_source::text = 'database'::text OR evidence <> '{}'::jsonb", name: "buyer_return_postings_backfill_evidence"
    t.check_constraint "recording_source::text = ANY (ARRAY['database'::character varying::text, 'backfill'::character varying::text])", name: "buyer_return_postings_recording_source_valid"
    t.check_constraint "sequence > 0", name: "buyer_return_postings_sequence_positive"
  end

  create_table "card_present_accounts", force: :cascade do |t|
    t.integer "connection_mode", default: 0, null: false
    t.datetime "created_at", null: false
    t.string "device_id"
    t.datetime "last_seen_at"
    t.string "merchant_id"
    t.bigint "organization_id", null: false
    t.string "pos_id"
    t.string "provider", default: "boh_clover", null: false
    t.integer "status", default: 0, null: false
    t.datetime "updated_at", null: false
    t.jsonb "verification_evidence", default: {}, null: false
    t.datetime "verified_at"
    t.bigint "verified_by_user_id"
    t.index ["organization_id"], name: "index_card_present_accounts_on_organization_id", unique: true
    t.index ["provider", "merchant_id"], name: "idx_card_present_provider_merchant", unique: true, where: "(merchant_id IS NOT NULL)"
    t.index ["verified_by_user_id"], name: "index_card_present_accounts_on_verified_by_user_id"
    t.check_constraint "connection_mode = ANY (ARRAY[0, 1])", name: "card_present_accounts_connection_mode_valid"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2])", name: "card_present_accounts_status_valid"
  end

  create_table "card_present_payment_attempts", force: :cascade do |t|
    t.integer "amount_cents", null: false
    t.bigint "card_present_account_id", null: false
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.string "currency", default: "usd", null: false
    t.bigint "event_id", null: false
    t.string "external_payment_id", null: false
    t.string "failure_code"
    t.text "failure_message"
    t.string "idempotency_key", null: false
    t.datetime "initiated_at", null: false
    t.bigint "initiated_by_user_id", null: false
    t.bigint "order_id", null: false
    t.bigint "organization_id", null: false
    t.bigint "payment_id", null: false
    t.string "provider", null: false
    t.string "provider_payment_id"
    t.jsonb "provider_response", default: {}, null: false
    t.integer "status", default: 0, null: false
    t.datetime "updated_at", null: false
    t.datetime "retention_anonymized_at"
    t.index ["card_present_account_id"], name: "index_card_present_payment_attempts_on_card_present_account_id"
    t.index ["event_id", "status"], name: "index_card_present_payment_attempts_on_event_id_and_status"
    t.index ["event_id"], name: "index_card_present_payment_attempts_on_event_id"
    t.index ["external_payment_id"], name: "index_card_present_payment_attempts_on_external_payment_id", unique: true
    t.index ["idempotency_key"], name: "index_card_present_payment_attempts_on_idempotency_key", unique: true
    t.index ["initiated_by_user_id"], name: "index_card_present_payment_attempts_on_initiated_by_user_id"
    t.index ["order_id"], name: "index_card_present_payment_attempts_on_order_id"
    t.index ["organization_id"], name: "index_card_present_payment_attempts_on_organization_id"
    t.index ["payment_id"], name: "index_card_present_payment_attempts_on_payment_id"
    t.index ["provider", "provider_payment_id"], name: "idx_card_present_unique_provider_payment", unique: true, where: "(provider_payment_id IS NOT NULL)"
    t.index ["retention_anonymized_at"], name: "index_card_present_payment_attempts_on_retention_anonymized_at"
    t.check_constraint "amount_cents > 0", name: "card_present_attempts_amount_positive"
    t.check_constraint "char_length(currency::text) = 3", name: "card_present_attempts_currency_length"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2, 3])", name: "card_present_attempts_status_valid"
  end

  create_table "catalog_fulfillments", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.datetime "fulfilled_at"
    t.bigint "fulfilled_by_user_id"
    t.bigint "order_item_id", null: false
    t.integer "status", default: 0, null: false
    t.datetime "updated_at", null: false
    t.index ["fulfilled_by_user_id"], name: "index_catalog_fulfillments_on_fulfilled_by_user_id"
    t.index ["order_item_id"], name: "index_catalog_fulfillments_on_order_item_id", unique: true
    t.check_constraint "status = ANY (ARRAY[0, 1, 2])", name: "catalog_fulfillments_status_valid"
  end

  create_table "catalog_item_holds", force: :cascade do |t|
    t.bigint "catalog_item_id", null: false
    t.datetime "consumed_at"
    t.datetime "created_at", null: false
    t.datetime "expires_at", null: false
    t.bigint "order_id", null: false
    t.bigint "order_item_id", null: false
    t.integer "quantity", null: false
    t.string "release_reason"
    t.datetime "released_at"
    t.integer "status", default: 0, null: false
    t.datetime "updated_at", null: false
    t.index ["catalog_item_id", "status", "expires_at"], name: "index_catalog_item_hold_inventory"
    t.index ["catalog_item_id"], name: "index_catalog_item_holds_on_catalog_item_id"
    t.index ["order_id"], name: "index_catalog_item_holds_on_order_id"
    t.index ["order_item_id"], name: "index_catalog_item_holds_on_order_item_id", unique: true
    t.check_constraint "quantity > 0", name: "catalog_item_holds_quantity_positive"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2, 3])", name: "catalog_item_holds_status_valid"
  end

  create_table "catalog_items", force: :cascade do |t|
    t.boolean "active", default: true, null: false
    t.datetime "created_at", null: false
    t.text "description"
    t.bigint "event_id", null: false
    t.integer "inventory_quantity"
    t.integer "kind", null: false
    t.integer "maximum_price_cents"
    t.integer "minimum_price_cents"
    t.string "name", null: false
    t.integer "position", default: 0, null: false
    t.integer "price_cents", default: 0, null: false
    t.integer "quantity_sold", default: 0, null: false
    t.datetime "updated_at", null: false
    t.index ["event_id", "active", "position"], name: "index_catalog_items_on_event_id_and_active_and_position"
    t.index ["event_id"], name: "index_catalog_items_on_event_id"
    t.check_constraint "inventory_quantity IS NULL OR inventory_quantity > 0", name: "catalog_items_inventory_positive"
    t.check_constraint "kind = ANY (ARRAY[1, 2, 3, 4])", name: "catalog_items_kind_valid"
    t.check_constraint "price_cents >= 0 AND quantity_sold >= 0", name: "catalog_items_values_nonnegative"
  end

  create_table "checkout_attempts", force: :cascade do |t|
    t.string "checkout_key_digest", limit: 64, null: false
    t.string "request_digest", limit: 64, null: false
    t.integer "status", default: 0, null: false
    t.string "lease_token_digest", limit: 64
    t.datetime "lease_expires_at"
    t.bigint "order_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["checkout_key_digest"], name: "index_checkout_attempts_on_checkout_key_digest", unique: true
    t.index ["order_id"], name: "index_checkout_attempts_on_order_id", unique: true
    t.check_constraint "status = 0 AND order_id IS NULL AND lease_token_digest IS NOT NULL AND lease_expires_at IS NOT NULL OR status = 1 AND order_id IS NULL AND lease_token_digest IS NULL AND lease_expires_at IS NULL OR status = 2 AND order_id IS NOT NULL AND lease_token_digest IS NULL AND lease_expires_at IS NULL", name: "checkout_attempt_state"
  end

  create_table "checkout_waiting_room_entries", force: :cascade do |t|
    t.bigint "checkout_waiting_room_id", null: false
    t.bigint "order_id"
    t.integer "generation", null: false
    t.string "visitor_digest", null: false
    t.datetime "admitted_at"
    t.datetime "expires_at"
    t.datetime "retired_at"
    t.datetime "consumed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.string "ip_digest"
    t.datetime "last_seen_at"
    t.index ["checkout_waiting_room_id", "generation", "id"], name: "checkout_waiting_room_fifo", where: "((admitted_at IS NULL) AND (retired_at IS NULL))"
    t.index ["checkout_waiting_room_id", "generation", "ip_digest"], name: "checkout_waiting_room_live_network", where: "((retired_at IS NULL) AND (consumed_at IS NULL))"
    t.index ["checkout_waiting_room_id", "generation", "visitor_digest"], name: "checkout_waiting_room_current_visitor", unique: true, where: "(retired_at IS NULL)"
    t.index ["checkout_waiting_room_id", "generation", "visitor_digest"], name: "checkout_waiting_room_retired_visitor", where: "(retired_at IS NOT NULL)"
    t.index ["checkout_waiting_room_id", "generation"], name: "checkout_waiting_room_counts"
    t.index ["created_at"], name: "index_checkout_waiting_room_entries_on_created_at"
    t.index ["order_id"], name: "index_checkout_waiting_room_entries_on_order_id", unique: true
    t.check_constraint "(admitted_at IS NULL) = (expires_at IS NULL)", name: "checkout_waiting_room_admission_expiry"
  end

  create_table "checkout_waiting_rooms", force: :cascade do |t|
    t.bigint "event_id", null: false
    t.integer "admissions_per_second", default: 3, null: false
    t.integer "generation", default: 1, null: false
    t.datetime "next_admission_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "enabled_at"
    t.bigint "head_entry_id"
    t.datetime "sales_open_at"
    t.bigint "position_frontier_id"
    t.jsonb "position_frontiers", default: {}, null: false
    t.index ["event_id"], name: "index_checkout_waiting_rooms_on_event_id", unique: true
    t.check_constraint "admissions_per_second >= 1 AND admissions_per_second <= 30", name: "checkout_waiting_room_rate"
  end

  create_table "communication_campaigns", force: :cascade do |t|
    t.text "body", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_user_id", null: false
    t.bigint "event_id", null: false
    t.string "name", null: false
    t.integer "recipient_count", default: 0, null: false
    t.datetime "scheduled_at"
    t.jsonb "segment", default: {"type"=>"all_attendees"}, null: false
    t.datetime "sent_at"
    t.datetime "started_at"
    t.integer "status", default: 0, null: false
    t.string "subject", null: false
    t.datetime "updated_at", null: false
    t.bigint "scheduled_by_user_id"
    t.bigint "sent_by_user_id"
    t.text "last_error"
    t.index ["created_by_user_id"], name: "index_communication_campaigns_on_created_by_user_id"
    t.index ["event_id"], name: "index_communication_campaigns_on_event_id"
    t.index ["scheduled_by_user_id"], name: "index_communication_campaigns_on_scheduled_by_user_id"
    t.index ["sent_by_user_id"], name: "index_communication_campaigns_on_sent_by_user_id"
    t.index ["status", "scheduled_at"], name: "index_communication_campaigns_on_status_and_scheduled_at"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2, 3, 4, 5])", name: "communication_campaigns_status_valid"
  end

  create_table "connected_accounts", force: :cascade do |t|
    t.jsonb "capabilities", default: {}, null: false
    t.boolean "charges_enabled", default: false, null: false
    t.string "country", default: "GU", null: false
    t.datetime "created_at", null: false
    t.string "currency", default: "usd", null: false
    t.boolean "details_submitted", default: false, null: false
    t.datetime "last_synced_at"
    t.bigint "organization_id", null: false
    t.boolean "payouts_enabled", default: false, null: false
    t.string "provider", null: false
    t.string "provider_account_id"
    t.integer "readiness_revision", default: 1, null: false
    t.jsonb "requirements_due", default: [], null: false
    t.integer "status", default: 0, null: false
    t.datetime "updated_at", null: false
    t.jsonb "payout_details", default: {}, null: false
    t.text "bank_account_number"
    t.index ["organization_id", "provider"], name: "index_connected_accounts_on_organization_id_and_provider", unique: true
    t.index ["organization_id"], name: "index_connected_accounts_on_organization_id"
    t.index ["provider", "provider_account_id"], name: "idx_connected_accounts_unique_provider_id", unique: true, where: "(provider_account_id IS NOT NULL)"
    t.check_constraint "char_length(currency::text) = 3", name: "connected_accounts_currency_length"
    t.check_constraint "jsonb_typeof(payout_details) = 'object'::text", name: "connected_accounts_payout_details_object"
    t.check_constraint "provider::text = ANY (ARRAY['paypal'::character varying::text, 'manual'::character varying::text, 'stripe'::character varying::text, 'legacy_manual'::character varying::text, 'check'::character varying::text])", name: "connected_accounts_provider_valid"
    t.check_constraint "readiness_revision > 0", name: "connected_accounts_readiness_revision_positive"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2, 3, 4, 5])", name: "connected_accounts_status_valid"
  end

  create_table "disputes", force: :cascade do |t|
    t.integer "amount_cents", null: false
    t.datetime "closed_at"
    t.datetime "created_at", null: false
    t.string "currency", default: "usd", null: false
    t.datetime "opened_at", null: false
    t.bigint "order_id", null: false
    t.bigint "payment_id"
    t.string "provider", default: "stripe", null: false
    t.string "provider_dispute_id", null: false
    t.jsonb "provider_payload", default: {}, null: false
    t.string "reason"
    t.integer "status", default: 0, null: false
    t.datetime "updated_at", null: false
    t.datetime "retention_anonymized_at"
    t.datetime "loss_recorded_at"
    t.datetime "loss_reversed_at"
    t.index ["order_id"], name: "index_disputes_on_order_id"
    t.index ["payment_id"], name: "index_disputes_on_payment_id"
    t.index ["provider", "provider_dispute_id"], name: "index_disputes_on_provider_and_provider_dispute_id", unique: true
    t.index ["retention_anonymized_at"], name: "index_disputes_on_retention_anonymized_at"
    t.check_constraint "amount_cents >= 0", name: "disputes_amount_nonnegative"
    t.check_constraint "char_length(currency::text) = 3", name: "disputes_currency_length"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2])", name: "disputes_status_valid"
  end

  create_table "distribution_links", force: :cascade do |t|
    t.boolean "active", default: true, null: false
    t.string "campaign", null: false
    t.string "code", null: false
    t.datetime "created_at", null: false
    t.bigint "created_by_user_id", null: false
    t.bigint "distribution_partner_id", null: false
    t.bigint "event_id", null: false
    t.datetime "expires_at"
    t.datetime "updated_at", null: false
    t.index ["code"], name: "index_distribution_links_on_code", unique: true
    t.index ["created_by_user_id"], name: "index_distribution_links_on_created_by_user_id"
    t.index ["distribution_partner_id", "active"], name: "index_distribution_links_on_distribution_partner_id_and_active"
    t.index ["distribution_partner_id"], name: "index_distribution_links_on_distribution_partner_id"
    t.index ["event_id", "active"], name: "index_distribution_links_on_event_id_and_active"
    t.index ["event_id"], name: "index_distribution_links_on_event_id"
  end

  create_table "distribution_partners", force: :cascade do |t|
    t.boolean "active", default: true, null: false
    t.string "contact_email"
    t.string "contact_name"
    t.datetime "created_at", null: false
    t.integer "kind", null: false
    t.string "name", null: false
    t.string "slug", null: false
    t.datetime "updated_at", null: false
    t.string "website_url"
    t.index ["active", "kind"], name: "index_distribution_partners_on_active_and_kind"
    t.index ["slug"], name: "index_distribution_partners_on_slug", unique: true
    t.check_constraint "kind = ANY (ARRAY[0, 1, 2, 3, 4])", name: "distribution_partners_kind_valid"
  end

  create_table "door_id_prompts", force: :cascade do |t|
    t.bigint "event_id", null: false
    t.bigint "scanner_device_id", null: false
    t.bigint "ticket_id", null: false
    t.bigint "admission_action_id"
    t.string "credential_hash", limit: 64, null: false
    t.integer "rule_version", null: false
    t.integer "min_age", null: false
    t.date "service_day", null: false
    t.datetime "issued_at", null: false
    t.datetime "expires_at", null: false
    t.datetime "consumed_at"
    t.datetime "retired_at"
    t.datetime "previous_prompt_ended_at"
    t.index ["admission_action_id"], name: "index_door_id_prompts_on_admission_action_id", unique: true
    t.index ["event_id"], name: "index_door_id_prompts_on_event_id"
    t.index ["expires_at"], name: "index_door_id_prompts_on_expires_at"
    t.index ["scanner_device_id", "ticket_id", "credential_hash", "rule_version", "service_day"], name: "index_door_id_prompts_on_unconsumed_scope", unique: true, where: "((consumed_at IS NULL) AND (retired_at IS NULL))"
    t.index ["scanner_device_id"], name: "index_door_id_prompts_on_scanner_device_id"
    t.index ["ticket_id"], name: "index_door_id_prompts_on_ticket_id"
    t.check_constraint "(min_age = ANY (ARRAY[18, 21])) AND rule_version > 0 AND credential_hash::text ~ '^[0-9a-f]{64}$'::text", name: "door_id_prompts_scope_valid"
    t.check_constraint "issued_at < expires_at AND expires_at <= (issued_at + 'PT10M'::interval) AND (retired_at IS NULL OR issued_at <= retired_at AND consumed_at IS NULL) AND (previous_prompt_ended_at IS NULL OR previous_prompt_ended_at <= issued_at) AND (consumed_at IS NULL AND admission_action_id IS NULL OR consumed_at IS NOT NULL AND admission_action_id IS NOT NULL AND issued_at <= consumed_at AND consumed_at < expires_at)", name: "door_id_prompts_lifetime_valid"
  end

  create_table "email_consents", force: :cascade do |t|
    t.string "email", null: false
    t.bigint "organization_id"
    t.string "scope", null: false
    t.string "action", null: false
    t.string "version", null: false
    t.string "source", null: false
    t.string "ip"
    t.string "user_agent"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["email", "created_at"], name: "index_email_consents_on_email_and_created_at"
    t.index ["organization_id"], name: "index_email_consents_on_organization_id"
  end

  create_table "email_preferences", force: :cascade do |t|
    t.string "email", null: false
    t.boolean "all_unsubscribed", default: false, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["email"], name: "index_email_preferences_on_email", unique: true
  end

  create_table "email_rate_slots", force: :cascade do |t|
    t.string "name", null: false
    t.datetime "available_at", null: false
    t.index ["name"], name: "index_email_rate_slots_on_name", unique: true
  end

  create_table "event_cancellation_refund_items", force: :cascade do |t|
    t.bigint "event_cancellation_refund_run_id"
    t.bigint "order_id", null: false
    t.integer "status", default: 0, null: false
    t.integer "amount_cents", default: 0, null: false
    t.integer "retry_generation", default: 0, null: false
    t.text "last_error"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "kind", default: 0, null: false
    t.jsonb "pass_ticket_shares", default: {}, null: false
    t.bigint "pass_night_run_id"
    t.index ["event_cancellation_refund_run_id", "order_id"], name: "index_cancellation_refund_items_on_run_and_order", unique: true
    t.index ["event_cancellation_refund_run_id"], name: "index_cancellation_refund_items_on_run"
    t.index ["order_id"], name: "index_cancellation_refund_items_on_order"
    t.index ["pass_night_run_id", "order_id"], name: "index_cancellation_refund_items_on_pass_run_and_order", unique: true, where: "(pass_night_run_id IS NOT NULL)"
    t.check_constraint "kind = 0 AND event_cancellation_refund_run_id IS NOT NULL AND pass_night_run_id IS NULL OR kind = 1 AND pass_night_run_id IS NOT NULL AND event_cancellation_refund_run_id IS NULL", name: "event_cancellation_refund_items_run_matches_kind"
  end

  create_table "event_cancellation_refund_runs", force: :cascade do |t|
    t.bigint "event_id", null: false
    t.bigint "started_by_id", null: false
    t.integer "status", default: 0, null: false
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["event_id"], name: "index_event_cancellation_refund_runs_on_event_id", unique: true
    t.index ["started_by_id"], name: "index_event_cancellation_refund_runs_on_started_by_id"
  end

  create_table "event_change_responses", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "decision", null: false
    t.bigint "event_change_id", null: false
    t.bigint "order_id", null: false
    t.datetime "responded_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "requested_ticket_ids", default: [], null: false, array: true
    t.index ["event_change_id", "order_id"], name: "idx_event_change_responses_unique", unique: true
    t.index ["event_change_id"], name: "index_event_change_responses_on_event_change_id"
    t.index ["order_id"], name: "index_event_change_responses_on_order_id"
  end

  create_table "event_changes", force: :cascade do |t|
    t.bigint "actor_user_id"
    t.jsonb "after_data", default: {}, null: false
    t.jsonb "before_data", default: {}, null: false
    t.string "change_type", null: false
    t.datetime "created_at", null: false
    t.bigint "event_id", null: false
    t.datetime "occurred_at", null: false
    t.string "reason"
    t.datetime "updated_at", null: false
    t.boolean "urgent", default: false, null: false
    t.index ["actor_user_id"], name: "index_event_changes_on_actor_user_id"
    t.index ["event_id", "occurred_at"], name: "index_event_changes_on_event_id_and_occurred_at"
    t.index ["event_id"], name: "index_event_changes_on_event_id"
  end

  create_table "event_day_rehearsal_reviews", force: :cascade do |t|
    t.bigint "actor_user_id", null: false
    t.string "application_revision", null: false
    t.jsonb "assignments", default: {}, null: false
    t.jsonb "controls", default: {}, null: false
    t.datetime "created_at", null: false
    t.integer "decision", null: false
    t.jsonb "device_results", default: [], null: false
    t.jsonb "door_sales_results", default: {}, null: false
    t.datetime "effective_at", null: false
    t.bigint "event_id", null: false
    t.string "event_state_digest", null: false
    t.string "evidence_digest", null: false
    t.string "evidence_reference", null: false
    t.datetime "expires_at", null: false
    t.jsonb "incident_drills", default: {}, null: false
    t.jsonb "manifest_results", default: {}, null: false
    t.bigint "parent_review_id"
    t.bigint "pilot_validation_review_id", null: false
    t.text "reason"
    t.jsonb "reconciliation_results", default: {}, null: false
    t.jsonb "scan_results", default: {}, null: false
    t.datetime "updated_at", null: false
    t.index ["actor_user_id"], name: "index_event_day_rehearsal_reviews_on_actor_user_id"
    t.index ["event_id", "created_at"], name: "idx_event_day_rehearsal_reviews_timeline"
    t.index ["event_id"], name: "index_event_day_rehearsal_reviews_on_event_id"
    t.index ["parent_review_id"], name: "idx_event_day_rehearsal_reviews_one_decision", unique: true, where: "((parent_review_id IS NOT NULL) AND (decision = ANY (ARRAY[1, 3])))"
    t.index ["parent_review_id"], name: "idx_event_day_rehearsal_reviews_one_revocation", unique: true, where: "((parent_review_id IS NOT NULL) AND (decision = 2))"
    t.index ["parent_review_id"], name: "index_event_day_rehearsal_reviews_on_parent_review_id"
    t.index ["pilot_validation_review_id"], name: "idx_on_pilot_validation_review_id_981bde49ad"
    t.check_constraint "decision = 0 AND parent_review_id IS NULL OR (decision = ANY (ARRAY[1, 2, 3])) AND parent_review_id IS NOT NULL", name: "event_day_rehearsal_reviews_parent_valid"
    t.check_constraint "decision = ANY (ARRAY[0, 1, 2, 3])", name: "event_day_rehearsal_reviews_decision_valid"
    t.check_constraint "evidence_digest::text ~ '^[0-9a-f]{64}$'::text AND event_state_digest::text ~ '^[0-9a-f]{64}$'::text", name: "event_day_rehearsal_reviews_digests_valid"
    t.check_constraint "expires_at > effective_at", name: "event_day_rehearsal_reviews_window_valid"
  end

  create_table "event_favorites", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "event_id", null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.index ["event_id"], name: "index_event_favorites_on_event_id"
    t.index ["user_id", "event_id"], name: "index_event_favorites_on_user_id_and_event_id", unique: true
    t.index ["user_id"], name: "index_event_favorites_on_user_id"
  end

  create_table "event_notice_dispatches", force: :cascade do |t|
    t.bigint "event_change_id"
    t.bigint "event_update_id"
    t.datetime "dispatch_at", null: false
    t.datetime "dispatched_at"
    t.integer "recovery_attempts", default: 0, null: false
    t.integer "recipient_count"
    t.index ["dispatch_at", "id"], name: "index_pending_event_notice_dispatches", where: "(dispatched_at IS NULL)"
    t.index ["event_change_id"], name: "index_event_notice_dispatches_on_event_change_id", unique: true
    t.index ["event_update_id"], name: "index_event_notice_dispatches_on_event_update_id", unique: true
    t.check_constraint "num_nonnulls(event_change_id, event_update_id) = 1", name: "event_notice_dispatch_subject"
  end

  create_table "event_price_zones", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "event_seating_configuration_id", null: false
    t.bigint "seating_price_zone_id", null: false
    t.bigint "ticket_type_id", null: false
    t.datetime "updated_at", null: false
    t.index ["event_seating_configuration_id", "seating_price_zone_id"], name: "index_event_price_zones_on_configuration_and_zone", unique: true
    t.index ["event_seating_configuration_id"], name: "index_event_price_zones_on_configuration_id"
    t.index ["seating_price_zone_id"], name: "index_event_price_zones_on_seating_price_zone_id"
    t.index ["ticket_type_id"], name: "index_event_price_zones_on_ticket_type_id"
  end

  create_table "event_referrals", force: :cascade do |t|
    t.boolean "active", default: true, null: false
    t.string "code", null: false
    t.datetime "created_at", null: false
    t.bigint "event_id", null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.index ["code"], name: "index_event_referrals_on_code", unique: true
    t.index ["event_id"], name: "index_event_referrals_on_event_id"
    t.index ["user_id", "event_id"], name: "index_event_referrals_on_user_id_and_event_id", unique: true
    t.index ["user_id"], name: "index_event_referrals_on_user_id"
  end

  create_table "event_reminders", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "event_id", null: false
    t.datetime "remind_at", null: false
    t.datetime "sent_at"
    t.integer "status", default: 0, null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.index ["event_id"], name: "index_event_reminders_on_event_id"
    t.index ["status", "remind_at"], name: "index_event_reminders_on_status_and_remind_at"
    t.index ["user_id", "event_id"], name: "index_event_reminders_on_user_id_and_event_id", unique: true
    t.index ["user_id"], name: "index_event_reminders_on_user_id"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2])", name: "event_reminders_status_valid"
  end

  create_table "event_scanner_invite_links", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "event_id", null: false
    t.bigint "created_by_user_id"
    t.bigint "revoked_by_user_id"
    t.string "token_digest", limit: 64, null: false
    t.string "label", limit: 120
    t.integer "status", default: 0, null: false
    t.integer "max_uses"
    t.integer "uses_count", default: 0, null: false
    t.datetime "expires_at", null: false
    t.datetime "revoked_at"
    t.datetime "retention_anonymized_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["created_by_user_id"], name: "index_event_scanner_invite_links_on_created_by_user_id"
    t.index ["event_id", "status"], name: "index_event_scanner_invite_links_on_event_id_and_status"
    t.index ["event_id"], name: "index_event_scanner_invite_links_on_event_id"
    t.index ["organization_id"], name: "index_event_scanner_invite_links_on_organization_id"
    t.index ["revoked_by_user_id"], name: "index_event_scanner_invite_links_on_revoked_by_user_id"
    t.index ["token_digest"], name: "index_event_scanner_invite_links_on_token_digest", unique: true
    t.check_constraint "char_length(token_digest::text) = 64", name: "event_scanner_invite_links_token_digest_length"
    t.check_constraint "max_uses IS NULL OR max_uses > 0", name: "event_scanner_invite_links_max_uses_positive"
    t.check_constraint "max_uses IS NULL OR uses_count <= max_uses", name: "event_scanner_invite_links_uses_within_cap"
    t.check_constraint "status = ANY (ARRAY[0, 1])", name: "event_scanner_invite_links_status_valid"
    t.check_constraint "uses_count >= 0", name: "event_scanner_invite_links_uses_count_nonnegative"
  end

  create_table "event_scanner_invite_redemptions", force: :cascade do |t|
    t.bigint "event_scanner_invite_link_id", null: false
    t.bigint "organization_id", null: false
    t.bigint "event_id", null: false
    t.bigint "user_id", null: false
    t.bigint "revoked_by_user_id"
    t.integer "status", default: 0, null: false
    t.datetime "expires_at", null: false
    t.datetime "joined_at", null: false
    t.datetime "revoked_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "scan_access_started_at"
    t.index ["event_id", "user_id", "status"], name: "idx_scanner_invite_redemptions_event_user_status"
    t.index ["event_id"], name: "index_event_scanner_invite_redemptions_on_event_id"
    t.index ["event_scanner_invite_link_id", "user_id"], name: "idx_scanner_invite_redemptions_link_user", unique: true
    t.index ["event_scanner_invite_link_id"], name: "index_scanner_invite_redemptions_on_link_id"
    t.index ["organization_id", "user_id", "status"], name: "idx_scanner_invite_redemptions_org_user_status"
    t.index ["organization_id"], name: "index_event_scanner_invite_redemptions_on_organization_id"
    t.index ["revoked_by_user_id"], name: "index_event_scanner_invite_redemptions_on_revoked_by_user_id"
    t.index ["user_id", "status", "expires_at"], name: "idx_scanner_invite_redemptions_user_active"
    t.index ["user_id"], name: "index_event_scanner_invite_redemptions_on_user_id"
    t.check_constraint "status = ANY (ARRAY[0, 1])", name: "event_scanner_invite_redemptions_status_valid"
  end

  create_table "event_seating_configurations", force: :cascade do |t|
    t.datetime "activated_at"
    t.datetime "created_at", null: false
    t.bigint "event_id", null: false
    t.string "provider_event_key"
    t.integer "status", default: 0, null: false
    t.datetime "updated_at", null: false
    t.bigint "venue_layout_id", null: false
    t.index ["event_id"], name: "index_event_seating_configurations_on_event_id", unique: true
    t.index ["venue_layout_id"], name: "index_event_seating_configurations_on_venue_layout_id"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2])", name: "event_seating_configurations_status_valid"
  end

  create_table "event_seats", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "event_seating_configuration_id", null: false
    t.datetime "general_release_at"
    t.integer "operational_status", default: 0, null: false
    t.string "status_reason"
    t.bigint "ticket_type_id", null: false
    t.datetime "updated_at", null: false
    t.bigint "venue_seat_id", null: false
    t.index ["event_seating_configuration_id", "ticket_type_id"], name: "idx_on_event_seating_configuration_id_ticket_type_i_3c06f89e8e"
    t.index ["event_seating_configuration_id", "venue_seat_id"], name: "index_event_seats_on_configuration_and_venue_seat", unique: true
    t.index ["event_seating_configuration_id"], name: "index_event_seats_on_configuration_id"
    t.index ["ticket_type_id"], name: "index_event_seats_on_ticket_type_id"
    t.index ["venue_seat_id"], name: "index_event_seats_on_venue_seat_id"
    t.check_constraint "operational_status = ANY (ARRAY[0, 1, 2])", name: "event_seats_status_valid"
  end

  create_table "event_series", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.string "name", null: false
    t.string "slug", null: false
    t.text "description"
    t.integer "status", default: 0, null: false
    t.integer "revenue_share_bps"
    t.string "revenue_share_base", default: "admissions_net_proceeds", null: false
    t.boolean "revenue_share_includes_door_cash", default: false, null: false
    t.string "revenue_share_label"
    t.string "primary_share_label"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.boolean "pass_night_refunds_enabled", default: true, null: false
    t.index ["organization_id", "slug"], name: "index_event_series_on_organization_id_and_slug", unique: true
    t.index ["organization_id"], name: "index_event_series_on_organization_id"
    t.check_constraint "revenue_share_base::text = ANY (ARRAY['admissions_net_proceeds'::character varying::text, 'admissions_gross'::character varying::text, 'admissions_net_after_processing'::character varying::text, 'all_net_proceeds'::character varying::text])", name: "chk_event_series_revenue_share_base"
    t.check_constraint "revenue_share_bps IS NULL OR revenue_share_bps >= 0 AND revenue_share_bps <= 10000", name: "chk_event_series_revenue_share_bps"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2, 3])", name: "chk_event_series_status"
  end

  create_table "event_series_memberships", force: :cascade do |t|
    t.bigint "event_series_id", null: false
    t.bigint "event_id", null: false
    t.integer "role", default: 0, null: false
    t.integer "position", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["event_id"], name: "index_event_series_memberships_on_event_id"
    t.index ["event_series_id", "event_id"], name: "index_event_series_memberships_on_event_series_id_and_event_id", unique: true
    t.check_constraint "\"position\" >= 0", name: "chk_event_series_memberships_position"
    t.check_constraint "role = ANY (ARRAY[0, 1, 2, 3, 4])", name: "chk_event_series_memberships_role"
  end

  create_table "event_slug_redirects", force: :cascade do |t|
    t.bigint "event_id", null: false
    t.string "slug", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["event_id"], name: "index_event_slug_redirects_on_event_id"
    t.index ["slug"], name: "index_event_slug_redirects_on_slug", unique: true
  end

  create_table "event_staff_assignments", force: :cascade do |t|
    t.bigint "assigned_by_user_id"
    t.datetime "created_at", null: false
    t.bigint "event_id", null: false
    t.datetime "expires_at"
    t.bigint "organization_id", null: false
    t.integer "role", null: false
    t.integer "status", default: 0, null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.datetime "scan_access_started_at"
    t.index ["assigned_by_user_id"], name: "index_event_staff_assignments_on_assigned_by_user_id"
    t.index ["event_id", "user_id", "role"], name: "idx_event_staff_assignments_unique_role", unique: true
    t.index ["event_id"], name: "index_event_staff_assignments_on_event_id"
    t.index ["organization_id"], name: "index_event_staff_assignments_on_organization_id"
    t.index ["user_id"], name: "index_event_staff_assignments_on_user_id"
    t.check_constraint "role = ANY (ARRAY[0, 1, 2, 3])", name: "event_staff_assignments_role_valid_re_entry"
    t.check_constraint "status = ANY (ARRAY[0, 1])", name: "event_staff_assignments_status_valid"
  end

  create_table "event_state_changes", force: :cascade do |t|
    t.string "action", null: false
    t.bigint "actor_user_id"
    t.datetime "created_at", null: false
    t.bigint "event_id", null: false
    t.string "from_status", null: false
    t.jsonb "metadata", default: {}, null: false
    t.datetime "occurred_at", null: false
    t.text "reason"
    t.string "to_status", null: false
    t.datetime "updated_at", null: false
    t.index ["actor_user_id"], name: "index_event_state_changes_on_actor_user_id"
    t.index ["event_id", "occurred_at"], name: "index_event_state_changes_on_event_id_and_occurred_at"
    t.index ["event_id"], name: "index_event_state_changes_on_event_id"
  end

  create_table "event_updates", force: :cascade do |t|
    t.bigint "event_id", null: false
    t.bigint "actor_user_id", null: false
    t.text "body", null: false
    t.string "organizer_name", null: false
    t.integer "recipient_count", null: false
    t.string "confirmation_key", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["actor_user_id"], name: "index_event_updates_on_actor_user_id"
    t.index ["event_id", "confirmation_key"], name: "index_event_updates_on_event_id_and_confirmation_key", unique: true
    t.index ["event_id", "created_at", "id"], name: "index_event_updates_on_event_id_and_created_at_and_id"
  end

  create_table "event_waivers", force: :cascade do |t|
    t.boolean "active", default: true, null: false
    t.text "body", null: false
    t.string "content_digest", null: false
    t.datetime "created_at", null: false
    t.bigint "event_id", null: false
    t.boolean "required", default: true, null: false
    t.string "title", null: false
    t.datetime "updated_at", null: false
    t.string "version", null: false
    t.jsonb "ticket_type_ids", default: [], null: false
    t.string "collect_minor_age_mode", default: "none", null: false
    t.index ["event_id", "version"], name: "index_event_waivers_on_event_id_and_version", unique: true
    t.index ["event_id"], name: "index_event_waivers_on_event_id"
    t.check_constraint "collect_minor_age_mode::text = ANY (ARRAY['none'::character varying::text, 'age'::character varying::text, 'dob'::character varying::text])", name: "event_waivers_collect_minor_age_mode_valid"
  end

  create_table "events", force: :cascade do |t|
    t.integer "age_restriction", default: 0
    t.integer "buyer_fee_percent", default: 100, null: false
    t.integer "category", default: 5
    t.string "cover_image_url"
    t.datetime "created_at", null: false
    t.text "description"
    t.datetime "doors_open_at"
    t.datetime "ends_at"
    t.integer "fee_policy", default: 0, null: false
    t.boolean "is_featured", default: false
    t.boolean "live_money_proof_candidate", default: false, null: false
    t.jsonb "localized_content", default: {}, null: false
    t.integer "max_capacity"
    t.bigint "organization_id", null: false
    t.bigint "organizer_profile_id", null: false
    t.datetime "published_at"
    t.date "recurrence_end_date"
    t.integer "recurrence_parent_id"
    t.string "recurrence_rule"
    t.datetime "sales_suspended_at"
    t.string "sales_suspension_reason"
    t.string "short_description"
    t.boolean "show_attendees", default: false
    t.string "slug", null: false
    t.datetime "starts_at"
    t.integer "status", default: 0
    t.jsonb "supported_locales", default: ["en"], null: false
    t.string "timezone", default: "Pacific/Guam"
    t.string "title", null: false
    t.boolean "transfers_enabled", default: true, null: false
    t.datetime "updated_at", null: false
    t.string "venue_address"
    t.string "venue_city"
    t.bigint "venue_id"
    t.string "venue_name"
    t.boolean "custom_slug", default: false, null: false
    t.datetime "policy_hold_at"
    t.string "policy_hold_scope"
    t.text "policy_hold_reason"
    t.bigint "policy_hold_by_user_id"
    t.jsonb "translations", default: {}, null: false
    t.string "translation_status", default: "untranslated", null: false
    t.datetime "translation_requested_at"
    t.jsonb "localized_content_sources", default: {}, null: false
    t.jsonb "page_customization", default: {}, null: false
    t.string "preview_token_digest"
    t.integer "preview_token_version", default: 0, null: false
    t.datetime "organizer_sales_suspended_at"
    t.text "organizer_sales_suspension_reason"
    t.boolean "online_door_card_enabled", default: false, null: false
    t.string "re_entry_mode", default: "off", null: false
    t.integer "re_entry_max_count"
    t.integer "re_entry_cooldown_minutes"
    t.string "re_entry_cutoff_time"
    t.boolean "checkout_waiting_room_enabled", default: false, null: false
    t.jsonb "box_office_locations", default: [{"name"=>"Door", "admits_at_door"=>true}], null: false
    t.datetime "suspension_lifted_at"
    t.bigint "admission_manifest_generation", default: 0, null: false
    t.integer "age_rule_version", default: 1, null: false
    t.decimal "latitude", precision: 10, scale: 6
    t.decimal "longitude", precision: 10, scale: 6
    t.text "getting_there_notes"
    t.index "lower(translate((venue_city)::text, 'åàáâäãāéèêëēíìîïīóòôöõōúùûüūñÅÀÁÂÄÃĀÉÈÊËĒÍÌÎÏĪÓÒÔÖÕŌÚÙÛÜŪÑ'::text, 'aaaaaaaeeeeeiiiiioooooouuuuunaaaaaaaeeeeeiiiiioooooouuuuun'::text))", name: "index_events_on_folded_venue_city"
    t.index ["live_money_proof_candidate"], name: "index_events_on_live_money_proof_candidate"
    t.index ["organization_id"], name: "index_events_on_organization_id"
    t.index ["organizer_profile_id"], name: "index_events_on_organizer_profile_id"
    t.index ["policy_hold_at"], name: "index_events_on_policy_hold_at", where: "(policy_hold_at IS NOT NULL)"
    t.index ["recurrence_parent_id"], name: "index_events_on_recurrence_parent_id"
    t.index ["slug"], name: "index_events_on_slug", unique: true
    t.index ["starts_at"], name: "index_events_on_starts_at"
    t.index ["status", "starts_at", "category"], name: "index_events_discovery"
    t.index ["status"], name: "index_events_on_status"
    t.index ["venue_id"], name: "index_events_on_venue_id"
    t.check_constraint "age_rule_version > 0", name: "events_age_rule_version_positive"
    t.check_constraint "buyer_fee_percent >= 0 AND buyer_fee_percent <= 100", name: "events_buyer_fee_percent_valid"
    t.check_constraint "fee_policy = ANY (ARRAY[0, 1, 2])", name: "events_fee_policy_valid"
    t.check_constraint "getting_there_notes IS NULL OR char_length(getting_there_notes) <= 500", name: "events_getting_there_notes_length"
    t.check_constraint "latitude IS NULL AND longitude IS NULL OR latitude >= '-90'::integer::numeric AND latitude <= 90::numeric AND longitude >= '-180'::integer::numeric AND longitude <= 180::numeric", name: "events_coordinates_valid"
    t.check_constraint "max_capacity IS NULL OR max_capacity > 0", name: "events_capacity_positive"
    t.check_constraint "policy_hold_at IS NULL AND policy_hold_scope IS NULL AND policy_hold_reason IS NULL OR policy_hold_at IS NOT NULL AND (policy_hold_scope::text = ANY (ARRAY['sales'::character varying::text, 'hidden'::character varying::text])) AND char_length(btrim(policy_hold_reason)) > 0", name: "events_policy_hold_consistent"
    t.check_constraint "re_entry_cooldown_minutes IS NULL OR re_entry_cooldown_minutes > 0", name: "events_re_entry_cooldown_positive"
    t.check_constraint "re_entry_cutoff_time IS NULL OR re_entry_cutoff_time::text ~ '^([01][0-9]|2[0-3]):[0-5][0-9]$'::text", name: "events_re_entry_cutoff_time_valid"
    t.check_constraint "re_entry_max_count IS NULL OR re_entry_max_count > 0", name: "events_re_entry_max_count_positive"
    t.check_constraint "re_entry_mode::text = ANY (ARRAY['off'::character varying::text, 'exit_scan'::character varying::text, 'cooldown'::character varying::text])", name: "events_re_entry_mode_valid"
  end

  create_table "fee_change_notices", force: :cascade do |t|
    t.bigint "fee_change_id", null: false
    t.bigint "organization_id", null: false
    t.bigint "owner_id", null: false
    t.string "recipient_email", null: false
    t.integer "buyer_fee_percent", null: false
    t.string "fee_policy", null: false
    t.bigint "event_id", null: false
    t.datetime "acknowledged_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["fee_change_id", "organization_id", "owner_id"], name: "fee_change_notice_recipient_uniqueness", unique: true
    t.index ["fee_change_id"], name: "index_fee_change_notices_on_fee_change_id"
    t.index ["organization_id"], name: "index_fee_change_notices_on_organization_id"
    t.index ["owner_id"], name: "index_fee_change_notices_on_owner_id"
  end

  create_table "fee_changes", force: :cascade do |t|
    t.bigint "created_by_id", null: false
    t.jsonb "old_terms", null: false
    t.jsonb "new_terms", null: false
    t.datetime "effective_at", null: false
    t.datetime "activated_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "preapproval_id"
    t.string "preapproved_registry_digest"
    t.datetime "blocked_at"
    t.string "activation_error"
    t.index "(1)", name: "one_pending_fee_change", unique: true, where: "((activated_at IS NULL) AND (blocked_at IS NULL))"
    t.index ["blocked_at"], name: "index_fee_changes_on_blocked_at"
    t.index ["created_by_id"], name: "index_fee_changes_on_created_by_id"
    t.index ["effective_at"], name: "index_fee_changes_on_effective_at"
    t.index ["preapproval_id"], name: "index_fee_changes_on_preapproval_id"
  end

  create_table "fee_components", force: :cascade do |t|
    t.integer "amount_cents", null: false
    t.datetime "created_at", null: false
    t.string "currency", default: "usd", null: false
    t.boolean "estimated", default: true, null: false
    t.string "kind", null: false
    t.jsonb "metadata", default: {}, null: false
    t.bigint "order_id", null: false
    t.bigint "order_item_id"
    t.string "provider_reference"
    t.datetime "updated_at", null: false
    t.datetime "retention_anonymized_at"
    t.index ["order_id"], name: "index_fee_components_on_order_id"
    t.index ["order_item_id"], name: "index_fee_components_on_order_item_id"
    t.index ["retention_anonymized_at"], name: "index_fee_components_on_retention_anonymized_at"
    t.check_constraint "amount_cents >= 0", name: "fee_components_amount_nonnegative"
    t.check_constraint "char_length(currency::text) = 3", name: "fee_components_currency_length"
  end

  create_table "financial_cutovers", force: :cascade do |t|
    t.string "key", null: false
    t.datetime "recorded_at", default: -> { "timezone('UTC'::text, clock_timestamp())" }, null: false
    t.index ["key"], name: "index_financial_cutovers_on_key", unique: true
  end

  create_table "guest_list_entries", force: :cascade do |t|
    t.string "added_by"
    t.datetime "created_at", null: false
    t.bigint "event_id", null: false
    t.string "guest_email"
    t.string "guest_name", null: false
    t.string "guest_phone"
    t.string "notes"
    t.bigint "order_id"
    t.integer "quantity", default: 1, null: false
    t.boolean "redeemed", default: false, null: false
    t.bigint "ticket_type_id", null: false
    t.datetime "updated_at", null: false
    t.datetime "retention_anonymized_at"
    t.bigint "inventory_allocation_id"
    t.index ["event_id", "guest_email"], name: "index_guest_list_entries_on_event_id_and_guest_email"
    t.index ["event_id"], name: "index_guest_list_entries_on_event_id"
    t.index ["inventory_allocation_id"], name: "index_guest_list_entries_on_inventory_allocation_id"
    t.index ["order_id"], name: "index_guest_list_entries_on_order_id"
    t.index ["retention_anonymized_at"], name: "index_guest_list_entries_on_retention_anonymized_at"
    t.index ["ticket_type_id"], name: "index_guest_list_entries_on_ticket_type_id"
  end

  create_table "image_upload_receipts", force: :cascade do |t|
    t.bigint "user_id", null: false
    t.bigint "organization_id", null: false
    t.bigint "event_id"
    t.string "source_key", null: false
    t.string "final_key", null: false
    t.string "public_url"
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["event_id"], name: "index_image_upload_receipts_on_event_id"
    t.index ["organization_id"], name: "index_image_upload_receipts_on_organization_id"
    t.index ["source_key"], name: "index_image_upload_receipts_on_source_key", unique: true
    t.index ["user_id"], name: "index_image_upload_receipts_on_user_id"
  end

  create_table "inventory_allocation_draws", force: :cascade do |t|
    t.bigint "inventory_allocation_id", null: false
    t.bigint "inventory_hold_id", null: false
    t.integer "quantity", null: false
    t.index ["inventory_allocation_id"], name: "index_inventory_allocation_draws_on_inventory_allocation_id"
    t.index ["inventory_hold_id", "inventory_allocation_id"], name: "index_allocation_draws_on_hold_and_allocation", unique: true
    t.check_constraint "quantity > 0", name: "inventory_allocation_draws_positive_quantity"
  end

  create_table "inventory_allocations", force: :cascade do |t|
    t.bigint "ticket_type_id", null: false
    t.string "name", null: false
    t.string "purpose", null: false
    t.string "sales_location"
    t.datetime "auto_release_at"
    t.integer "quantity", null: false
    t.integer "issued_quantity", default: 0, null: false
    t.integer "released_quantity", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "offline_reserved_quantity", default: 0, null: false
    t.bigint "sponsor_package_id"
    t.integer "corrected_quantity", default: 0, null: false
    t.index ["auto_release_at"], name: "index_unsettled_allocations_on_auto_release_at", where: "((auto_release_at IS NOT NULL) AND (quantity > (issued_quantity + released_quantity)))"
    t.index ["sponsor_package_id"], name: "index_inventory_allocations_on_sponsor_package_id", where: "(sponsor_package_id IS NOT NULL)"
    t.index ["ticket_type_id"], name: "index_inventory_allocations_on_ticket_type_id"
    t.check_constraint "corrected_quantity >= 0", name: "inventory_allocations_corrected_quantity_nonnegative"
    t.check_constraint "offline_reserved_quantity >= 0", name: "inventory_allocations_offline_reserved_nonnegative"
    t.check_constraint "quantity > 0 AND issued_quantity >= 0 AND released_quantity >= 0 AND (issued_quantity + released_quantity) <= quantity", name: "inventory_allocations_valid_quantities"
  end

  create_table "inventory_holds", force: :cascade do |t|
    t.datetime "consumed_at"
    t.datetime "created_at", null: false
    t.bigint "event_id", null: false
    t.datetime "expires_at", null: false
    t.bigint "order_id", null: false
    t.bigint "order_item_id", null: false
    t.bigint "pricing_tier_id"
    t.integer "quantity", null: false
    t.string "release_reason"
    t.datetime "released_at"
    t.integer "status", default: 0, null: false
    t.bigint "ticket_type_id", null: false
    t.datetime "updated_at", null: false
    t.boolean "allocation_drawn", default: false, null: false
    t.index ["event_id"], name: "index_inventory_holds_on_event_id"
    t.index ["order_id"], name: "index_inventory_holds_on_order_id"
    t.index ["order_item_id"], name: "index_inventory_holds_on_order_item_id", unique: true
    t.index ["pricing_tier_id"], name: "index_inventory_holds_on_pricing_tier_id"
    t.index ["status", "expires_at"], name: "index_inventory_holds_on_status_and_expires_at"
    t.index ["ticket_type_id"], name: "index_inventory_holds_on_ticket_type_id"
    t.check_constraint "quantity > 0", name: "inventory_holds_quantity_positive"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2, 3])", name: "inventory_holds_status_valid"
  end

  create_table "legal_holds", force: :cascade do |t|
    t.string "scope_type", null: false
    t.string "scope_value", null: false
    t.text "reason", null: false
    t.bigint "placed_by_id", null: false
    t.bigint "released_by_id"
    t.datetime "released_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["placed_by_id"], name: "index_legal_holds_on_placed_by_id"
    t.index ["released_by_id"], name: "index_legal_holds_on_released_by_id"
    t.index ["scope_type", "scope_value"], name: "index_active_legal_holds_on_scope", unique: true, where: "(released_at IS NULL)"
  end

  create_table "live_money_proof_authorizations", force: :cascade do |t|
    t.string "application_revision", null: false
    t.datetime "approved_at"
    t.bigint "approved_by_user_id"
    t.string "buyer_email_digest", null: false
    t.bigint "connected_account_id", null: false
    t.datetime "consumed_at"
    t.datetime "created_at", null: false
    t.bigint "event_day_rehearsal_review_id", null: false
    t.bigint "event_id", null: false
    t.string "event_state_digest", null: false
    t.datetime "expires_at", null: false
    t.integer "max_amount_cents", null: false
    t.bigint "order_id"
    t.string "platform_configuration_digest", null: false
    t.string "provider_state_digest", null: false
    t.bigint "requested_by_user_id", null: false
    t.text "revocation_reason"
    t.datetime "revoked_at"
    t.datetime "updated_at", null: false
    t.index ["approved_by_user_id"], name: "index_live_money_proof_authorizations_on_approved_by_user_id"
    t.index ["connected_account_id"], name: "index_live_money_proof_authorizations_on_connected_account_id"
    t.index ["event_day_rehearsal_review_id"], name: "idx_on_event_day_rehearsal_review_id_75d99fc8d7"
    t.index ["event_id", "created_at"], name: "idx_live_money_authorizations_timeline"
    t.index ["event_id"], name: "index_live_money_proof_authorizations_on_event_id"
    t.index ["order_id"], name: "idx_live_money_authorizations_unique_order", unique: true, where: "(order_id IS NOT NULL)"
    t.index ["order_id"], name: "index_live_money_proof_authorizations_on_order_id"
    t.index ["requested_by_user_id"], name: "index_live_money_proof_authorizations_on_requested_by_user_id"
    t.check_constraint "approved_at IS NULL AND approved_by_user_id IS NULL OR approved_at IS NOT NULL AND approved_by_user_id IS NOT NULL", name: "live_money_authorizations_approval_valid"
    t.check_constraint "buyer_email_digest::text ~ '^[0-9a-f]{64}$'::text AND event_state_digest::text ~ '^[0-9a-f]{64}$'::text AND provider_state_digest::text ~ '^[0-9a-f]{64}$'::text AND platform_configuration_digest::text ~ '^[0-9a-f]{64}$'::text", name: "live_money_authorizations_digests_valid"
    t.check_constraint "consumed_at IS NULL AND order_id IS NULL OR consumed_at IS NOT NULL AND order_id IS NOT NULL", name: "live_money_authorizations_consumption_valid"
    t.check_constraint "max_amount_cents > 0 AND max_amount_cents <= 500", name: "live_money_authorizations_amount_valid"
    t.check_constraint "revoked_at IS NULL AND revocation_reason IS NULL OR revoked_at IS NOT NULL AND revocation_reason IS NOT NULL AND length(btrim(revocation_reason)) > 0", name: "live_money_authorizations_revocation_valid"
  end

  create_table "live_money_proof_reviews", force: :cascade do |t|
    t.bigint "actor_user_id", null: false
    t.string "application_revision", null: false
    t.bigint "authorization_id", null: false
    t.jsonb "communication_results", default: {}, null: false
    t.bigint "connected_account_id", null: false
    t.jsonb "controls", default: {}, null: false
    t.datetime "created_at", null: false
    t.integer "decision", null: false
    t.datetime "effective_at", null: false
    t.jsonb "entity_results", default: {}, null: false
    t.bigint "event_day_rehearsal_review_id", null: false
    t.string "evidence_digest", null: false
    t.string "evidence_reference", null: false
    t.datetime "expires_at", null: false
    t.bigint "final_refund_id", null: false
    t.bigint "initial_settlement_id", null: false
    t.bigint "order_id", null: false
    t.bigint "organization_id", null: false
    t.bigint "parent_review_id"
    t.bigint "partial_refund_id", null: false
    t.bigint "payment_id", null: false
    t.bigint "payout_id", null: false
    t.string "platform_configuration_digest", null: false
    t.bigint "post_payout_settlement_id", null: false
    t.bigint "proof_event_id", null: false
    t.jsonb "provider_results", default: {}, null: false
    t.string "provider_state_digest", null: false
    t.text "reason"
    t.jsonb "reconciliation_results", default: {}, null: false
    t.datetime "updated_at", null: false
    t.index ["actor_user_id"], name: "index_live_money_proof_reviews_on_actor_user_id"
    t.index ["authorization_id"], name: "index_live_money_proof_reviews_on_authorization_id"
    t.index ["connected_account_id"], name: "index_live_money_proof_reviews_on_connected_account_id"
    t.index ["event_day_rehearsal_review_id"], name: "idx_on_event_day_rehearsal_review_id_b090a5215f"
    t.index ["final_refund_id"], name: "index_live_money_proof_reviews_on_final_refund_id"
    t.index ["initial_settlement_id"], name: "index_live_money_proof_reviews_on_initial_settlement_id"
    t.index ["order_id"], name: "index_live_money_proof_reviews_on_order_id"
    t.index ["organization_id", "created_at"], name: "idx_live_money_proof_reviews_timeline"
    t.index ["organization_id"], name: "index_live_money_proof_reviews_on_organization_id"
    t.index ["parent_review_id"], name: "idx_live_money_proof_reviews_one_decision", unique: true, where: "((parent_review_id IS NOT NULL) AND (decision = ANY (ARRAY[1, 3])))"
    t.index ["parent_review_id"], name: "idx_live_money_proof_reviews_one_revocation", unique: true, where: "((parent_review_id IS NOT NULL) AND (decision = 2))"
    t.index ["parent_review_id"], name: "index_live_money_proof_reviews_on_parent_review_id"
    t.index ["partial_refund_id"], name: "index_live_money_proof_reviews_on_partial_refund_id"
    t.index ["payment_id"], name: "index_live_money_proof_reviews_on_payment_id"
    t.index ["payout_id"], name: "index_live_money_proof_reviews_on_payout_id"
    t.index ["post_payout_settlement_id"], name: "index_live_money_proof_reviews_on_post_payout_settlement_id"
    t.index ["proof_event_id"], name: "index_live_money_proof_reviews_on_proof_event_id"
    t.check_constraint "decision = 0 AND parent_review_id IS NULL OR (decision = ANY (ARRAY[1, 2, 3])) AND parent_review_id IS NOT NULL", name: "live_money_proof_reviews_parent_valid"
    t.check_constraint "decision = ANY (ARRAY[0, 1, 2, 3])", name: "live_money_proof_reviews_decision_valid"
    t.check_constraint "evidence_digest::text ~ '^[0-9a-f]{64}$'::text AND provider_state_digest::text ~ '^[0-9a-f]{64}$'::text AND platform_configuration_digest::text ~ '^[0-9a-f]{64}$'::text", name: "live_money_proof_reviews_digests_valid"
    t.check_constraint "expires_at > effective_at", name: "live_money_proof_reviews_window_valid"
  end

  create_table "live_pilot_incidents", force: :cascade do |t|
    t.integer "action", null: false
    t.bigint "actor_user_id", null: false
    t.string "category", null: false
    t.datetime "created_at", null: false
    t.bigint "event_id", null: false
    t.string "evidence_digest", null: false
    t.string "evidence_reference", null: false
    t.bigint "live_pilot_run_id", null: false
    t.datetime "occurred_at", null: false
    t.bigint "parent_incident_id"
    t.integer "severity", null: false
    t.text "summary", null: false
    t.datetime "updated_at", null: false
    t.index ["actor_user_id"], name: "index_live_pilot_incidents_on_actor_user_id"
    t.index ["event_id"], name: "index_live_pilot_incidents_on_event_id"
    t.index ["live_pilot_run_id", "occurred_at"], name: "idx_live_pilot_incidents_timeline"
    t.index ["live_pilot_run_id"], name: "index_live_pilot_incidents_on_live_pilot_run_id"
    t.index ["parent_incident_id"], name: "idx_live_pilot_incidents_one_resolution", unique: true, where: "((parent_incident_id IS NOT NULL) AND (action = 1))"
    t.index ["parent_incident_id"], name: "index_live_pilot_incidents_on_parent_incident_id"
    t.check_constraint "action = 0 AND parent_incident_id IS NULL OR action = 1 AND parent_incident_id IS NOT NULL", name: "live_pilot_incidents_parent_valid"
    t.check_constraint "action = ANY (ARRAY[0, 1])", name: "live_pilot_incidents_action_valid"
    t.check_constraint "evidence_digest::text ~ '^[0-9a-f]{64}$'::text", name: "live_pilot_incidents_digest_valid"
    t.check_constraint "severity = ANY (ARRAY[0, 1, 2, 3])", name: "live_pilot_incidents_severity_valid"
  end

  create_table "live_pilot_metric_snapshots", force: :cascade do |t|
    t.jsonb "breached_thresholds", default: {}, null: false
    t.datetime "created_at", null: false
    t.bigint "event_id", null: false
    t.string "evidence_digest", null: false
    t.string "evidence_reference", null: false
    t.jsonb "external_metrics", default: {}, null: false
    t.bigint "live_pilot_run_id", null: false
    t.jsonb "local_metrics", default: {}, null: false
    t.datetime "observed_at", null: false
    t.bigint "recorded_by_user_id", null: false
    t.datetime "updated_at", null: false
    t.index ["event_id"], name: "index_live_pilot_metric_snapshots_on_event_id"
    t.index ["live_pilot_run_id", "observed_at"], name: "idx_live_pilot_metrics_timeline"
    t.index ["live_pilot_run_id"], name: "index_live_pilot_metric_snapshots_on_live_pilot_run_id"
    t.index ["recorded_by_user_id"], name: "index_live_pilot_metric_snapshots_on_recorded_by_user_id"
    t.check_constraint "evidence_digest::text ~ '^[0-9a-f]{64}$'::text", name: "live_pilot_metrics_digest_valid"
  end

  create_table "live_pilot_reviews", force: :cascade do |t|
    t.bigint "actor_user_id", null: false
    t.string "application_revision", null: false
    t.jsonb "assignments", default: {}, null: false
    t.jsonb "controls", default: {}, null: false
    t.datetime "created_at", null: false
    t.integer "decision", null: false
    t.datetime "effective_at", null: false
    t.bigint "event_day_rehearsal_review_id", null: false
    t.bigint "event_id", null: false
    t.string "event_state_digest", null: false
    t.string "evidence_digest", null: false
    t.string "evidence_reference", null: false
    t.datetime "expires_at", null: false
    t.integer "inventory_cap", null: false
    t.bigint "live_money_proof_review_id"
    t.bigint "parent_review_id"
    t.text "reason"
    t.jsonb "support_coverage", default: {}, null: false
    t.jsonb "thresholds", default: {}, null: false
    t.datetime "updated_at", null: false
    t.index ["actor_user_id"], name: "index_live_pilot_reviews_on_actor_user_id"
    t.index ["event_day_rehearsal_review_id"], name: "index_live_pilot_reviews_on_event_day_rehearsal_review_id"
    t.index ["event_id", "created_at"], name: "idx_live_pilot_reviews_timeline"
    t.index ["event_id"], name: "index_live_pilot_reviews_on_event_id"
    t.index ["live_money_proof_review_id"], name: "index_live_pilot_reviews_on_live_money_proof_review_id"
    t.index ["parent_review_id"], name: "idx_live_pilot_reviews_one_approval", unique: true, where: "((parent_review_id IS NOT NULL) AND (decision = 1))"
    t.index ["parent_review_id"], name: "idx_live_pilot_reviews_one_rejection", unique: true, where: "((parent_review_id IS NOT NULL) AND (decision = 3))"
    t.index ["parent_review_id"], name: "idx_live_pilot_reviews_one_revocation", unique: true, where: "((parent_review_id IS NOT NULL) AND (decision = 2))"
    t.index ["parent_review_id"], name: "index_live_pilot_reviews_on_parent_review_id"
    t.check_constraint "decision = 0 AND parent_review_id IS NULL OR (decision = ANY (ARRAY[1, 2, 3])) AND parent_review_id IS NOT NULL", name: "live_pilot_reviews_parent_valid"
    t.check_constraint "decision = ANY (ARRAY[0, 1, 2, 3])", name: "live_pilot_reviews_decision_valid"
    t.check_constraint "evidence_digest::text ~ '^[0-9a-f]{64}$'::text AND event_state_digest::text ~ '^[0-9a-f]{64}$'::text", name: "live_pilot_reviews_digests_valid"
    t.check_constraint "expires_at > effective_at", name: "live_pilot_reviews_window_valid"
    t.check_constraint "inventory_cap > 0 AND inventory_cap <= 250", name: "live_pilot_reviews_inventory_cap_valid"
  end

  create_table "live_pilot_run_actions", force: :cascade do |t|
    t.bigint "actor_user_id"
    t.datetime "created_at", null: false
    t.jsonb "details", default: {}, null: false
    t.bigint "event_id", null: false
    t.integer "kind", null: false
    t.bigint "live_pilot_run_id", null: false
    t.datetime "occurred_at", null: false
    t.datetime "updated_at", null: false
    t.index ["actor_user_id"], name: "index_live_pilot_run_actions_on_actor_user_id"
    t.index ["event_id"], name: "index_live_pilot_run_actions_on_event_id"
    t.index ["live_pilot_run_id", "occurred_at"], name: "idx_live_pilot_actions_timeline"
    t.index ["live_pilot_run_id"], name: "index_live_pilot_run_actions_on_live_pilot_run_id"
    t.check_constraint "kind = ANY (ARRAY[0, 1, 2, 3, 4])", name: "live_pilot_run_actions_kind_valid"
  end

  create_table "live_pilot_runs", force: :cascade do |t|
    t.text "abort_reason"
    t.datetime "aborted_at"
    t.datetime "completed_at"
    t.bigint "completed_by_user_id"
    t.string "completion_evidence_digest"
    t.string "completion_evidence_reference"
    t.jsonb "completion_results", default: {}, null: false
    t.datetime "created_at", null: false
    t.bigint "event_id", null: false
    t.bigint "live_pilot_review_id", null: false
    t.text "pause_reason"
    t.datetime "paused_at"
    t.datetime "started_at", null: false
    t.bigint "started_by_user_id", null: false
    t.integer "status", default: 0, null: false
    t.datetime "updated_at", null: false
    t.index ["completed_by_user_id"], name: "index_live_pilot_runs_on_completed_by_user_id"
    t.index ["event_id", "created_at"], name: "idx_live_pilot_runs_timeline"
    t.index ["event_id"], name: "idx_live_pilot_runs_one_open", unique: true, where: "(status = ANY (ARRAY[0, 1]))"
    t.index ["event_id"], name: "index_live_pilot_runs_on_event_id"
    t.index ["live_pilot_review_id"], name: "index_live_pilot_runs_on_live_pilot_review_id", unique: true
    t.index ["started_by_user_id"], name: "index_live_pilot_runs_on_started_by_user_id"
    t.check_constraint "completion_evidence_digest IS NULL OR completion_evidence_digest::text ~ '^[0-9a-f]{64}$'::text", name: "live_pilot_runs_completion_digest_valid"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2, 3])", name: "live_pilot_runs_status_valid"
  end

  create_table "marketing_unsubscribes", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.string "email", null: false
    t.datetime "unsubscribed_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["organization_id", "email"], name: "index_marketing_unsubscribes_on_organization_id_and_email", unique: true
    t.index ["organization_id"], name: "index_marketing_unsubscribes_on_organization_id"
  end

  create_table "marketplace_collection_events", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "event_id", null: false
    t.bigint "marketplace_collection_id", null: false
    t.integer "position", default: 0, null: false
    t.datetime "updated_at", null: false
    t.index ["event_id"], name: "index_marketplace_collection_events_on_event_id"
    t.index ["marketplace_collection_id", "event_id"], name: "index_collection_events_unique", unique: true
    t.index ["marketplace_collection_id", "position"], name: "index_collection_events_position"
    t.index ["marketplace_collection_id"], name: "idx_on_marketplace_collection_id_32110578bf"
  end

  create_table "marketplace_collections", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "created_by_user_id", null: false
    t.text "description"
    t.datetime "ends_at"
    t.integer "position", default: 0, null: false
    t.string "seo_description"
    t.string "seo_title"
    t.string "slug", null: false
    t.datetime "starts_at"
    t.integer "status", default: 0, null: false
    t.string "title", null: false
    t.datetime "updated_at", null: false
    t.index ["created_by_user_id"], name: "index_marketplace_collections_on_created_by_user_id"
    t.index ["slug"], name: "index_marketplace_collections_on_slug", unique: true
    t.index ["status", "position"], name: "index_marketplace_collections_on_status_and_position"
    t.check_constraint "ends_at IS NULL OR starts_at IS NULL OR ends_at > starts_at", name: "marketplace_collections_dates_valid"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2])", name: "marketplace_collections_status_valid"
  end

  create_table "marketplace_funnel_events", force: :cascade do |t|
    t.string "campaign"
    t.datetime "created_at", null: false
    t.bigint "distribution_link_id"
    t.bigint "event_id", null: false
    t.bigint "event_referral_id"
    t.string "medium"
    t.datetime "occurred_at", null: false
    t.bigint "order_id"
    t.string "source"
    t.integer "stage", null: false
    t.datetime "updated_at", null: false
    t.string "visitor_hash", null: false
    t.bigint "promoter_id"
    t.date "event_local_date"
    t.index ["distribution_link_id"], name: "index_marketplace_funnel_events_on_distribution_link_id"
    t.index ["event_id", "stage", "occurred_at"], name: "index_funnel_event_stage_time"
    t.index ["event_id"], name: "index_marketplace_funnel_events_on_event_id"
    t.index ["event_referral_id"], name: "index_marketplace_funnel_events_on_event_referral_id"
    t.index ["order_id", "stage"], name: "index_funnel_order_stage_unique", unique: true, where: "(order_id IS NOT NULL)"
    t.index ["order_id"], name: "index_marketplace_funnel_events_on_order_id"
    t.index ["promoter_id", "stage", "event_local_date"], name: "index_marketplace_funnel_events_on_promoter_stage_local_date", where: "(promoter_id IS NOT NULL)"
    t.index ["promoter_id", "visitor_hash", "event_local_date"], name: "index_marketplace_funnel_events_on_promoter_landing_daily", unique: true, where: "((promoter_id IS NOT NULL) AND (stage = 0))"
    t.index ["visitor_hash", "occurred_at"], name: "index_funnel_visitor_time"
    t.check_constraint "promoter_id IS NULL OR distribution_link_id IS NULL AND event_referral_id IS NULL", name: "marketplace_funnel_events_promoter_exclusive"
    t.check_constraint "promoter_id IS NULL OR stage <> 0 OR event_local_date IS NOT NULL AND btrim(visitor_hash::text) <> ''::text", name: "marketplace_funnel_events_promoter_landing_fields"
    t.check_constraint "stage = ANY (ARRAY[0, 1, 2, 3])", name: "marketplace_funnel_stage_valid"
  end

  create_table "message_deliveries", force: :cascade do |t|
    t.integer "attempts", default: 0, null: false
    t.datetime "bounced_at"
    t.string "channel", default: "email", null: false
    t.bigint "communication_campaign_id"
    t.datetime "complained_at"
    t.datetime "created_at", null: false
    t.datetime "delivered_at"
    t.bigint "event_id"
    t.datetime "failed_at"
    t.string "idempotency_key", null: false
    t.text "last_error"
    t.datetime "last_event_at"
    t.jsonb "metadata", default: {}, null: false
    t.bigint "order_id"
    t.string "payload_digest"
    t.string "provider", default: "resend", null: false
    t.string "provider_id"
    t.string "recipient", null: false
    t.bigint "requested_by_id"
    t.datetime "sent_at"
    t.integer "status", default: 0, null: false
    t.datetime "suppressed_at"
    t.string "template", null: false
    t.bigint "ticket_id"
    t.datetime "updated_at", null: false
    t.jsonb "outbound_payload", default: {}, null: false
    t.datetime "provider_attempted_at"
    t.boolean "provider_outcome_unknown", default: false, null: false
    t.string "send_lease_token"
    t.datetime "send_lease_expires_at"
    t.string "transport_context_digest"
    t.text "outbound_wire_body"
    t.string "wire_body_digest"
    t.bigint "organization_membership_id"
    t.bigint "platform_invitation_id"
    t.bigint "privacy_request_id"
    t.datetime "retention_anonymized_at"
    t.datetime "reconciled_at"
    t.datetime "replay_requested_at"
    t.bigint "audience_mailing_id"
    t.bigint "platform_subscriber_id"
    t.text "encrypted_outbound_payload"
    t.text "encrypted_outbound_wire_body"
    t.datetime "content_replay_blocked_at"
    t.string "content_replay_block_reason", limit: 32
    t.string "delivery_lane", limit: 32, default: "standard", null: false
    t.bigint "roster_participant_ticket_id"
    t.bigint "supersedes_message_delivery_id"
    t.string "release_reference", limit: 128
    t.string "correction_reference", limit: 128
    t.datetime "superseded_at"
    t.string "superseded_reason", limit: 64
    t.datetime "content_finalized_at"
    t.datetime "content_purged_at"
    t.bigint "sponsor_package_id"
    t.index "lower((recipient)::text)", name: "index_message_deliveries_lower_recipient"
    t.index ["audience_mailing_id"], name: "index_message_deliveries_on_audience_mailing_id"
    t.index ["communication_campaign_id"], name: "index_message_deliveries_on_communication_campaign_id"
    t.index ["content_finalized_at", "id"], name: "idx_message_deliveries_content_purge_candidates", where: "((content_finalized_at IS NOT NULL) AND (content_purged_at IS NULL))"
    t.index ["created_at", "id"], name: "idx_waitlist_deliveries_pending_reconciliation", where: "((reconciled_at IS NULL) AND ((template)::text = ANY (ARRAY[('waitlist_notification'::character varying)::text, ('waitlist_offer'::character varying)::text])) AND (status = ANY (ARRAY[2, 3, 6, 7])))"
    t.index ["event_id", "delivery_lane"], name: "index_message_deliveries_on_event_id_and_delivery_lane"
    t.index ["event_id"], name: "index_message_deliveries_on_event_id"
    t.index ["idempotency_key"], name: "index_message_deliveries_on_idempotency_key", unique: true
    t.index ["order_id", "created_at"], name: "index_message_deliveries_on_order_id_and_created_at"
    t.index ["order_id"], name: "index_message_deliveries_on_order_id"
    t.index ["organization_membership_id"], name: "index_message_deliveries_on_organization_membership_id"
    t.index ["platform_invitation_id"], name: "index_message_deliveries_on_platform_invitation_id"
    t.index ["platform_subscriber_id"], name: "index_message_deliveries_on_platform_subscriber_id"
    t.index ["privacy_request_id"], name: "index_message_deliveries_on_privacy_request_id"
    t.index ["provider_id"], name: "index_message_deliveries_on_provider_id"
    t.index ["requested_by_id"], name: "index_message_deliveries_on_requested_by_id"
    t.index ["retention_anonymized_at"], name: "index_message_deliveries_on_retention_anonymized_at"
    t.index ["roster_participant_ticket_id"], name: "index_message_deliveries_on_roster_participant_ticket_id", where: "(roster_participant_ticket_id IS NOT NULL)"
    t.index ["sponsor_package_id"], name: "index_message_deliveries_on_sponsor_package_id", where: "(sponsor_package_id IS NOT NULL)"
    t.index ["status", "updated_at"], name: "index_message_deliveries_on_status_and_updated_at"
    t.index ["supersedes_message_delivery_id"], name: "index_message_deliveries_on_supersedes_unique", unique: true, where: "(supersedes_message_delivery_id IS NOT NULL)"
    t.index ["ticket_id"], name: "index_message_deliveries_on_ticket_id"
    t.check_constraint "NOT (outbound_payload <> '{}'::jsonb AND encrypted_outbound_payload IS NOT NULL) AND NOT (outbound_payload <> '{}'::jsonb AND encrypted_outbound_wire_body IS NOT NULL) AND NOT (encrypted_outbound_payload IS NOT NULL AND outbound_wire_body IS NOT NULL)", name: "message_deliveries_single_content_format"
    t.check_constraint "attempts >= 0", name: "message_deliveries_attempts_nonnegative"
    t.check_constraint "content_purged_at IS NULL OR content_finalized_at IS NOT NULL AND content_purged_at >= content_finalized_at", name: "message_deliveries_content_purge_requires_finalized"
    t.check_constraint "content_purged_at IS NULL OR content_replay_blocked_at IS NOT NULL AND content_replay_block_reason IS NOT NULL AND outbound_payload = '{}'::jsonb AND encrypted_outbound_payload IS NULL AND outbound_wire_body IS NULL AND encrypted_outbound_wire_body IS NULL AND wire_body_digest IS NULL", name: "message_deliveries_content_purge_clears_content"
    t.check_constraint "content_replay_blocked_at IS NULL AND content_replay_block_reason IS NULL OR content_replay_blocked_at IS NOT NULL AND content_replay_block_reason IS NOT NULL AND (content_replay_block_reason::text = ANY (ARRAY['privacy_redacted'::text, 'content_purged'::text]))", name: "message_deliveries_content_replay_block_consistency"
    t.check_constraint "delivery_lane::text = ANY (ARRAY['standard'::character varying::text, 'bulk_transactional'::character varying::text])", name: "message_deliveries_delivery_lane_valid"
    t.check_constraint "order_id IS NOT NULL OR ticket_id IS NOT NULL OR event_id IS NOT NULL OR organization_membership_id IS NOT NULL OR platform_invitation_id IS NOT NULL OR privacy_request_id IS NOT NULL OR audience_mailing_id IS NOT NULL OR platform_subscriber_id IS NOT NULL OR sponsor_package_id IS NOT NULL", name: "message_deliveries_subject_present_sponsor_package"
    t.check_constraint "outbound_wire_body IS NULL AND encrypted_outbound_wire_body IS NULL AND wire_body_digest IS NULL OR outbound_wire_body IS NOT NULL AND encrypted_outbound_wire_body IS NULL AND wire_body_digest IS NOT NULL AND wire_body_digest::text = encode(sha256(convert_to(outbound_wire_body, 'UTF8'::name)), 'hex'::text) OR outbound_wire_body IS NULL AND encrypted_outbound_wire_body IS NOT NULL AND encrypted_outbound_wire_body <> ''::text AND wire_body_digest IS NOT NULL AND wire_body_digest::text ~ '^[0-9a-f]{64}$'::text", name: "message_deliveries_dual_wire_digest_valid"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2, 3, 4, 5, 6, 7, 8])", name: "message_deliveries_status_valid"
    t.check_constraint "superseded_at IS NULL AND superseded_reason IS NULL OR superseded_at IS NOT NULL AND superseded_reason IS NOT NULL", name: "message_deliveries_superseded_consistency"
    t.check_constraint "supersedes_message_delivery_id IS NULL OR supersedes_message_delivery_id <> id", name: "message_deliveries_no_self_supersede"
  end

  create_table "message_provider_events", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "event_type", null: false
    t.bigint "message_delivery_id"
    t.datetime "occurred_at", null: false
    t.jsonb "payload", default: {}, null: false
    t.datetime "processed_at"
    t.text "processing_error"
    t.string "provider", default: "resend", null: false
    t.string "provider_event_id", null: false
    t.string "provider_message_id"
    t.datetime "received_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "retention_anonymized_at"
    t.index ["message_delivery_id"], name: "index_message_provider_events_on_message_delivery_id"
    t.index ["provider", "provider_event_id"], name: "index_message_provider_events_on_provider_event", unique: true
    t.index ["provider_message_id", "occurred_at"], name: "idx_on_provider_message_id_occurred_at_71bff7dab0"
    t.index ["retention_anonymized_at"], name: "index_message_provider_events_on_retention_anonymized_at"
  end

  create_table "never_fulfilled_captures", force: :cascade do |t|
    t.bigint "order_id", null: false
    t.bigint "payment_id", null: false
    t.string "capture_scope", null: false
    t.string "code", null: false
    t.integer "captured_cents", null: false
    t.string "currency", null: false
    t.integer "proceeds_cents", null: false
    t.integer "fee_cents", null: false
    t.integer "organizer_fee_cents", null: false
    t.integer "tax_cents", null: false
    t.datetime "capture_recorded_at", null: false
    t.string "processing_bearer", null: false
    t.string "dispute_fee_bearer", null: false
    t.string "allocation_policy", null: false
    t.string "policy_version", null: false
    t.string "provenance", null: false
    t.jsonb "provenance_evidence", default: {}, null: false
    t.datetime "created_at", default: -> { "timezone('UTC'::text, clock_timestamp())" }, null: false
    t.index ["order_id"], name: "index_never_fulfilled_captures_on_order_id"
    t.index ["payment_id"], name: "index_never_fulfilled_captures_on_payment_id", unique: true
    t.check_constraint "(proceeds_cents + fee_cents + organizer_fee_cents + tax_cents) = captured_cents", name: "never_fulfilled_captures_components_sum"
    t.check_constraint "(processing_bearer::text = ANY (ARRAY['platform'::character varying::text, 'organizer'::character varying::text])) AND (dispute_fee_bearer::text = ANY (ARRAY['platform'::character varying::text, 'organizer'::character varying::text]))", name: "never_fulfilled_captures_bearers_valid"
    t.check_constraint "allocation_policy::text = ANY (ARRAY['item_record'::character varying::text, 'cumulative_pro_rata'::character varying::text])", name: "never_fulfilled_captures_allocation_policy_valid"
    t.check_constraint "capture_scope::text = 'order'::text OR fee_cents = 0 AND organizer_fee_cents = 0 AND tax_cents = 0", name: "never_fulfilled_captures_payment_scope_principal"
    t.check_constraint "capture_scope::text = ANY (ARRAY['order'::character varying::text, 'payment'::character varying::text])", name: "never_fulfilled_captures_scope_valid"
    t.check_constraint "captured_cents > 0", name: "never_fulfilled_captures_captured_positive"
    t.check_constraint "char_length(currency::text) = 3", name: "never_fulfilled_captures_currency_length"
    t.check_constraint "code::text = ANY (ARRAY['late_payment_success_after_inventory_release'::character varying::text, 'late_payment_success_after_hold_expiry'::character varying::text, 'pass_all_included_nights_cancelled'::character varying::text, 'unfulfilled_second_capture'::character varying::text, 'event_not_eligible'::character varying::text])", name: "never_fulfilled_captures_code_valid"
    t.check_constraint "proceeds_cents >= 0 AND fee_cents >= 0 AND organizer_fee_cents >= 0 AND tax_cents >= 0", name: "never_fulfilled_captures_components_nonnegative"
    t.check_constraint "provenance::text = 'lifecycle'::text OR provenance_evidence <> '{}'::jsonb", name: "never_fulfilled_captures_backfill_evidence"
    t.check_constraint "provenance::text = ANY (ARRAY['lifecycle'::character varying::text, 'backfill'::character varying::text])", name: "never_fulfilled_captures_provenance_valid"
  end

  create_table "offline_cash_packs", force: :cascade do |t|
    t.bigint "event_id", null: false
    t.bigint "seller_id", null: false
    t.string "device_id", null: false
    t.string "sales_location", null: false
    t.datetime "opens_at", null: false
    t.datetime "expires_at", null: false
    t.datetime "closed_at"
    t.jsonb "lines", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "voided_at"
    t.integer "pack_version", default: 1, null: false
    t.datetime "handoff_confirmed_at"
    t.string "handoff_journal_digest", limit: 64
    t.jsonb "handoff_journal_entries"
    t.index ["event_id", "expires_at"], name: "index_offline_cash_packs_on_unconfirmed_event_expiry", where: "(handoff_confirmed_at IS NULL)"
    t.index ["event_id", "seller_id", "device_id"], name: "index_offline_cash_packs_on_open_device", unique: true, where: "(closed_at IS NULL)"
    t.index ["event_id"], name: "index_offline_cash_packs_on_event_id"
    t.check_constraint "pack_version >= 1 AND (handoff_confirmed_at IS NULL AND handoff_journal_digest IS NULL AND handoff_journal_entries IS NULL OR handoff_confirmed_at IS NOT NULL AND handoff_journal_digest IS NOT NULL AND handoff_journal_digest::text ~ '^[0-9a-f]{64}$'::text AND handoff_journal_entries IS NOT NULL AND jsonb_typeof(handoff_journal_entries) = 'array'::text AND jsonb_array_length(handoff_journal_entries) <= 10000)", name: "offline_cash_packs_handoff_shape_valid"
  end

  create_table "order_items", force: :cascade do |t|
    t.bigint "catalog_item_id"
    t.datetime "created_at", null: false
    t.string "currency", default: "usd", null: false
    t.integer "discount_cents", default: 0, null: false
    t.integer "fee_cents", default: 0, null: false
    t.integer "item_kind", default: 0, null: false
    t.string "name", null: false
    t.bigint "order_id", null: false
    t.integer "organizer_fee_cents", default: 0, null: false
    t.integer "organizer_proceeds_cents", null: false
    t.bigint "pricing_tier_id"
    t.integer "quantity", null: false
    t.integer "subtotal_cents", null: false
    t.integer "tax_cents", default: 0, null: false
    t.bigint "ticket_type_id"
    t.string "tier_name"
    t.integer "unit_price_cents", null: false
    t.datetime "updated_at", null: false
    t.jsonb "metadata", default: {}, null: false
    t.integer "face_value_cents"
    t.index ["catalog_item_id"], name: "index_order_items_on_catalog_item_id"
    t.index ["order_id"], name: "index_order_items_on_order_id"
    t.index ["pricing_tier_id"], name: "index_order_items_on_pricing_tier_id"
    t.index ["ticket_type_id"], name: "index_order_items_on_ticket_type_id"
    t.check_constraint "char_length(currency::text) = 3", name: "order_items_currency_length"
    t.check_constraint "discount_cents >= 0", name: "order_items_discount_nonnegative"
    t.check_constraint "face_value_cents IS NULL OR face_value_cents >= 0", name: "order_items_face_value_nonnegative"
    t.check_constraint "fee_cents >= 0", name: "order_items_fee_nonnegative"
    t.check_constraint "item_kind = 0 AND ticket_type_id IS NOT NULL AND catalog_item_id IS NULL OR item_kind <> 0 AND ticket_type_id IS NULL AND catalog_item_id IS NOT NULL", name: "order_items_catalog_or_ticket"
    t.check_constraint "item_kind = ANY (ARRAY[0, 1, 2, 3, 4])", name: "order_items_kind_valid"
    t.check_constraint "organizer_fee_cents >= 0", name: "order_items_organizer_fee_nonnegative"
    t.check_constraint "organizer_proceeds_cents <= subtotal_cents", name: "order_items_proceeds_within_subtotal"
    t.check_constraint "organizer_proceeds_cents >= 0", name: "order_items_proceeds_nonnegative"
    t.check_constraint "quantity > 0", name: "order_items_quantity_positive"
    t.check_constraint "subtotal_cents >= 0", name: "order_items_subtotal_nonnegative"
    t.check_constraint "tax_cents >= 0", name: "order_items_tax_nonnegative"
    t.check_constraint "unit_price_cents >= 0", name: "order_items_unit_price_nonnegative"
  end

  create_table "orders", force: :cascade do |t|
    t.string "buyer_email"
    t.integer "buyer_fee_percent_snapshot", default: 100, null: false
    t.string "buyer_name"
    t.string "buyer_phone"
    t.datetime "buyer_terms_accepted_at"
    t.string "buyer_terms_digest"
    t.string "buyer_terms_version"
    t.datetime "cancelled_at"
    t.datetime "completed_at"
    t.datetime "created_at", null: false
    t.string "currency", default: "usd", null: false
    t.integer "discount_cents", default: 0, null: false
    t.bigint "event_id", null: false
    t.datetime "expired_at"
    t.datetime "expires_at"
    t.integer "fee_policy_snapshot", default: 0, null: false
    t.datetime "guest_access_expires_at"
    t.datetime "guest_access_revoked_at"
    t.integer "guest_access_version", default: 1, null: false
    t.integer "organizer_fee_cents", default: 0, null: false
    t.string "payment_method"
    t.bigint "promo_code_id"
    t.string "reference", null: false
    t.integer "refund_amount_cents", default: 0, null: false
    t.string "refund_reason"
    t.datetime "refunded_at"
    t.integer "service_fee_cents", default: 0, null: false
    t.string "source"
    t.integer "status", default: 0, null: false
    t.string "stripe_payment_intent_id"
    t.string "stripe_refund_id"
    t.integer "subtotal_cents", default: 0, null: false
    t.integer "total_cents", default: 0, null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id"
    t.string "wallet_type"
    t.string "cash_sale_key"
    t.string "cash_sale_request_digest"
    t.string "checkout_key_digest"
    t.string "checkout_request_digest"
    t.datetime "checkout_recovery_expires_at"
    t.string "processing_fee_bearer_snapshot"
    t.string "locale", default: "en", null: false
    t.boolean "marketing_opt_in", default: false, null: false
    t.datetime "retention_anonymized_at"
    t.string "checkout_ip_digest"
    t.bigint "sold_by_id"
    t.datetime "platform_opt_in_at"
    t.datetime "never_fulfilled_at"
    t.bigint "fulfilled_by_payment_id"
    t.string "sales_location"
    t.jsonb "offline_cash_details"
    t.string "age_acknowledgement_status", limit: 32
    t.datetime "age_acknowledged_at"
    t.jsonb "age_acknowledgement_scope", default: [], null: false
    t.bigint "sponsor_claim_id"
    t.integer "sponsor_claim_recipient_ordinal"
    t.index "lower((buyer_email)::text), event_id, created_at DESC, id DESC", name: "index_orders_on_event_and_consent_email"
    t.index "lower(btrim((buyer_email)::text))", name: "index_orders_on_normalized_guest_buyer_email", where: "(user_id IS NULL)"
    t.index ["cash_sale_key"], name: "index_orders_on_cash_sale_key", unique: true
    t.index ["checkout_key_digest"], name: "index_orders_on_checkout_key_digest", unique: true
    t.index ["event_id", "checkout_ip_digest"], name: "index_orders_on_event_id_and_checkout_ip_digest", where: "(checkout_ip_digest IS NOT NULL)"
    t.index ["event_id", "completed_at", "id"], name: "index_orders_on_event_box_office_completed_at", where: "((source)::text = 'box_office'::text)"
    t.index ["event_id"], name: "index_orders_on_event_id"
    t.index ["fulfilled_by_payment_id"], name: "index_orders_on_fulfilled_by_payment_id", where: "(fulfilled_by_payment_id IS NOT NULL)"
    t.index ["payment_method"], name: "index_orders_on_payment_method"
    t.index ["promo_code_id"], name: "index_orders_on_promo_code_id"
    t.index ["reference"], name: "index_orders_on_reference", unique: true
    t.index ["retention_anonymized_at"], name: "index_orders_on_retention_anonymized_at"
    t.index ["sold_by_id"], name: "index_orders_on_sold_by_id"
    t.index ["source"], name: "index_orders_on_source"
    t.index ["sponsor_claim_id", "event_id", "sponsor_claim_recipient_ordinal"], name: "index_orders_on_sponsor_claim_event_ordinal", unique: true, where: "(sponsor_claim_id IS NOT NULL)"
    t.index ["sponsor_claim_id"], name: "index_orders_on_sponsor_claim_id", where: "(sponsor_claim_id IS NOT NULL)"
    t.index ["stripe_payment_intent_id"], name: "index_orders_on_unique_payment_intent", unique: true, where: "(stripe_payment_intent_id IS NOT NULL)"
    t.index ["user_id"], name: "index_orders_on_user_id"
    t.check_constraint "NOT age_acknowledgement_status::text IS DISTINCT FROM 'acknowledged'::text AND age_acknowledged_at IS NOT NULL OR age_acknowledgement_status::text IS DISTINCT FROM 'acknowledged'::text AND age_acknowledged_at IS NULL", name: "orders_age_acknowledged_at_consistency"
    t.check_constraint "age_acknowledgement_status IS NULL OR (age_acknowledgement_status::text = ANY (ARRAY['acknowledged'::character varying::text, 'not_collected'::character varying::text, 'exempt'::character varying::text]))", name: "orders_age_acknowledgement_status_valid"
    t.check_constraint "buyer_fee_percent_snapshot >= 0 AND buyer_fee_percent_snapshot <= 100", name: "orders_buyer_fee_percent_snapshot_valid"
    t.check_constraint "char_length(currency::text) = 3", name: "orders_currency_length"
    t.check_constraint "discount_cents <= (subtotal_cents + service_fee_cents)", name: "orders_discount_within_charge"
    t.check_constraint "discount_cents >= 0", name: "orders_discount_nonnegative"
    t.check_constraint "fee_policy_snapshot = ANY (ARRAY[0, 1, 2])", name: "orders_fee_policy_snapshot_valid"
    t.check_constraint "guest_access_version > 0", name: "orders_guest_access_version_positive"
    t.check_constraint "jsonb_typeof(age_acknowledgement_scope) = 'array'::text", name: "orders_age_acknowledgement_scope_is_array"
    t.check_constraint "never_fulfilled_at IS NULL OR completed_at IS NULL AND (status <> ALL (ARRAY[0, 1]))", name: "orders_never_fulfilled_not_completed"
    t.check_constraint "never_fulfilled_at IS NULL OR fulfilled_by_payment_id IS NULL", name: "orders_fulfilled_xor_never_fulfilled"
    t.check_constraint "organizer_fee_cents >= 0", name: "orders_organizer_fee_nonnegative"
    t.check_constraint "processing_fee_bearer_snapshot IS NULL OR (processing_fee_bearer_snapshot::text = ANY (ARRAY['platform'::character varying::text, 'organizer'::character varying::text]))", name: "orders_processing_fee_bearer_snapshot_valid"
    t.check_constraint "refund_amount_cents <= total_cents", name: "orders_refund_within_total"
    t.check_constraint "refund_amount_cents >= 0", name: "orders_refund_nonnegative"
    t.check_constraint "service_fee_cents >= 0", name: "orders_service_fee_nonnegative"
    t.check_constraint "sponsor_claim_id IS NULL AND sponsor_claim_recipient_ordinal IS NULL OR sponsor_claim_id IS NOT NULL AND sponsor_claim_recipient_ordinal IS NOT NULL AND sponsor_claim_recipient_ordinal > 0", name: "orders_sponsor_claim_fields_together"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2, 3, 4, 5])", name: "orders_status_valid"
    t.check_constraint "subtotal_cents >= 0", name: "orders_subtotal_nonnegative"
    t.check_constraint "total_cents = GREATEST(subtotal_cents + service_fee_cents - discount_cents, 0)", name: "orders_total_matches_components"
    t.check_constraint "total_cents >= 0", name: "orders_total_nonnegative"
  end

  create_table "organization_invitation_dispatches", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "actor_user_id", null: false
    t.string "recipient", null: false
    t.datetime "created_at", null: false
    t.index ["actor_user_id", "created_at"], name: "index_invitation_dispatches_actor_time"
    t.index ["actor_user_id"], name: "index_organization_invitation_dispatches_on_actor_user_id"
    t.index ["organization_id", "created_at"], name: "index_invitation_dispatches_org_time"
    t.index ["organization_id", "recipient", "created_at"], name: "index_invitation_dispatches_recipient_time"
    t.index ["organization_id"], name: "index_organization_invitation_dispatches_on_organization_id"
  end

  create_table "organization_memberships", force: :cascade do |t|
    t.datetime "accepted_at"
    t.datetime "created_at", null: false
    t.datetime "expires_at"
    t.integer "invitation_version", default: 1, null: false
    t.datetime "invited_at"
    t.bigint "invited_by_user_id"
    t.string "invited_email"
    t.bigint "organization_id", null: false
    t.integer "role", null: false
    t.integer "status", default: 0, null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id"
    t.datetime "invitation_expires_at"
    t.jsonb "pending_event_assignments", default: [], null: false
    t.datetime "scan_access_started_at"
    t.datetime "active_since"
    t.index "organization_id, lower((invited_email)::text)", name: "idx_organization_memberships_unique_invite", unique: true, where: "((invited_email IS NOT NULL) AND (status = 0))"
    t.index ["invited_by_user_id"], name: "index_organization_memberships_on_invited_by_user_id"
    t.index ["organization_id", "user_id"], name: "idx_organization_memberships_unique_user", unique: true, where: "(user_id IS NOT NULL)"
    t.index ["organization_id"], name: "index_organization_memberships_on_organization_id"
    t.index ["user_id"], name: "index_organization_memberships_on_user_id"
    t.check_constraint "invitation_version > 0", name: "organization_memberships_invitation_version_positive"
    t.check_constraint "jsonb_typeof(pending_event_assignments) = 'array'::text", name: "organization_memberships_pending_event_assignments_array"
    t.check_constraint "role = ANY (ARRAY[0, 1, 2, 3, 4, 5])", name: "organization_memberships_role_valid"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2])", name: "organization_memberships_status_valid"
    t.check_constraint "user_id IS NOT NULL OR invited_email IS NOT NULL", name: "organization_memberships_identity_present"
  end

  create_table "organizations", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "currency", default: "usd", null: false
    t.string "name", null: false
    t.string "slug", null: false
    t.integer "status", default: 0, null: false
    t.string "timezone", default: "Pacific/Guam", null: false
    t.datetime "updated_at", null: false
    t.text "marketing_mailing_address"
    t.datetime "marketing_address_certified_at"
    t.bigint "payout_connected_account_id"
    t.datetime "suspension_lifted_at"
    t.index ["payout_connected_account_id"], name: "index_organizations_on_payout_connected_account_id"
    t.index ["slug"], name: "index_organizations_on_slug", unique: true
    t.check_constraint "char_length(currency::text) = 3", name: "organizations_currency_length"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2])", name: "organizations_status_valid"
  end

  create_table "organizer_follows", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "organization_id", null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.datetime "email_opted_in_at"
    t.string "email_consent_version"
    t.string "email_opted_in_address"
    t.index ["organization_id"], name: "index_organizer_follows_on_organization_id"
    t.index ["user_id", "organization_id"], name: "index_organizer_follows_on_user_id_and_organization_id", unique: true
    t.index ["user_id"], name: "index_organizer_follows_on_user_id"
  end

  create_table "organizer_profiles", force: :cascade do |t|
    t.text "business_description"
    t.string "business_name"
    t.datetime "created_at", null: false
    t.boolean "is_ambros_partner", default: false
    t.string "logo_url"
    t.bigint "organization_id", null: false
    t.boolean "payout_ready", default: false, null: false
    t.datetime "policy_accepted_at"
    t.string "policy_digest"
    t.string "policy_version"
    t.string "stripe_account_id"
    t.datetime "updated_at", null: false
    t.bigint "user_id"
    t.text "verification_notes"
    t.datetime "verification_requested_at"
    t.integer "verification_status", default: 0, null: false
    t.datetime "verified_at"
    t.bigint "verified_by_user_id"
    t.string "verification_phone"
    t.string "verification_link"
    t.text "verification_request_note"
    t.integer "verification_request_version", default: 0, null: false
    t.jsonb "verification_change_diff", default: {}, null: false
    t.datetime "suspension_lifted_at"
    t.index ["organization_id"], name: "index_organizer_profiles_on_organization_id", unique: true
    t.index ["user_id"], name: "index_organizer_profiles_on_user_id", unique: true
    t.index ["verification_status"], name: "index_organizer_profiles_on_verification_status"
    t.index ["verified_by_user_id"], name: "index_organizer_profiles_on_verified_by_user_id"
  end

  create_table "organizer_sales_export_requests", force: :cascade do |t|
    t.bigint "event_id", null: false
    t.bigint "actor_user_id", null: false
    t.jsonb "filters", default: {}, null: false
    t.jsonb "columns", default: [], null: false
    t.integer "row_count", default: 0, null: false
    t.string "status", default: "pending", null: false
    t.string "storage_key"
    t.datetime "expires_at"
    t.datetime "claimed_at"
    t.string "failure_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["actor_user_id", "created_at"], name: "index_sales_exports_on_actor_and_created_at"
    t.index ["actor_user_id"], name: "index_organizer_sales_export_requests_on_actor_user_id"
    t.index ["event_id"], name: "index_organizer_sales_export_requests_on_event_id"
    t.index ["storage_key"], name: "index_sales_exports_on_storage_key"
    t.check_constraint "row_count >= 0", name: "organizer_sales_export_requests_row_count_nonnegative"
    t.check_constraint "status::text = ANY (ARRAY['pending'::character varying::text, 'processing'::character varying::text, 'ready'::character varying::text, 'failed'::character varying::text, 'expired'::character varying::text])", name: "organizer_sales_export_requests_status_valid"
  end

  create_table "organizer_tax_informations", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.string "legal_name", null: false
    t.string "business_name"
    t.string "tax_classification", null: false
    t.string "tin_type", null: false
    t.text "tin", null: false
    t.string "tin_last_four", limit: 4, null: false
    t.text "mailing_address", null: false
    t.string "exempt_payee_code"
    t.string "signer_name", null: false
    t.datetime "certified_at", null: false
    t.string "certification_version", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "retention_anonymized_at"
    t.string "tin_match_status", default: "unverified", null: false
    t.integer "tin_match_result_code"
    t.datetime "tin_matched_at"
    t.string "b_notice_stage"
    t.datetime "b_notice_sent_at"
    t.date "b_notice_response_due_on"
    t.boolean "backup_withholding_flag", default: false, null: false
    t.text "backup_withholding_reason"
    t.date "irs_notice_received_on"
    t.date "b_notice_send_due_on"
    t.date "first_b_notice_received_on"
    t.string "irs_validation_evidence_type"
    t.date "irs_validation_recorded_on"
    t.bigint "irs_validation_admin_id"
    t.string "irs_validation_document_reference"
    t.string "tin_digest"
    t.string "validation_identity_digest"
    t.string "tin_match_identity_digest"
    t.string "b_notice_identity_digest"
    t.index ["organization_id"], name: "index_organizer_tax_informations_on_organization_id", unique: true
    t.index ["retention_anonymized_at"], name: "index_organizer_tax_informations_on_retention_anonymized_at"
    t.index ["tin_digest"], name: "index_organizer_tax_informations_on_tin_digest"
    t.check_constraint "tin_match_status::text = ANY (ARRAY['unverified'::character varying::text, 'matched'::character varying::text, 'missing_or_invalid'::character varying::text, 'not_issued'::character varying::text, 'mismatch'::character varying::text, 'invalid_request'::character varying::text, 'duplicate'::character varying::text, 'matched_ssn'::character varying::text, 'matched_ein'::character varying::text, 'matched_both'::character varying::text])", name: "tax_information_tin_match_status_valid"
  end

  create_table "partner_stats_links", force: :cascade do |t|
    t.bigint "promoter_id", null: false
    t.bigint "event_id", null: false
    t.string "token_digest", limit: 64, null: false
    t.string "salt", limit: 64, null: false
    t.integer "key_version", null: false
    t.bigint "created_by_user_id"
    t.bigint "revoked_by_user_id"
    t.datetime "revoked_at"
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["created_by_user_id"], name: "index_partner_stats_links_on_created_by_user_id"
    t.index ["event_id", "promoter_id"], name: "index_partner_stats_links_unique_active", unique: true, where: "(revoked_at IS NULL)"
    t.index ["event_id"], name: "index_partner_stats_links_on_event_id"
    t.index ["promoter_id"], name: "index_partner_stats_links_on_promoter_id"
    t.index ["revoked_by_user_id"], name: "index_partner_stats_links_on_revoked_by_user_id"
    t.index ["token_digest"], name: "index_partner_stats_links_on_token_digest", unique: true
    t.check_constraint "key_version > 0", name: "partner_stats_links_key_version_positive"
  end

  create_table "payment_events", force: :cascade do |t|
    t.integer "amount_cents"
    t.datetime "created_at", null: false
    t.string "currency"
    t.jsonb "data", default: {}, null: false
    t.string "event_type", null: false
    t.bigint "payment_id"
    t.datetime "provider_created_at"
    t.datetime "updated_at", null: false
    t.bigint "webhook_event_id", null: false
    t.datetime "retention_anonymized_at"
    t.index ["payment_id"], name: "index_payment_events_on_payment_id"
    t.index ["retention_anonymized_at"], name: "index_payment_events_on_retention_anonymized_at"
    t.index ["webhook_event_id"], name: "index_payment_events_on_webhook_event_id", unique: true
    t.check_constraint "amount_cents IS NULL OR amount_cents >= 0", name: "payment_events_amount_nonnegative"
    t.check_constraint "currency IS NULL OR char_length(currency::text) = 3", name: "payment_events_currency_length"
  end

  create_table "payment_readiness_reviews", force: :cascade do |t|
    t.bigint "actor_user_id", null: false
    t.bigint "connected_account_id", null: false
    t.jsonb "controls", default: {}, null: false
    t.datetime "created_at", null: false
    t.integer "decision", null: false
    t.datetime "effective_at", null: false
    t.string "evidence_digest", null: false
    t.string "evidence_reference", null: false
    t.datetime "expires_at", null: false
    t.string "fee_tax_schedule_reference", null: false
    t.string "liability_schedule_reference", null: false
    t.string "merchant_of_record", null: false
    t.bigint "parent_review_id"
    t.string "provider_approval_reference", null: false
    t.string "provider_state_digest", null: false
    t.text "reason"
    t.datetime "updated_at", null: false
    t.string "review_kind", default: "provider_evidence", null: false
    t.jsonb "reviewed_snapshot", default: {}, null: false
    t.index ["actor_user_id"], name: "index_payment_readiness_reviews_on_actor_user_id"
    t.index ["connected_account_id", "created_at"], name: "idx_payment_reviews_account_timeline"
    t.index ["connected_account_id"], name: "index_payment_readiness_reviews_on_connected_account_id"
    t.index ["parent_review_id"], name: "idx_payment_reviews_one_approval", unique: true, where: "((parent_review_id IS NOT NULL) AND (decision = 1))"
    t.index ["parent_review_id"], name: "idx_payment_reviews_one_rejection", unique: true, where: "((parent_review_id IS NOT NULL) AND (decision = 3))"
    t.index ["parent_review_id"], name: "idx_payment_reviews_one_revocation", unique: true, where: "((parent_review_id IS NOT NULL) AND (decision = 2))"
    t.index ["parent_review_id"], name: "index_payment_readiness_reviews_on_parent_review_id"
    t.check_constraint "decision = 0 AND parent_review_id IS NULL OR (decision = ANY (ARRAY[1, 2, 3])) AND parent_review_id IS NOT NULL", name: "payment_readiness_reviews_parent_valid"
    t.check_constraint "decision = ANY (ARRAY[0, 1, 2, 3])", name: "payment_readiness_reviews_decision_valid"
    t.check_constraint "evidence_digest::text ~ '^[0-9a-f]{64}$'::text", name: "payment_readiness_reviews_digest_valid"
    t.check_constraint "expires_at > effective_at", name: "payment_readiness_reviews_window_valid"
    t.check_constraint "merchant_of_record::text = ANY (ARRAY['platform'::character varying::text, 'organizer'::character varying::text, 'provider_managed'::character varying::text])", name: "payment_readiness_reviews_merchant_valid"
    t.check_constraint "provider_state_digest::text ~ '^[0-9a-f]{64}$'::text", name: "payment_readiness_reviews_provider_state_digest_valid"
  end

  create_table "payments", force: :cascade do |t|
    t.integer "amount_cents", null: false
    t.datetime "created_at", null: false
    t.string "currency", default: "usd", null: false
    t.datetime "failed_at"
    t.string "failure_code"
    t.text "failure_message"
    t.string "idempotency_key", null: false
    t.bigint "order_id", null: false
    t.string "provider", default: "stripe", null: false
    t.jsonb "provider_payload", default: {}, null: false
    t.string "provider_payment_id"
    t.integer "status", default: 0, null: false
    t.datetime "succeeded_at"
    t.datetime "updated_at", null: false
    t.string "provider_environment"
    t.string "provider_account_id"
    t.string "provider_platform_account_id"
    t.datetime "retention_anonymized_at"
    t.string "stripe_checkout_session_id"
    t.text "stripe_checkout_url"
    t.datetime "capture_recorded_at"
    t.datetime "provider_cancel_due_at"
    t.integer "provider_cancel_attempts", default: 0, null: false
    t.index ["id", "order_id"], name: "index_payments_on_id_and_order_id", unique: true
    t.index ["idempotency_key"], name: "index_payments_on_idempotency_key", unique: true
    t.index ["order_id"], name: "index_payments_on_order_id"
    t.index ["provider", "provider_payment_id"], name: "index_payments_on_unique_provider_payment", unique: true, where: "(provider_payment_id IS NOT NULL)"
    t.index ["provider_cancel_due_at"], name: "index_payments_on_provider_cancel_due_at", where: "(provider_cancel_due_at IS NOT NULL)"
    t.index ["retention_anonymized_at"], name: "index_payments_on_retention_anonymized_at"
    t.index ["stripe_checkout_session_id"], name: "index_payments_on_stripe_checkout_session_id", unique: true, where: "(stripe_checkout_session_id IS NOT NULL)"
    t.check_constraint "amount_cents >= 0", name: "payments_amount_nonnegative"
    t.check_constraint "char_length(currency::text) = 3", name: "payments_currency_length"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2, 3, 4, 5])", name: "payments_status_valid"
  end

  create_table "payout_check_adjustments", force: :cascade do |t|
    t.bigint "payout_id", null: false
    t.bigint "created_by_user_id", null: false
    t.integer "amount_cents", null: false
    t.text "reason", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["created_by_user_id"], name: "index_payout_check_adjustments_on_created_by_user_id"
    t.index ["payout_id"], name: "index_payout_check_adjustments_on_payout_id"
    t.check_constraint "amount_cents <> 0", name: "payout_check_adjustments_nonzero"
  end

  create_table "payout_line_allocations", force: :cascade do |t|
    t.bigint "payout_id", null: false
    t.bigint "order_item_id", null: false
    t.integer "amount_cents", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["order_item_id"], name: "index_payout_line_allocations_on_order_item_id"
    t.index ["payout_id", "order_item_id"], name: "index_payout_line_allocations_on_payout_id_and_order_item_id", unique: true
    t.index ["payout_id"], name: "index_payout_line_allocations_on_payout_id"
    t.check_constraint "amount_cents >= 0", name: "payout_line_allocations_nonnegative"
  end

  create_table "payouts", force: :cascade do |t|
    t.integer "amount_cents", null: false
    t.bigint "connected_account_id", null: false
    t.datetime "created_at", null: false
    t.string "currency", default: "usd", null: false
    t.bigint "event_id", null: false
    t.string "failure_code"
    t.text "failure_message"
    t.string "idempotency_key", null: false
    t.datetime "initiated_at"
    t.bigint "organization_id", null: false
    t.datetime "paid_at"
    t.string "provider", null: false
    t.string "provider_payout_id"
    t.bigint "settlement_id", null: false
    t.integer "status", default: 0, null: false
    t.datetime "updated_at", null: false
    t.jsonb "payee_snapshot", default: {}, null: false
    t.string "payee_approval_digest"
    t.jsonb "tax_information_snapshot", default: {}, null: false
    t.text "tax_information_tin"
    t.string "tax_approval_digest"
    t.string "held_from_status"
    t.datetime "retention_anonymized_at"
    t.integer "withheld_cents", default: 0, null: false
    t.integer "withholding_rate_bps", default: 0, null: false
    t.string "withholding_reason"
    t.text "withholding_override_reason"
    t.integer "under_withheld_cents", default: 0, null: false
    t.integer "carried_withholding_cents", default: 0, null: false
    t.index ["connected_account_id"], name: "index_payouts_on_connected_account_id"
    t.index ["event_id"], name: "index_payouts_on_event_id"
    t.index ["idempotency_key"], name: "index_payouts_on_idempotency_key", unique: true
    t.index ["organization_id"], name: "index_payouts_on_organization_id"
    t.index ["provider", "provider_payout_id"], name: "idx_payouts_unique_provider_id", unique: true, where: "(provider_payout_id IS NOT NULL)"
    t.index ["retention_anonymized_at"], name: "index_payouts_on_retention_anonymized_at"
    t.index ["settlement_id"], name: "index_payouts_on_settlement_id"
    t.check_constraint "(withheld_cents + carried_withholding_cents) <= amount_cents", name: "payouts_total_withholding_within_gross"
    t.check_constraint "amount_cents > 0", name: "payouts_amount_positive"
    t.check_constraint "carried_withholding_cents >= 0", name: "payouts_carried_withholding_nonnegative"
    t.check_constraint "char_length(currency::text) = 3", name: "payouts_currency_length"
    t.check_constraint "jsonb_typeof(payee_snapshot) = 'object'::text", name: "payouts_payee_snapshot_object"
    t.check_constraint "jsonb_typeof(tax_information_snapshot) = 'object'::text", name: "payouts_tax_snapshot_object"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2, 3, 4, 5])", name: "payouts_status_valid"
    t.check_constraint "under_withheld_cents >= 0", name: "payouts_under_withheld_nonnegative"
    t.check_constraint "withheld_cents >= 0 AND withheld_cents < amount_cents", name: "payouts_withholding_valid"
  end

  create_table "pilot_closeout_reviews", force: :cascade do |t|
    t.bigint "actor_user_id", null: false
    t.string "application_revision", null: false
    t.jsonb "cleanup_results", default: {}, null: false
    t.datetime "created_at", null: false
    t.integer "decision", null: false
    t.bigint "event_id", null: false
    t.string "evidence_digest", null: false
    t.string "evidence_reference", null: false
    t.jsonb "evidence_references", default: {}, null: false
    t.integer "expansion_decision", null: false
    t.jsonb "expansion_scope", default: {}, null: false
    t.bigint "live_pilot_run_id", null: false
    t.jsonb "local_metrics", default: {}, null: false
    t.string "local_state_digest", null: false
    t.jsonb "outcome_metrics", default: {}, null: false
    t.bigint "parent_review_id"
    t.text "reason"
    t.jsonb "reconciliation_results", default: {}, null: false
    t.jsonb "retrospective_actions", default: [], null: false
    t.datetime "signed_at", null: false
    t.datetime "updated_at", null: false
    t.index ["actor_user_id"], name: "index_pilot_closeout_reviews_on_actor_user_id"
    t.index ["event_id", "created_at"], name: "idx_pilot_closeout_timeline"
    t.index ["event_id"], name: "index_pilot_closeout_reviews_on_event_id"
    t.index ["live_pilot_run_id", "created_at"], name: "idx_pilot_closeout_run_timeline"
    t.index ["live_pilot_run_id"], name: "index_pilot_closeout_reviews_on_live_pilot_run_id"
    t.index ["parent_review_id"], name: "idx_pilot_closeout_one_approval", unique: true, where: "((parent_review_id IS NOT NULL) AND (decision = 1))"
    t.index ["parent_review_id"], name: "idx_pilot_closeout_one_rejection", unique: true, where: "((parent_review_id IS NOT NULL) AND (decision = 3))"
    t.index ["parent_review_id"], name: "idx_pilot_closeout_one_revocation", unique: true, where: "((parent_review_id IS NOT NULL) AND (decision = 2))"
    t.index ["parent_review_id"], name: "index_pilot_closeout_reviews_on_parent_review_id"
    t.check_constraint "decision = 0 AND parent_review_id IS NULL OR (decision = ANY (ARRAY[1, 2, 3])) AND parent_review_id IS NOT NULL", name: "pilot_closeout_parent_valid"
    t.check_constraint "decision = ANY (ARRAY[0, 1, 2, 3])", name: "pilot_closeout_decision_valid"
    t.check_constraint "evidence_digest::text ~ '^[0-9a-f]{64}$'::text AND local_state_digest::text ~ '^[0-9a-f]{64}$'::text", name: "pilot_closeout_digests_valid"
    t.check_constraint "expansion_decision = ANY (ARRAY[0, 1, 2])", name: "pilot_closeout_expansion_valid"
  end

  create_table "pilot_readiness_reviews", force: :cascade do |t|
    t.bigint "actor_user_id", null: false
    t.string "application_revision", null: false
    t.jsonb "assignments", default: {}, null: false
    t.jsonb "controls", default: {}, null: false
    t.datetime "created_at", null: false
    t.integer "decision", null: false
    t.datetime "effective_at", null: false
    t.bigint "event_id", null: false
    t.string "event_state_digest", null: false
    t.string "evidence_digest", null: false
    t.string "evidence_reference", null: false
    t.datetime "expires_at", null: false
    t.bigint "parent_review_id"
    t.text "reason"
    t.datetime "updated_at", null: false
    t.index ["actor_user_id"], name: "index_pilot_readiness_reviews_on_actor_user_id"
    t.index ["event_id", "created_at"], name: "idx_pilot_readiness_reviews_timeline"
    t.index ["event_id"], name: "index_pilot_readiness_reviews_on_event_id"
    t.index ["parent_review_id"], name: "idx_pilot_readiness_reviews_one_decision", unique: true, where: "((parent_review_id IS NOT NULL) AND (decision = ANY (ARRAY[1, 3])))"
    t.index ["parent_review_id"], name: "idx_pilot_readiness_reviews_one_revocation", unique: true, where: "((parent_review_id IS NOT NULL) AND (decision = 2))"
    t.index ["parent_review_id"], name: "index_pilot_readiness_reviews_on_parent_review_id"
    t.check_constraint "decision = 0 AND parent_review_id IS NULL OR (decision = ANY (ARRAY[1, 2, 3])) AND parent_review_id IS NOT NULL", name: "pilot_readiness_reviews_parent_valid"
    t.check_constraint "decision = ANY (ARRAY[0, 1, 2, 3])", name: "pilot_readiness_reviews_decision_valid"
    t.check_constraint "evidence_digest::text ~ '^[0-9a-f]{64}$'::text AND event_state_digest::text ~ '^[0-9a-f]{64}$'::text", name: "pilot_readiness_reviews_digests_valid"
    t.check_constraint "expires_at > effective_at", name: "pilot_readiness_reviews_window_valid"
  end

  create_table "pilot_validation_reviews", force: :cascade do |t|
    t.jsonb "accessibility_results", default: {}, null: false
    t.bigint "actor_user_id", null: false
    t.string "application_revision", null: false
    t.jsonb "buyer_flows", default: {}, null: false
    t.jsonb "controls", default: {}, null: false
    t.datetime "created_at", null: false
    t.integer "decision", null: false
    t.jsonb "device_matrix", default: {}, null: false
    t.datetime "effective_at", null: false
    t.bigint "event_id", null: false
    t.string "event_state_digest", null: false
    t.string "evidence_digest", null: false
    t.string "evidence_reference", null: false
    t.datetime "expires_at", null: false
    t.jsonb "load_results", default: {}, null: false
    t.jsonb "organizer_flows", default: {}, null: false
    t.bigint "parent_review_id"
    t.bigint "pilot_readiness_review_id", null: false
    t.text "reason"
    t.datetime "updated_at", null: false
    t.index ["actor_user_id"], name: "index_pilot_validation_reviews_on_actor_user_id"
    t.index ["event_id", "created_at"], name: "idx_pilot_validation_reviews_timeline"
    t.index ["event_id"], name: "index_pilot_validation_reviews_on_event_id"
    t.index ["parent_review_id"], name: "idx_pilot_validation_reviews_one_decision", unique: true, where: "((parent_review_id IS NOT NULL) AND (decision = ANY (ARRAY[1, 3])))"
    t.index ["parent_review_id"], name: "idx_pilot_validation_reviews_one_revocation", unique: true, where: "((parent_review_id IS NOT NULL) AND (decision = 2))"
    t.index ["parent_review_id"], name: "index_pilot_validation_reviews_on_parent_review_id"
    t.index ["pilot_readiness_review_id"], name: "index_pilot_validation_reviews_on_pilot_readiness_review_id"
    t.check_constraint "decision = 0 AND parent_review_id IS NULL OR (decision = ANY (ARRAY[1, 2, 3])) AND parent_review_id IS NOT NULL", name: "pilot_validation_reviews_parent_valid"
    t.check_constraint "decision = ANY (ARRAY[0, 1, 2, 3])", name: "pilot_validation_reviews_decision_valid"
    t.check_constraint "evidence_digest::text ~ '^[0-9a-f]{64}$'::text AND event_state_digest::text ~ '^[0-9a-f]{64}$'::text", name: "pilot_validation_reviews_digests_valid"
    t.check_constraint "expires_at > effective_at", name: "pilot_validation_reviews_window_valid"
  end

  create_table "platform_capability_reviews", force: :cascade do |t|
    t.bigint "actor_user_id", null: false
    t.string "capability", null: false
    t.string "configuration_digest", null: false
    t.jsonb "controls", default: {}, null: false
    t.datetime "created_at", null: false
    t.integer "decision", null: false
    t.datetime "effective_at", null: false
    t.string "evidence_digest", null: false
    t.string "evidence_reference", null: false
    t.datetime "expires_at", null: false
    t.bigint "parent_review_id"
    t.text "reason"
    t.datetime "updated_at", null: false
    t.index ["actor_user_id"], name: "index_platform_capability_reviews_on_actor_user_id"
    t.index ["capability", "created_at"], name: "idx_platform_capability_reviews_timeline"
    t.index ["parent_review_id"], name: "idx_platform_capability_reviews_one_approval", unique: true, where: "((parent_review_id IS NOT NULL) AND (decision = 1))"
    t.index ["parent_review_id"], name: "idx_platform_capability_reviews_one_rejection", unique: true, where: "((parent_review_id IS NOT NULL) AND (decision = 3))"
    t.index ["parent_review_id"], name: "idx_platform_capability_reviews_one_revocation", unique: true, where: "((parent_review_id IS NOT NULL) AND (decision = 2))"
    t.index ["parent_review_id"], name: "index_platform_capability_reviews_on_parent_review_id"
    t.check_constraint "capability::text = ANY (ARRAY['stripe_live'::character varying::text, 'resend_production'::character varying::text, 'apple_wallet'::character varying::text, 'google_wallet'::character varying::text, 'clover_card_present'::character varying::text, 'policy_register'::character varying::text])", name: "platform_capability_reviews_capability_valid"
    t.check_constraint "decision = 0 AND parent_review_id IS NULL OR (decision = ANY (ARRAY[1, 2, 3])) AND parent_review_id IS NOT NULL", name: "platform_capability_reviews_parent_valid"
    t.check_constraint "decision = ANY (ARRAY[0, 1, 2, 3])", name: "platform_capability_reviews_decision_valid"
    t.check_constraint "evidence_digest::text ~ '^[0-9a-f]{64}$'::text AND configuration_digest::text ~ '^[0-9a-f]{64}$'::text", name: "platform_capability_reviews_digests_valid"
    t.check_constraint "expires_at > effective_at", name: "platform_capability_reviews_window_valid"
  end

  create_table "platform_invitations", force: :cascade do |t|
    t.string "email", null: false
    t.integer "role", null: false
    t.integer "status", default: 0, null: false
    t.integer "invitation_version", default: 1, null: false
    t.datetime "invited_at", null: false
    t.datetime "expires_at", null: false
    t.datetime "accepted_at"
    t.datetime "revoked_at"
    t.bigint "invited_by_user_id", null: false
    t.bigint "accepted_by_user_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "lower((email)::text)", name: "idx_platform_invitations_unique_pending_email", unique: true, where: "(status = 0)"
    t.index ["accepted_by_user_id"], name: "index_platform_invitations_on_accepted_by_user_id"
    t.index ["invited_by_user_id"], name: "index_platform_invitations_on_invited_by_user_id"
    t.check_constraint "invitation_version > 0", name: "platform_invitations_version_positive"
    t.check_constraint "role = ANY (ARRAY[2, 3])", name: "platform_invitations_staff_role"
    t.check_constraint "status <> 1 OR accepted_at IS NOT NULL AND accepted_by_user_id IS NOT NULL", name: "platform_invitations_acceptance_recorded"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2])", name: "platform_invitations_status_valid"
  end

  create_table "platform_subscribers", force: :cascade do |t|
    t.string "email", null: false
    t.string "name"
    t.string "status", default: "pending", null: false
    t.string "source", null: false
    t.jsonb "interests", default: [], null: false
    t.jsonb "villages", default: [], null: false
    t.string "confirmation_nonce", null: false
    t.datetime "confirmed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["email"], name: "index_platform_subscribers_on_email", unique: true
  end

  create_table "pricing_tiers", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.datetime "ends_at"
    t.string "name"
    t.integer "position", default: 0, null: false
    t.integer "price_cents"
    t.integer "quantity_limit"
    t.integer "quantity_sold", default: 0, null: false
    t.datetime "starts_at"
    t.bigint "ticket_type_id", null: false
    t.integer "tier_type"
    t.datetime "updated_at", null: false
    t.index ["ticket_type_id"], name: "index_pricing_tiers_on_ticket_type_id"
    t.check_constraint "price_cents >= 0", name: "pricing_tiers_price_nonnegative"
    t.check_constraint "quantity_sold >= 0", name: "pricing_tiers_sold_nonnegative"
    t.check_constraint "tier_type <> 1 OR quantity_sold <= quantity_limit", name: "pricing_tiers_sold_within_limit"
  end

  create_table "privacy_email_suppressions", force: :cascade do |t|
    t.string "email_digest", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["email_digest"], name: "index_privacy_email_suppressions_on_email_digest", unique: true
  end

  create_table "privacy_external_cleanup_targets", force: :cascade do |t|
    t.bigint "privacy_request_id", null: false
    t.string "target_kind", limit: 32, null: false
    t.string "target_slot", limit: 64, null: false
    t.string "status", limit: 32, default: "pending", null: false
    t.text "encrypted_reference"
    t.text "encrypted_hold_scope"
    t.integer "attempt_count", default: 0, null: false
    t.datetime "last_attempted_at"
    t.string "last_outcome_code", limit: 64
    t.datetime "settled_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["privacy_request_id", "status"], name: "index_privacy_ext_cleanup_targets_on_request_and_status"
    t.index ["privacy_request_id", "target_slot"], name: "index_privacy_ext_cleanup_targets_on_request_and_slot", unique: true
    t.check_constraint "attempt_count >= 0", name: "privacy_external_cleanup_targets_attempt_count_non_negative"
    t.check_constraint "status::text = 'settled'::text AND encrypted_reference IS NULL AND encrypted_hold_scope IS NULL AND settled_at IS NOT NULL OR status::text <> 'settled'::text AND encrypted_reference IS NOT NULL AND encrypted_reference <> ''::text AND encrypted_hold_scope IS NOT NULL AND encrypted_hold_scope <> ''::text AND settled_at IS NULL", name: "privacy_external_cleanup_targets_reference_consistency"
    t.check_constraint "status::text = ANY (ARRAY['pending'::text, 'failed'::text, 'uncertain'::text, 'held'::text, 'settled'::text])", name: "privacy_external_cleanup_targets_status_valid"
    t.check_constraint "target_kind::text = ANY (ARRAY['clerk_user'::text, 's3_upload'::text])", name: "privacy_external_cleanup_targets_kind_valid"
  end

  create_table "privacy_requests", force: :cascade do |t|
    t.string "guest_challenge_digest"
    t.datetime "guest_challenge_expires_at"
    t.integer "guest_challenge_attempts", default: 0, null: false
    t.datetime "guest_challenge_passed_at"
    t.string "kind", null: false
    t.string "status", default: "submitted", null: false
    t.bigint "user_id"
    t.bigint "order_id"
    t.string "requester_email", null: false
    t.bigint "verified_by_id"
    t.datetime "verified_at"
    t.bigint "executed_by_id"
    t.datetime "executed_at"
    t.jsonb "result", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "retention_anonymized_at"
    t.jsonb "verified_emails", default: [], null: false
    t.datetime "external_cleanup_review_at"
    t.string "external_cleanup_lease_token", limit: 64
    t.datetime "external_cleanup_lease_expires_at"
    t.index ["executed_by_id"], name: "index_privacy_requests_on_executed_by_id"
    t.index ["external_cleanup_review_at"], name: "index_privacy_requests_on_external_cleanup_review_at", where: "(external_cleanup_review_at IS NOT NULL)"
    t.index ["order_id"], name: "index_privacy_requests_on_order_id"
    t.index ["retention_anonymized_at"], name: "index_privacy_requests_on_retention_anonymized_at"
    t.index ["status", "created_at"], name: "index_privacy_requests_on_status_and_created_at"
    t.index ["user_id"], name: "index_privacy_requests_on_user_id"
    t.index ["verified_by_id"], name: "index_privacy_requests_on_verified_by_id"
    t.check_constraint "external_cleanup_lease_token IS NULL AND external_cleanup_lease_expires_at IS NULL OR external_cleanup_lease_token IS NOT NULL AND external_cleanup_lease_token::text <> ''::text AND external_cleanup_lease_expires_at IS NOT NULL", name: "privacy_requests_external_cleanup_lease_consistency"
  end

  create_table "promo_code_ticket_types", force: :cascade do |t|
    t.bigint "promo_code_id", null: false
    t.bigint "ticket_type_id", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["promo_code_id", "ticket_type_id"], name: "index_promo_code_ticket_types_on_code_and_type", unique: true
    t.index ["ticket_type_id"], name: "index_promo_code_ticket_types_on_ticket_type_id"
  end

  create_table "promo_codes", force: :cascade do |t|
    t.boolean "active", default: true, null: false
    t.string "code", null: false
    t.datetime "created_at", null: false
    t.integer "current_uses", default: 0, null: false
    t.string "discount_type", default: "percentage", null: false
    t.integer "discount_value", null: false
    t.bigint "event_id", null: false
    t.datetime "expires_at"
    t.integer "max_uses"
    t.datetime "starts_at"
    t.datetime "updated_at", null: false
    t.string "kind", default: "promo", null: false
    t.string "discount_scope", default: "order", null: false
    t.string "usage_unit", default: "orders", null: false
    t.integer "max_per_buyer"
    t.string "batch_id"
    t.index ["event_id", "code"], name: "index_promo_codes_on_event_id_and_code", unique: true
    t.index ["event_id"], name: "index_promo_codes_on_event_id"
    t.check_constraint "current_uses >= 0", name: "promo_codes_uses_nonnegative"
    t.check_constraint "discount_scope::text = ANY (ARRAY['order'::character varying::text, 'ticket'::character varying::text])", name: "promo_codes_discount_scope_valid"
    t.check_constraint "discount_value >= 0", name: "promo_codes_discount_nonnegative"
    t.check_constraint "kind::text = ANY (ARRAY['promo'::character varying::text, 'access'::character varying::text])", name: "promo_codes_kind_valid"
    t.check_constraint "max_per_buyer IS NULL OR max_per_buyer > 0", name: "promo_codes_max_per_buyer_positive"
    t.check_constraint "max_uses IS NULL OR max_uses > 0", name: "promo_codes_max_uses_positive"
    t.check_constraint "usage_unit::text = ANY (ARRAY['orders'::character varying::text, 'tickets'::character varying::text])", name: "promo_codes_usage_unit_valid"
  end

  create_table "promo_redemptions", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.integer "discount_cents", null: false
    t.datetime "expires_at"
    t.datetime "finalized_at"
    t.bigint "order_id", null: false
    t.bigint "promo_code_id", null: false
    t.datetime "released_at"
    t.integer "status", default: 0, null: false
    t.datetime "updated_at", null: false
    t.integer "units", default: 1, null: false
    t.integer "ticket_quantity", default: 0, null: false
    t.index ["order_id"], name: "index_promo_redemptions_on_order_id", unique: true
    t.index ["promo_code_id", "status"], name: "index_promo_redemptions_on_promo_code_id_and_status"
    t.index ["promo_code_id"], name: "index_promo_redemptions_on_promo_code_id"
    t.check_constraint "discount_cents >= 0", name: "promo_redemptions_discount_nonnegative"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2])", name: "promo_redemptions_status_valid"
    t.check_constraint "ticket_quantity >= 0", name: "promo_redemptions_ticket_quantity_nonnegative"
    t.check_constraint "units > 0", name: "promo_redemptions_units_positive"
  end

  create_table "promoter_commission_adjustments", force: :cascade do |t|
    t.bigint "order_id", null: false
    t.bigint "referral_attribution_id", null: false
    t.bigint "authorized_by_user_id", null: false
    t.bigint "reconciliation_exception_id", null: false
    t.bigint "dispute_id"
    t.string "request_key", limit: 128, null: false
    t.string "request_digest", limit: 128, null: false
    t.string "approved_reason", limit: 500, null: false
    t.integer "authorized_credit_cents", null: false
    t.datetime "approved_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["authorized_by_user_id"], name: "index_promoter_commission_adjustments_on_authorizer"
    t.index ["dispute_id"], name: "index_promoter_commission_adjustments_on_dispute_id", unique: true, where: "(dispute_id IS NOT NULL)"
    t.index ["order_id", "request_key"], name: "index_promoter_commission_adjustments_on_order_request_key", unique: true
    t.index ["order_id"], name: "index_promoter_commission_adjustments_on_order_id"
    t.index ["reconciliation_exception_id"], name: "index_promoter_commission_adjustments_on_exception_id"
    t.index ["referral_attribution_id"], name: "index_promoter_commission_adjustments_on_attribution_id"
    t.check_constraint "authorized_credit_cents >= 0", name: "promoter_commission_adjustments_authorized_credit_nonnegative"
  end

  create_table "promoter_commission_entries", force: :cascade do |t|
    t.integer "amount_cents", null: false
    t.datetime "created_at", null: false
    t.string "currency", default: "usd", null: false
    t.string "idempotency_key", null: false
    t.integer "kind", null: false
    t.datetime "occurred_at", null: false
    t.bigint "order_id", null: false
    t.bigint "promoter_id", null: false
    t.bigint "refund_id"
    t.datetime "updated_at", null: false
    t.bigint "dispute_id"
    t.bigint "commission_adjustment_id"
    t.bigint "authorized_by_user_id"
    t.string "authorization_reason", limit: 500
    t.index ["authorized_by_user_id"], name: "index_promoter_commission_entries_on_authorizer_id", where: "(authorized_by_user_id IS NOT NULL)"
    t.index ["commission_adjustment_id"], name: "index_promoter_commission_entries_on_adjustment_id", where: "(commission_adjustment_id IS NOT NULL)"
    t.index ["dispute_id"], name: "index_promoter_commission_entries_on_dispute_id", where: "(dispute_id IS NOT NULL)"
    t.index ["dispute_id"], name: "index_promoter_commission_entries_one_dispute_reversal", unique: true, where: "((dispute_id IS NOT NULL) AND (kind = 3))"
    t.index ["idempotency_key"], name: "index_promoter_commission_entries_idempotency", unique: true
    t.index ["order_id"], name: "index_promoter_commission_entries_on_order_id"
    t.index ["promoter_id"], name: "index_promoter_commission_entries_on_promoter_id"
    t.index ["refund_id"], name: "index_promoter_commission_entries_on_refund_id"
    t.check_constraint "amount_cents <> 0", name: "promoter_commission_entries_amount_nonzero"
    t.check_constraint "kind = ANY (ARRAY[0, 1, 2, 3, 4])", name: "promoter_commission_entries_kind_valid_v2"
  end

  create_table "promoter_commission_sale_effects", force: :cascade do |t|
    t.bigint "order_id", null: false
    t.bigint "referral_attribution_id", null: false
    t.bigint "promoter_id", null: false
    t.bigint "refund_id"
    t.bigint "dispute_id"
    t.integer "reversed_cents", null: false
    t.datetime "applied_at", null: false
    t.bigint "covered_dispute_ids", array: true
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["dispute_id"], name: "index_promoter_commission_sale_effects_on_dispute_id", unique: true, where: "(dispute_id IS NOT NULL)"
    t.index ["order_id"], name: "index_promoter_commission_sale_effects_on_order_id"
    t.index ["promoter_id"], name: "index_promoter_commission_sale_effects_on_promoter_id"
    t.index ["referral_attribution_id"], name: "index_promoter_commission_sale_effects_on_attribution_id"
    t.index ["refund_id"], name: "index_promoter_commission_sale_effects_on_refund_id", unique: true, where: "(refund_id IS NOT NULL)"
    t.check_constraint "((refund_id IS NOT NULL)::integer + (dispute_id IS NOT NULL)::integer) = 1", name: "promoter_commission_sale_effects_source_exclusive"
    t.check_constraint "reversed_cents >= 0", name: "promoter_commission_sale_effects_reversed_nonnegative"
  end

  create_table "promoters", force: :cascade do |t|
    t.boolean "active", default: true, null: false
    t.string "code", null: false
    t.integer "commission_bps", default: 0, null: false
    t.datetime "created_at", null: false
    t.string "email"
    t.bigint "event_id", null: false
    t.string "name", null: false
    t.datetime "updated_at", null: false
    t.string "category", limit: 32
    t.index ["event_id", "code"], name: "index_promoters_on_event_id_and_code", unique: true
    t.index ["event_id"], name: "index_promoters_on_event_id"
    t.check_constraint "category IS NULL OR (category::text = ANY (ARRAY['bar'::character varying::text, 'gym'::character varying::text, 'business'::character varying::text, 'promoter'::character varying::text, 'other'::character varying::text]))", name: "promoters_category_valid"
    t.check_constraint "commission_bps >= 0 AND commission_bps <= 10000", name: "promoters_commission_valid"
  end

  create_table "public_cache_generations", force: :cascade do |t|
    t.string "name", null: false
    t.bigint "value", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["name"], name: "index_public_cache_generations_on_name", unique: true
  end

  create_table "reconciliation_exceptions", force: :cascade do |t|
    t.integer "actual_amount_cents"
    t.string "actual_currency"
    t.string "code", null: false
    t.datetime "created_at", null: false
    t.jsonb "details", default: {}, null: false
    t.integer "expected_amount_cents"
    t.string "expected_currency"
    t.bigint "order_id"
    t.bigint "payment_id"
    t.datetime "resolved_at"
    t.integer "status", default: 0, null: false
    t.datetime "updated_at", null: false
    t.bigint "webhook_event_id"
    t.datetime "retention_anonymized_at"
    t.datetime "hold_started_at"
    t.index "((details ->> 'warning_id'::text))", name: "index_reconciliation_exceptions_on_early_fraud_warning_id", unique: true, where: "(((code)::text = 'early_fraud_warning'::text) AND (details ? 'warning_id'::text))"
    t.index ["order_id"], name: "index_reconciliation_exceptions_on_order_id"
    t.index ["payment_id"], name: "index_reconciliation_exceptions_on_payment_id"
    t.index ["retention_anonymized_at"], name: "index_reconciliation_exceptions_on_retention_anonymized_at"
    t.index ["status", "created_at"], name: "index_reconciliation_exceptions_on_status_and_created_at"
    t.index ["webhook_event_id"], name: "index_reconciliation_exceptions_on_webhook_event_id"
    t.check_constraint "status = ANY (ARRAY[0, 1])", name: "reconciliation_exceptions_status_valid"
  end

  create_table "referral_attributions", force: :cascade do |t|
    t.datetime "attributed_at", null: false
    t.string "campaign"
    t.string "code_snapshot", null: false
    t.datetime "created_at", null: false
    t.string "medium"
    t.bigint "order_id", null: false
    t.bigint "promoter_id", null: false
    t.string "source"
    t.datetime "updated_at", null: false
    t.integer "commission_bps_snapshot"
    t.index ["order_id"], name: "index_referral_attributions_on_order_id", unique: true
    t.index ["promoter_id"], name: "index_referral_attributions_on_promoter_id"
    t.check_constraint "commission_bps_snapshot IS NULL OR commission_bps_snapshot >= 0 AND commission_bps_snapshot <= 10000", name: "referral_attributions_commission_bps_snapshot_range"
  end

  create_table "refund_items", force: :cascade do |t|
    t.integer "amount_cents", null: false
    t.datetime "created_at", null: false
    t.integer "fee_cents", default: 0, null: false
    t.bigint "order_item_id", null: false
    t.integer "organizer_fee_cents", default: 0, null: false
    t.integer "organizer_proceeds_cents", default: 0, null: false
    t.integer "quantity", default: 0, null: false
    t.bigint "refund_id", null: false
    t.integer "tax_cents", default: 0, null: false
    t.datetime "updated_at", null: false
    t.index ["order_item_id"], name: "index_refund_items_on_order_item_id"
    t.index ["refund_id", "order_item_id"], name: "index_refund_items_on_refund_id_and_order_item_id", unique: true
    t.index ["refund_id"], name: "index_refund_items_on_refund_id"
    t.check_constraint "amount_cents = (organizer_proceeds_cents + fee_cents + organizer_fee_cents + tax_cents)", name: "refund_items_components_match_amount"
    t.check_constraint "amount_cents >= 0", name: "refund_items_amount_nonnegative"
    t.check_constraint "fee_cents >= 0", name: "refund_items_fee_nonnegative"
    t.check_constraint "organizer_fee_cents >= 0", name: "refund_items_organizer_fee_nonnegative"
    t.check_constraint "organizer_proceeds_cents >= 0", name: "refund_items_proceeds_nonnegative"
    t.check_constraint "quantity >= 0", name: "refund_items_quantity_nonnegative"
    t.check_constraint "tax_cents >= 0", name: "refund_items_tax_nonnegative"
  end

  create_table "refund_tickets", force: :cascade do |t|
    t.integer "amount_cents", null: false
    t.datetime "created_at", null: false
    t.bigint "refund_id", null: false
    t.datetime "released_at"
    t.bigint "ticket_id", null: false
    t.datetime "updated_at", null: false
    t.index ["refund_id"], name: "index_refund_tickets_on_refund_id"
    t.index ["ticket_id"], name: "index_refund_tickets_on_ticket_id", unique: true, where: "(released_at IS NULL)"
    t.check_constraint "amount_cents >= 0", name: "refund_tickets_amount_nonnegative"
  end

  create_table "refunds", force: :cascade do |t|
    t.integer "amount_cents", null: false
    t.datetime "created_at", null: false
    t.string "currency", default: "usd", null: false
    t.datetime "failed_at"
    t.string "failure_code"
    t.text "failure_message"
    t.string "idempotency_key", null: false
    t.bigint "order_id", null: false
    t.bigint "payment_id"
    t.string "provider", default: "stripe", null: false
    t.jsonb "provider_payload", default: {}, null: false
    t.string "provider_refund_id"
    t.string "reason"
    t.bigint "requested_by_id"
    t.integer "status", default: 0, null: false
    t.datetime "succeeded_at"
    t.datetime "updated_at", null: false
    t.datetime "retention_anonymized_at"
    t.datetime "success_recorded_at"
    t.bigint "repayment_operation_id"
    t.index ["idempotency_key"], name: "index_refunds_on_idempotency_key", unique: true
    t.index ["order_id"], name: "index_refunds_on_order_id"
    t.index ["payment_id"], name: "index_refunds_on_payment_id"
    t.index ["provider", "provider_refund_id"], name: "index_refunds_on_unique_provider_refund", unique: true, where: "(provider_refund_id IS NOT NULL)"
    t.index ["repayment_operation_id"], name: "index_refunds_on_repayment_operation_id", unique: true, where: "(repayment_operation_id IS NOT NULL)"
    t.index ["requested_by_id"], name: "index_refunds_on_requested_by_id"
    t.index ["retention_anonymized_at"], name: "index_refunds_on_retention_anonymized_at"
    t.check_constraint "amount_cents > 0", name: "refunds_amount_positive"
    t.check_constraint "char_length(currency::text) = 3", name: "refunds_currency_length"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2, 3])", name: "refunds_status_valid"
  end

  create_table "registration_questions", force: :cascade do |t|
    t.boolean "active", default: true, null: false
    t.datetime "created_at", null: false
    t.bigint "event_id", null: false
    t.integer "kind", default: 0, null: false
    t.jsonb "options", default: [], null: false
    t.integer "position", default: 0, null: false
    t.string "prompt", null: false
    t.boolean "required", default: false, null: false
    t.datetime "updated_at", null: false
    t.integer "scope", default: 0, null: false
    t.jsonb "ticket_type_ids", default: [], null: false
    t.boolean "show_on_scanner", default: false, null: false
    t.string "help_text", limit: 250
    t.jsonb "validation_rules", default: {}, null: false
    t.index ["event_id", "active", "position"], name: "idx_on_event_id_active_position_0e532f85bc"
    t.index ["event_id"], name: "index_registration_questions_on_event_id"
    t.check_constraint "jsonb_typeof(ticket_type_ids) = 'array'::text", name: "registration_questions_ticket_type_ids_array"
    t.check_constraint "jsonb_typeof(validation_rules) = 'object'::text", name: "registration_questions_validation_rules_object"
    t.check_constraint "kind = ANY (ARRAY[0, 1, 2, 3, 4, 5, 6, 7])", name: "registration_questions_kind_valid"
    t.check_constraint "scope = ANY (ARRAY[0, 1])", name: "registration_questions_scope_valid"
  end

  create_table "registration_responses", force: :cascade do |t|
    t.jsonb "answer", default: {}, null: false
    t.datetime "answered_at", null: false
    t.datetime "created_at", null: false
    t.integer "kind_snapshot", null: false
    t.jsonb "options_snapshot", default: [], null: false
    t.bigint "order_id", null: false
    t.string "prompt_snapshot", null: false
    t.bigint "registration_question_id", null: false
    t.boolean "required_snapshot", default: false, null: false
    t.datetime "updated_at", null: false
    t.datetime "retention_anonymized_at"
    t.bigint "ticket_id"
    t.index ["order_id", "registration_question_id"], name: "index_registration_responses_unique_order", unique: true, where: "(ticket_id IS NULL)"
    t.index ["order_id"], name: "index_registration_responses_on_order_id"
    t.index ["registration_question_id"], name: "index_registration_responses_on_registration_question_id"
    t.index ["retention_anonymized_at"], name: "index_registration_responses_on_retention_anonymized_at"
    t.index ["ticket_id", "registration_question_id"], name: "index_registration_responses_unique_ticket", unique: true, where: "(ticket_id IS NOT NULL)"
    t.index ["ticket_id"], name: "index_registration_responses_on_ticket_id"
  end

  create_table "repayment_operations", force: :cascade do |t|
    t.bigint "never_fulfilled_capture_id", null: false
    t.bigint "payment_id", null: false
    t.integer "sequence", null: false
    t.integer "amount_cents", null: false
    t.string "currency", null: false
    t.string "idempotency_key", null: false
    t.string "state", default: "reserved", null: false
    t.string "source", null: false
    t.boolean "adopted", default: false, null: false
    t.bigint "refund_id"
    t.integer "submission_count", default: 0, null: false
    t.datetime "last_submitted_at"
    t.string "terminal_reason"
    t.jsonb "evidence", default: {}, null: false
    t.datetime "created_at", default: -> { "timezone('UTC'::text, clock_timestamp())" }, null: false
    t.datetime "updated_at", null: false
    t.index ["idempotency_key"], name: "index_repayment_operations_on_idempotency_key", unique: true
    t.index ["never_fulfilled_capture_id", "sequence"], name: "index_repayment_operations_on_capture_sequence", unique: true
    t.index ["payment_id", "state"], name: "index_repayment_operations_on_payment_id_and_state"
    t.index ["refund_id"], name: "index_repayment_operations_on_refund_id", unique: true
    t.check_constraint "(state::text <> ALL (ARRAY['submitting'::character varying::text, 'unknown'::character varying::text])) OR refund_id IS NOT NULL", name: "repayment_operations_submitted_has_refund"
    t.check_constraint "amount_cents > 0", name: "repayment_operations_amount_positive"
    t.check_constraint "sequence > 0", name: "repayment_operations_sequence_positive"
    t.check_constraint "source::text = ANY (ARRAY['automatic'::character varying::text, 'admin_late_capture'::character varying::text, 'admin_order_refund'::character varying::text, 'fraud_warning'::character varying::text, 'evaluator'::character varying::text, 'queue_retry'::character varying::text, 'adoption'::character varying::text])", name: "repayment_operations_source_valid"
    t.check_constraint "state::text = ANY (ARRAY['reserved'::character varying::text, 'submitting'::character varying::text, 'unknown'::character varying::text, 'succeeded'::character varying::text, 'failed_terminal'::character varying::text])", name: "repayment_operations_state_valid"
    t.check_constraint "submission_count >= 0", name: "repayment_operations_submission_count_nonnegative"
  end

  create_table "roster_commit_run_items", force: :cascade do |t|
    t.bigint "roster_commit_run_id", null: false
    t.bigint "roster_import_row_id"
    t.bigint "event_id", null: false
    t.bigint "roster_participant_id"
    t.bigint "order_id"
    t.bigint "ticket_id"
    t.integer "row_number", null: false
    t.string "status", default: "pending", null: false
    t.string "reason_code"
    t.datetime "processed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["event_id"], name: "index_roster_commit_run_items_on_event_id"
    t.index ["order_id"], name: "index_roster_commit_run_items_on_order_id"
    t.index ["roster_commit_run_id", "row_number"], name: "index_roster_commit_run_items_on_run_and_row", unique: true
    t.index ["roster_commit_run_id", "status", "row_number"], name: "index_roster_commit_run_items_on_run_status_row"
    t.index ["roster_import_row_id"], name: "index_roster_commit_run_items_on_roster_import_row_id"
    t.index ["roster_participant_id"], name: "index_roster_commit_run_items_on_roster_participant_id"
    t.index ["ticket_id"], name: "index_roster_commit_run_items_on_ticket_id"
    t.check_constraint "row_number >= 1", name: "roster_commit_run_items_row_positive"
    t.check_constraint "status::text = ANY (ARRAY['pending'::character varying::text, 'issued'::character varying::text, 'already_issued'::character varying::text, 'skipped'::character varying::text, 'conflict'::character varying::text, 'failed'::character varying::text])", name: "roster_commit_run_items_status_valid"
  end

  create_table "roster_commit_runs", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "event_id", null: false
    t.bigint "roster_import_preview_id"
    t.bigint "roster_event_configuration_id", null: false
    t.bigint "inventory_allocation_id", null: false
    t.bigint "initiated_by_id", null: false
    t.string "idempotency_key_digest", limit: 64, null: false
    t.string "request_digest", limit: 64, null: false
    t.integer "preview_revision", null: false
    t.string "status", default: "queued", null: false
    t.string "lease_token", limit: 64
    t.bigint "lease_epoch", default: 0, null: false
    t.datetime "lease_expires_at"
    t.datetime "last_heartbeat_at"
    t.integer "total_eligible_rows", default: 0, null: false
    t.integer "processed_count", default: 0, null: false
    t.integer "issued_count", default: 0, null: false
    t.integer "already_issued_count", default: 0, null: false
    t.integer "skipped_count", default: 0, null: false
    t.integer "failed_count", default: 0, null: false
    t.integer "held_confirmation_count", default: 0, null: false
    t.integer "no_email_count", default: 0, null: false
    t.integer "last_processed_row_number", default: 0, null: false
    t.string "pause_reason"
    t.string "failure_code"
    t.string "failure_message"
    t.datetime "started_at"
    t.datetime "paused_at"
    t.datetime "completed_at"
    t.jsonb "metrics", default: {}, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["event_id", "idempotency_key_digest"], name: "index_roster_commit_runs_on_event_and_key", unique: true
    t.index ["event_id"], name: "index_roster_commit_runs_one_active_per_event", unique: true, where: "((status)::text = ANY (ARRAY[('queued'::character varying)::text, ('running'::character varying)::text, ('paused_stock'::character varying)::text, ('paused_operator'::character varying)::text]))"
    t.index ["initiated_by_id"], name: "index_roster_commit_runs_on_initiated_by_id"
    t.index ["inventory_allocation_id"], name: "index_roster_commit_runs_on_inventory_allocation_id"
    t.index ["organization_id"], name: "index_roster_commit_runs_on_organization_id"
    t.index ["roster_event_configuration_id"], name: "index_roster_commit_runs_on_roster_event_configuration_id"
    t.index ["roster_import_preview_id"], name: "index_roster_commit_runs_on_roster_import_preview_id"
    t.index ["status", "lease_expires_at"], name: "index_roster_commit_runs_recoverable", where: "((status)::text = ANY (ARRAY[('queued'::character varying)::text, ('running'::character varying)::text]))"
    t.check_constraint "char_length(idempotency_key_digest::text) = 64", name: "roster_commit_runs_key_digest_length"
    t.check_constraint "char_length(request_digest::text) = 64", name: "roster_commit_runs_request_digest_length"
    t.check_constraint "lease_epoch >= 0", name: "roster_commit_runs_lease_epoch_nonnegative"
    t.check_constraint "preview_revision >= 1", name: "roster_commit_runs_preview_revision_positive"
    t.check_constraint "status::text = ANY (ARRAY['queued'::character varying::text, 'running'::character varying::text, 'paused_stock'::character varying::text, 'paused_operator'::character varying::text, 'completed'::character varying::text, 'failed'::character varying::text, 'cancelled'::character varying::text, 'expired'::character varying::text])", name: "roster_commit_runs_status_valid"
    t.check_constraint "total_eligible_rows >= 0 AND processed_count >= 0 AND issued_count >= 0 AND already_issued_count >= 0 AND skipped_count >= 0 AND failed_count >= 0 AND held_confirmation_count >= 0 AND no_email_count >= 0 AND last_processed_row_number >= 0", name: "roster_commit_runs_counts_nonnegative"
  end

  create_table "roster_event_configurations", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "event_id", null: false
    t.bigint "ticket_type_id", null: false
    t.bigint "bulk_inventory_allocation_id", null: false
    t.bigint "late_inventory_allocation_id", null: false
    t.bigint "configured_by_id", null: false
    t.datetime "issuance_cutoff_at"
    t.datetime "paused_at"
    t.string "pause_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["bulk_inventory_allocation_id"], name: "index_roster_event_configs_on_bulk_allocation", unique: true
    t.index ["configured_by_id"], name: "index_roster_event_configurations_on_configured_by_id"
    t.index ["event_id"], name: "index_roster_event_configurations_on_event_id", unique: true
    t.index ["late_inventory_allocation_id"], name: "index_roster_event_configs_on_late_allocation", unique: true
    t.index ["organization_id"], name: "index_roster_event_configurations_on_organization_id"
    t.index ["ticket_type_id"], name: "index_roster_event_configurations_on_ticket_type_id", unique: true
    t.check_constraint "bulk_inventory_allocation_id <> late_inventory_allocation_id", name: "roster_event_configs_distinct_holds"
  end

  create_table "roster_import_previews", force: :cascade do |t|
    t.bigint "created_by_id", null: false
    t.bigint "organization_id", null: false
    t.bigint "event_id", null: false
    t.string "source_scope", null: false
    t.string "status", default: "previewed", null: false
    t.integer "revision", default: 1, null: false
    t.boolean "eligible_only_confirmed", default: false, null: false
    t.boolean "has_status_column", default: false, null: false
    t.string "name_mode", null: false
    t.string "name_order", default: "given_first", null: false
    t.integer "accepted_status_count", default: 0, null: false
    t.integer "total_rows", default: 0, null: false
    t.integer "ready_count", default: 0, null: false
    t.integer "repeated_count", default: 0, null: false
    t.integer "excluded_count", default: 0, null: false
    t.integer "review_count", default: 0, null: false
    t.integer "invalid_count", default: 0, null: false
    t.integer "no_email_count", default: 0, null: false
    t.datetime "expires_at", null: false
    t.datetime "roster_deadline_at", null: false
    t.datetime "staging_purged_at"
    t.datetime "invalidated_at"
    t.string "invalidation_reason"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.integer "already_issued_count", default: 0, null: false
    t.index ["created_by_id"], name: "index_roster_import_previews_on_created_by_id"
    t.index ["event_id", "created_at"], name: "index_roster_import_previews_on_event_id_and_created_at"
    t.index ["event_id"], name: "index_roster_import_previews_on_event_id"
    t.index ["expires_at"], name: "index_roster_import_previews_on_unpurged_expires_at", where: "(staging_purged_at IS NULL)"
    t.index ["organization_id"], name: "index_roster_import_previews_on_organization_id"
    t.index ["roster_deadline_at"], name: "index_roster_import_previews_on_roster_deadline_at"
    t.check_constraint "accepted_status_count >= 0", name: "roster_import_previews_accepted_status_count_nonnegative"
    t.check_constraint "already_issued_count >= 0", name: "roster_import_previews_already_issued_count_nonnegative"
    t.check_constraint "excluded_count >= 0", name: "roster_import_previews_excluded_count_nonnegative"
    t.check_constraint "expires_at > created_at", name: "roster_import_previews_expires_after_creation"
    t.check_constraint "invalid_count >= 0", name: "roster_import_previews_invalid_count_nonnegative"
    t.check_constraint "name_mode::text = ANY (ARRAY['full'::character varying::text, 'split'::character varying::text])", name: "roster_import_previews_name_mode_valid"
    t.check_constraint "name_order::text = ANY (ARRAY['given_first'::character varying::text, 'family_first'::character varying::text])", name: "roster_import_previews_name_order_valid"
    t.check_constraint "no_email_count >= 0", name: "roster_import_previews_no_email_count_nonnegative"
    t.check_constraint "ready_count >= 0", name: "roster_import_previews_ready_count_nonnegative"
    t.check_constraint "repeated_count >= 0", name: "roster_import_previews_repeated_count_nonnegative"
    t.check_constraint "review_count >= 0", name: "roster_import_previews_review_count_nonnegative"
    t.check_constraint "revision >= 1", name: "roster_import_previews_revision_positive"
    t.check_constraint "roster_deadline_at >= expires_at", name: "roster_import_previews_deadline_not_before_expiry"
    t.check_constraint "source_scope::text = ANY (ARRAY['gi'::character varying::text, 'no_gi'::character varying::text])", name: "roster_import_previews_source_scope_valid"
    t.check_constraint "status::text = ANY (ARRAY['previewed'::character varying::text, 'expired'::character varying::text, 'purged'::character varying::text, 'invalidated'::character varying::text])", name: "roster_import_previews_status_valid"
    t.check_constraint "total_rows >= 0", name: "roster_import_previews_total_rows_nonnegative"
  end

  create_table "roster_import_rows", force: :cascade do |t|
    t.bigint "roster_import_preview_id", null: false
    t.bigint "event_id", null: false
    t.integer "row_number", null: false
    t.string "outcome", null: false
    t.string "reason_code"
    t.text "display_name"
    t.text "email"
    t.string "email_choice", default: "none", null: false
    t.string "contact_hold_state", default: "unknown", null: false
    t.string "contact_hold_digest", limit: 64
    t.string "source_scope", null: false
    t.string "member_id_digest", limit: 64
    t.string "registration_number_digest", limit: 64
    t.integer "duplicate_of_row_number"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.text "academy"
    t.text "division"
    t.text "member_id_value"
    t.text "registration_number_value"
    t.bigint "matched_participant_id"
    t.index ["event_id", "member_id_digest"], name: "index_roster_import_rows_on_event_and_member_digest", where: "(member_id_digest IS NOT NULL)"
    t.index ["event_id", "source_scope", "registration_number_digest"], name: "index_roster_import_rows_on_event_source_and_reg_digest", where: "(registration_number_digest IS NOT NULL)"
    t.index ["roster_import_preview_id", "outcome"], name: "index_roster_import_rows_on_preview_and_outcome"
    t.index ["roster_import_preview_id", "row_number"], name: "index_roster_import_rows_on_preview_and_row_number", unique: true
    t.check_constraint "contact_hold_digest IS NULL OR char_length(contact_hold_digest::text) = 64", name: "roster_import_rows_contact_hold_digest_length"
    t.check_constraint "contact_hold_state::text = 'suppressed'::text AND contact_hold_digest IS NOT NULL AND email IS NULL OR contact_hold_state::text = 'absent'::text AND contact_hold_digest IS NULL AND email IS NULL OR contact_hold_state::text = 'present'::text AND contact_hold_digest IS NULL AND email IS NOT NULL OR contact_hold_state::text = 'unknown'::text AND contact_hold_digest IS NULL", name: "roster_import_rows_contact_hold_consistency"
    t.check_constraint "contact_hold_state::text = ANY (ARRAY['unknown'::character varying::text, 'absent'::character varying::text, 'present'::character varying::text, 'suppressed'::character varying::text])", name: "roster_import_rows_contact_hold_state_valid"
    t.check_constraint "duplicate_of_row_number IS NULL OR duplicate_of_row_number >= 1", name: "roster_import_rows_duplicate_row_positive"
    t.check_constraint "email_choice::text = ANY (ARRAY['use_email'::character varying::text, 'issue_without_email'::character varying::text, 'needs_resolution'::character varying::text, 'none'::character varying::text])", name: "roster_import_rows_email_choice_valid"
    t.check_constraint "member_id_digest IS NULL OR char_length(member_id_digest::text) = 64", name: "roster_import_rows_member_digest_length"
    t.check_constraint "outcome::text = ANY (ARRAY['ready'::character varying::text, 'repeated'::character varying::text, 'already_issued'::character varying::text, 'excluded'::character varying::text, 'review'::character varying::text, 'invalid'::character varying::text])", name: "roster_import_rows_outcome_valid_v2"
    t.check_constraint "registration_number_digest IS NULL OR char_length(registration_number_digest::text) = 64", name: "roster_import_rows_reg_digest_length"
    t.check_constraint "row_number >= 1", name: "roster_import_rows_row_number_positive"
    t.check_constraint "source_scope::text = ANY (ARRAY['gi'::character varying::text, 'no_gi'::character varying::text])", name: "roster_import_rows_source_scope_valid"
  end

  create_table "roster_manual_requests", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "event_id", null: false
    t.bigint "roster_event_configuration_id", null: false
    t.bigint "inventory_allocation_id", null: false
    t.bigint "requested_by_id", null: false
    t.bigint "roster_participant_id"
    t.bigint "order_id"
    t.bigint "ticket_id"
    t.string "channel", null: false
    t.string "idempotency_key_digest", limit: 64, null: false
    t.string "request_digest", limit: 64, null: false
    t.string "status", default: "pending", null: false
    t.string "lease_token", limit: 64
    t.datetime "lease_expires_at"
    t.string "failure_code"
    t.string "failure_message"
    t.datetime "erased_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["event_id", "idempotency_key_digest"], name: "index_roster_manual_requests_on_event_and_key", unique: true
    t.index ["inventory_allocation_id"], name: "index_roster_manual_requests_on_inventory_allocation_id"
    t.index ["order_id"], name: "index_roster_manual_requests_on_order_id"
    t.index ["organization_id"], name: "index_roster_manual_requests_on_organization_id"
    t.index ["requested_by_id"], name: "index_roster_manual_requests_on_requested_by_id"
    t.index ["roster_event_configuration_id"], name: "index_roster_manual_requests_on_roster_event_configuration_id"
    t.index ["roster_participant_id"], name: "index_roster_manual_requests_on_roster_participant_id"
    t.index ["ticket_id"], name: "index_roster_manual_requests_on_ticket_id"
    t.check_constraint "channel::text = ANY (ARRAY['pre_event'::character varying::text, 'door'::character varying::text])", name: "roster_manual_requests_channel_valid"
    t.check_constraint "char_length(idempotency_key_digest::text) = 64", name: "roster_manual_requests_key_digest_length"
    t.check_constraint "char_length(request_digest::text) = 64", name: "roster_manual_requests_request_digest_length"
    t.check_constraint "status::text = ANY (ARRAY['pending'::character varying::text, 'issued'::character varying::text, 'already_issued'::character varying::text, 'failed'::character varying::text, 'erased'::character varying::text])", name: "roster_manual_requests_status_valid"
  end

  create_table "roster_participant_aliases", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "event_id", null: false
    t.bigint "roster_participant_id", null: false
    t.string "alias_kind", null: false
    t.string "source_scope"
    t.string "alias_digest", limit: 64, null: false
    t.boolean "active", default: true, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["event_id", "alias_digest"], name: "index_roster_aliases_unique_member_id", unique: true, where: "(((alias_kind)::text = 'member_id'::text) AND (active = true))"
    t.index ["event_id", "source_scope", "alias_digest"], name: "index_roster_aliases_unique_reg_number", unique: true, where: "(((alias_kind)::text = 'registration_number'::text) AND (active = true))"
    t.index ["organization_id"], name: "index_roster_participant_aliases_on_organization_id"
    t.index ["roster_participant_id", "source_scope"], name: "index_roster_aliases_one_reg_per_participant_scope", unique: true, where: "(((alias_kind)::text = 'registration_number'::text) AND (active = true))"
    t.index ["roster_participant_id"], name: "index_roster_aliases_one_member_per_participant", unique: true, where: "(((alias_kind)::text = 'member_id'::text) AND (active = true))"
    t.check_constraint "alias_kind::text = 'member_id'::text AND source_scope IS NULL OR alias_kind::text = 'registration_number'::text AND (source_scope::text = ANY (ARRAY['gi'::character varying::text, 'no_gi'::character varying::text]))", name: "roster_participant_aliases_scope_consistent"
    t.check_constraint "alias_kind::text = ANY (ARRAY['member_id'::character varying::text, 'registration_number'::character varying::text])", name: "roster_participant_aliases_kind_valid"
    t.check_constraint "char_length(alias_digest::text) = 64", name: "roster_participant_aliases_digest_length"
  end

  create_table "roster_participant_tickets", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "event_id", null: false
    t.bigint "roster_participant_id"
    t.bigint "order_id", null: false
    t.bigint "ticket_id", null: false
    t.bigint "inventory_allocation_id", null: false
    t.bigint "roster_commit_run_id"
    t.bigint "roster_manual_request_id"
    t.string "issuance_kind", null: false
    t.string "email_intent", null: false
    t.string "confirmation_state", default: "held", null: false
    t.string "status", default: "active", null: false
    t.datetime "voided_at"
    t.datetime "erased_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "confirmation_released_at"
    t.bigint "confirmation_released_by_id"
    t.string "confirmation_release_reference", limit: 128
    t.bigint "active_message_delivery_id"
    t.datetime "last_corrected_at"
    t.bigint "last_corrected_by_id"
    t.string "last_correction_reference", limit: 128
    t.index ["active_message_delivery_id"], name: "index_roster_participant_tickets_on_active_message_delivery_id", where: "(active_message_delivery_id IS NOT NULL)"
    t.index ["event_id", "confirmation_state"], name: "index_roster_participant_tickets_on_event_and_conf_state"
    t.index ["event_id"], name: "index_roster_participant_tickets_on_event_id"
    t.index ["inventory_allocation_id"], name: "index_roster_participant_tickets_on_inventory_allocation_id"
    t.index ["order_id"], name: "index_roster_participant_tickets_on_order_id", unique: true
    t.index ["organization_id"], name: "index_roster_participant_tickets_on_organization_id"
    t.index ["roster_commit_run_id"], name: "index_roster_participant_tickets_on_roster_commit_run_id"
    t.index ["roster_manual_request_id"], name: "index_roster_participant_tickets_on_roster_manual_request_id"
    t.index ["roster_participant_id"], name: "index_roster_participant_tickets_one_active_per_participant", unique: true, where: "((roster_participant_id IS NOT NULL) AND ((status)::text = 'active'::text))"
    t.index ["ticket_id"], name: "index_roster_participant_tickets_on_ticket_id", unique: true
    t.check_constraint "confirmation_state::text = ANY (ARRAY['held'::character varying::text, 'no_email'::character varying::text, 'released'::character varying::text, 'erased'::character varying::text])", name: "roster_participant_tickets_confirmation_state_valid"
    t.check_constraint "email_intent::text = ANY (ARRAY['held'::character varying::text, 'no_email'::character varying::text])", name: "roster_participant_tickets_email_intent_valid"
    t.check_constraint "issuance_kind::text = ANY (ARRAY['bulk_import'::character varying::text, 'manual_pre_event'::character varying::text, 'manual_door'::character varying::text])", name: "roster_participant_tickets_issuance_kind_valid"
    t.check_constraint "status::text = ANY (ARRAY['active'::character varying::text, 'voided'::character varying::text, 'erased'::character varying::text])", name: "roster_participant_tickets_status_valid"
  end

  create_table "roster_participants", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "event_id", null: false
    t.bigint "active_order_id"
    t.bigint "active_ticket_id"
    t.bigint "erased_by_privacy_request_id"
    t.text "display_name"
    t.text "academy"
    t.text "division"
    t.text "asjjf_member_id"
    t.text "asjjf_gi_registration_number"
    t.text "asjjf_no_gi_registration_number"
    t.text "contact_email"
    t.string "contact_hold_state", default: "absent", null: false
    t.string "contact_hold_digest", limit: 64
    t.string "email_delivery_intent", default: "held", null: false
    t.string "issuance_status", default: "issued", null: false
    t.string "source_channel", null: false
    t.datetime "admitted_at"
    t.datetime "erased_at"
    t.datetime "retention_anonymized_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["active_order_id"], name: "index_roster_participants_on_active_order_unique", unique: true, where: "(active_order_id IS NOT NULL)"
    t.index ["active_ticket_id"], name: "index_roster_participants_on_active_ticket_unique", unique: true, where: "(active_ticket_id IS NOT NULL)"
    t.index ["created_at"], name: "index_roster_participants_on_retention_unarchived", where: "(retention_anonymized_at IS NULL)"
    t.index ["event_id", "issuance_status"], name: "index_roster_participants_on_event_and_status"
    t.index ["event_id"], name: "index_roster_participants_on_event_id"
    t.index ["organization_id"], name: "index_roster_participants_on_organization_id"
    t.check_constraint "contact_hold_digest IS NULL OR char_length(contact_hold_digest::text) = 64", name: "roster_participants_contact_hold_digest_length"
    t.check_constraint "contact_hold_state::text = ANY (ARRAY['unknown'::character varying::text, 'absent'::character varying::text, 'present'::character varying::text, 'suppressed'::character varying::text])", name: "roster_participants_contact_hold_state_valid"
    t.check_constraint "email_delivery_intent::text = ANY (ARRAY['held'::character varying::text, 'no_email'::character varying::text, 'erased'::character varying::text])", name: "roster_participants_email_delivery_intent_valid"
    t.check_constraint "issuance_status::text = ANY (ARRAY['issued'::character varying::text, 'voided'::character varying::text, 'erased'::character varying::text])", name: "roster_participants_issuance_status_valid"
    t.check_constraint "source_channel::text = ANY (ARRAY['bulk_import'::character varying::text, 'manual_pre_event'::character varying::text, 'manual_door'::character varying::text])", name: "roster_participants_source_channel_valid"
  end

  create_table "runtime_alert_states", primary_key: "signal", id: :string, force: :cascade do |t|
    t.integer "last_count", default: 0, null: false
    t.datetime "last_alerted_at"
    t.datetime "updated_at", null: false
    t.datetime "incident_opened_at"
  end

  create_table "runtime_executions", id: false, force: :cascade do |t|
    t.string "task_key", null: false
    t.string "application_revision", null: false
    t.datetime "last_succeeded_at", null: false
    t.index ["task_key", "application_revision"], name: "index_runtime_executions_on_task_key_and_application_revision", unique: true
  end

  create_table "runtime_throttle_buckets", id: false, force: :cascade do |t|
    t.string "key_hash", limit: 64, null: false
    t.bigint "value", default: 0, null: false
    t.datetime "expires_at", null: false
    t.index ["expires_at"], name: "index_runtime_throttle_buckets_on_expires_at"
    t.index ["key_hash"], name: "index_runtime_throttle_buckets_on_key_hash", unique: true
  end

  create_table "scanner_devices", force: :cascade do |t|
    t.datetime "authorization_expires_at", null: false
    t.datetime "authorization_started_at"
    t.datetime "created_at", null: false
    t.bigint "event_id", null: false
    t.string "identifier", null: false
    t.string "last_manifest_digest"
    t.integer "last_manifest_version", default: 0, null: false
    t.datetime "last_seen_at"
    t.integer "last_sequence", default: 0, null: false
    t.datetime "last_synced_at"
    t.datetime "manifest_downloaded_at"
    t.jsonb "metadata", default: {}, null: false
    t.string "name", null: false
    t.bigint "organization_id", null: false
    t.datetime "revoked_at"
    t.integer "status", default: 0, null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id", null: false
    t.index ["event_id", "identifier"], name: "index_scanner_devices_on_event_id_and_identifier", unique: true
    t.index ["event_id", "status"], name: "index_scanner_devices_on_event_id_and_status"
    t.index ["event_id"], name: "index_scanner_devices_on_event_id"
    t.index ["organization_id"], name: "index_scanner_devices_on_organization_id"
    t.index ["user_id"], name: "index_scanner_devices_on_user_id"
    t.check_constraint "last_manifest_version >= 0", name: "scanner_devices_manifest_version_nonnegative"
    t.check_constraint "last_sequence >= 0", name: "scanner_devices_sequence_nonnegative"
    t.check_constraint "status = ANY (ARRAY[0, 1])", name: "scanner_devices_status_valid"
  end

  create_table "seat_audit_events", force: :cascade do |t|
    t.string "action", null: false
    t.bigint "actor_user_id"
    t.datetime "created_at", null: false
    t.bigint "event_id", null: false
    t.bigint "event_seat_id"
    t.jsonb "metadata", default: {}, null: false
    t.datetime "occurred_at", null: false
    t.bigint "seat_hold_session_id"
    t.bigint "ticket_id"
    t.datetime "updated_at", null: false
    t.index ["actor_user_id"], name: "index_seat_audit_events_on_actor_user_id"
    t.index ["event_id", "occurred_at"], name: "index_seat_audit_events_on_event_id_and_occurred_at"
    t.index ["event_id"], name: "index_seat_audit_events_on_event_id"
    t.index ["event_seat_id"], name: "index_seat_audit_events_on_event_seat_id"
    t.index ["seat_hold_session_id"], name: "index_seat_audit_events_on_seat_hold_session_id"
    t.index ["ticket_id"], name: "index_seat_audit_events_on_ticket_id"
  end

  create_table "seat_hold_sessions", force: :cascade do |t|
    t.boolean "accessibility_attested", default: false, null: false
    t.datetime "claimed_at"
    t.datetime "consumed_at"
    t.datetime "created_at", null: false
    t.bigint "event_seating_configuration_id", null: false
    t.datetime "expires_at", null: false
    t.bigint "order_id"
    t.datetime "released_at"
    t.string "source", default: "online", null: false
    t.integer "status", default: 0, null: false
    t.string "token_digest", null: false
    t.datetime "updated_at", null: false
    t.bigint "user_id"
    t.index ["event_seating_configuration_id"], name: "index_seat_hold_sessions_on_configuration_id"
    t.index ["order_id"], name: "index_seat_hold_sessions_on_order_id", unique: true
    t.index ["status", "expires_at"], name: "index_seat_hold_sessions_on_status_and_expires_at"
    t.index ["token_digest"], name: "index_seat_hold_sessions_on_token_digest", unique: true
    t.index ["user_id"], name: "index_seat_hold_sessions_on_user_id"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2, 3, 4])", name: "seat_hold_sessions_status_valid"
  end

  create_table "seat_holds", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.bigint "event_seat_id", null: false
    t.bigint "order_item_id"
    t.bigint "pricing_tier_id"
    t.string "release_reason"
    t.datetime "released_at"
    t.bigint "seat_hold_session_id", null: false
    t.integer "status", default: 0, null: false
    t.integer "unit_price_cents", null: false
    t.datetime "updated_at", null: false
    t.index ["event_seat_id"], name: "index_seat_holds_on_event_seat_id"
    t.index ["event_seat_id"], name: "index_seat_holds_one_blocking_per_event_seat", unique: true, where: "(status = ANY (ARRAY[0, 1]))"
    t.index ["order_item_id"], name: "index_seat_holds_on_order_item_id"
    t.index ["pricing_tier_id"], name: "index_seat_holds_on_pricing_tier_id"
    t.index ["seat_hold_session_id", "event_seat_id"], name: "index_seat_holds_on_session_and_event_seat", unique: true
    t.index ["seat_hold_session_id"], name: "index_seat_holds_on_seat_hold_session_id"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2, 3, 4])", name: "seat_holds_status_valid"
    t.check_constraint "unit_price_cents >= 0", name: "seat_holds_price_nonnegative"
  end

  create_table "seating_price_zones", force: :cascade do |t|
    t.string "code", null: false
    t.string "color", default: "#2563EB", null: false
    t.datetime "created_at", null: false
    t.string "name", null: false
    t.integer "position", default: 0, null: false
    t.datetime "updated_at", null: false
    t.bigint "venue_layout_id", null: false
    t.index ["venue_layout_id", "code"], name: "index_seating_price_zones_on_venue_layout_id_and_code", unique: true
    t.index ["venue_layout_id"], name: "index_seating_price_zones_on_venue_layout_id"
  end

  create_table "seating_rows", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "label", null: false
    t.integer "position", default: 0, null: false
    t.bigint "seating_section_id", null: false
    t.datetime "updated_at", null: false
    t.index ["seating_section_id", "label"], name: "index_seating_rows_on_seating_section_id_and_label", unique: true
    t.index ["seating_section_id"], name: "index_seating_rows_on_seating_section_id"
  end

  create_table "seating_sections", force: :cascade do |t|
    t.string "code", null: false
    t.datetime "created_at", null: false
    t.string "name", null: false
    t.integer "position", default: 0, null: false
    t.datetime "updated_at", null: false
    t.bigint "venue_layout_id", null: false
    t.index ["venue_layout_id", "code"], name: "index_seating_sections_on_venue_layout_id_and_code", unique: true
    t.index ["venue_layout_id"], name: "index_seating_sections_on_venue_layout_id"
  end

  create_table "settlement_items", force: :cascade do |t|
    t.integer "amount_cents", null: false
    t.datetime "created_at", null: false
    t.string "currency", default: "usd", null: false
    t.string "description", null: false
    t.string "kind", null: false
    t.jsonb "metadata", default: {}, null: false
    t.datetime "occurred_at", null: false
    t.bigint "settlement_id", null: false
    t.bigint "source_id"
    t.string "source_type"
    t.datetime "updated_at", null: false
    t.index ["settlement_id", "kind", "source_type", "source_id"], name: "idx_settlement_items_unique_source", unique: true, where: "(source_id IS NOT NULL)"
    t.index ["settlement_id"], name: "index_settlement_items_on_settlement_id"
    t.index ["source_type", "source_id"], name: "index_settlement_items_on_source_type_and_source_id"
    t.check_constraint "char_length(currency::text) = 3", name: "settlement_items_currency_length"
  end

  create_table "settlements", force: :cascade do |t|
    t.integer "adjustment_cents", default: 0, null: false
    t.datetime "calculated_at", null: false
    t.datetime "created_at", null: false
    t.string "currency", default: "usd", null: false
    t.integer "discount_cents", default: 0, null: false
    t.bigint "event_id", null: false
    t.datetime "finalized_at"
    t.integer "gross_cents", default: 0, null: false
    t.integer "negative_balance_cents", default: 0, null: false
    t.integer "net_cents", default: 0, null: false
    t.bigint "organization_id", null: false
    t.integer "organizer_proceeds_cents", default: 0, null: false
    t.integer "paid_cents", default: 0, null: false
    t.integer "payable_cents", default: 0, null: false
    t.integer "platform_fee_cents", default: 0, null: false
    t.integer "processing_fee_cents", default: 0, null: false
    t.integer "refund_cents", default: 0, null: false
    t.integer "reserve_cents", default: 0, null: false
    t.string "source_digest", null: false
    t.integer "status", default: 0, null: false
    t.datetime "updated_at", null: false
    t.integer "version", null: false
    t.integer "platform_processing_fee_cents", default: 0, null: false
    t.index ["event_id", "source_digest"], name: "index_settlements_on_event_id_and_source_digest", unique: true
    t.index ["event_id", "version"], name: "index_settlements_on_event_id_and_version", unique: true
    t.index ["event_id"], name: "index_settlements_on_event_id"
    t.index ["organization_id"], name: "index_settlements_on_organization_id"
    t.check_constraint "char_length(currency::text) = 3", name: "settlements_currency_length"
    t.check_constraint "discount_cents >= 0", name: "settlements_discount_nonnegative"
    t.check_constraint "gross_cents >= 0", name: "settlements_gross_nonnegative"
    t.check_constraint "negative_balance_cents >= 0", name: "settlements_negative_balance_nonnegative"
    t.check_constraint "net_cents >= 0", name: "settlements_net_nonnegative"
    t.check_constraint "organizer_proceeds_cents >= 0", name: "settlements_organizer_proceeds_nonnegative"
    t.check_constraint "paid_cents >= 0", name: "settlements_paid_nonnegative"
    t.check_constraint "payable_cents >= 0", name: "settlements_payable_nonnegative"
    t.check_constraint "platform_fee_cents >= 0", name: "settlements_platform_fee_nonnegative"
    t.check_constraint "platform_processing_fee_cents >= 0", name: "settlements_platform_processing_fee_nonnegative"
    t.check_constraint "processing_fee_cents >= 0", name: "settlements_processing_fee_nonnegative"
    t.check_constraint "refund_cents >= 0", name: "settlements_refund_nonnegative"
    t.check_constraint "reserve_cents >= 0", name: "settlements_reserve_nonnegative"
    t.check_constraint "status = ANY (ARRAY[0, 1])", name: "settlements_status_valid"
    t.check_constraint "version > 0", name: "settlements_version_positive"
  end

  create_table "site_settings", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "payment_mode", default: "simulate", null: false
    t.string "platform_email"
    t.string "platform_name", default: "HåfaPass"
    t.string "platform_phone"
    t.integer "service_fee_flat_cents", default: 100
    t.decimal "service_fee_percent", precision: 5, scale: 2, default: "5.0"
    t.integer "singleton_guard", default: 0, null: false
    t.datetime "updated_at", null: false
    t.string "processing_fee_bearer", default: "platform", null: false
    t.string "payout_schedule_text", default: "within 3 business days after your event", null: false
    t.text "business_mailing_address"
    t.boolean "retention_purge_enabled", default: false, null: false
    t.integer "fee_notice_days", default: 30, null: false
    t.string "backup_withholding_mode", default: "block", null: false
    t.integer "backup_withholding_rate_bps", default: 2400, null: false
    t.jsonb "tax_reporting_thresholds", default: {"1099-k"=>2000000, "1099-nec"=>200000, "1099-misc"=>200000}, null: false
    t.datetime "scan_access_tracking_started_at"
    t.index ["singleton_guard"], name: "index_site_settings_on_singleton_guard", unique: true
    t.check_constraint "backup_withholding_mode::text = ANY (ARRAY['block'::character varying::text, 'withhold'::character varying::text])", name: "site_settings_backup_withholding_mode_valid"
    t.check_constraint "processing_fee_bearer::text = ANY (ARRAY['platform'::character varying::text, 'organizer'::character varying::text])", name: "site_settings_processing_fee_bearer_valid"
  end

  create_table "solid_queue_batch_executions", force: :cascade do |t|
    t.bigint "job_id", null: false
    t.bigint "batch_id", null: false
    t.datetime "created_at", null: false
    t.index ["batch_id"], name: "index_solid_queue_batch_executions_on_batch_id"
    t.index ["job_id"], name: "index_solid_queue_batch_executions_on_job_id", unique: true
  end

  create_table "solid_queue_batches", force: :cascade do |t|
    t.string "active_job_batch_id"
    t.string "description"
    t.text "on_finish"
    t.text "on_success"
    t.text "on_failure"
    t.text "metadata"
    t.integer "total_jobs", default: 0, null: false
    t.integer "completed_jobs", default: 0, null: false
    t.integer "failed_jobs", default: 0, null: false
    t.datetime "enqueued_at"
    t.datetime "finished_at"
    t.datetime "failed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["active_job_batch_id"], name: "index_solid_queue_batches_on_active_job_batch_id", unique: true
    t.index ["finished_at"], name: "index_solid_queue_batches_on_finished_at"
  end

  create_table "solid_queue_blocked_executions", force: :cascade do |t|
    t.bigint "job_id", null: false
    t.string "queue_name", null: false
    t.integer "priority", default: 0, null: false
    t.string "concurrency_key", null: false
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.index ["concurrency_key", "priority", "job_id"], name: "index_solid_queue_blocked_executions_for_release"
    t.index ["expires_at", "concurrency_key"], name: "index_solid_queue_blocked_executions_for_maintenance"
    t.index ["job_id"], name: "index_solid_queue_blocked_executions_on_job_id", unique: true
  end

  create_table "solid_queue_claimed_executions", force: :cascade do |t|
    t.bigint "job_id", null: false
    t.bigint "process_id"
    t.datetime "created_at", null: false
    t.index ["job_id"], name: "index_solid_queue_claimed_executions_on_job_id", unique: true
    t.index ["process_id", "job_id"], name: "index_solid_queue_claimed_executions_on_process_id_and_job_id"
  end

  create_table "solid_queue_failed_executions", force: :cascade do |t|
    t.bigint "job_id", null: false
    t.text "error"
    t.datetime "created_at", null: false
    t.index ["job_id"], name: "index_solid_queue_failed_executions_on_job_id", unique: true
  end

  create_table "solid_queue_jobs", force: :cascade do |t|
    t.string "queue_name", null: false
    t.string "class_name", null: false
    t.text "arguments"
    t.integer "priority", default: 0, null: false
    t.string "active_job_id"
    t.datetime "scheduled_at"
    t.datetime "finished_at"
    t.string "concurrency_key"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.bigint "batch_id"
    t.index ["active_job_id"], name: "index_solid_queue_jobs_on_active_job_id"
    t.index ["batch_id"], name: "index_solid_queue_jobs_on_batch_id"
    t.index ["class_name"], name: "index_solid_queue_jobs_on_class_name"
    t.index ["finished_at"], name: "index_solid_queue_jobs_on_finished_at"
    t.index ["queue_name", "finished_at"], name: "index_solid_queue_jobs_for_filtering"
    t.index ["scheduled_at", "finished_at"], name: "index_solid_queue_jobs_for_alerting"
  end

  create_table "solid_queue_pauses", force: :cascade do |t|
    t.string "queue_name", null: false
    t.datetime "created_at", null: false
    t.index ["queue_name"], name: "index_solid_queue_pauses_on_queue_name", unique: true
  end

  create_table "solid_queue_processes", force: :cascade do |t|
    t.string "kind", null: false
    t.datetime "last_heartbeat_at", null: false
    t.bigint "supervisor_id"
    t.integer "pid", null: false
    t.string "hostname"
    t.text "metadata"
    t.datetime "created_at", null: false
    t.string "name", null: false
    t.index ["last_heartbeat_at"], name: "index_solid_queue_processes_on_last_heartbeat_at"
    t.index ["name", "supervisor_id"], name: "index_solid_queue_processes_on_name_and_supervisor_id", unique: true
    t.index ["supervisor_id"], name: "index_solid_queue_processes_on_supervisor_id"
  end

  create_table "solid_queue_ready_executions", force: :cascade do |t|
    t.bigint "job_id", null: false
    t.string "queue_name", null: false
    t.integer "priority", default: 0, null: false
    t.datetime "created_at", null: false
    t.index ["job_id"], name: "index_solid_queue_ready_executions_on_job_id", unique: true
    t.index ["priority", "job_id"], name: "index_solid_queue_poll_all"
    t.index ["queue_name", "priority", "job_id"], name: "index_solid_queue_poll_by_queue"
  end

  create_table "solid_queue_recurring_executions", force: :cascade do |t|
    t.bigint "job_id", null: false
    t.string "task_key", null: false
    t.datetime "run_at", null: false
    t.datetime "created_at", null: false
    t.index ["job_id"], name: "index_solid_queue_recurring_executions_on_job_id", unique: true
    t.index ["task_key", "run_at"], name: "index_solid_queue_recurring_executions_on_task_key_and_run_at", unique: true
  end

  create_table "solid_queue_recurring_tasks", force: :cascade do |t|
    t.string "key", null: false
    t.string "schedule", null: false
    t.string "command", limit: 2048
    t.string "class_name"
    t.text "arguments"
    t.string "queue_name"
    t.integer "priority", default: 0
    t.boolean "static", default: true, null: false
    t.text "description"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["key"], name: "index_solid_queue_recurring_tasks_on_key", unique: true
    t.index ["static"], name: "index_solid_queue_recurring_tasks_on_static"
  end

  create_table "solid_queue_scheduled_executions", force: :cascade do |t|
    t.bigint "job_id", null: false
    t.string "queue_name", null: false
    t.integer "priority", default: 0, null: false
    t.datetime "scheduled_at", null: false
    t.datetime "created_at", null: false
    t.index ["job_id"], name: "index_solid_queue_scheduled_executions_on_job_id", unique: true
    t.index ["scheduled_at", "priority", "job_id"], name: "index_solid_queue_dispatch_all"
  end

  create_table "solid_queue_semaphores", force: :cascade do |t|
    t.string "key", null: false
    t.integer "value", default: 1, null: false
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["expires_at"], name: "index_solid_queue_semaphores_on_expires_at"
    t.index ["key", "value"], name: "index_solid_queue_semaphores_on_key_and_value"
    t.index ["key"], name: "index_solid_queue_semaphores_on_key", unique: true
  end

  create_table "sponsor_claim_links", force: :cascade do |t|
    t.bigint "sponsor_package_id", null: false
    t.string "token_digest", limit: 64, null: false
    t.string "token_salt", limit: 64, null: false
    t.integer "secret_version", null: false
    t.integer "generation", null: false
    t.datetime "expires_at", null: false
    t.datetime "revoked_at"
    t.bigint "created_by_user_id"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["created_by_user_id"], name: "index_sponsor_claim_links_on_created_by_user_id"
    t.index ["sponsor_package_id"], name: "index_sponsor_claim_links_active_per_package", unique: true, where: "(revoked_at IS NULL)"
    t.index ["token_digest"], name: "index_sponsor_claim_links_on_token_digest", unique: true
    t.check_constraint "generation > 0", name: "sponsor_claim_links_positive_generation"
    t.check_constraint "secret_version > 0", name: "sponsor_claim_links_positive_secret_version"
  end

  create_table "sponsor_claims", force: :cascade do |t|
    t.bigint "sponsor_package_id", null: false
    t.bigint "sponsor_claim_link_id", null: false
    t.string "claim_key_digest", limit: 64, null: false
    t.string "request_digest", limit: 64, null: false
    t.integer "status", default: 0, null: false
    t.string "lease_owner_digest", limit: 64
    t.datetime "lease_expires_at"
    t.integer "recipient_count", default: 0, null: false
    t.jsonb "blind_receipt"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["sponsor_package_id", "claim_key_digest"], name: "index_sponsor_claims_unique_package_key", unique: true
    t.check_constraint "(lease_owner_digest IS NULL) = (lease_expires_at IS NULL)", name: "sponsor_claims_lease_consistency"
    t.check_constraint "recipient_count >= 0", name: "sponsor_claims_nonneg_count"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2])", name: "sponsor_claims_valid_status"
  end

  create_table "sponsor_comp_corrections", force: :cascade do |t|
    t.bigint "sponsor_package_id", null: false
    t.bigint "inventory_allocation_id", null: false
    t.bigint "old_ticket_id", null: false
    t.bigint "replacement_ticket_id", null: false
    t.bigint "actor_id", null: false
    t.string "request_key_digest", limit: 64, null: false
    t.string "request_digest", limit: 64, null: false
    t.integer "old_face_value_cents"
    t.integer "replacement_face_value_cents"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["actor_id"], name: "index_sponsor_comp_corrections_on_actor_id"
    t.index ["inventory_allocation_id"], name: "index_sponsor_comp_corrections_on_inventory_allocation_id"
    t.index ["old_ticket_id"], name: "index_sponsor_comp_corrections_unique_old_ticket", unique: true
    t.index ["replacement_ticket_id"], name: "index_sponsor_comp_corrections_on_replacement_ticket_id"
    t.index ["sponsor_package_id", "request_key_digest"], name: "index_sponsor_comp_corrections_unique_package_key", unique: true
    t.index ["sponsor_package_id"], name: "index_sponsor_comp_corrections_on_sponsor_package_id"
  end

  create_table "sponsor_package_lines", force: :cascade do |t|
    t.bigint "sponsor_package_id", null: false
    t.bigint "event_id", null: false
    t.bigint "ticket_type_id", null: false
    t.bigint "inventory_allocation_id", null: false
    t.integer "per_type_cap"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["event_id"], name: "index_sponsor_package_lines_on_event_id"
    t.index ["inventory_allocation_id"], name: "index_sponsor_package_lines_on_inventory_allocation_id", unique: true
    t.index ["sponsor_package_id", "ticket_type_id"], name: "idx_on_sponsor_package_id_ticket_type_id_d640074b97", unique: true
    t.check_constraint "per_type_cap > 0", name: "sponsor_package_lines_positive_type_cap"
  end

  create_table "sponsor_packages", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.bigint "sponsor_id", null: false
    t.bigint "event_id"
    t.bigint "event_series_id"
    t.string "name", limit: 160, null: false
    t.integer "state", default: 0, null: false
    t.datetime "claim_deadline_at", null: false
    t.integer "per_claim_cap"
    t.datetime "closed_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.datetime "reminder_24h_sent_at"
    t.index ["claim_deadline_at"], name: "index_sponsor_packages_on_reminder_due", where: "((state = 1) AND (reminder_24h_sent_at IS NULL))"
    t.index ["event_id"], name: "index_sponsor_packages_on_event_id", where: "(event_id IS NOT NULL)"
    t.index ["event_series_id"], name: "index_sponsor_packages_on_event_series_id", where: "(event_series_id IS NOT NULL)"
    t.index ["organization_id", "state"], name: "index_sponsor_packages_on_organization_id_and_state"
    t.index ["sponsor_id"], name: "index_sponsor_packages_on_sponsor_id"
    t.check_constraint "num_nonnulls(event_id, event_series_id) = 1", name: "sponsor_packages_one_selling_scope"
    t.check_constraint "per_claim_cap > 0", name: "sponsor_packages_positive_claim_cap"
    t.check_constraint "state = ANY (ARRAY[0, 1, 2])", name: "sponsor_packages_valid_state"
  end

  create_table "sponsors", force: :cascade do |t|
    t.bigint "organization_id", null: false
    t.string "name", limit: 160, null: false
    t.string "contact_name", limit: 160
    t.string "contact_email", limit: 255
    t.string "contact_phone", limit: 40
    t.string "tier", limit: 80
    t.string "agreement_reference", limit: 160
    t.datetime "archived_at"
    t.datetime "retention_anonymized_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index "organization_id, lower((name)::text)", name: "index_sponsors_on_org_and_lower_name"
    t.index ["organization_id"], name: "index_sponsors_on_organization_id"
  end

  create_table "stripe_fee_evidences", force: :cascade do |t|
    t.bigint "payment_id", null: false
    t.bigint "fee_component_id"
    t.string "status", default: "pending", null: false
    t.string "context_digest", null: false
    t.string "provider_charge_id"
    t.string "provider_balance_transaction_id"
    t.string "evidence_digest"
    t.integer "amount_cents"
    t.integer "fee_cents"
    t.integer "net_cents"
    t.string "currency"
    t.string "balance_status"
    t.jsonb "fee_details", default: [], null: false
    t.integer "attempts", default: 0, null: false
    t.string "last_error_code"
    t.datetime "next_attempt_at"
    t.datetime "verified_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["context_digest", "provider_balance_transaction_id"], name: "idx_stripe_fee_provider_identity", unique: true, where: "(provider_balance_transaction_id IS NOT NULL)"
    t.index ["fee_component_id"], name: "index_stripe_fee_evidences_on_fee_component_id", unique: true
    t.index ["payment_id"], name: "index_stripe_fee_evidences_on_payment_id", unique: true
    t.check_constraint "status::text = ANY (ARRAY['pending'::character varying::text, 'verified'::character varying::text, 'review_required'::character varying::text])", name: "stripe_fee_evidence_status"
  end

  create_table "support_notes", force: :cascade do |t|
    t.bigint "author_user_id", null: false
    t.text "body", null: false
    t.datetime "created_at", null: false
    t.bigint "event_id"
    t.bigint "order_id"
    t.bigint "ticket_id"
    t.datetime "updated_at", null: false
    t.datetime "retention_anonymized_at"
    t.index ["author_user_id"], name: "index_support_notes_on_author_user_id"
    t.index ["event_id", "created_at"], name: "index_support_notes_on_event_id_and_created_at"
    t.index ["event_id"], name: "index_support_notes_on_event_id"
    t.index ["order_id", "created_at"], name: "index_support_notes_on_order_id_and_created_at"
    t.index ["order_id"], name: "index_support_notes_on_order_id"
    t.index ["retention_anonymized_at"], name: "index_support_notes_on_retention_anonymized_at"
    t.index ["ticket_id", "created_at"], name: "index_support_notes_on_ticket_id_and_created_at"
    t.index ["ticket_id"], name: "index_support_notes_on_ticket_id"
    t.check_constraint "order_id IS NOT NULL OR ticket_id IS NOT NULL OR event_id IS NOT NULL", name: "support_notes_subject_present"
  end

  create_table "ticket_inventory_retentions", force: :cascade do |t|
    t.bigint "ticket_id", null: false
    t.bigint "refund_id"
    t.bigint "dispute_id"
    t.bigint "reconciliation_exception_id", null: false
    t.datetime "retained_at", null: false
    t.index ["dispute_id"], name: "index_ticket_inventory_retentions_on_dispute_id"
    t.index ["reconciliation_exception_id"], name: "index_ticket_retentions_on_reconciliation"
    t.index ["refund_id"], name: "index_ticket_inventory_retentions_on_refund_id"
    t.index ["ticket_id"], name: "index_ticket_inventory_retentions_on_ticket_id", unique: true
    t.check_constraint "refund_id IS NOT NULL AND dispute_id IS NULL OR refund_id IS NULL AND dispute_id IS NOT NULL", name: "ticket_inventory_retentions_one_origin"
  end

  create_table "ticket_transfers", force: :cascade do |t|
    t.datetime "accepted_at"
    t.bigint "accepted_by_user_id"
    t.datetime "cancelled_at"
    t.datetime "created_at", null: false
    t.datetime "expires_at", null: false
    t.bigint "initiated_by_user_id"
    t.string "recipient_email", null: false
    t.string "recipient_name"
    t.integer "status", default: 0, null: false
    t.bigint "ticket_id", null: false
    t.integer "token_version", default: 0, null: false
    t.datetime "updated_at", null: false
    t.string "locale", default: "en", null: false
    t.datetime "retention_anonymized_at"
    t.index "lower((recipient_email)::text)", name: "index_ticket_transfers_on_lower_recipient"
    t.index ["accepted_by_user_id"], name: "index_ticket_transfers_on_accepted_by_user_id"
    t.index ["initiated_by_user_id"], name: "index_ticket_transfers_on_initiated_by_user_id"
    t.index ["retention_anonymized_at"], name: "index_ticket_transfers_on_retention_anonymized_at"
    t.index ["ticket_id"], name: "index_ticket_transfers_on_ticket_id"
    t.index ["ticket_id"], name: "index_ticket_transfers_one_pending", unique: true, where: "(status = 0)"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2, 3, 4])", name: "ticket_transfers_status_valid"
  end

  create_table "ticket_type_included_events", force: :cascade do |t|
    t.bigint "ticket_type_id", null: false
    t.bigint "included_event_id", null: false
    t.integer "position", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["included_event_id"], name: "index_ticket_type_included_events_on_included_event_id"
    t.index ["ticket_type_id", "included_event_id"], name: "index_ticket_type_included_events_uniqueness", unique: true
    t.check_constraint "\"position\" >= 0", name: "chk_ticket_type_included_events_position_nonnegative"
  end

  create_table "ticket_types", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.text "description"
    t.integer "door_allocation"
    t.bigint "event_id", null: false
    t.integer "max_per_buyer"
    t.integer "max_per_order", default: 10
    t.string "name", null: false
    t.integer "price_cents"
    t.integer "quantity_available"
    t.integer "quantity_sold", default: 0, null: false
    t.datetime "sales_end_at"
    t.datetime "sales_start_at"
    t.integer "sort_order", default: 0
    t.datetime "updated_at", null: false
    t.jsonb "translations", default: {}, null: false
    t.string "translation_status", default: "untranslated", null: false
    t.datetime "translation_requested_at"
    t.boolean "is_pass", default: false, null: false
    t.string "attendee_info_mode", default: "none", null: false
    t.string "door_check_mode", default: "instant", null: false
    t.string "door_alert_label", limit: 120
    t.text "door_instructions"
    t.boolean "scanner_show_buyer", default: false, null: false
    t.string "visibility", default: "public", null: false
    t.datetime "sales_paused_at"
    t.string "sales_pause_reason"
    t.integer "admissions_per_night", default: 1, null: false
    t.integer "pass_transfer_cap", default: 0, null: false
    t.integer "offline_overflow_quantity", default: 0, null: false
    t.integer "age_restriction_override"
    t.index ["event_id"], name: "index_ticket_types_on_event_id"
    t.check_constraint "admissions_per_night >= 1 AND admissions_per_night <= 10", name: "ticket_types_admissions_per_night_valid"
    t.check_constraint "age_restriction_override IS NULL OR (age_restriction_override = ANY (ARRAY[1, 2]))", name: "ticket_types_age_restriction_override_valid"
    t.check_constraint "attendee_info_mode::text = ANY (ARRAY['none'::character varying::text, 'name_only'::character varying::text, 'name_and_email'::character varying::text])", name: "ticket_types_attendee_info_mode_valid"
    t.check_constraint "door_allocation IS NULL OR door_allocation >= 0", name: "ticket_types_door_allocation_nonnegative"
    t.check_constraint "door_check_mode::text = ANY (ARRAY['instant'::character varying::text, 'verify'::character varying::text])", name: "ticket_types_door_check_mode_valid"
    t.check_constraint "max_per_buyer IS NULL OR max_per_buyer > 0", name: "ticket_types_max_per_buyer_positive"
    t.check_constraint "max_per_order IS NULL OR max_per_order > 0", name: "ticket_types_max_per_order_positive"
    t.check_constraint "offline_overflow_quantity >= 0", name: "ticket_types_offline_overflow_nonnegative"
    t.check_constraint "pass_transfer_cap >= 0", name: "ticket_types_pass_transfer_cap_nonnegative"
    t.check_constraint "price_cents >= 0", name: "ticket_types_price_nonnegative"
    t.check_constraint "quantity_available > 0", name: "ticket_types_quantity_positive"
    t.check_constraint "quantity_sold <= (quantity_available::bigint + offline_overflow_quantity)", name: "ticket_types_sold_within_capacity_including_offline_overflow"
    t.check_constraint "quantity_sold >= 0", name: "ticket_types_sold_nonnegative"
    t.check_constraint "visibility::text = ANY (ARRAY['public'::character varying::text, 'hidden'::character varying::text, 'off'::character varying::text])", name: "ticket_types_visibility_valid"
  end

  create_table "tickets", force: :cascade do |t|
    t.string "attendee_email"
    t.string "attendee_name"
    t.string "cancellation_reason"
    t.datetime "cancelled_at"
    t.datetime "checked_in_at"
    t.datetime "created_at", null: false
    t.integer "display_credential_version", default: 1, null: false
    t.bigint "event_id", null: false
    t.bigint "event_seat_id"
    t.string "holder_email"
    t.bigint "holder_user_id"
    t.bigint "order_id", null: false
    t.bigint "order_item_id"
    t.bigint "pricing_tier_id"
    t.string "qr_code"
    t.integer "scan_credential_version", default: 1, null: false
    t.integer "status", default: 0, null: false
    t.bigint "ticket_type_id", null: false
    t.datetime "updated_at", null: false
    t.datetime "first_admitted_at"
    t.datetime "retention_anonymized_at"
    t.bigint "parent_ticket_id"
    t.string "occupancy_state", default: "outside", null: false
    t.date "occupancy_day"
    t.datetime "last_entry_at"
    t.datetime "last_exit_at"
    t.bigint "last_entry_device_id"
    t.integer "re_entry_count", default: 0, null: false
    t.boolean "re_entry_conflict_flagged", default: false, null: false
    t.bigint "inventory_allocation_id"
    t.bigint "pass_night_event_ids", array: true
    t.integer "pass_admission_number", default: 1, null: false
    t.integer "waiver_generation", default: 0, null: false
    t.integer "face_value_cents"
    t.index "lower((holder_email)::text)", name: "index_tickets_on_lower_holder_email"
    t.index ["event_id", "occupancy_state"], name: "index_tickets_on_event_id_and_occupancy_state"
    t.index ["event_id"], name: "index_tickets_on_event_id"
    t.index ["event_seat_id"], name: "index_tickets_on_event_seat_id"
    t.index ["event_seat_id"], name: "index_tickets_one_active_per_event_seat", unique: true, where: "((event_seat_id IS NOT NULL) AND (status = ANY (ARRAY[0, 1, 3])))"
    t.index ["holder_user_id"], name: "index_tickets_on_holder_user_id"
    t.index ["inventory_allocation_id", "cancellation_reason"], name: "index_tickets_allocation_cancellation_reason", where: "((inventory_allocation_id IS NOT NULL) AND (cancellation_reason IS NOT NULL))"
    t.index ["inventory_allocation_id"], name: "index_tickets_on_inventory_allocation_id", where: "(inventory_allocation_id IS NOT NULL)"
    t.index ["last_entry_device_id"], name: "index_tickets_on_last_entry_device_id", where: "(last_entry_device_id IS NOT NULL)"
    t.index ["order_id"], name: "index_tickets_on_order_id"
    t.index ["order_item_id"], name: "index_tickets_on_order_item_id"
    t.index ["parent_ticket_id", "event_id", "pass_admission_number"], name: "index_tickets_on_pass_night_and_admission", unique: true, where: "(parent_ticket_id IS NOT NULL)"
    t.index ["parent_ticket_id"], name: "index_tickets_on_parent_ticket_id"
    t.index ["pricing_tier_id"], name: "index_tickets_on_pricing_tier_id"
    t.index ["qr_code"], name: "index_tickets_on_qr_code", unique: true
    t.index ["retention_anonymized_at"], name: "index_tickets_on_retention_anonymized_at"
    t.index ["ticket_type_id"], name: "index_tickets_on_ticket_type_id"
    t.check_constraint "display_credential_version > 0", name: "tickets_display_version_positive"
    t.check_constraint "face_value_cents IS NULL OR face_value_cents >= 0", name: "tickets_face_value_nonnegative"
    t.check_constraint "occupancy_state::text = ANY (ARRAY['outside'::character varying::text, 'inside'::character varying::text])", name: "tickets_occupancy_state_valid"
    t.check_constraint "parent_ticket_id IS NULL OR order_item_id IS NULL", name: "chk_tickets_pass_child_no_order_item"
    t.check_constraint "re_entry_count >= 0", name: "tickets_re_entry_count_non_negative"
    t.check_constraint "scan_credential_version > 0", name: "tickets_scan_version_positive"
    t.check_constraint "waiver_generation >= 0", name: "tickets_waiver_generation_non_negative"
  end

  create_table "tin_match_requests", force: :cascade do |t|
    t.bigint "organizer_tax_information_id", null: false
    t.string "account_reference", null: false
    t.datetime "tax_information_updated_at", null: false
    t.datetime "exported_at", null: false
    t.datetime "imported_at"
    t.integer "result_code"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["account_reference"], name: "index_tin_match_requests_on_account_reference", unique: true
    t.index ["organizer_tax_information_id"], name: "index_tin_match_requests_on_organizer_tax_information_id"
  end

  create_table "users", force: :cascade do |t|
    t.string "clerk_id", null: false
    t.datetime "created_at", null: false
    t.string "email"
    t.string "first_name"
    t.string "last_name"
    t.string "phone"
    t.integer "role", default: 0, null: false
    t.datetime "updated_at", null: false
    t.datetime "clerk_profile_checked_at"
    t.datetime "admin_since"
    t.index ["clerk_id"], name: "index_users_on_clerk_id", unique: true
  end

  create_table "venue_layouts", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "name", null: false
    t.bigint "organization_id", null: false
    t.string "provider_chart_key"
    t.integer "renderer", default: 0, null: false
    t.integer "status", default: 0, null: false
    t.datetime "updated_at", null: false
    t.bigint "venue_id", null: false
    t.integer "version", default: 1, null: false
    t.index ["organization_id", "venue_id", "name", "version"], name: "index_venue_layouts_on_owner_venue_name_version", unique: true
    t.index ["organization_id"], name: "index_venue_layouts_on_organization_id"
    t.index ["venue_id"], name: "index_venue_layouts_on_venue_id"
    t.check_constraint "renderer = ANY (ARRAY[0, 1])", name: "venue_layouts_renderer_valid"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2])", name: "venue_layouts_status_valid"
    t.check_constraint "version > 0", name: "venue_layouts_version_positive"
  end

  create_table "venue_map_previews", force: :cascade do |t|
    t.string "lookup_key", null: false
    t.string "content_type", default: "image/jpeg", null: false
    t.binary "image_data", null: false
    t.integer "byte_size", null: false
    t.integer "width", null: false
    t.integer "height", null: false
    t.datetime "fetched_at", null: false
    t.datetime "expires_at", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["lookup_key"], name: "index_venue_map_previews_on_lookup_key", unique: true
    t.check_constraint "byte_size > 0", name: "venue_map_previews_byte_size_positive"
    t.check_constraint "width > 0 AND height > 0", name: "venue_map_previews_dimensions_positive"
  end

  create_table "venue_seats", force: :cascade do |t|
    t.integer "accessibility_kind", default: 0, null: false
    t.boolean "active", default: true, null: false
    t.string "companion_group"
    t.datetime "created_at", null: false
    t.string "label", null: false
    t.boolean "obstructed_view", default: false, null: false
    t.integer "position", null: false
    t.bigint "seating_price_zone_id", null: false
    t.bigint "seating_row_id", null: false
    t.datetime "updated_at", null: false
    t.string "view_note"
    t.decimal "x", precision: 10, scale: 3
    t.decimal "y", precision: 10, scale: 3
    t.index ["seating_price_zone_id"], name: "index_venue_seats_on_seating_price_zone_id"
    t.index ["seating_row_id", "label"], name: "index_venue_seats_on_seating_row_id_and_label", unique: true
    t.index ["seating_row_id", "position"], name: "index_venue_seats_on_seating_row_id_and_position", unique: true
    t.index ["seating_row_id"], name: "index_venue_seats_on_seating_row_id"
    t.check_constraint "\"position\" >= 0", name: "venue_seats_position_nonnegative"
    t.check_constraint "accessibility_kind = ANY (ARRAY[0, 1, 2, 3])", name: "venue_seats_accessibility_kind_valid"
  end

  create_table "venue_slug_redirects", force: :cascade do |t|
    t.bigint "venue_id", null: false
    t.string "slug", null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["slug"], name: "index_venue_slug_redirects_on_slug", unique: true
    t.index ["venue_id"], name: "index_venue_slug_redirects_on_venue_id"
  end

  create_table "venues", force: :cascade do |t|
    t.text "accessibility_notes"
    t.boolean "active", default: true, null: false
    t.string "address", null: false
    t.datetime "created_at", null: false
    t.text "description"
    t.string "name", null: false
    t.string "slug", null: false
    t.datetime "updated_at", null: false
    t.boolean "verified", default: false, null: false
    t.string "village", null: false
    t.string "website_url"
    t.decimal "latitude", precision: 10, scale: 6
    t.decimal "longitude", precision: 10, scale: 6
    t.index "lower(translate((village)::text, 'åàáâäãāéèêëēíìîïīóòôöõōúùûüūñÅÀÁÂÄÃĀÉÈÊËĒÍÌÎÏĪÓÒÔÖÕŌÚÙÛÜŪÑ'::text, 'aaaaaaaeeeeeiiiiioooooouuuuunaaaaaaaeeeeeiiiiioooooouuuuun'::text))", name: "index_venues_on_folded_village"
    t.index ["active", "village", "name"], name: "index_venues_on_active_and_village_and_name"
    t.index ["slug"], name: "index_venues_on_slug", unique: true
    t.check_constraint "latitude IS NULL AND longitude IS NULL OR latitude >= '-90'::integer::numeric AND latitude <= 90::numeric AND longitude >= '-180'::integer::numeric AND longitude <= 180::numeric", name: "venues_coordinates_valid"
  end

  create_table "waitlist_entries", force: :cascade do |t|
    t.datetime "created_at", null: false
    t.string "email", null: false
    t.bigint "event_id", null: false
    t.datetime "expires_at"
    t.integer "management_version", default: 0, null: false
    t.string "name"
    t.datetime "notified_at"
    t.string "phone"
    t.integer "position", null: false
    t.integer "quantity", default: 1, null: false
    t.integer "status", default: 0, null: false
    t.bigint "ticket_type_id"
    t.datetime "updated_at", null: false
    t.bigint "user_id"
    t.string "locale", default: "en", null: false
    t.datetime "requested_at"
    t.string "request_ip"
    t.text "request_user_agent"
    t.string "delivery_failure"
    t.index ["event_id", "ticket_type_id", "email"], name: "idx_waitlist_unique_entry", unique: true
    t.index ["event_id", "ticket_type_id", "position"], name: "idx_on_event_id_ticket_type_id_position_e28bca8bda"
    t.index ["event_id"], name: "index_waitlist_entries_on_event_id"
    t.index ["ticket_type_id"], name: "index_waitlist_entries_on_ticket_type_id"
    t.index ["user_id"], name: "index_waitlist_entries_on_user_id"
  end

  create_table "waitlist_offers", force: :cascade do |t|
    t.datetime "claimed_at"
    t.datetime "converted_at"
    t.datetime "created_at", null: false
    t.bigint "event_id", null: false
    t.datetime "expires_at", null: false
    t.bigint "order_id"
    t.bigint "pricing_tier_id"
    t.integer "quantity", null: false
    t.integer "status", default: 0, null: false
    t.bigint "ticket_type_id", null: false
    t.integer "token_version", default: 0, null: false
    t.integer "unit_price_cents", null: false
    t.datetime "updated_at", null: false
    t.bigint "waitlist_entry_id", null: false
    t.string "cancel_reason"
    t.index ["event_id"], name: "index_waitlist_offers_on_event_id"
    t.index ["order_id"], name: "index_waitlist_offers_on_order_id"
    t.index ["pricing_tier_id"], name: "index_waitlist_offers_on_pricing_tier_id"
    t.index ["ticket_type_id", "status", "expires_at"], name: "index_waitlist_offer_inventory"
    t.index ["ticket_type_id"], name: "index_waitlist_offers_on_ticket_type_id"
    t.index ["waitlist_entry_id"], name: "index_waitlist_offers_on_waitlist_entry_id"
    t.index ["waitlist_entry_id"], name: "index_waitlist_offers_one_active", unique: true, where: "(status = ANY (ARRAY[0, 1]))"
    t.check_constraint "quantity > 0", name: "waitlist_offers_quantity_positive"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2, 3, 4])", name: "waitlist_offers_status_valid"
    t.check_constraint "unit_price_cents >= 0", name: "waitlist_offers_price_nonnegative"
  end

  create_table "waiver_acceptances", force: :cascade do |t|
    t.datetime "accepted_at", null: false
    t.string "content_digest", null: false
    t.datetime "created_at", null: false
    t.bigint "event_waiver_id", null: false
    t.bigint "order_id", null: false
    t.datetime "updated_at", null: false
    t.string "version", null: false
    t.bigint "ticket_id"
    t.integer "holder_generation", default: 0, null: false
    t.integer "pass_admission_number", default: 1, null: false
    t.string "participant_name"
    t.string "signed_name"
    t.boolean "is_minor", default: false, null: false
    t.integer "minor_age"
    t.date "minor_date_of_birth"
    t.string "guardian_name"
    t.string "guardian_signed_name"
    t.string "guardian_relationship"
    t.string "ip_address"
    t.string "user_agent"
    t.string "signing_method", default: "checkout", null: false
    t.datetime "retention_anonymized_at"
    t.bigint "waiver_signing_link_id"
    t.string "signing_link_recipient_email"
    t.index ["event_waiver_id"], name: "index_waiver_acceptances_on_event_waiver_id"
    t.index ["order_id", "event_waiver_id"], name: "index_waiver_acceptances_on_order_and_waiver_legacy", unique: true, where: "(ticket_id IS NULL)"
    t.index ["order_id"], name: "index_waiver_acceptances_on_order_id"
    t.index ["ticket_id", "event_waiver_id", "holder_generation", "pass_admission_number"], name: "index_waiver_acceptances_on_ticket_waiver_generation", unique: true, where: "(ticket_id IS NOT NULL)"
    t.index ["ticket_id"], name: "index_waiver_acceptances_on_ticket_id"
    t.index ["waiver_signing_link_id"], name: "index_waiver_acceptances_on_waiver_signing_link_id"
    t.check_constraint "holder_generation >= 0", name: "waiver_acceptances_holder_generation_non_negative"
    t.check_constraint "minor_age IS NULL OR minor_age >= 0 AND minor_age <= 17", name: "waiver_acceptances_minor_age_range"
    t.check_constraint "pass_admission_number >= 1", name: "waiver_acceptances_pass_admission_number_positive"
    t.check_constraint "signing_method::text = ANY (ARRAY['checkout'::character varying::text, 'sign_later_link'::character varying::text, 'legacy_order'::character varying::text])", name: "waiver_acceptances_signing_method_valid"
  end

  create_table "waiver_signing_links", force: :cascade do |t|
    t.bigint "ticket_id", null: false
    t.bigint "order_id", null: false
    t.bigint "event_id", null: false
    t.string "token_digest", null: false
    t.integer "token_version", default: 1, null: false
    t.string "token_salt", null: false
    t.integer "holder_generation", default: 0, null: false
    t.integer "pass_admission_number", default: 1, null: false
    t.string "recipient_email", null: false
    t.string "participant_name"
    t.string "locale", default: "en", null: false
    t.datetime "sent_at"
    t.datetime "last_resent_at"
    t.datetime "reminder_72h_sent_at"
    t.datetime "reminder_24h_sent_at"
    t.datetime "used_at"
    t.datetime "revoked_at"
    t.datetime "expires_at", null: false
    t.datetime "retention_anonymized_at"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["event_id", "used_at", "revoked_at"], name: "index_waiver_signing_links_on_event_active"
    t.index ["event_id"], name: "index_waiver_signing_links_on_event_id"
    t.index ["order_id"], name: "index_waiver_signing_links_on_order_id"
    t.index ["ticket_id", "holder_generation", "pass_admission_number"], name: "index_waiver_signing_links_active_per_ticket_generation", unique: true, where: "((revoked_at IS NULL) AND (used_at IS NULL))"
    t.index ["ticket_id"], name: "index_waiver_signing_links_on_ticket_id"
    t.index ["token_digest"], name: "index_waiver_signing_links_on_token_digest", unique: true
    t.check_constraint "char_length(token_digest::text) = 64", name: "waiver_signing_links_token_digest_length"
    t.check_constraint "holder_generation >= 0", name: "waiver_signing_links_holder_generation_non_negative"
    t.check_constraint "pass_admission_number >= 1", name: "waiver_signing_links_pass_admission_number_positive"
    t.check_constraint "token_version >= 1", name: "waiver_signing_links_token_version_positive"
  end

  create_table "wallet_passes", force: :cascade do |t|
    t.bigint "ticket_id", null: false
    t.string "provider", null: false
    t.string "serial_number", null: false
    t.integer "scan_credential_version", null: false
    t.string "authentication_token_digests", default: [], null: false, array: true
    t.string "content_digest"
    t.datetime "content_updated_at"
    t.string "synced_digest"
    t.datetime "synced_at"
    t.integer "sync_attempts", default: 0, null: false
    t.text "last_error"
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["provider", "serial_number"], name: "index_wallet_passes_on_provider_and_serial_number", unique: true
    t.index ["ticket_id"], name: "index_wallet_passes_on_ticket_id"
    t.check_constraint "provider::text = ANY (ARRAY['apple'::character varying::text, 'google'::character varying::text])", name: "wallet_passes_provider_known"
  end

  create_table "webhook_events", force: :cascade do |t|
    t.integer "attempts", default: 0, null: false
    t.datetime "created_at", null: false
    t.string "event_type", null: false
    t.text "last_error"
    t.jsonb "payload", default: {}, null: false
    t.datetime "processed_at"
    t.string "provider", default: "stripe", null: false
    t.datetime "provider_created_at"
    t.string "provider_event_id", null: false
    t.integer "status", default: 0, null: false
    t.datetime "updated_at", null: false
    t.datetime "retention_anonymized_at"
    t.datetime "replayed_at"
    t.string "provider_payment_intent_id"
    t.string "provider_object_id"
    t.boolean "provider_livemode"
    t.string "provider_account_id"
    t.bigint "provider_amount_cents"
    t.string "provider_currency"
    t.index ["provider", "provider_event_id"], name: "index_webhook_events_on_unique_provider_event", unique: true
    t.index ["provider_payment_intent_id"], name: "index_webhook_events_on_provider_payment_intent_id", where: "(provider_payment_intent_id IS NOT NULL)"
    t.index ["retention_anonymized_at"], name: "index_webhook_events_on_retention_anonymized_at"
    t.index ["status", "created_at"], name: "index_webhook_events_on_status_and_created_at"
    t.check_constraint "attempts >= 0", name: "webhook_events_attempts_nonnegative"
    t.check_constraint "status = ANY (ARRAY[0, 1, 2, 3, 4])", name: "webhook_events_status_valid"
  end

  create_table "webhook_rejection_counts", force: :cascade do |t|
    t.string "provider", null: false
    t.string "reason", null: false
    t.datetime "bucket_started_at", null: false
    t.integer "count", default: 0, null: false
    t.datetime "created_at", null: false
    t.datetime "updated_at", null: false
    t.index ["bucket_started_at"], name: "index_webhook_rejection_counts_on_bucket_started_at"
    t.index ["provider", "reason", "bucket_started_at"], name: "index_webhook_rejection_counts_on_bucket", unique: true
    t.check_constraint "count >= 0", name: "webhook_rejection_counts_nonnegative"
  end

  add_foreign_key "accessible_seat_releases", "event_seats", on_delete: :restrict
  add_foreign_key "accessible_seat_releases", "users", column: "released_by_user_id", on_delete: :restrict
  add_foreign_key "acquisition_attributions", "distribution_links", on_delete: :restrict
  add_foreign_key "acquisition_attributions", "event_referrals", on_delete: :restrict
  add_foreign_key "acquisition_attributions", "orders", on_delete: :restrict
  add_foreign_key "admission_actions", "admission_actions", column: "reverses_action_id", on_delete: :restrict
  add_foreign_key "admission_actions", "events", on_delete: :restrict
  add_foreign_key "admission_actions", "organizations", on_delete: :restrict
  add_foreign_key "admission_actions", "scanner_devices", on_delete: :restrict
  add_foreign_key "admission_actions", "tickets", on_delete: :restrict
  add_foreign_key "admission_actions", "users", column: "actor_user_id", on_delete: :restrict
  add_foreign_key "admission_manifests", "events", on_delete: :restrict
  add_foreign_key "admission_manifests", "organizations", on_delete: :restrict
  add_foreign_key "admission_manifests", "users", column: "generated_by_user_id", on_delete: :restrict
  add_foreign_key "age_rule_cutoffs", "events", column: "admission_event_id", on_delete: :restrict
  add_foreign_key "age_rule_cutoffs", "ticket_types", column: "selling_ticket_type_id", on_delete: :restrict
  add_foreign_key "annual_tax_report_settings", "organizations"
  add_foreign_key "apple_wallet_registrations", "wallet_passes"
  add_foreign_key "audience_mailings", "organizations"
  add_foreign_key "audience_mailings", "users", column: "created_by_id"
  add_foreign_key "audit_logs", "organizations", on_delete: :restrict
  add_foreign_key "balance_adjustments", "balance_adjustments", column: "reversal_of_id", on_delete: :restrict
  add_foreign_key "balance_adjustments", "disputes", on_delete: :restrict
  add_foreign_key "balance_adjustments", "events", on_delete: :restrict
  add_foreign_key "balance_adjustments", "orders", on_delete: :restrict
  add_foreign_key "balance_adjustments", "organizations", on_delete: :restrict
  add_foreign_key "balance_adjustments", "users", column: "created_by_user_id", on_delete: :nullify
  add_foreign_key "balance_adjustments", "users", column: "reversed_by_user_id", on_delete: :nullify
  add_foreign_key "buyer_return_postings", "buyer_return_postings", column: "reverses_posting_id"
  add_foreign_key "buyer_return_postings", "never_fulfilled_captures"
  add_foreign_key "card_present_accounts", "organizations", on_delete: :restrict
  add_foreign_key "card_present_accounts", "users", column: "verified_by_user_id", on_delete: :restrict
  add_foreign_key "card_present_payment_attempts", "card_present_accounts", on_delete: :restrict
  add_foreign_key "card_present_payment_attempts", "events", on_delete: :restrict
  add_foreign_key "card_present_payment_attempts", "orders", on_delete: :restrict
  add_foreign_key "card_present_payment_attempts", "organizations", on_delete: :restrict
  add_foreign_key "card_present_payment_attempts", "payments", on_delete: :restrict
  add_foreign_key "card_present_payment_attempts", "users", column: "initiated_by_user_id", on_delete: :restrict
  add_foreign_key "catalog_fulfillments", "order_items", on_delete: :restrict
  add_foreign_key "catalog_fulfillments", "users", column: "fulfilled_by_user_id", on_delete: :restrict
  add_foreign_key "catalog_item_holds", "catalog_items", on_delete: :restrict
  add_foreign_key "catalog_item_holds", "order_items", on_delete: :restrict
  add_foreign_key "catalog_item_holds", "orders", on_delete: :restrict
  add_foreign_key "catalog_items", "events", on_delete: :restrict
  add_foreign_key "checkout_attempts", "orders"
  add_foreign_key "checkout_waiting_room_entries", "checkout_waiting_rooms", on_delete: :cascade
  add_foreign_key "checkout_waiting_room_entries", "orders", on_delete: :nullify
  add_foreign_key "checkout_waiting_rooms", "events", on_delete: :cascade
  add_foreign_key "communication_campaigns", "events", on_delete: :restrict
  add_foreign_key "communication_campaigns", "users", column: "created_by_user_id", on_delete: :restrict
  add_foreign_key "communication_campaigns", "users", column: "scheduled_by_user_id"
  add_foreign_key "communication_campaigns", "users", column: "sent_by_user_id"
  add_foreign_key "connected_accounts", "organizations", on_delete: :restrict
  add_foreign_key "disputes", "orders", on_delete: :restrict
  add_foreign_key "disputes", "payments", on_delete: :restrict
  add_foreign_key "distribution_links", "distribution_partners", on_delete: :restrict
  add_foreign_key "distribution_links", "events", on_delete: :restrict
  add_foreign_key "distribution_links", "users", column: "created_by_user_id", on_delete: :restrict
  add_foreign_key "door_id_prompts", "admission_actions"
  add_foreign_key "door_id_prompts", "events"
  add_foreign_key "door_id_prompts", "scanner_devices"
  add_foreign_key "door_id_prompts", "tickets"
  add_foreign_key "email_consents", "organizations"
  add_foreign_key "event_cancellation_refund_items", "event_cancellation_refund_runs"
  add_foreign_key "event_cancellation_refund_items", "event_cancellation_refund_runs", column: "pass_night_run_id"
  add_foreign_key "event_cancellation_refund_items", "orders"
  add_foreign_key "event_cancellation_refund_runs", "events"
  add_foreign_key "event_cancellation_refund_runs", "users", column: "started_by_id"
  add_foreign_key "event_change_responses", "event_changes", on_delete: :restrict
  add_foreign_key "event_change_responses", "orders", on_delete: :restrict
  add_foreign_key "event_changes", "events", on_delete: :restrict
  add_foreign_key "event_changes", "users", column: "actor_user_id", on_delete: :nullify
  add_foreign_key "event_day_rehearsal_reviews", "event_day_rehearsal_reviews", column: "parent_review_id", on_delete: :restrict
  add_foreign_key "event_day_rehearsal_reviews", "events", on_delete: :restrict
  add_foreign_key "event_day_rehearsal_reviews", "pilot_validation_reviews", on_delete: :restrict
  add_foreign_key "event_day_rehearsal_reviews", "users", column: "actor_user_id", on_delete: :restrict
  add_foreign_key "event_favorites", "events", on_delete: :cascade
  add_foreign_key "event_favorites", "users", on_delete: :cascade
  add_foreign_key "event_notice_dispatches", "event_changes"
  add_foreign_key "event_notice_dispatches", "event_updates"
  add_foreign_key "event_price_zones", "event_seating_configurations", on_delete: :cascade
  add_foreign_key "event_price_zones", "seating_price_zones", on_delete: :restrict
  add_foreign_key "event_price_zones", "ticket_types", on_delete: :restrict
  add_foreign_key "event_referrals", "events", on_delete: :restrict
  add_foreign_key "event_referrals", "users", on_delete: :cascade
  add_foreign_key "event_reminders", "events", on_delete: :cascade
  add_foreign_key "event_reminders", "users", on_delete: :cascade
  add_foreign_key "event_scanner_invite_links", "events"
  add_foreign_key "event_scanner_invite_links", "organizations"
  add_foreign_key "event_scanner_invite_links", "users", column: "created_by_user_id"
  add_foreign_key "event_scanner_invite_links", "users", column: "revoked_by_user_id"
  add_foreign_key "event_scanner_invite_redemptions", "event_scanner_invite_links"
  add_foreign_key "event_scanner_invite_redemptions", "events"
  add_foreign_key "event_scanner_invite_redemptions", "organizations"
  add_foreign_key "event_scanner_invite_redemptions", "users"
  add_foreign_key "event_scanner_invite_redemptions", "users", column: "revoked_by_user_id"
  add_foreign_key "event_seating_configurations", "events", on_delete: :restrict
  add_foreign_key "event_seating_configurations", "venue_layouts", on_delete: :restrict
  add_foreign_key "event_seats", "event_seating_configurations", on_delete: :restrict
  add_foreign_key "event_seats", "ticket_types", on_delete: :restrict
  add_foreign_key "event_seats", "venue_seats", on_delete: :restrict
  add_foreign_key "event_series", "organizations"
  add_foreign_key "event_series_memberships", "event_series", on_delete: :cascade
  add_foreign_key "event_series_memberships", "events", on_delete: :cascade
  add_foreign_key "event_slug_redirects", "events"
  add_foreign_key "event_staff_assignments", "events", on_delete: :restrict
  add_foreign_key "event_staff_assignments", "organizations", on_delete: :restrict
  add_foreign_key "event_staff_assignments", "users", column: "assigned_by_user_id", on_delete: :nullify
  add_foreign_key "event_staff_assignments", "users", on_delete: :restrict
  add_foreign_key "event_state_changes", "events"
  add_foreign_key "event_state_changes", "users", column: "actor_user_id"
  add_foreign_key "event_updates", "events"
  add_foreign_key "event_updates", "users", column: "actor_user_id"
  add_foreign_key "event_waivers", "events", on_delete: :restrict
  add_foreign_key "events", "organizations", on_delete: :restrict
  add_foreign_key "events", "organizer_profiles"
  add_foreign_key "events", "users", column: "policy_hold_by_user_id"
  add_foreign_key "events", "venues", on_delete: :restrict
  add_foreign_key "fee_change_notices", "events"
  add_foreign_key "fee_change_notices", "fee_changes"
  add_foreign_key "fee_change_notices", "organizations"
  add_foreign_key "fee_change_notices", "users", column: "owner_id"
  add_foreign_key "fee_changes", "platform_capability_reviews", column: "preapproval_id"
  add_foreign_key "fee_changes", "users", column: "created_by_id"
  add_foreign_key "fee_components", "order_items", on_delete: :restrict
  add_foreign_key "fee_components", "orders", on_delete: :restrict
  add_foreign_key "guest_list_entries", "events"
  add_foreign_key "guest_list_entries", "inventory_allocations"
  add_foreign_key "guest_list_entries", "orders"
  add_foreign_key "guest_list_entries", "ticket_types"
  add_foreign_key "image_upload_receipts", "events", on_delete: :cascade
  add_foreign_key "image_upload_receipts", "organizations", on_delete: :cascade
  add_foreign_key "image_upload_receipts", "users", on_delete: :cascade
  add_foreign_key "inventory_allocation_draws", "inventory_allocations"
  add_foreign_key "inventory_allocation_draws", "inventory_holds", on_delete: :cascade
  add_foreign_key "inventory_allocations", "sponsor_packages"
  add_foreign_key "inventory_allocations", "ticket_types"
  add_foreign_key "inventory_holds", "events", on_delete: :restrict
  add_foreign_key "inventory_holds", "order_items", on_delete: :restrict
  add_foreign_key "inventory_holds", "orders", on_delete: :restrict
  add_foreign_key "inventory_holds", "pricing_tiers", on_delete: :restrict
  add_foreign_key "inventory_holds", "ticket_types", on_delete: :restrict
  add_foreign_key "legal_holds", "users", column: "placed_by_id", on_delete: :restrict
  add_foreign_key "legal_holds", "users", column: "released_by_id", on_delete: :restrict
  add_foreign_key "live_money_proof_authorizations", "connected_accounts", on_delete: :restrict
  add_foreign_key "live_money_proof_authorizations", "event_day_rehearsal_reviews", on_delete: :restrict
  add_foreign_key "live_money_proof_authorizations", "events", on_delete: :restrict
  add_foreign_key "live_money_proof_authorizations", "orders", on_delete: :restrict
  add_foreign_key "live_money_proof_authorizations", "users", column: "approved_by_user_id", on_delete: :restrict
  add_foreign_key "live_money_proof_authorizations", "users", column: "requested_by_user_id", on_delete: :restrict
  add_foreign_key "live_money_proof_reviews", "connected_accounts", on_delete: :restrict
  add_foreign_key "live_money_proof_reviews", "event_day_rehearsal_reviews", on_delete: :restrict
  add_foreign_key "live_money_proof_reviews", "events", column: "proof_event_id", on_delete: :restrict
  add_foreign_key "live_money_proof_reviews", "live_money_proof_authorizations", column: "authorization_id", on_delete: :restrict
  add_foreign_key "live_money_proof_reviews", "live_money_proof_reviews", column: "parent_review_id", on_delete: :restrict
  add_foreign_key "live_money_proof_reviews", "orders", on_delete: :restrict
  add_foreign_key "live_money_proof_reviews", "organizations", on_delete: :restrict
  add_foreign_key "live_money_proof_reviews", "payments", on_delete: :restrict
  add_foreign_key "live_money_proof_reviews", "payouts", on_delete: :restrict
  add_foreign_key "live_money_proof_reviews", "refunds", column: "final_refund_id", on_delete: :restrict
  add_foreign_key "live_money_proof_reviews", "refunds", column: "partial_refund_id", on_delete: :restrict
  add_foreign_key "live_money_proof_reviews", "settlements", column: "initial_settlement_id", on_delete: :restrict
  add_foreign_key "live_money_proof_reviews", "settlements", column: "post_payout_settlement_id", on_delete: :restrict
  add_foreign_key "live_money_proof_reviews", "users", column: "actor_user_id", on_delete: :restrict
  add_foreign_key "live_pilot_incidents", "events", on_delete: :restrict
  add_foreign_key "live_pilot_incidents", "live_pilot_incidents", column: "parent_incident_id", on_delete: :restrict
  add_foreign_key "live_pilot_incidents", "live_pilot_runs", on_delete: :restrict
  add_foreign_key "live_pilot_incidents", "users", column: "actor_user_id", on_delete: :restrict
  add_foreign_key "live_pilot_metric_snapshots", "events", on_delete: :restrict
  add_foreign_key "live_pilot_metric_snapshots", "live_pilot_runs", on_delete: :restrict
  add_foreign_key "live_pilot_metric_snapshots", "users", column: "recorded_by_user_id", on_delete: :restrict
  add_foreign_key "live_pilot_reviews", "event_day_rehearsal_reviews", on_delete: :restrict
  add_foreign_key "live_pilot_reviews", "events", on_delete: :restrict
  add_foreign_key "live_pilot_reviews", "live_money_proof_reviews", on_delete: :restrict
  add_foreign_key "live_pilot_reviews", "live_pilot_reviews", column: "parent_review_id", on_delete: :restrict
  add_foreign_key "live_pilot_reviews", "users", column: "actor_user_id", on_delete: :restrict
  add_foreign_key "live_pilot_run_actions", "events", on_delete: :restrict
  add_foreign_key "live_pilot_run_actions", "live_pilot_runs", on_delete: :restrict
  add_foreign_key "live_pilot_run_actions", "users", column: "actor_user_id", on_delete: :restrict
  add_foreign_key "live_pilot_runs", "events", on_delete: :restrict
  add_foreign_key "live_pilot_runs", "live_pilot_reviews", on_delete: :restrict
  add_foreign_key "live_pilot_runs", "users", column: "completed_by_user_id", on_delete: :restrict
  add_foreign_key "live_pilot_runs", "users", column: "started_by_user_id", on_delete: :restrict
  add_foreign_key "marketing_unsubscribes", "organizations"
  add_foreign_key "marketplace_collection_events", "events", on_delete: :restrict
  add_foreign_key "marketplace_collection_events", "marketplace_collections", on_delete: :cascade
  add_foreign_key "marketplace_collections", "users", column: "created_by_user_id", on_delete: :restrict
  add_foreign_key "marketplace_funnel_events", "distribution_links", on_delete: :restrict
  add_foreign_key "marketplace_funnel_events", "event_referrals", on_delete: :restrict
  add_foreign_key "marketplace_funnel_events", "events", on_delete: :restrict
  add_foreign_key "marketplace_funnel_events", "orders", on_delete: :restrict
  add_foreign_key "marketplace_funnel_events", "promoters", on_delete: :nullify
  add_foreign_key "message_deliveries", "audience_mailings"
  add_foreign_key "message_deliveries", "communication_campaigns", on_delete: :restrict
  add_foreign_key "message_deliveries", "events", on_delete: :restrict
  add_foreign_key "message_deliveries", "message_deliveries", column: "supersedes_message_delivery_id", on_delete: :restrict
  add_foreign_key "message_deliveries", "orders", on_delete: :restrict
  add_foreign_key "message_deliveries", "organization_memberships"
  add_foreign_key "message_deliveries", "platform_invitations"
  add_foreign_key "message_deliveries", "platform_subscribers"
  add_foreign_key "message_deliveries", "privacy_requests", on_delete: :restrict
  add_foreign_key "message_deliveries", "roster_participant_tickets", on_delete: :restrict
  add_foreign_key "message_deliveries", "sponsor_packages", on_delete: :restrict
  add_foreign_key "message_deliveries", "tickets", on_delete: :restrict
  add_foreign_key "message_deliveries", "users", column: "requested_by_id", on_delete: :nullify
  add_foreign_key "message_provider_events", "message_deliveries", on_delete: :nullify
  add_foreign_key "never_fulfilled_captures", "orders"
  add_foreign_key "never_fulfilled_captures", "payments", column: ["payment_id", "order_id"], primary_key: ["id", "order_id"], name: "fk_never_fulfilled_captures_same_order_payment"
  add_foreign_key "offline_cash_packs", "events", on_delete: :cascade
  add_foreign_key "order_items", "catalog_items", on_delete: :restrict
  add_foreign_key "order_items", "orders", on_delete: :restrict
  add_foreign_key "order_items", "pricing_tiers", on_delete: :restrict
  add_foreign_key "order_items", "ticket_types", on_delete: :restrict
  add_foreign_key "orders", "events"
  add_foreign_key "orders", "payments", column: ["fulfilled_by_payment_id", "id"], primary_key: ["id", "order_id"], name: "fk_orders_fulfilled_by_same_order_payment"
  add_foreign_key "orders", "promo_codes"
  add_foreign_key "orders", "sponsor_claims"
  add_foreign_key "orders", "users"
  add_foreign_key "orders", "users", column: "sold_by_id"
  add_foreign_key "organization_invitation_dispatches", "organizations"
  add_foreign_key "organization_invitation_dispatches", "users", column: "actor_user_id"
  add_foreign_key "organization_memberships", "organizations", on_delete: :restrict
  add_foreign_key "organization_memberships", "users", column: "invited_by_user_id", on_delete: :nullify
  add_foreign_key "organization_memberships", "users", on_delete: :restrict
  add_foreign_key "organizations", "connected_accounts", column: "payout_connected_account_id"
  add_foreign_key "organizer_follows", "organizations", on_delete: :cascade
  add_foreign_key "organizer_follows", "users", on_delete: :cascade
  add_foreign_key "organizer_profiles", "organizations", on_delete: :restrict
  add_foreign_key "organizer_profiles", "users"
  add_foreign_key "organizer_profiles", "users", column: "verified_by_user_id"
  add_foreign_key "organizer_sales_export_requests", "events"
  add_foreign_key "organizer_sales_export_requests", "users", column: "actor_user_id"
  add_foreign_key "organizer_tax_informations", "organizations"
  add_foreign_key "organizer_tax_informations", "users", column: "irs_validation_admin_id"
  add_foreign_key "partner_stats_links", "events"
  add_foreign_key "partner_stats_links", "promoters"
  add_foreign_key "partner_stats_links", "users", column: "created_by_user_id"
  add_foreign_key "partner_stats_links", "users", column: "revoked_by_user_id"
  add_foreign_key "payment_events", "payments", on_delete: :restrict
  add_foreign_key "payment_events", "webhook_events", on_delete: :restrict
  add_foreign_key "payment_readiness_reviews", "connected_accounts", on_delete: :restrict
  add_foreign_key "payment_readiness_reviews", "payment_readiness_reviews", column: "parent_review_id", on_delete: :restrict
  add_foreign_key "payment_readiness_reviews", "users", column: "actor_user_id", on_delete: :restrict
  add_foreign_key "payments", "orders", on_delete: :restrict
  add_foreign_key "payout_check_adjustments", "payouts"
  add_foreign_key "payout_check_adjustments", "users", column: "created_by_user_id"
  add_foreign_key "payout_line_allocations", "order_items"
  add_foreign_key "payout_line_allocations", "payouts"
  add_foreign_key "payouts", "connected_accounts", on_delete: :restrict
  add_foreign_key "payouts", "events", on_delete: :restrict
  add_foreign_key "payouts", "organizations", on_delete: :restrict
  add_foreign_key "payouts", "settlements", on_delete: :restrict
  add_foreign_key "pilot_closeout_reviews", "events", on_delete: :restrict
  add_foreign_key "pilot_closeout_reviews", "live_pilot_runs", on_delete: :restrict
  add_foreign_key "pilot_closeout_reviews", "pilot_closeout_reviews", column: "parent_review_id", on_delete: :restrict
  add_foreign_key "pilot_closeout_reviews", "users", column: "actor_user_id", on_delete: :restrict
  add_foreign_key "pilot_readiness_reviews", "events", on_delete: :restrict
  add_foreign_key "pilot_readiness_reviews", "pilot_readiness_reviews", column: "parent_review_id", on_delete: :restrict
  add_foreign_key "pilot_readiness_reviews", "users", column: "actor_user_id", on_delete: :restrict
  add_foreign_key "pilot_validation_reviews", "events", on_delete: :restrict
  add_foreign_key "pilot_validation_reviews", "pilot_readiness_reviews", on_delete: :restrict
  add_foreign_key "pilot_validation_reviews", "pilot_validation_reviews", column: "parent_review_id", on_delete: :restrict
  add_foreign_key "pilot_validation_reviews", "users", column: "actor_user_id", on_delete: :restrict
  add_foreign_key "platform_capability_reviews", "platform_capability_reviews", column: "parent_review_id", on_delete: :restrict
  add_foreign_key "platform_capability_reviews", "users", column: "actor_user_id", on_delete: :restrict
  add_foreign_key "platform_invitations", "users", column: "accepted_by_user_id"
  add_foreign_key "platform_invitations", "users", column: "invited_by_user_id"
  add_foreign_key "pricing_tiers", "ticket_types"
  add_foreign_key "privacy_external_cleanup_targets", "privacy_requests", on_delete: :restrict
  add_foreign_key "privacy_requests", "orders", on_delete: :restrict
  add_foreign_key "privacy_requests", "users", column: "executed_by_id", on_delete: :restrict
  add_foreign_key "privacy_requests", "users", column: "verified_by_id", on_delete: :restrict
  add_foreign_key "privacy_requests", "users", on_delete: :nullify
  add_foreign_key "promo_code_ticket_types", "promo_codes"
  add_foreign_key "promo_code_ticket_types", "ticket_types"
  add_foreign_key "promo_codes", "events"
  add_foreign_key "promo_redemptions", "orders", on_delete: :restrict
  add_foreign_key "promo_redemptions", "promo_codes", on_delete: :restrict
  add_foreign_key "promoter_commission_adjustments", "disputes", on_delete: :restrict
  add_foreign_key "promoter_commission_adjustments", "orders", on_delete: :restrict
  add_foreign_key "promoter_commission_adjustments", "reconciliation_exceptions", on_delete: :restrict
  add_foreign_key "promoter_commission_adjustments", "referral_attributions", on_delete: :restrict
  add_foreign_key "promoter_commission_adjustments", "users", column: "authorized_by_user_id", on_delete: :restrict
  add_foreign_key "promoter_commission_entries", "disputes", on_delete: :restrict
  add_foreign_key "promoter_commission_entries", "orders", on_delete: :restrict
  add_foreign_key "promoter_commission_entries", "promoter_commission_adjustments", column: "commission_adjustment_id", on_delete: :restrict
  add_foreign_key "promoter_commission_entries", "promoters", on_delete: :restrict
  add_foreign_key "promoter_commission_entries", "refunds", on_delete: :restrict
  add_foreign_key "promoter_commission_entries", "users", column: "authorized_by_user_id", on_delete: :restrict
  add_foreign_key "promoter_commission_sale_effects", "disputes", on_delete: :restrict
  add_foreign_key "promoter_commission_sale_effects", "orders", on_delete: :restrict
  add_foreign_key "promoter_commission_sale_effects", "promoters", on_delete: :restrict
  add_foreign_key "promoter_commission_sale_effects", "referral_attributions", on_delete: :restrict
  add_foreign_key "promoter_commission_sale_effects", "refunds", on_delete: :restrict
  add_foreign_key "promoters", "events", on_delete: :restrict
  add_foreign_key "reconciliation_exceptions", "orders", on_delete: :restrict
  add_foreign_key "reconciliation_exceptions", "payments", on_delete: :restrict
  add_foreign_key "reconciliation_exceptions", "webhook_events", on_delete: :restrict
  add_foreign_key "referral_attributions", "orders", on_delete: :restrict
  add_foreign_key "referral_attributions", "promoters", on_delete: :restrict
  add_foreign_key "refund_items", "order_items", on_delete: :restrict
  add_foreign_key "refund_items", "refunds", on_delete: :restrict
  add_foreign_key "refund_tickets", "refunds", on_delete: :restrict
  add_foreign_key "refund_tickets", "tickets", on_delete: :restrict
  add_foreign_key "refunds", "orders", on_delete: :restrict
  add_foreign_key "refunds", "payments", on_delete: :restrict
  add_foreign_key "refunds", "repayment_operations"
  add_foreign_key "refunds", "users", column: "requested_by_id", on_delete: :nullify
  add_foreign_key "registration_questions", "events", on_delete: :restrict
  add_foreign_key "registration_responses", "orders", on_delete: :restrict
  add_foreign_key "registration_responses", "registration_questions", on_delete: :restrict
  add_foreign_key "registration_responses", "tickets", on_delete: :restrict
  add_foreign_key "repayment_operations", "never_fulfilled_captures"
  add_foreign_key "repayment_operations", "payments"
  add_foreign_key "repayment_operations", "refunds"
  add_foreign_key "roster_commit_run_items", "events", on_delete: :restrict
  add_foreign_key "roster_commit_run_items", "orders", on_delete: :restrict
  add_foreign_key "roster_commit_run_items", "roster_commit_runs", on_delete: :cascade
  add_foreign_key "roster_commit_run_items", "roster_import_rows", on_delete: :nullify
  add_foreign_key "roster_commit_run_items", "roster_participants", on_delete: :nullify
  add_foreign_key "roster_commit_run_items", "tickets", on_delete: :restrict
  add_foreign_key "roster_commit_runs", "events", on_delete: :restrict
  add_foreign_key "roster_commit_runs", "inventory_allocations", on_delete: :restrict
  add_foreign_key "roster_commit_runs", "organizations", on_delete: :restrict
  add_foreign_key "roster_commit_runs", "roster_event_configurations", on_delete: :restrict
  add_foreign_key "roster_commit_runs", "roster_import_previews", on_delete: :nullify
  add_foreign_key "roster_commit_runs", "users", column: "initiated_by_id", on_delete: :restrict
  add_foreign_key "roster_event_configurations", "events", on_delete: :restrict
  add_foreign_key "roster_event_configurations", "inventory_allocations", column: "bulk_inventory_allocation_id", on_delete: :restrict
  add_foreign_key "roster_event_configurations", "inventory_allocations", column: "late_inventory_allocation_id", on_delete: :restrict
  add_foreign_key "roster_event_configurations", "organizations", on_delete: :restrict
  add_foreign_key "roster_event_configurations", "ticket_types", on_delete: :restrict
  add_foreign_key "roster_event_configurations", "users", column: "configured_by_id", on_delete: :restrict
  add_foreign_key "roster_import_previews", "events", on_delete: :restrict
  add_foreign_key "roster_import_previews", "organizations", on_delete: :restrict
  add_foreign_key "roster_import_previews", "users", column: "created_by_id", on_delete: :restrict
  add_foreign_key "roster_import_rows", "events", on_delete: :restrict
  add_foreign_key "roster_import_rows", "roster_import_previews", on_delete: :cascade
  add_foreign_key "roster_manual_requests", "events", on_delete: :restrict
  add_foreign_key "roster_manual_requests", "inventory_allocations", on_delete: :restrict
  add_foreign_key "roster_manual_requests", "orders", on_delete: :restrict
  add_foreign_key "roster_manual_requests", "organizations", on_delete: :restrict
  add_foreign_key "roster_manual_requests", "roster_event_configurations", on_delete: :restrict
  add_foreign_key "roster_manual_requests", "roster_participants", on_delete: :nullify
  add_foreign_key "roster_manual_requests", "tickets", on_delete: :restrict
  add_foreign_key "roster_manual_requests", "users", column: "requested_by_id", on_delete: :restrict
  add_foreign_key "roster_participant_aliases", "events", on_delete: :restrict
  add_foreign_key "roster_participant_aliases", "organizations", on_delete: :restrict
  add_foreign_key "roster_participant_aliases", "roster_participants", on_delete: :restrict
  add_foreign_key "roster_participant_tickets", "events", on_delete: :restrict
  add_foreign_key "roster_participant_tickets", "inventory_allocations", on_delete: :restrict
  add_foreign_key "roster_participant_tickets", "message_deliveries", column: "active_message_delivery_id", on_delete: :restrict
  add_foreign_key "roster_participant_tickets", "orders", on_delete: :restrict
  add_foreign_key "roster_participant_tickets", "organizations", on_delete: :restrict
  add_foreign_key "roster_participant_tickets", "roster_commit_runs", on_delete: :nullify
  add_foreign_key "roster_participant_tickets", "roster_manual_requests", on_delete: :nullify
  add_foreign_key "roster_participant_tickets", "roster_participants", on_delete: :nullify
  add_foreign_key "roster_participant_tickets", "tickets", on_delete: :restrict
  add_foreign_key "roster_participant_tickets", "users", column: "confirmation_released_by_id", on_delete: :restrict
  add_foreign_key "roster_participant_tickets", "users", column: "last_corrected_by_id", on_delete: :restrict
  add_foreign_key "roster_participants", "events", on_delete: :restrict
  add_foreign_key "roster_participants", "orders", column: "active_order_id", on_delete: :restrict
  add_foreign_key "roster_participants", "organizations", on_delete: :restrict
  add_foreign_key "roster_participants", "privacy_requests", column: "erased_by_privacy_request_id", on_delete: :restrict
  add_foreign_key "roster_participants", "tickets", column: "active_ticket_id", on_delete: :restrict
  add_foreign_key "scanner_devices", "events", on_delete: :restrict
  add_foreign_key "scanner_devices", "organizations", on_delete: :restrict
  add_foreign_key "scanner_devices", "users", on_delete: :restrict
  add_foreign_key "seat_audit_events", "event_seats", on_delete: :restrict
  add_foreign_key "seat_audit_events", "events", on_delete: :restrict
  add_foreign_key "seat_audit_events", "seat_hold_sessions", on_delete: :restrict
  add_foreign_key "seat_audit_events", "tickets", on_delete: :restrict
  add_foreign_key "seat_audit_events", "users", column: "actor_user_id", on_delete: :nullify
  add_foreign_key "seat_hold_sessions", "event_seating_configurations", on_delete: :restrict
  add_foreign_key "seat_hold_sessions", "orders", on_delete: :restrict
  add_foreign_key "seat_hold_sessions", "users", on_delete: :nullify
  add_foreign_key "seat_holds", "event_seats", on_delete: :restrict
  add_foreign_key "seat_holds", "order_items", on_delete: :restrict
  add_foreign_key "seat_holds", "pricing_tiers", on_delete: :restrict
  add_foreign_key "seat_holds", "seat_hold_sessions", on_delete: :restrict
  add_foreign_key "seating_price_zones", "venue_layouts", on_delete: :cascade
  add_foreign_key "seating_rows", "seating_sections", on_delete: :cascade
  add_foreign_key "seating_sections", "venue_layouts", on_delete: :cascade
  add_foreign_key "settlement_items", "settlements", on_delete: :restrict
  add_foreign_key "settlements", "events", on_delete: :restrict
  add_foreign_key "settlements", "organizations", on_delete: :restrict
  add_foreign_key "solid_queue_batch_executions", "solid_queue_batches", column: "batch_id", on_delete: :cascade
  add_foreign_key "solid_queue_batch_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "solid_queue_blocked_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "solid_queue_claimed_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "solid_queue_failed_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "solid_queue_ready_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "solid_queue_recurring_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "solid_queue_scheduled_executions", "solid_queue_jobs", column: "job_id", on_delete: :cascade
  add_foreign_key "sponsor_claim_links", "sponsor_packages"
  add_foreign_key "sponsor_claim_links", "users", column: "created_by_user_id"
  add_foreign_key "sponsor_claims", "sponsor_claim_links"
  add_foreign_key "sponsor_claims", "sponsor_packages"
  add_foreign_key "sponsor_comp_corrections", "inventory_allocations"
  add_foreign_key "sponsor_comp_corrections", "sponsor_packages"
  add_foreign_key "sponsor_comp_corrections", "tickets", column: "old_ticket_id"
  add_foreign_key "sponsor_comp_corrections", "tickets", column: "replacement_ticket_id"
  add_foreign_key "sponsor_comp_corrections", "users", column: "actor_id"
  add_foreign_key "sponsor_package_lines", "events"
  add_foreign_key "sponsor_package_lines", "inventory_allocations"
  add_foreign_key "sponsor_package_lines", "sponsor_packages"
  add_foreign_key "sponsor_package_lines", "ticket_types"
  add_foreign_key "sponsor_packages", "event_series"
  add_foreign_key "sponsor_packages", "events"
  add_foreign_key "sponsor_packages", "organizations"
  add_foreign_key "sponsor_packages", "sponsors"
  add_foreign_key "sponsors", "organizations"
  add_foreign_key "stripe_fee_evidences", "fee_components"
  add_foreign_key "stripe_fee_evidences", "payments"
  add_foreign_key "support_notes", "events", on_delete: :restrict
  add_foreign_key "support_notes", "orders", on_delete: :restrict
  add_foreign_key "support_notes", "tickets", on_delete: :restrict
  add_foreign_key "support_notes", "users", column: "author_user_id", on_delete: :restrict
  add_foreign_key "ticket_inventory_retentions", "disputes"
  add_foreign_key "ticket_inventory_retentions", "reconciliation_exceptions"
  add_foreign_key "ticket_inventory_retentions", "refunds"
  add_foreign_key "ticket_inventory_retentions", "tickets"
  add_foreign_key "ticket_transfers", "tickets", on_delete: :restrict
  add_foreign_key "ticket_transfers", "users", column: "accepted_by_user_id", on_delete: :restrict
  add_foreign_key "ticket_transfers", "users", column: "initiated_by_user_id", on_delete: :restrict
  add_foreign_key "ticket_type_included_events", "events", column: "included_event_id", on_delete: :restrict
  add_foreign_key "ticket_type_included_events", "ticket_types", on_delete: :cascade
  add_foreign_key "ticket_types", "events"
  add_foreign_key "tickets", "event_seats", on_delete: :restrict
  add_foreign_key "tickets", "events"
  add_foreign_key "tickets", "inventory_allocations"
  add_foreign_key "tickets", "order_items", on_delete: :restrict
  add_foreign_key "tickets", "orders"
  add_foreign_key "tickets", "pricing_tiers"
  add_foreign_key "tickets", "scanner_devices", column: "last_entry_device_id"
  add_foreign_key "tickets", "ticket_types"
  add_foreign_key "tickets", "tickets", column: "parent_ticket_id", on_delete: :restrict
  add_foreign_key "tickets", "users", column: "holder_user_id", on_delete: :restrict
  add_foreign_key "tin_match_requests", "organizer_tax_informations"
  add_foreign_key "venue_layouts", "organizations", on_delete: :restrict
  add_foreign_key "venue_layouts", "venues", on_delete: :restrict
  add_foreign_key "venue_seats", "seating_price_zones", on_delete: :restrict
  add_foreign_key "venue_seats", "seating_rows", on_delete: :cascade
  add_foreign_key "venue_slug_redirects", "venues"
  add_foreign_key "waitlist_entries", "events"
  add_foreign_key "waitlist_entries", "ticket_types"
  add_foreign_key "waitlist_entries", "users"
  add_foreign_key "waitlist_offers", "events", on_delete: :restrict
  add_foreign_key "waitlist_offers", "orders", on_delete: :restrict
  add_foreign_key "waitlist_offers", "pricing_tiers", on_delete: :restrict
  add_foreign_key "waitlist_offers", "ticket_types", on_delete: :restrict
  add_foreign_key "waitlist_offers", "waitlist_entries", on_delete: :restrict
  add_foreign_key "waiver_acceptances", "event_waivers", on_delete: :restrict
  add_foreign_key "waiver_acceptances", "orders", on_delete: :restrict
  add_foreign_key "waiver_acceptances", "tickets"
  add_foreign_key "waiver_acceptances", "waiver_signing_links"
  add_foreign_key "waiver_signing_links", "events"
  add_foreign_key "waiver_signing_links", "orders"
  add_foreign_key "waiver_signing_links", "tickets"
  add_foreign_key "wallet_passes", "tickets"
  execute <<~SQL
    CREATE OR REPLACE FUNCTION hafapass_protect_audit_log() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'Audit logs cannot be deleted' USING ERRCODE = '23514';
      END IF;
      IF current_setting('hafapass.audit_redaction', true) IS DISTINCT FROM 'on' THEN
        RAISE EXCEPTION 'Audit logs are append-only' USING ERRCODE = '23514';
      END IF;
      IF (to_jsonb(NEW) - ARRAY['before_data','after_data','metadata','ip_address','retention_anonymized_at','updated_at'])
          IS DISTINCT FROM
         (to_jsonb(OLD) - ARRAY['before_data','after_data','metadata','ip_address','retention_anonymized_at','updated_at']) THEN
        RAISE EXCEPTION 'Audit identity cannot be redacted' USING ERRCODE = '23514';
      END IF;
      RETURN NEW;
    END;
    $$;
    DROP TRIGGER IF EXISTS audit_logs_append_only ON audit_logs;
    CREATE TRIGGER audit_logs_append_only BEFORE UPDATE OR DELETE ON audit_logs
      FOR EACH ROW EXECUTE FUNCTION hafapass_protect_audit_log();
    CREATE OR REPLACE FUNCTION hafapass_protect_audit_log_truncate() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF current_setting('hafapass.audit_truncate', true) IS DISTINCT FROM 'on' THEN
        RAISE EXCEPTION 'Audit logs cannot be truncated' USING ERRCODE = '23514';
      END IF;
      RETURN NULL;
    END;
    $$;
    CREATE OR REPLACE TRIGGER audit_logs_no_truncate BEFORE TRUNCATE ON audit_logs
      FOR EACH STATEMENT EXECUTE FUNCTION hafapass_protect_audit_log_truncate();
  SQL

  execute <<~SQL
    CREATE OR REPLACE FUNCTION hafapass_payment_capture_recorded_at() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      captured boolean := NEW.status IN (1, 4, 5);
    BEGIN
      IF TG_OP = 'UPDATE' AND OLD.capture_recorded_at IS NOT NULL THEN
        IF NEW.capture_recorded_at IS DISTINCT FROM OLD.capture_recorded_at THEN
          RAISE EXCEPTION 'A payment''s capture recording time is set once' USING ERRCODE = '23514';
        END IF;
        RETURN NEW;
      END IF;
      IF captured AND (TG_OP = 'INSERT' OR OLD.status NOT IN (1, 4, 5)) THEN
        NEW.capture_recorded_at := COALESCE(NEW.capture_recorded_at, timezone('UTC', clock_timestamp()));
      ELSIF NEW.capture_recorded_at IS NOT NULL THEN
        RAISE EXCEPTION 'A capture recording time is written only when the payment is first captured'
          USING ERRCODE = '23514';
      END IF;
      RETURN NEW;
    END;
    $$;
    DROP TRIGGER IF EXISTS payments_capture_recorded_at ON payments;
    CREATE TRIGGER payments_capture_recorded_at BEFORE INSERT OR UPDATE OF status, capture_recorded_at ON payments
      FOR EACH ROW EXECUTE FUNCTION hafapass_payment_capture_recorded_at();
    CREATE OR REPLACE FUNCTION hafapass_append_only() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      RAISE EXCEPTION '% rows are append-only', TG_TABLE_NAME USING ERRCODE = '23514';
    END;
    $$;
    -- Only the confirmed synthetic-data purge may empty these tables, with the
    -- same transaction-scoped opt-in it sets for audit_logs.
    CREATE OR REPLACE FUNCTION hafapass_append_only_truncate() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF current_setting('hafapass.audit_truncate', true) IS DISTINCT FROM 'on' THEN
        RAISE EXCEPTION '% cannot be truncated', TG_TABLE_NAME USING ERRCODE = '23514';
      END IF;
      RETURN NULL;
    END;
    $$;
    DROP TRIGGER IF EXISTS never_fulfilled_captures_append_only ON never_fulfilled_captures;
    CREATE TRIGGER never_fulfilled_captures_append_only BEFORE UPDATE OR DELETE ON never_fulfilled_captures
      FOR EACH ROW EXECUTE FUNCTION hafapass_append_only();
    CREATE OR REPLACE TRIGGER never_fulfilled_captures_no_truncate BEFORE TRUNCATE ON never_fulfilled_captures
      FOR EACH STATEMENT EXECUTE FUNCTION hafapass_append_only_truncate();
    DROP TRIGGER IF EXISTS financial_cutovers_append_only ON financial_cutovers;
    CREATE TRIGGER financial_cutovers_append_only BEFORE UPDATE OR DELETE ON financial_cutovers
      FOR EACH ROW EXECUTE FUNCTION hafapass_append_only();
    CREATE OR REPLACE TRIGGER financial_cutovers_no_truncate BEFORE TRUNCATE ON financial_cutovers
      FOR EACH STATEMENT EXECUTE FUNCTION hafapass_append_only_truncate();
    CREATE OR REPLACE FUNCTION hafapass_check_never_fulfilled_capture() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      ord orders%ROWTYPE;
      pay payments%ROWTYPE;
      cutover timestamp;
    BEGIN
      SELECT * INTO ord FROM orders WHERE id = NEW.order_id FOR UPDATE;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'Classified order does not exist' USING ERRCODE = '23503';
      END IF;
      SELECT * INTO pay FROM payments WHERE id = NEW.payment_id FOR SHARE;
      IF NOT FOUND OR pay.order_id <> NEW.order_id THEN
        RAISE EXCEPTION 'A classified payment must belong to the classified order' USING ERRCODE = '23503';
      END IF;
      IF pay.status NOT IN (1, 4, 5) THEN
        RAISE EXCEPTION 'Only a captured payment can be classified' USING ERRCODE = '23514';
      END IF;
      IF pay.amount_cents <> NEW.captured_cents OR lower(pay.currency) <> lower(NEW.currency) THEN
        RAISE EXCEPTION 'A classification must match its payment''s amount and currency' USING ERRCODE = '23514';
      END IF;

      IF pay.capture_recorded_at IS NOT NULL THEN
        NEW.capture_recorded_at := COALESCE(NEW.capture_recorded_at, pay.capture_recorded_at);
        IF NEW.capture_recorded_at <> pay.capture_recorded_at THEN
          RAISE EXCEPTION 'A classification must use its payment''s recorded capture time' USING ERRCODE = '23514';
        END IF;
      ELSE
        SELECT recorded_at INTO cutover FROM financial_cutovers WHERE key = 'a1_capture_recording';
        IF NEW.provenance <> 'backfill' OR NEW.capture_recorded_at IS NULL OR cutover IS NULL
            OR NEW.capture_recorded_at > cutover THEN
          RAISE EXCEPTION 'A capture recorded before A1 needs a backfilled time with evidence, no later than the cutover'
            USING ERRCODE = '23514';
        END IF;
      END IF;

      IF NEW.capture_scope = 'order' THEN
        IF ord.completed_at IS NOT NULL OR ord.status IN (0, 1) OR ord.fulfilled_by_payment_id IS NOT NULL
            OR EXISTS (SELECT 1 FROM audit_logs WHERE action = 'order.completed'
              AND deduplication_key = 'order:' || ord.id || ':completed') THEN
          RAISE EXCEPTION 'A pending or fulfilled order cannot be classified as never fulfilled' USING ERRCODE = '23514';
        END IF;
        IF EXISTS (SELECT 1 FROM tickets WHERE order_id = NEW.order_id AND status <> 2) THEN
          RAISE EXCEPTION 'An order with active tickets cannot be classified as never fulfilled' USING ERRCODE = '23514';
        END IF;
      ELSE
        IF ord.fulfilled_by_payment_id IS NULL THEN
          RAISE EXCEPTION 'A second capture needs the order''s verified fulfilling payment' USING ERRCODE = '23514';
        END IF;
        IF ord.fulfilled_by_payment_id = NEW.payment_id THEN
          RAISE EXCEPTION 'The fulfilling payment cannot be classified as never fulfilled' USING ERRCODE = '23514';
        END IF;
      END IF;
      RETURN NEW;
    END;
    $$;
    DROP TRIGGER IF EXISTS never_fulfilled_captures_check ON never_fulfilled_captures;
    CREATE TRIGGER never_fulfilled_captures_check BEFORE INSERT ON never_fulfilled_captures
      FOR EACH ROW EXECUTE FUNCTION hafapass_check_never_fulfilled_capture();

    -- The order marker is derived from its first order-scope row, never written directly.
    CREATE OR REPLACE FUNCTION hafapass_mark_never_fulfilled_order() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF NEW.capture_scope = 'order' THEN
        UPDATE orders SET never_fulfilled_at = NEW.created_at WHERE id = NEW.order_id AND never_fulfilled_at IS NULL;
      END IF;
      RETURN NULL;
    END;
    $$;
    DROP TRIGGER IF EXISTS never_fulfilled_captures_mark_order ON never_fulfilled_captures;
    CREATE TRIGGER never_fulfilled_captures_mark_order AFTER INSERT ON never_fulfilled_captures
      FOR EACH ROW EXECUTE FUNCTION hafapass_mark_never_fulfilled_order();
    CREATE OR REPLACE FUNCTION hafapass_guard_order_fulfillment() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      payment_status integer;
    BEGIN
      IF TG_OP = 'INSERT' THEN
        IF NEW.never_fulfilled_at IS NOT NULL OR NEW.fulfilled_by_payment_id IS NOT NULL THEN
          RAISE EXCEPTION 'An order''s fulfilment is recorded by its lifecycle, not at creation' USING ERRCODE = '23514';
        END IF;
        RETURN NEW;
      END IF;

      IF NEW.never_fulfilled_at IS DISTINCT FROM OLD.never_fulfilled_at THEN
        IF OLD.never_fulfilled_at IS NOT NULL THEN
          RAISE EXCEPTION 'An order''s never-fulfilled marker is set once' USING ERRCODE = '23514';
        END IF;
        IF NOT EXISTS (SELECT 1 FROM never_fulfilled_captures WHERE order_id = NEW.id AND capture_scope = 'order'
            AND created_at = NEW.never_fulfilled_at) THEN
          RAISE EXCEPTION 'The never-fulfilled marker comes only from an order-scope classification' USING ERRCODE = '23514';
        END IF;
      END IF;

      IF NEW.fulfilled_by_payment_id IS DISTINCT FROM OLD.fulfilled_by_payment_id THEN
        IF OLD.fulfilled_by_payment_id IS NOT NULL THEN
          RAISE EXCEPTION 'An order''s fulfilling payment is set once' USING ERRCODE = '23514';
        END IF;
        IF NEW.status NOT IN (1, 2, 4) THEN
          RAISE EXCEPTION 'Only a fulfilled order records its fulfilling payment' USING ERRCODE = '23514';
        END IF;
        SELECT status INTO payment_status FROM payments
          WHERE id = NEW.fulfilled_by_payment_id AND order_id = NEW.id FOR KEY SHARE;
        IF NOT FOUND THEN
          RAISE EXCEPTION 'The fulfilling payment must belong to this order' USING ERRCODE = '23503';
        END IF;
        IF payment_status NOT IN (1, 4, 5) THEN
          RAISE EXCEPTION 'The fulfilling payment must be captured' USING ERRCODE = '23514';
        END IF;
        IF EXISTS (SELECT 1 FROM never_fulfilled_captures WHERE payment_id = NEW.fulfilled_by_payment_id
            OR (order_id = NEW.id AND capture_scope = 'order')) THEN
          RAISE EXCEPTION 'A never-fulfilled payment or order cannot record a fulfilling payment' USING ERRCODE = '23514';
        END IF;
      END IF;
      RETURN NEW;
    END;
    $$;
    DROP TRIGGER IF EXISTS orders_fulfillment_guard ON orders;
    CREATE TRIGGER orders_fulfillment_guard BEFORE INSERT OR UPDATE OF never_fulfilled_at, fulfilled_by_payment_id ON orders
      FOR EACH ROW EXECUTE FUNCTION hafapass_guard_order_fulfillment();
    CREATE OR REPLACE FUNCTION hafapass_guard_ticket_issuance() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF NEW.status = 2 THEN
        RETURN NEW;
      END IF;
      IF TG_OP = 'UPDATE' AND OLD.status <> 2 AND OLD.order_id = NEW.order_id THEN
        RETURN NEW;
      END IF;
      IF TG_OP = 'INSERT' THEN
        PERFORM 1 FROM orders WHERE id = NEW.order_id FOR KEY SHARE;
      ELSE
        BEGIN
          PERFORM 1 FROM orders WHERE id = NEW.order_id FOR KEY SHARE NOWAIT;
        EXCEPTION WHEN lock_not_available THEN
          RAISE EXCEPTION 'Lock the order before reactivating or reassigning a ticket' USING ERRCODE = '55P03';
        END;
      END IF;
      IF EXISTS (SELECT 1 FROM orders WHERE id = NEW.order_id AND never_fulfilled_at IS NOT NULL)
          OR EXISTS (SELECT 1 FROM never_fulfilled_captures WHERE order_id = NEW.order_id AND capture_scope = 'order') THEN
        RAISE EXCEPTION 'Tickets cannot be issued on a never-fulfilled order' USING ERRCODE = '23514';
      END IF;
      RETURN NEW;
    END;
    $$;
    DROP TRIGGER IF EXISTS tickets_issuance_guard ON tickets;
    CREATE TRIGGER tickets_issuance_guard BEFORE INSERT OR UPDATE OF order_id, status ON tickets
      FOR EACH ROW EXECUTE FUNCTION hafapass_guard_ticket_issuance();
    CREATE OR REPLACE FUNCTION hafapass_refund_success_recorded_at() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF TG_OP = 'UPDATE' AND OLD.success_recorded_at IS NOT NULL THEN
        IF NEW.success_recorded_at IS DISTINCT FROM OLD.success_recorded_at THEN
          RAISE EXCEPTION 'A refund''s success recording time is set once' USING ERRCODE = '23514';
        END IF;
        RETURN NEW;
      END IF;
      IF NEW.success_recorded_at IS NOT NULL THEN
        RAISE EXCEPTION 'A refund''s success recording time is written by the database' USING ERRCODE = '23514';
      END IF;
      IF NEW.status = 1 AND (TG_OP = 'INSERT' OR OLD.status <> 1) THEN
        NEW.success_recorded_at := timezone('UTC', clock_timestamp());
      END IF;
      RETURN NEW;
    END;
    $$;
    DROP TRIGGER IF EXISTS refunds_success_recorded_at ON refunds;
    CREATE TRIGGER refunds_success_recorded_at BEFORE INSERT OR UPDATE OF status, success_recorded_at ON refunds
      FOR EACH ROW EXECUTE FUNCTION hafapass_refund_success_recorded_at();

    -- loss_reversed_at: the application asks for it by writing any value on a
    -- lost dispute; the database replaces it with its own time, once.
    CREATE OR REPLACE FUNCTION hafapass_dispute_recorded_at() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF TG_OP = 'UPDATE' AND OLD.loss_recorded_at IS NOT NULL THEN
        IF NEW.loss_recorded_at IS DISTINCT FROM OLD.loss_recorded_at THEN
          RAISE EXCEPTION 'A dispute''s loss recording time is set once' USING ERRCODE = '23514';
        END IF;
      ELSIF NEW.loss_recorded_at IS NOT NULL THEN
        RAISE EXCEPTION 'A dispute''s loss recording time is written by the database' USING ERRCODE = '23514';
      ELSIF NEW.status = 2 AND (TG_OP = 'INSERT' OR OLD.status <> 2) THEN
        NEW.loss_recorded_at := timezone('UTC', clock_timestamp());
      END IF;

      IF TG_OP = 'INSERT' THEN
        IF NEW.loss_reversed_at IS NOT NULL THEN
          RAISE EXCEPTION 'A dispute loss is reversed only after it was recorded' USING ERRCODE = '23514';
        END IF;
      ELSIF OLD.loss_reversed_at IS NOT NULL THEN
        IF NEW.loss_reversed_at IS DISTINCT FROM OLD.loss_reversed_at OR NEW.status <> 2 THEN
          RAISE EXCEPTION 'A reversed dispute loss is final' USING ERRCODE = '23514';
        END IF;
      ELSIF NEW.loss_reversed_at IS NOT NULL THEN
        IF OLD.status <> 2 OR NEW.status <> 2 THEN
          RAISE EXCEPTION 'Only a recorded dispute loss can be reversed' USING ERRCODE = '23514';
        END IF;
        NEW.loss_reversed_at := timezone('UTC', clock_timestamp());
      END IF;
      RETURN NEW;
    END;
    $$;
    DROP TRIGGER IF EXISTS disputes_recorded_at ON disputes;
    CREATE TRIGGER disputes_recorded_at BEFORE INSERT OR UPDATE OF status, loss_recorded_at, loss_reversed_at ON disputes
      FOR EACH ROW EXECUTE FUNCTION hafapass_dispute_recorded_at();
    CREATE OR REPLACE FUNCTION hafapass_check_buyer_return_posting() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      cap never_fulfilled_captures%ROWTYPE;
      src_payment bigint;
      src_amount integer;
      src_currency text;
      src_status integer;
      stamp timestamp;
      cutover timestamp;
      reversed buyer_return_postings%ROWTYPE;
      prev_sequence integer;
      prev_applied bigint;
      prev_proceeds bigint;
      prev_fee bigint;
      prev_organizer_fee bigint;
      prev_tax bigint;
    BEGIN
      SELECT * INTO cap FROM never_fulfilled_captures WHERE id = NEW.never_fulfilled_capture_id;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'A return posting needs its classified capture' USING ERRCODE = '23503';
      END IF;
      PERFORM 1 FROM orders WHERE id = cap.order_id FOR UPDATE;

      NEW.capture_recorded_at := COALESCE(NEW.capture_recorded_at, cap.capture_recorded_at);
      IF NEW.capture_recorded_at <> cap.capture_recorded_at OR NEW.allocation_policy <> cap.allocation_policy
          OR NEW.policy_version <> cap.policy_version THEN
        RAISE EXCEPTION 'A return posting copies its capture''s recording time and allocation policy' USING ERRCODE = '23514';
      END IF;

      IF NEW.source_type = 'Refund' THEN
        SELECT payment_id, amount_cents, currency, status, success_recorded_at
          INTO src_payment, src_amount, src_currency, src_status, stamp FROM refunds WHERE id = NEW.source_id;
      ELSE
        SELECT payment_id, amount_cents, currency, status,
            CASE WHEN NEW.kind = 'dispute_loss_reversal' THEN loss_reversed_at ELSE loss_recorded_at END
          INTO src_payment, src_amount, src_currency, src_status, stamp FROM disputes WHERE id = NEW.source_id;
      END IF;
      IF NOT FOUND OR src_payment IS DISTINCT FROM cap.payment_id THEN
        RAISE EXCEPTION 'A return posting''s movement must belong to the classified payment' USING ERRCODE = '23503';
      END IF;
      IF lower(src_currency) <> lower(cap.currency) THEN
        RAISE EXCEPTION 'A return posting''s movement must be in the capture''s currency' USING ERRCODE = '23514';
      END IF;

      IF NEW.kind = 'refund' THEN
        IF src_status <> 1 OR NEW.gross_cents <> src_amount THEN
          RAISE EXCEPTION 'A refund posting needs a succeeded refund of the same gross amount' USING ERRCODE = '23514';
        END IF;
      ELSIF NEW.kind = 'dispute_loss' THEN
        IF src_status <> 2 OR NEW.gross_cents <> src_amount THEN
          RAISE EXCEPTION 'A dispute posting needs a lost dispute of the same gross amount' USING ERRCODE = '23514';
        END IF;
      ELSIF NEW.kind = 'dispute_loss_reversal' THEN
        SELECT * INTO reversed FROM buyer_return_postings WHERE id = NEW.reverses_posting_id;
        IF NOT FOUND OR reversed.never_fulfilled_capture_id <> NEW.never_fulfilled_capture_id
            OR reversed.kind <> 'dispute_loss' OR reversed.source_id <> NEW.source_id
            OR src_status <> 2 OR stamp IS NULL OR NEW.gross_cents <> -reversed.gross_cents THEN
          RAISE EXCEPTION 'A loss reversal needs the reversed loss''s posting and a recorded reversal' USING ERRCODE = '23514';
        END IF;
      ELSE
        -- refund_reversal needs an approved finance action, which A1 does not ship.
        RAISE EXCEPTION 'Refund reversals are posted only by an approved finance correction' USING ERRCODE = '23514';
      END IF;

      IF stamp IS NOT NULL THEN
        NEW.recorded_at := COALESCE(NEW.recorded_at, stamp);
        IF NEW.recorded_at <> stamp OR NEW.recording_source <> 'database' THEN
          RAISE EXCEPTION 'A return posting uses its movement''s database recording time' USING ERRCODE = '23514';
        END IF;
      ELSE
        SELECT recorded_at INTO cutover FROM financial_cutovers WHERE key = 'a1_return_recording';
        IF NEW.recording_source <> 'backfill' OR NEW.recorded_at IS NULL OR cutover IS NULL
            OR NEW.recorded_at > cutover OR NEW.evidence = '{}'::jsonb THEN
          RAISE EXCEPTION 'A movement recorded before A1 needs a backfilled time with evidence, no later than the cutover'
            USING ERRCODE = '23514';
        END IF;
      END IF;
      NEW.recognized_at := COALESCE(NEW.recognized_at, GREATEST(NEW.recorded_at, NEW.capture_recorded_at));

      SELECT COALESCE(MAX(sequence), 0), COALESCE(SUM(applied_cents), 0), COALESCE(SUM(proceeds_cents), 0),
          COALESCE(SUM(fee_cents), 0), COALESCE(SUM(organizer_fee_cents), 0), COALESCE(SUM(tax_cents), 0)
        INTO prev_sequence, prev_applied, prev_proceeds, prev_fee, prev_organizer_fee, prev_tax
        FROM buyer_return_postings WHERE never_fulfilled_capture_id = NEW.never_fulfilled_capture_id;
      IF NEW.sequence <> prev_sequence + 1 THEN
        RAISE EXCEPTION 'Return postings are sequenced 1, 2, ... per capture' USING ERRCODE = '23514';
      END IF;
      -- Excess is decided on gross against the captured amount alone.
      IF NEW.kind IN ('refund', 'dispute_loss') AND NEW.applied_cents <> LEAST(NEW.gross_cents, cap.captured_cents - prev_applied) THEN
        RAISE EXCEPTION 'A return applies the smaller of its gross and the amount still owed' USING ERRCODE = '23514';
      END IF;
      IF prev_applied + NEW.applied_cents NOT BETWEEN 0 AND cap.captured_cents
          OR prev_proceeds + NEW.proceeds_cents NOT BETWEEN 0 AND cap.proceeds_cents
          OR prev_fee + NEW.fee_cents NOT BETWEEN 0 AND cap.fee_cents
          OR prev_organizer_fee + NEW.organizer_fee_cents NOT BETWEEN 0 AND cap.organizer_fee_cents
          OR prev_tax + NEW.tax_cents NOT BETWEEN 0 AND cap.tax_cents THEN
        RAISE EXCEPTION 'Cumulative returned shares must stay within the capture''s components' USING ERRCODE = '23514';
      END IF;
      RETURN NEW;
    END;
    $$;
    DROP TRIGGER IF EXISTS buyer_return_postings_check ON buyer_return_postings;
    CREATE TRIGGER buyer_return_postings_check BEFORE INSERT ON buyer_return_postings
      FOR EACH ROW EXECUTE FUNCTION hafapass_check_buyer_return_posting();
    DROP TRIGGER IF EXISTS buyer_return_postings_append_only ON buyer_return_postings;
    CREATE TRIGGER buyer_return_postings_append_only BEFORE UPDATE OR DELETE ON buyer_return_postings
      FOR EACH ROW EXECUTE FUNCTION hafapass_append_only();
    CREATE OR REPLACE TRIGGER buyer_return_postings_no_truncate BEFORE TRUNCATE ON buyer_return_postings
      FOR EACH STATEMENT EXECUTE FUNCTION hafapass_append_only_truncate();
    CREATE OR REPLACE FUNCTION hafapass_fenced_payment(target bigint) RETURNS boolean
    LANGUAGE sql STABLE AS $$
      SELECT target IS NOT NULL AND (
        EXISTS (SELECT 1 FROM never_fulfilled_captures WHERE payment_id = target)
        OR EXISTS (SELECT 1 FROM reconciliation_exceptions WHERE payment_id = target
          AND code IN ('late_payment_success_after_inventory_release', 'late_payment_success_after_hold_expiry', 'pass_all_included_nights_cancelled', 'unfulfilled_second_capture', 'never_fulfilled_ownership_ambiguous', 'never_fulfilled_classification_quarantined')))
    $$;

    -- Identity is append-only; state moves forward only. Operation n > 1 is
    -- reserved only after every earlier operation reached a verified
    -- terminal state, so a retry is never a new operation (design §6.3).
    CREATE OR REPLACE FUNCTION hafapass_check_repayment_operation() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      cap never_fulfilled_captures%ROWTYPE;
      last_sequence integer;
      expected_key text;
    BEGIN
      IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'Repayment operations are append-only' USING ERRCODE = '23514';
      END IF;
      IF TG_OP = 'INSERT' THEN
        SELECT * INTO cap FROM never_fulfilled_captures WHERE id = NEW.never_fulfilled_capture_id;
        IF NOT FOUND OR cap.payment_id <> NEW.payment_id OR cap.currency <> NEW.currency THEN
          RAISE EXCEPTION 'A repayment operation belongs to its classified payment' USING ERRCODE = '23514';
        END IF;
        PERFORM 1 FROM orders WHERE id = cap.order_id FOR UPDATE;
        SELECT COALESCE(MAX(sequence), 0) INTO last_sequence FROM repayment_operations
          WHERE never_fulfilled_capture_id = NEW.never_fulfilled_capture_id;
        IF NEW.sequence <> last_sequence + 1 THEN
          RAISE EXCEPTION 'Repayment operations are numbered contiguously' USING ERRCODE = '23514';
        END IF;
        -- Each reserved operation has its own key; only an adopted legacy
        -- first operation keeps the older release's key.
        expected_key := 'late-capture:payment:' || NEW.payment_id ||
          CASE WHEN NEW.adopted THEN '' ELSE ':op:' || NEW.sequence END;
        IF NEW.idempotency_key <> expected_key THEN
          RAISE EXCEPTION 'Repayment operation % must use key %', NEW.sequence, expected_key USING ERRCODE = '23514';
        END IF;
        IF EXISTS (SELECT 1 FROM repayment_operations WHERE never_fulfilled_capture_id = NEW.never_fulfilled_capture_id
            AND state NOT IN ('succeeded', 'failed_terminal')) THEN
          RAISE EXCEPTION 'A new repayment operation waits until earlier ones are verified' USING ERRCODE = '23514';
        END IF;
        IF NOT NEW.adopted AND (NEW.state <> 'reserved' OR NEW.refund_id IS NOT NULL OR NEW.submission_count <> 0) THEN
          RAISE EXCEPTION 'A new repayment operation starts reserved' USING ERRCODE = '23514';
        END IF;
        IF NEW.adopted AND (NEW.sequence <> 1 OR NEW.refund_id IS NULL) THEN
          RAISE EXCEPTION 'Only the legacy first operation is adopted, with its refund' USING ERRCODE = '23514';
        END IF;
        RETURN NEW;
      END IF;

      IF (NEW.never_fulfilled_capture_id, NEW.payment_id, NEW.sequence, NEW.amount_cents, NEW.currency,
          NEW.idempotency_key, NEW.source, NEW.adopted, NEW.created_at) IS DISTINCT FROM
         (OLD.never_fulfilled_capture_id, OLD.payment_id, OLD.sequence, OLD.amount_cents, OLD.currency,
          OLD.idempotency_key, OLD.source, OLD.adopted, OLD.created_at) THEN
        RAISE EXCEPTION 'A repayment operation''s identity is immutable' USING ERRCODE = '23514';
      END IF;
      IF OLD.refund_id IS NOT NULL AND NEW.refund_id IS DISTINCT FROM OLD.refund_id THEN
        RAISE EXCEPTION 'A repayment operation''s refund is set once' USING ERRCODE = '23514';
      END IF;
      IF NEW.submission_count < OLD.submission_count THEN
        RAISE EXCEPTION 'Submission counts never decrease' USING ERRCODE = '23514';
      END IF;
      IF OLD.state IN ('succeeded', 'failed_terminal') AND NEW.state IS DISTINCT FROM OLD.state THEN
        RAISE EXCEPTION 'A verified repayment outcome is final' USING ERRCODE = '23514';
      END IF;
      IF NEW.state IS DISTINCT FROM OLD.state AND NOT (
          -- reserved -> succeeded records a provider fact that arrived without
          -- this operation's own send; it is never refused, and is audited.
          (OLD.state = 'reserved' AND NEW.state IN ('submitting', 'failed_terminal', 'succeeded')) OR
          (OLD.state = 'submitting' AND NEW.state IN ('unknown', 'succeeded', 'failed_terminal')) OR
          (OLD.state = 'unknown' AND NEW.state IN ('submitting', 'succeeded', 'failed_terminal'))) THEN
        RAISE EXCEPTION 'Repayment operation cannot move from % to %', OLD.state, NEW.state USING ERRCODE = '23514';
      END IF;
      -- Only the gate sends, and each send is counted once: entering
      -- "submitting", or re-sending a stale "submitting" after the in-flight
      -- bound, adds exactly one.
      IF NEW.state = 'submitting' AND OLD.state <> 'submitting' AND NEW.submission_count <> OLD.submission_count + 1 THEN
        RAISE EXCEPTION 'Each submission is counted once' USING ERRCODE = '23514';
      END IF;
      IF NEW.submission_count <> OLD.submission_count AND
          (NEW.state <> 'submitting' OR NEW.submission_count <> OLD.submission_count + 1) THEN
        RAISE EXCEPTION 'Submissions are counted only by the gate, one at a time' USING ERRCODE = '23514';
      END IF;
      RETURN NEW;
    END;
    $$;
    DROP TRIGGER IF EXISTS repayment_operations_check ON repayment_operations;
    CREATE TRIGGER repayment_operations_check BEFORE INSERT OR UPDATE OR DELETE ON repayment_operations
      FOR EACH ROW EXECUTE FUNCTION hafapass_check_repayment_operation();
    CREATE OR REPLACE TRIGGER repayment_operations_no_truncate BEFORE TRUNCATE ON repayment_operations
      FOR EACH STATEMENT EXECUTE FUNCTION hafapass_append_only_truncate();

    CREATE OR REPLACE FUNCTION hafapass_refund_repayment_fence() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      op repayment_operations%ROWTYPE;
      inbound boolean;
    BEGIN
      IF NEW.repayment_operation_id IS NOT NULL AND
          (TG_OP = 'INSERT' OR NEW.repayment_operation_id IS DISTINCT FROM OLD.repayment_operation_id) THEN
        IF TG_OP = 'UPDATE' AND OLD.repayment_operation_id IS NOT NULL THEN
          RAISE EXCEPTION 'A refund''s repayment operation is set once' USING ERRCODE = '23514';
        END IF;
        SELECT * INTO op FROM repayment_operations WHERE id = NEW.repayment_operation_id;
        IF NOT FOUND OR op.payment_id IS DISTINCT FROM NEW.payment_id OR op.idempotency_key <> NEW.idempotency_key
            OR op.amount_cents <> NEW.amount_cents OR op.currency <> NEW.currency THEN
          RAISE EXCEPTION 'A refund matches its repayment operation exactly' USING ERRCODE = '23514';
        END IF;
      ELSIF TG_OP = 'UPDATE' AND OLD.repayment_operation_id IS NOT NULL AND NEW.repayment_operation_id IS NULL THEN
        RAISE EXCEPTION 'A refund''s repayment operation is set once' USING ERRCODE = '23514';
      END IF;

      IF NOT hafapass_fenced_payment(NEW.payment_id) THEN
        RETURN NEW;
      END IF;
      -- Provider evidence passes only when positively identified: a row that
      -- carries the provider's refund ID, or the insert of an inbound record
      -- (provider:stripe:refund:<id>), which never reaches the gate.
      IF NEW.provider_refund_id IS NOT NULL THEN
        RETURN NEW;
      END IF;
      inbound := NEW.idempotency_key LIKE 'provider:stripe:refund:%';
      IF TG_OP = 'INSERT' AND inbound THEN
        RETURN NEW;
      END IF;
      IF TG_OP = 'INSERT' AND NEW.repayment_operation_id IS NULL THEN
        RAISE EXCEPTION 'Repayment fence: this payment is returned only through a repayment operation'
          USING ERRCODE = '23514';
      END IF;
      IF NEW.failure_code = 'provider_result_unknown' AND
          (TG_OP = 'INSERT' OR OLD.failure_code IS DISTINCT FROM 'provider_result_unknown') THEN
        IF NEW.repayment_operation_id IS NULL THEN
          RAISE EXCEPTION 'Repayment fence: this refund cannot be submitted' USING ERRCODE = '23514';
        END IF;
        SELECT * INTO op FROM repayment_operations WHERE id = NEW.repayment_operation_id;
        IF op.state <> 'submitting' THEN
          RAISE EXCEPTION 'Repayment fence: only the operation gate submits this refund' USING ERRCODE = '23514';
        END IF;
      END IF;
      RETURN NEW;
    END;
    $$;
    DROP TRIGGER IF EXISTS refunds_repayment_fence ON refunds;
    CREATE TRIGGER refunds_repayment_fence BEFORE INSERT OR UPDATE OF failure_code, repayment_operation_id, provider_refund_id ON refunds
      FOR EACH ROW EXECUTE FUNCTION hafapass_refund_repayment_fence();

    -- P10 strict for every payout writer, old or new: no payout on an event
    -- with an open never-fulfilled item is created, released from hold or
    -- submitted. Holding, failing, reversing and recording a transfer that
    -- already left are not refused here (the application guards paid
    -- recording with the existing queue rule).
    CREATE OR REPLACE FUNCTION hafapass_payout_repayment_fence() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF NEW.status NOT IN (0, 1) OR
          (TG_OP = 'UPDATE' AND NEW.status = OLD.status) THEN
        RETURN NEW;
      END IF;
      IF EXISTS (SELECT 1 FROM reconciliation_exceptions re
          WHERE re.status = 0 AND re.code IN ('late_payment_success_after_inventory_release', 'late_payment_success_after_hold_expiry', 'pass_all_included_nights_cancelled', 'unfulfilled_second_capture', 'never_fulfilled_ownership_ambiguous', 'never_fulfilled_classification_quarantined', 'never_fulfilled_return_quarantined', 'never_fulfilled_backfill_ambiguous', 'never_fulfilled_backfill_restatement', 'never_fulfilled_repayment_reopened', 'never_fulfilled_sale_effects_held')
            AND (re.order_id IN (SELECT id FROM orders WHERE event_id = NEW.event_id)
              OR re.payment_id IN (SELECT p.id FROM payments p JOIN orders o ON o.id = p.order_id
                WHERE o.event_id = NEW.event_id))) THEN
        RAISE EXCEPTION 'Repayment fence: a buyer repayment on this event is unresolved' USING ERRCODE = '23514';
      END IF;
      RETURN NEW;
    END;
    $$;
    DROP TRIGGER IF EXISTS payouts_repayment_fence ON payouts;
    CREATE TRIGGER payouts_repayment_fence BEFORE INSERT OR UPDATE OF status ON payouts
      FOR EACH ROW EXECUTE FUNCTION hafapass_payout_repayment_fence();
    -- The payment that may change the sale's items, tickets and commission:
    -- the order's recorded fulfilling payment; an order-scope never-
    -- fulfilled capture (there is no sale to damage); or, with no fulfilling
    -- payment recorded, the order's only captured payment of its mode, and
    -- for a fenced payment only when the order was never fulfilled.
    -- Payment.live_or_legacy_capture's mode rule: a test or simulated
    -- capture never competes with a live one for the same sale.
    CREATE OR REPLACE FUNCTION hafapass_live_or_legacy(environment text, payload jsonb) RETURNS boolean
    LANGUAGE sql IMMUTABLE AS $$
      SELECT COALESCE(environment = 'live', false) OR (environment IS NULL
        AND payload->>'livemode' IS DISTINCT FROM 'false' AND payload->>'simulated' IS DISTINCT FROM 'true')
    $$;

    CREATE OR REPLACE FUNCTION hafapass_sale_owner_payment(target bigint) RETURNS boolean
    LANGUAGE sql STABLE AS $$
      SELECT COALESCE((
        SELECT CASE
          WHEN o.fulfilled_by_payment_id IS NOT NULL THEN o.fulfilled_by_payment_id = p.id
          WHEN EXISTS (SELECT 1 FROM never_fulfilled_captures c WHERE c.payment_id = p.id AND c.capture_scope = 'order')
            THEN true
          ELSE NOT EXISTS (SELECT 1 FROM payments other WHERE other.order_id = p.order_id AND other.id <> p.id
              AND other.status IN (1, 4, 5)
              AND hafapass_live_or_legacy(other.provider_environment, other.provider_payload)
                = hafapass_live_or_legacy(p.provider_environment, p.provider_payload))
            AND (NOT hafapass_fenced_payment(p.id) OR (o.completed_at IS NULL
              AND NOT EXISTS (SELECT 1 FROM tickets t WHERE t.order_id = o.id AND t.status <> 2)))
        END
        FROM payments p JOIN orders o ON o.id = p.order_id WHERE p.id = target), false)
    $$;

    CREATE OR REPLACE FUNCTION hafapass_sale_effect_guard() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      origin_payment bigint;
    BEGIN
      IF TG_TABLE_NAME = 'tickets' THEN
        IF NOT EXISTS (SELECT 1 FROM disputes d WHERE d.order_id = NEW.order_id AND d.status = 2
            AND (d.payment_id IS NULL OR hafapass_sale_owner_payment(d.payment_id))) THEN
          RAISE EXCEPTION 'Sale ownership: a lost dispute on another payment cannot cancel this order''s tickets'
            USING ERRCODE = '23514';
        END IF;
        RETURN NEW;
      END IF;
      IF NEW.refund_id IS NOT NULL THEN
        SELECT payment_id INTO origin_payment FROM refunds WHERE id = NEW.refund_id;
      ELSIF TG_TABLE_NAME = 'ticket_inventory_retentions' THEN
        SELECT payment_id INTO origin_payment FROM disputes WHERE id = NEW.dispute_id;
      END IF;
      IF origin_payment IS NOT NULL AND NOT hafapass_sale_owner_payment(origin_payment) THEN
        RAISE EXCEPTION 'Sale ownership: payment % does not own this sale', origin_payment USING ERRCODE = '23514';
      END IF;
      RETURN NEW;
    END;
    $$;
    DROP TRIGGER IF EXISTS refund_items_sale_ownership ON refund_items;
    CREATE TRIGGER refund_items_sale_ownership BEFORE INSERT ON refund_items
      FOR EACH ROW EXECUTE FUNCTION hafapass_sale_effect_guard();
    DROP TRIGGER IF EXISTS promoter_commission_entries_sale_ownership ON promoter_commission_entries;
    CREATE TRIGGER promoter_commission_entries_sale_ownership BEFORE INSERT ON promoter_commission_entries
      FOR EACH ROW WHEN (NEW.refund_id IS NOT NULL) EXECUTE FUNCTION hafapass_sale_effect_guard();
    DROP TRIGGER IF EXISTS ticket_inventory_retentions_sale_ownership ON ticket_inventory_retentions;
    CREATE TRIGGER ticket_inventory_retentions_sale_ownership BEFORE INSERT ON ticket_inventory_retentions
      FOR EACH ROW EXECUTE FUNCTION hafapass_sale_effect_guard();
    DROP TRIGGER IF EXISTS tickets_dispute_sale_ownership ON tickets;
    CREATE TRIGGER tickets_dispute_sale_ownership BEFORE UPDATE OF status ON tickets
      FOR EACH ROW WHEN (NEW.status = 2 AND OLD.status IS DISTINCT FROM NEW.status
        AND NEW.cancellation_reason = 'payment_dispute_lost')
      EXECUTE FUNCTION hafapass_sale_effect_guard();

    -- When the event's earliest open blocking never-fulfilled item opened,
    -- or NULL when nothing blocks it.
    CREATE OR REPLACE FUNCTION hafapass_payout_block_start(target_event bigint) RETURNS timestamp
    LANGUAGE sql STABLE AS $$
      SELECT MIN(re.created_at) FROM reconciliation_exceptions re
        WHERE re.status = 0 AND re.code IN ('late_payment_success_after_inventory_release', 'late_payment_success_after_hold_expiry', 'pass_all_included_nights_cancelled', 'unfulfilled_second_capture', 'never_fulfilled_ownership_ambiguous', 'never_fulfilled_classification_quarantined', 'never_fulfilled_return_quarantined', 'never_fulfilled_backfill_ambiguous', 'never_fulfilled_backfill_restatement', 'never_fulfilled_repayment_reopened', 'never_fulfilled_sale_effects_held')
          AND (re.order_id IN (SELECT id FROM orders WHERE event_id = target_event)
            OR re.payment_id IN (SELECT p.id FROM payments p JOIN orders o ON o.id = p.order_id
              WHERE o.event_id = target_event))
    $$;

    -- An event whose never-fulfilled order is in a status the 7bcd97c2
    -- settlement reader counts as a sale (completed, refunded or partially
    -- refunded). That reader would pay the organizer its proceeds, so only a
    -- reader that excludes them (this release's Settlements::Finalizer and
    -- PayoutCreator, which name themselves in hafapass.settlement_reader)
    -- may finalize its statement or create a payout on it. This keeps the
    -- fence across a rollback until the A2 readers (A1-R1 review finding 2).
    CREATE OR REPLACE FUNCTION hafapass_settlement_reader_required(target_event bigint) RETURNS boolean
    LANGUAGE sql STABLE AS $$
      SELECT EXISTS (SELECT 1 FROM orders o WHERE o.event_id = target_event AND o.never_fulfilled_at IS NOT NULL
          AND o.status IN (1, 2, 4))
        AND current_setting('hafapass.settlement_reader', true) IS DISTINCT FROM 'nfc-a1r1'
    $$;

    -- P10 strict for every payout writer, old or new. Refused on an event
    -- with an open blocking item: creating a payout; releasing a held one;
    -- and moving one to processing or paid, unless its submission was
    -- authorized before the earliest open item. That is the outcome of a
    -- request already sent (or money that already left), recorded with its
    -- evidence, never a new payment. Holding, failing and reversing are
    -- never refused.
    CREATE OR REPLACE FUNCTION hafapass_payout_repayment_fence() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      block_start timestamp;
    BEGIN
      IF TG_OP = 'INSERT' AND hafapass_settlement_reader_required(NEW.event_id) THEN
        RAISE EXCEPTION 'Repayment fence: this event''s payouts need the never-fulfilled settlement reader'
          USING ERRCODE = '23514';
      END IF;
      IF NEW.status NOT IN (0, 1, 2) OR
          (TG_OP = 'UPDATE' AND NEW.status = OLD.status) THEN
        RETURN NEW;
      END IF;
      block_start := hafapass_payout_block_start(NEW.event_id);
      IF block_start IS NULL THEN
        RETURN NEW;
      END IF;
      IF TG_OP = 'UPDATE' AND ((NEW.status = 1 AND OLD.status = 0)
            OR (NEW.status = 2 AND OLD.status IN (0, 1, 5)))
          AND EXISTS (SELECT 1 FROM audit_logs a
          WHERE a.auditable_type = 'Payout' AND a.auditable_id = NEW.id AND a.action = 'payout.submission_requested'
            AND a.occurred_at < block_start) THEN
        RETURN NEW;
      END IF;
      RAISE EXCEPTION 'Repayment fence: a buyer repayment on this event is unresolved' USING ERRCODE = '23514';
    END;
    $$;
    DROP TRIGGER IF EXISTS payouts_repayment_fence ON payouts;
    CREATE TRIGGER payouts_repayment_fence BEFORE INSERT OR UPDATE OF status ON payouts
      FOR EACH ROW EXECUTE FUNCTION hafapass_payout_repayment_fence();

    -- The actual submission authorization of both releases is this audit
    -- row, written under the payout lock before the gateway call; a pending
    -- payout is submitted without a status change.
    CREATE OR REPLACE FUNCTION hafapass_payout_submission_fence() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF hafapass_payout_block_start((SELECT event_id FROM payouts WHERE id = NEW.auditable_id)) IS NOT NULL THEN
        RAISE EXCEPTION 'Repayment fence: a buyer repayment on this event is unresolved' USING ERRCODE = '23514';
      END IF;
      RETURN NEW;
    END;
    $$;
    DROP TRIGGER IF EXISTS audit_logs_payout_submission_fence ON audit_logs;
    CREATE TRIGGER audit_logs_payout_submission_fence BEFORE INSERT ON audit_logs
      FOR EACH ROW WHEN (NEW.action = 'payout.submission_requested' AND NEW.auditable_type = 'Payout')
      EXECUTE FUNCTION hafapass_payout_submission_fence();

    CREATE OR REPLACE FUNCTION hafapass_settlement_finalization_fence() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF hafapass_payout_block_start(NEW.event_id) IS NOT NULL THEN
        RAISE EXCEPTION 'Repayment fence: a buyer repayment on this event is unresolved' USING ERRCODE = '23514';
      END IF;
      IF hafapass_settlement_reader_required(NEW.event_id) THEN
        RAISE EXCEPTION 'Repayment fence: this event''s statement needs the never-fulfilled settlement reader'
          USING ERRCODE = '23514';
      END IF;
      RETURN NEW;
    END;
    $$;
    DROP TRIGGER IF EXISTS settlements_finalization_fence ON settlements;
    CREATE TRIGGER settlements_finalization_fence BEFORE INSERT OR UPDATE OF status ON settlements
      FOR EACH ROW WHEN (NEW.status = 1)
      EXECUTE FUNCTION hafapass_settlement_finalization_fence();

    CREATE OR REPLACE FUNCTION hafapass_evidence_hold_guard() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF current_setting('hafapass.evidence_resolution', true) IS DISTINCT FROM NEW.id::text THEN
        RAISE EXCEPTION 'Evidence hold: % closes only when its evidence is recorded', NEW.code USING ERRCODE = '23514';
      END IF;
      RETURN NEW;
    END;
    $$;
    DROP TRIGGER IF EXISTS reconciliation_exceptions_evidence_hold ON reconciliation_exceptions;
    CREATE TRIGGER reconciliation_exceptions_evidence_hold BEFORE UPDATE OF status ON reconciliation_exceptions
      FOR EACH ROW WHEN (OLD.status = 0 AND NEW.status IS DISTINCT FROM OLD.status
        AND NEW.code IN ('unfulfilled_second_capture', 'never_fulfilled_ownership_ambiguous', 'never_fulfilled_classification_quarantined', 'never_fulfilled_return_quarantined', 'never_fulfilled_backfill_ambiguous', 'never_fulfilled_backfill_restatement', 'never_fulfilled_repayment_reopened', 'never_fulfilled_sale_effects_held'))
      EXECUTE FUNCTION hafapass_evidence_hold_guard();

    -- An outbound row of a fenced payment gets a provider refund ID only
    -- from an exact identity (the provider ID or the row's own metadata
    -- key) that the application matched in this transaction. Never from an
    -- amount and date, and never by an older release's writer.
    CREATE OR REPLACE FUNCTION hafapass_refund_identity_fence() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF NEW.idempotency_key = 'provider:stripe:refund:' || NEW.provider_refund_id
          OR NOT hafapass_fenced_payment(NEW.payment_id)
          OR current_setting('hafapass.refund_identity', true) IS NOT DISTINCT FROM NEW.id::text THEN
        RETURN NEW;
      END IF;
      RAISE EXCEPTION 'Repayment fence: refund % needs an exact provider identity match', NEW.id USING ERRCODE = '23514';
    END;
    $$;
    DROP TRIGGER IF EXISTS refunds_identity_fence ON refunds;
    CREATE TRIGGER refunds_identity_fence BEFORE UPDATE OF provider_refund_id ON refunds
      FOR EACH ROW WHEN (OLD.provider_refund_id IS NULL AND NEW.provider_refund_id IS NOT NULL)
      EXECUTE FUNCTION hafapass_refund_identity_fence();
    -- What the sale's own payment returned (refunds without a payment are
    -- the sale's: cash and manual returns).
    CREATE OR REPLACE FUNCTION hafapass_sale_refund_total(target_order bigint) RETURNS bigint
    LANGUAGE sql STABLE AS $$
      SELECT COALESCE(SUM(r.amount_cents), 0)::bigint FROM refunds r
        WHERE r.order_id = target_order AND r.status = 1
          AND (r.payment_id IS NULL OR hafapass_sale_owner_payment(r.payment_id))
    $$;

    -- An older release sums every same-mode refund on the order, so a refund
    -- on another payment (B) would count toward the sale paid by A and could
    -- mark it fully refunded, cancel its tickets and release its inventory.
    -- Once the order has such a refund, its refund total may not exceed what
    -- the owning payment returned and it may become refunded only when that
    -- covers the total. Orders whose refunds all come from the sale's own
    -- payment are never affected.
    CREATE OR REPLACE FUNCTION hafapass_guard_order_refund_aggregate() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      owned bigint;
    BEGIN
      IF NOT EXISTS (SELECT 1 FROM refunds r WHERE r.order_id = NEW.id AND r.status = 1
          AND r.payment_id IS NOT NULL AND NOT hafapass_sale_owner_payment(r.payment_id)) THEN
        RETURN NEW;
      END IF;
      owned := LEAST(hafapass_sale_refund_total(NEW.id), NEW.total_cents);
      IF (NEW.refund_amount_cents IS DISTINCT FROM OLD.refund_amount_cents AND NEW.refund_amount_cents > owned)
          OR (NEW.status = 2 AND OLD.status IS DISTINCT FROM NEW.status AND owned < NEW.total_cents) THEN
        RAISE EXCEPTION 'Sale ownership: order % refund total would count another payment''s refunds', NEW.id
          USING ERRCODE = '23514';
      END IF;
      RETURN NEW;
    END;
    $$;
    DROP TRIGGER IF EXISTS orders_sale_refund_aggregate ON orders;
    CREATE TRIGGER orders_sale_refund_aggregate BEFORE UPDATE OF status, refund_amount_cents ON orders
      FOR EACH ROW WHEN (OLD.status IS DISTINCT FROM NEW.status OR OLD.refund_amount_cents IS DISTINCT FROM NEW.refund_amount_cents)
      EXECUTE FUNCTION hafapass_guard_order_refund_aggregate();

    -- A real Stripe capture recorded since the A1 capture cutover that no
    -- release classified: on an order another payment fulfilled, or on a sold
    -- order with another capture and no recorded fulfilling payment. 7bcd97c2
    -- acknowledges such a second capture without an exception; this release
    -- classifies or quarantines it (Commerce::NeverFulfilledReconcile).
    CREATE OR REPLACE FUNCTION hafapass_unclassified_capture(target bigint) RETURNS boolean
    LANGUAGE sql STABLE AS $$
      SELECT COALESCE((
        SELECT p.provider = 'stripe' AND p.status IN (1, 4, 5) AND p.capture_recorded_at IS NOT NULL
          AND p.provider_environment IN ('test', 'live') AND p.provider_payment_id IS NOT NULL
          AND NOT starts_with(p.provider_payment_id, 'sim_') AND p.provider_payload->>'simulated' IS DISTINCT FROM 'true'
          AND o.never_fulfilled_at IS NULL
          -- Payment.live_or_legacy_capture's mode rule: a test capture never
          -- competes with a live one for the same sale.
          AND CASE WHEN o.fulfilled_by_payment_id IS NOT NULL THEN o.fulfilled_by_payment_id <> p.id
              AND EXISTS (SELECT 1 FROM payments f WHERE f.id = o.fulfilled_by_payment_id
                AND hafapass_live_or_legacy(f.provider_environment, f.provider_payload)
                  = hafapass_live_or_legacy(p.provider_environment, p.provider_payload))
            ELSE (o.completed_at IS NOT NULL OR o.status IN (1, 2, 4))
              AND EXISTS (SELECT 1 FROM payments other WHERE other.order_id = o.id AND other.id <> p.id
                AND other.status IN (1, 4, 5)
                AND hafapass_live_or_legacy(other.provider_environment, other.provider_payload)
                  = hafapass_live_or_legacy(p.provider_environment, p.provider_payload))
              -- An item on another capture already holds this order.
              AND NOT EXISTS (SELECT 1 FROM reconciliation_exceptions held JOIN payments other ON other.id = held.payment_id
                WHERE other.order_id = o.id AND other.id <> p.id AND held.code IN ('late_payment_success_after_inventory_release', 'late_payment_success_after_hold_expiry', 'pass_all_included_nights_cancelled', 'unfulfilled_second_capture', 'never_fulfilled_ownership_ambiguous', 'never_fulfilled_classification_quarantined', 'never_fulfilled_backfill_ambiguous', 'never_fulfilled_backfill_restatement'))
          END
          AND NOT EXISTS (SELECT 1 FROM never_fulfilled_captures c WHERE c.payment_id = p.id)
          AND NOT EXISTS (SELECT 1 FROM reconciliation_exceptions re WHERE re.payment_id = p.id
            AND re.code IN ('late_payment_success_after_inventory_release', 'late_payment_success_after_hold_expiry', 'pass_all_included_nights_cancelled', 'unfulfilled_second_capture', 'never_fulfilled_ownership_ambiguous', 'never_fulfilled_classification_quarantined', 'never_fulfilled_backfill_ambiguous', 'never_fulfilled_backfill_restatement'))
        FROM payments p JOIN orders o ON o.id = p.order_id WHERE p.id = target), false)
    $$;

    CREATE OR REPLACE FUNCTION hafapass_payout_block_start(target_event bigint) RETURNS timestamp
    LANGUAGE sql STABLE AS $$
      SELECT MIN(started) FROM (
        SELECT re.created_at AS started FROM reconciliation_exceptions re
          WHERE re.status = 0 AND re.code IN ('late_payment_success_after_inventory_release', 'late_payment_success_after_hold_expiry', 'pass_all_included_nights_cancelled', 'unfulfilled_second_capture', 'never_fulfilled_ownership_ambiguous', 'never_fulfilled_classification_quarantined', 'never_fulfilled_return_quarantined', 'never_fulfilled_backfill_ambiguous', 'never_fulfilled_backfill_restatement', 'never_fulfilled_repayment_reopened', 'never_fulfilled_sale_effects_held')
            AND (re.order_id IN (SELECT id FROM orders WHERE event_id = target_event)
              OR re.payment_id IN (SELECT p.id FROM payments p JOIN orders o ON o.id = p.order_id
                WHERE o.event_id = target_event))
        UNION ALL
        SELECT p.capture_recorded_at FROM payments p JOIN orders o ON o.id = p.order_id
          WHERE o.event_id = target_event AND p.capture_recorded_at IS NOT NULL
            AND p.status IN (1, 4, 5) AND hafapass_unclassified_capture(p.id)
      ) blocks
    $$;

    -- P10 strict for every payout writer, old or new. On an event with an
    -- open blocking item: creating a payout, releasing a held one and any
    -- other move to pending, processing or paid is refused, except
    --   pending -> processing: the gateway outcome of a submission
    --     authorized before the earliest open item (a request already sent);
    --   pending, processing or held -> paid: that pre-hold submission, a
    --     transfer time (paid_at) before the earliest open item, and this
    --     release's verified confirmation that the money left before the
    --     hold, named in the same transaction (hafapass.payout_transfer).
    --     A submission authorization does not prove a transfer, and a
    --     timestamp alone proves nothing. 7bcd97c2 never names one.
    -- Holding, failing and reversing are never refused.
    CREATE OR REPLACE FUNCTION hafapass_payout_repayment_fence() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      block_start timestamp;
      submitted_before boolean;
    BEGIN
      IF TG_OP = 'INSERT' AND hafapass_settlement_reader_required(NEW.event_id) THEN
        RAISE EXCEPTION 'Repayment fence: this event''s payouts need the never-fulfilled settlement reader'
          USING ERRCODE = '23514';
      END IF;
      IF NEW.status NOT IN (0, 1, 2) OR
          (TG_OP = 'UPDATE' AND NEW.status = OLD.status) THEN
        RETURN NEW;
      END IF;
      block_start := hafapass_payout_block_start(NEW.event_id);
      IF block_start IS NULL THEN
        RETURN NEW;
      END IF;
      IF TG_OP = 'UPDATE' THEN
        submitted_before := EXISTS (SELECT 1 FROM audit_logs a
          WHERE a.auditable_type = 'Payout' AND a.auditable_id = NEW.id AND a.action = 'payout.submission_requested'
            AND a.occurred_at < block_start);
        IF NEW.status = 1 AND OLD.status = 0 AND submitted_before THEN
          RETURN NEW;
        END IF;
        IF NEW.status = 2
            AND OLD.status IN (0, 1, 5)
            AND submitted_before AND NEW.paid_at IS NOT NULL AND NEW.paid_at < block_start
            AND current_setting('hafapass.payout_transfer', true) IS NOT DISTINCT FROM NEW.id::text THEN
          RETURN NEW;
        END IF;
        IF NEW.status = 2 THEN
          RAISE EXCEPTION 'Repayment fence: payout % needs verified transfer evidence from before the hold', NEW.id
            USING ERRCODE = '23514';
        END IF;
      END IF;
      RAISE EXCEPTION 'Repayment fence: a buyer repayment on this event is unresolved' USING ERRCODE = '23514';
    END;
    $$;
    DROP TRIGGER IF EXISTS payouts_repayment_fence ON payouts;
    CREATE TRIGGER payouts_repayment_fence BEFORE INSERT OR UPDATE OF status ON payouts
      FOR EACH ROW EXECUTE FUNCTION hafapass_payout_repayment_fence();

    -- A signed receipt's provider identity, read from its own payload (the
    -- same fields StripeWebhookProcessor.provider_identity stores). A
    -- capture receipt carries it only when the intent succeeded.
    CREATE OR REPLACE FUNCTION hafapass_keep_receipt_identity() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      object jsonb := OLD.payload -> 'data' -> 'object';
      amount jsonb;
    BEGIN
      IF NEW.provider_payment_intent_id IS NOT NULL OR jsonb_typeof(object) IS DISTINCT FROM 'object'
          OR (OLD.event_type = 'payment_intent.succeeded' AND object->>'status' IS DISTINCT FROM 'succeeded') THEN
        RETURN NEW;
      END IF;
      NEW.provider_payment_intent_id := CASE
        WHEN starts_with(OLD.event_type, 'payment_intent.') THEN NULLIF(object->>'id', '')
        WHEN jsonb_typeof(object->'payment_intent') = 'object' THEN NULLIF(object->'payment_intent'->>'id', '')
        ELSE NULLIF(object->>'payment_intent', '') END;
      IF NEW.provider_payment_intent_id IS NULL THEN
        RETURN NEW;
      END IF;
      amount := CASE OLD.event_type WHEN 'charge.refunded' THEN object->'amount_refunded'
        WHEN 'payment_intent.succeeded' THEN object->'amount_received' ELSE object->'amount' END;
      NEW.provider_object_id := COALESCE(NEW.provider_object_id, NULLIF(object->>'id', ''));
      NEW.provider_livemode := COALESCE(NEW.provider_livemode,
        CASE WHEN OLD.payload ? 'livemode' THEN OLD.payload->'livemode' = 'true'::jsonb END);
      NEW.provider_account_id := COALESCE(NEW.provider_account_id, NULLIF(OLD.payload->>'account', ''));
      NEW.provider_amount_cents := COALESCE(NEW.provider_amount_cents,
        CASE WHEN jsonb_typeof(amount) = 'number' AND (amount #>> '{}') ~ '^[0-9]+$' THEN (amount #>> '{}')::bigint END);
      NEW.provider_currency := COALESCE(NEW.provider_currency, lower(NULLIF(object->>'currency', '')));
      RETURN NEW;
    END;
    $$;
    DROP TRIGGER IF EXISTS webhook_events_keep_identity ON webhook_events;
    CREATE TRIGGER webhook_events_keep_identity BEFORE UPDATE OF payload ON webhook_events
      FOR EACH ROW WHEN (OLD.payload IS DISTINCT FROM NEW.payload
        AND OLD.event_type IN ('payment_intent.succeeded', 'refund.created', 'refund.updated', 'refund.failed', 'charge.refund.updated', 'charge.refunded', 'charge.dispute.created', 'charge.dispute.updated', 'charge.dispute.closed'))
      EXECUTE FUNCTION hafapass_keep_receipt_identity();
    CREATE OR REPLACE FUNCTION hafapass_unclassified_capture(target bigint) RETURNS boolean
    LANGUAGE sql STABLE AS $$
      SELECT COALESCE((
        SELECT p.provider = 'stripe' AND p.status IN (1, 4, 5) AND p.capture_recorded_at IS NOT NULL
          AND p.provider_environment IN ('test', 'live') AND p.provider_payment_id IS NOT NULL
          AND NOT starts_with(p.provider_payment_id, 'sim_') AND p.provider_payload->>'simulated' IS DISTINCT FROM 'true'
          AND CASE
            -- Another payment's order-scope capture marked the order. Every
            -- further capture on it is another order-scope capture
            -- (OrderLifecycle), whatever the order's status since; there is
            -- no sale for a test capture to compete with.
            WHEN o.never_fulfilled_at IS NOT NULL THEN true
            -- Payment.live_or_legacy_capture's mode rule: a test capture never
            -- competes with a live one for the same sale.
            WHEN o.fulfilled_by_payment_id IS NOT NULL THEN o.fulfilled_by_payment_id <> p.id
              AND EXISTS (SELECT 1 FROM payments f WHERE f.id = o.fulfilled_by_payment_id
                AND hafapass_live_or_legacy(f.provider_environment, f.provider_payload)
                  = hafapass_live_or_legacy(p.provider_environment, p.provider_payload))
            ELSE (o.completed_at IS NOT NULL OR o.status IN (1, 2, 4))
              AND EXISTS (SELECT 1 FROM payments other WHERE other.order_id = o.id AND other.id <> p.id
                AND other.status IN (1, 4, 5)
                AND hafapass_live_or_legacy(other.provider_environment, other.provider_payload)
                  = hafapass_live_or_legacy(p.provider_environment, p.provider_payload))
              -- With no recorded fulfilling payment, the order's first capture
              -- of this mode (a capture from before the cutover counts as
              -- first) may be the sale itself: once another capture of this
              -- mode has an item, that first capture alone is no longer an
              -- overlap. Every later capture stays one until it has its own
              -- item, so one payment's item never hides another's liability.
              AND NOT (EXISTS (SELECT 1 FROM reconciliation_exceptions held JOIN payments other ON other.id = held.payment_id
                  WHERE other.order_id = o.id AND other.id <> p.id AND held.code IN ('late_payment_success_after_inventory_release', 'late_payment_success_after_hold_expiry', 'pass_all_included_nights_cancelled', 'unfulfilled_second_capture', 'never_fulfilled_ownership_ambiguous', 'never_fulfilled_classification_quarantined', 'never_fulfilled_backfill_ambiguous', 'never_fulfilled_backfill_restatement')
                    AND hafapass_live_or_legacy(other.provider_environment, other.provider_payload)
                      = hafapass_live_or_legacy(p.provider_environment, p.provider_payload))
                AND NOT EXISTS (SELECT 1 FROM payments earlier WHERE earlier.order_id = o.id AND earlier.id <> p.id
                  AND earlier.status IN (1, 4, 5)
                  AND hafapass_live_or_legacy(earlier.provider_environment, earlier.provider_payload)
                    = hafapass_live_or_legacy(p.provider_environment, p.provider_payload)
                  AND (COALESCE(earlier.capture_recorded_at, '-infinity'::timestamp), earlier.id) < (p.capture_recorded_at, p.id)))
          END
          AND NOT EXISTS (SELECT 1 FROM never_fulfilled_captures c WHERE c.payment_id = p.id)
          AND NOT EXISTS (SELECT 1 FROM reconciliation_exceptions re WHERE re.payment_id = p.id
            AND re.code IN ('late_payment_success_after_inventory_release', 'late_payment_success_after_hold_expiry', 'pass_all_included_nights_cancelled', 'unfulfilled_second_capture', 'never_fulfilled_ownership_ambiguous', 'never_fulfilled_classification_quarantined', 'never_fulfilled_backfill_ambiguous', 'never_fulfilled_backfill_restatement'))
        FROM payments p JOIN orders o ON o.id = p.order_id WHERE p.id = target), false)
    $$;

    -- When an unclassified overlap capture began to overlap, or NULL when the
    -- payment is not one: the later of its own capture and the order's first
    -- other capture that can compete with it, by the predicate's own mode
    -- rule (of its mode; any mode on a marked order). The fulfilling or
    -- marking payment is one of them. A capture from before the cutover has
    -- no recording time and was captured before every recorded one, so it
    -- counts as the earliest (-infinity), never as absent. Recording times
    -- are database-stamped once (payments_capture_recorded_at), so a later
    -- capture only adds a competitor and can only make this earlier.
    CREATE OR REPLACE FUNCTION hafapass_overlap_hold_start(target bigint) RETURNS timestamp
    LANGUAGE sql STABLE AS $$
      SELECT GREATEST(p.capture_recorded_at, (SELECT MIN(COALESCE(other.capture_recorded_at, '-infinity'::timestamp))
          FROM payments other WHERE other.order_id = p.order_id AND other.id <> p.id
            AND other.status IN (1, 4, 5)
            AND (o.never_fulfilled_at IS NOT NULL OR hafapass_live_or_legacy(other.provider_environment, other.provider_payload)
              = hafapass_live_or_legacy(p.provider_environment, p.provider_payload))))
        FROM payments p JOIN orders o ON o.id = p.order_id WHERE p.id = target AND hafapass_unclassified_capture(p.id)
    $$;

    CREATE OR REPLACE FUNCTION hafapass_payout_block_start(target_event bigint) RETURNS timestamp
    LANGUAGE sql STABLE AS $$
      SELECT MIN(started) FROM (
        SELECT LEAST(re.created_at, COALESCE(re.hold_started_at, re.created_at)) AS started
          FROM reconciliation_exceptions re
          WHERE re.status = 0 AND re.code IN ('late_payment_success_after_inventory_release', 'late_payment_success_after_hold_expiry', 'pass_all_included_nights_cancelled', 'unfulfilled_second_capture', 'never_fulfilled_ownership_ambiguous', 'never_fulfilled_classification_quarantined', 'never_fulfilled_return_quarantined', 'never_fulfilled_backfill_ambiguous', 'never_fulfilled_backfill_restatement', 'never_fulfilled_repayment_reopened', 'never_fulfilled_sale_effects_held')
            AND (re.order_id IN (SELECT id FROM orders WHERE event_id = target_event)
              OR re.payment_id IN (SELECT p.id FROM payments p JOIN orders o ON o.id = p.order_id
                WHERE o.event_id = target_event))
        UNION ALL
        SELECT hafapass_overlap_hold_start(p.id) FROM payments p JOIN orders o ON o.id = p.order_id
          WHERE o.event_id = target_event AND p.capture_recorded_at IS NOT NULL
            AND p.status IN (1, 4, 5)
      ) blocks
    $$;

    -- Stamped on insert by the database (whatever value a writer supplies)
    -- and never changed: the earliest overlap start of any unclassified
    -- capture on the payment's order (its own included), or the start of a
    -- blocking item still open on the same payment, whichever is earlier.
    -- The new row is not yet visible here, so the first classifying exception
    -- still sees the overlap it is about to end, and any start it takes out
    -- of the overlap set (its own, or the order's first capture that its
    -- item stops counting) is kept on the row. The items discovery writes
    -- after it (a quarantine, a repayment wait) keep the same start for as
    -- long as the payment's hold stays open. Once every item on the payment
    -- is closed and no capture on the order is unclassified, a later item
    -- starts at its own time.
    CREATE OR REPLACE FUNCTION hafapass_exception_hold_start() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF TG_OP = 'UPDATE' THEN
        IF NEW.hold_started_at IS DISTINCT FROM OLD.hold_started_at THEN
          RAISE EXCEPTION 'An exception''s hold start is recorded once, from its capture' USING ERRCODE = '23514';
        END IF;
        RETURN NEW;
      END IF;
      NEW.hold_started_at := CASE WHEN NEW.payment_id IS NOT NULL AND NEW.code IN ('late_payment_success_after_inventory_release', 'late_payment_success_after_hold_expiry', 'pass_all_included_nights_cancelled', 'unfulfilled_second_capture', 'never_fulfilled_ownership_ambiguous', 'never_fulfilled_classification_quarantined', 'never_fulfilled_return_quarantined', 'never_fulfilled_backfill_ambiguous', 'never_fulfilled_backfill_restatement', 'never_fulfilled_repayment_reopened', 'never_fulfilled_sale_effects_held')
        THEN LEAST((SELECT MIN(hafapass_overlap_hold_start(x.id)) FROM payments x
            WHERE x.order_id = (SELECT target.order_id FROM payments target WHERE target.id = NEW.payment_id)),
          (SELECT MIN(LEAST(re.created_at, COALESCE(re.hold_started_at, re.created_at))) FROM reconciliation_exceptions re
            WHERE re.payment_id = NEW.payment_id AND re.status = 0
              AND re.code IN ('late_payment_success_after_inventory_release', 'late_payment_success_after_hold_expiry', 'pass_all_included_nights_cancelled', 'unfulfilled_second_capture', 'never_fulfilled_ownership_ambiguous', 'never_fulfilled_classification_quarantined', 'never_fulfilled_return_quarantined', 'never_fulfilled_backfill_ambiguous', 'never_fulfilled_backfill_restatement', 'never_fulfilled_repayment_reopened', 'never_fulfilled_sale_effects_held'))) END;
      RETURN NEW;
    END;
    $$;
    DROP TRIGGER IF EXISTS reconciliation_exceptions_hold_start ON reconciliation_exceptions;
    CREATE TRIGGER reconciliation_exceptions_hold_start BEFORE INSERT OR UPDATE OF hold_started_at ON reconciliation_exceptions
      FOR EACH ROW EXECUTE FUNCTION hafapass_exception_hold_start();

    -- The event row every capture holds until it commits (docs/LOCKING.md
    -- rank 2). Already held by this release's payout writers; NOWAIT for an
    -- older writer that holds the payout (rank 3) and would otherwise wait
    -- in reverse order. A row lock taken in this block's subtransaction is
    -- kept when the block returns.
    CREATE OR REPLACE FUNCTION hafapass_lock_payout_event(target_event bigint) RETURNS void
    LANGUAGE plpgsql AS $$
    BEGIN
      PERFORM 1 FROM events WHERE id = target_event FOR NO KEY UPDATE NOWAIT;
    EXCEPTION WHEN lock_not_available THEN
      RAISE EXCEPTION 'Repayment fence: event % has a sale or capture in progress; retry this payout step', target_event
        USING ERRCODE = '55P03';
    END;
    $$;

    -- 20261126140000's fence, after the event lock (finding 3).
    CREATE OR REPLACE FUNCTION hafapass_payout_repayment_fence() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      block_start timestamp;
      submitted_before boolean;
    BEGIN
      IF TG_OP = 'UPDATE' AND (NEW.status = OLD.status
          OR NEW.status NOT IN (0, 1, 2)) THEN
        RETURN NEW;
      END IF;
      -- Lock in one statement; every later statement reads a fresh snapshot.
      PERFORM hafapass_lock_payout_event(NEW.event_id);
      IF TG_OP = 'INSERT' AND hafapass_settlement_reader_required(NEW.event_id) THEN
        RAISE EXCEPTION 'Repayment fence: this event''s payouts need the never-fulfilled settlement reader'
          USING ERRCODE = '23514';
      END IF;
      IF NEW.status NOT IN (0, 1, 2) THEN
        RETURN NEW;
      END IF;
      block_start := hafapass_payout_block_start(NEW.event_id);
      IF block_start IS NULL THEN
        RETURN NEW;
      END IF;
      IF TG_OP = 'UPDATE' THEN
        submitted_before := EXISTS (SELECT 1 FROM audit_logs a
          WHERE a.auditable_type = 'Payout' AND a.auditable_id = NEW.id AND a.action = 'payout.submission_requested'
            AND a.occurred_at < block_start);
        IF NEW.status = 1 AND OLD.status = 0 AND submitted_before THEN
          RETURN NEW;
        END IF;
        IF NEW.status = 2
            AND OLD.status IN (0, 1, 5)
            AND submitted_before AND NEW.paid_at IS NOT NULL AND NEW.paid_at < block_start
            AND current_setting('hafapass.payout_transfer', true) IS NOT DISTINCT FROM NEW.id::text THEN
          RETURN NEW;
        END IF;
        IF NEW.status = 2 THEN
          RAISE EXCEPTION 'Repayment fence: payout % needs verified transfer evidence from before the hold', NEW.id
            USING ERRCODE = '23514';
        END IF;
      END IF;
      RAISE EXCEPTION 'Repayment fence: a buyer repayment on this event is unresolved' USING ERRCODE = '23514';
    END;
    $$;

    CREATE OR REPLACE FUNCTION hafapass_payout_submission_fence() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      target_event bigint;
    BEGIN
      SELECT event_id INTO target_event FROM payouts WHERE id = NEW.auditable_id;
      PERFORM hafapass_lock_payout_event(target_event);
      IF hafapass_payout_block_start(target_event) IS NOT NULL THEN
        RAISE EXCEPTION 'Repayment fence: a buyer repayment on this event is unresolved' USING ERRCODE = '23514';
      END IF;
      RETURN NEW;
    END;
    $$;

    CREATE OR REPLACE FUNCTION hafapass_settlement_finalization_fence() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      PERFORM hafapass_lock_payout_event(NEW.event_id);
      IF hafapass_payout_block_start(NEW.event_id) IS NOT NULL THEN
        RAISE EXCEPTION 'Repayment fence: a buyer repayment on this event is unresolved' USING ERRCODE = '23514';
      END IF;
      IF hafapass_settlement_reader_required(NEW.event_id) THEN
        RAISE EXCEPTION 'Repayment fence: this event''s statement needs the never-fulfilled settlement reader'
          USING ERRCODE = '23514';
      END IF;
      RETURN NEW;
    END;
    $$;
    CREATE OR REPLACE FUNCTION hafapass_commission_entry_v2_guard() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      ref refunds%ROWTYPE;
      dis disputes%ROWTYPE;
      ord orders%ROWTYPE;
      adj promoter_commission_adjustments%ROWTYPE;
      atr referral_attributions%ROWTYPE;
      total_credit bigint;
    BEGIN
      -- Earn (0) and payout (2): never carry direct FKs or finance authorization.
      IF NEW.kind = 0 OR NEW.kind = 2 THEN
        IF NEW.refund_id IS NOT NULL OR NEW.dispute_id IS NOT NULL
            OR NEW.commission_adjustment_id IS NOT NULL
            OR NEW.authorized_by_user_id IS NOT NULL OR NEW.authorization_reason IS NOT NULL THEN
          RAISE EXCEPTION 'Commission guard: kind % must not carry source or authorization fields', NEW.kind
            USING ERRCODE = '23514';
        END IF;
        RETURN NEW;
      END IF;

      -- Refund reversal (1): compatible with legacy no-payment refunds; must
      -- belong to the sale; must be a negative deduction (design-p1 line 185).
      IF NEW.kind = 1 THEN
        IF NEW.refund_id IS NULL THEN
          RAISE EXCEPTION 'Commission guard: a refund reversal needs its refund' USING ERRCODE = '23514';
        END IF;
        IF NEW.amount_cents >= 0 THEN
          RAISE EXCEPTION 'Commission guard: a refund reversal must be a negative deduction'
            USING ERRCODE = '23514';
        END IF;
        IF NEW.dispute_id IS NOT NULL OR NEW.commission_adjustment_id IS NOT NULL
            OR NEW.authorized_by_user_id IS NOT NULL OR NEW.authorization_reason IS NOT NULL THEN
          RAISE EXCEPTION 'Commission guard: a refund reversal does not carry finance authorization fields'
            USING ERRCODE = '23514';
        END IF;
        SELECT * INTO ref FROM refunds WHERE id = NEW.refund_id;
        IF NOT FOUND OR ref.order_id <> NEW.order_id THEN
          RAISE EXCEPTION 'Commission guard: refund % does not belong to order %', NEW.refund_id, NEW.order_id
            USING ERRCODE = '23514';
        END IF;
        IF ref.payment_id IS NOT NULL AND NOT hafapass_sale_owner_payment(ref.payment_id) THEN
          RAISE EXCEPTION 'Sale ownership: refund %''s payment does not own this sale (commission guard)', NEW.refund_id
            USING ERRCODE = '23514';
        END IF;
        RETURN NEW;
      END IF;

      -- Dispute reversal (3): a lost dispute on a payment that owns the sale,
      -- fulfilled sale, not late-won, no open sale-effects hold for this
      -- order at all - the held-release path resolves the hold in the same
      -- transaction before inserting the deduction (design-p1 line 187).
      IF NEW.kind = 3 THEN
        IF NEW.amount_cents >= 0 THEN
          RAISE EXCEPTION 'Commission guard: a dispute reversal must be a negative deduction' USING ERRCODE = '23514';
        END IF;
        IF NEW.refund_id IS NOT NULL OR NEW.commission_adjustment_id IS NOT NULL
            OR NEW.authorized_by_user_id IS NOT NULL OR NEW.authorization_reason IS NOT NULL THEN
          RAISE EXCEPTION 'Commission guard: a dispute reversal uses only its dispute source'
            USING ERRCODE = '23514';
        END IF;
        IF NEW.dispute_id IS NULL THEN
          RAISE EXCEPTION 'Commission guard: a dispute reversal needs its dispute' USING ERRCODE = '23514';
        END IF;
        SELECT * INTO dis FROM disputes WHERE id = NEW.dispute_id;
        IF NOT FOUND OR dis.order_id <> NEW.order_id THEN
          RAISE EXCEPTION 'Commission guard: dispute % does not belong to order %', NEW.dispute_id, NEW.order_id
            USING ERRCODE = '23514';
        END IF;
        IF dis.payment_id IS NULL THEN
          RAISE EXCEPTION 'Commission guard: a new dispute reversal needs a non-null owning payment'
            USING ERRCODE = '23514';
        END IF;
        -- Bind the dispute's owning payment to THIS order AND require the
        -- payment to be captured/partially-refunded/refunded (never pending
        -- or failed). Defense in depth: `Dispute#payment_id` is also readonly
        -- in the Rails model.
        IF NOT EXISTS (SELECT 1 FROM payments p WHERE p.id = dis.payment_id
            AND p.order_id = NEW.order_id
            AND p.status IN (1, 4, 5)) THEN
          RAISE EXCEPTION 'Commission guard: dispute %''s payment is not a captured payment on this order', NEW.dispute_id
            USING ERRCODE = '23514';
        END IF;
        IF NOT hafapass_sale_owner_payment(dis.payment_id) THEN
          RAISE EXCEPTION 'Commission guard: dispute %''s payment does not own this sale', NEW.dispute_id
            USING ERRCODE = '23514';
        END IF;
        -- Verify the write's promoter matches the attribution on this order
        -- (same check kind-4 performs). A kind-3 row for a wrong promoter
        -- on the same order cannot post.
        SELECT * INTO atr FROM referral_attributions WHERE order_id = NEW.order_id;
        IF NOT FOUND OR atr.promoter_id <> NEW.promoter_id THEN
          RAISE EXCEPTION 'Commission guard: dispute reversal promoter does not match this order''s attribution'
            USING ERRCODE = '23514';
        END IF;
        IF dis.status <> 2 THEN
          RAISE EXCEPTION 'Commission guard: dispute % is not in lost state', NEW.dispute_id
            USING ERRCODE = '23514';
        END IF;
        IF dis.loss_reversed_at IS NOT NULL THEN
          RAISE EXCEPTION 'Commission guard: dispute % was late-won; use an approved credit', NEW.dispute_id
            USING ERRCODE = '23514';
        END IF;
        SELECT * INTO ord FROM orders WHERE id = NEW.order_id;
        IF NOT FOUND OR ord.never_fulfilled_at IS NOT NULL THEN
          RAISE EXCEPTION 'Commission guard: dispute % cannot land on a never-fulfilled order', NEW.dispute_id
            USING ERRCODE = '23514';
        END IF;
        -- A fulfilled sale is one with a recorded completion time OR a legacy
        -- settled status (completed/refunded/partially_refunded).
        IF ord.completed_at IS NULL AND ord.status NOT IN (1, 2, 4) THEN
          RAISE EXCEPTION 'Commission guard: dispute % needs a fulfilled sale', NEW.dispute_id
            USING ERRCODE = '23514';
        END IF;
        IF EXISTS (SELECT 1 FROM promoter_commission_entries e
            WHERE e.dispute_id = NEW.dispute_id AND e.kind = 3) THEN
          RAISE EXCEPTION 'Commission guard: dispute % already has a reversal', NEW.dispute_id
            USING ERRCODE = '23514';
        END IF;
        -- Only an open sale-effects hold for THIS dispute refuses the
        -- write. `SaleEffectHold.release_one!` resolves this dispute's own
        -- hold before appending the deduction, so by the time the insert
        -- runs the matching hold is closed. Unrelated holds on the order
        -- (e.g., a held refund on a second payment while a webhook posts a
        -- loss on the owning payment) do not block the deduction. Compared
        -- with text so a non-numeric `source_id` cannot raise a cast error.
        IF EXISTS (SELECT 1 FROM reconciliation_exceptions held
            WHERE held.order_id = NEW.order_id AND held.status = 0
              AND held.code = 'never_fulfilled_sale_effects_held'
              AND held.details->>'source_type' = 'Dispute'
              AND held.details->>'source_id' = NEW.dispute_id::text) THEN
          RAISE EXCEPTION 'Commission guard: dispute % has an unresolved sale-effects hold', NEW.dispute_id
            USING ERRCODE = '23514';
        END IF;
        RETURN NEW;
      END IF;

      -- Reversal credit (4): positive, NULL direct FKs, authorized adjustment
      -- with matching attribution promoter, cumulative kind-4 credits bounded
      -- by the adjustment's authorized budget, late-win adjustment's dispute
      -- (if any) owned by this order and late-won.
      IF NEW.kind = 4 THEN
        IF NEW.amount_cents <= 0 THEN
          RAISE EXCEPTION 'Commission guard: a reversal credit must be positive' USING ERRCODE = '23514';
        END IF;
        IF NEW.refund_id IS NOT NULL OR NEW.dispute_id IS NOT NULL THEN
          RAISE EXCEPTION 'Commission guard: a reversal credit has NULL direct refund and dispute FKs'
            USING ERRCODE = '23514';
        END IF;
        IF NEW.commission_adjustment_id IS NULL OR NEW.authorized_by_user_id IS NULL
            OR NEW.authorization_reason IS NULL OR btrim(NEW.authorization_reason) = '' THEN
          RAISE EXCEPTION 'Commission guard: a reversal credit needs its adjustment, authorizer and reason'
            USING ERRCODE = '23514';
        END IF;
        -- Lock the adjustment row so a concurrent direct-SQL kind-4 insert
        -- against the same adjustment serializes on this row and both
        -- inserts see the same `total_credit` baseline. The service writer
        -- (`CommissionCreditAuthorization`) already holds the order lock and
        -- created the adjustment in the same transaction, so FOR UPDATE on
        -- this row is deadlock-free for the normal path. A raw-SQL writer
        -- reaches the same lock.
        SELECT * INTO adj FROM promoter_commission_adjustments
          WHERE id = NEW.commission_adjustment_id FOR UPDATE;
        IF NOT FOUND OR adj.order_id <> NEW.order_id THEN
          RAISE EXCEPTION 'Commission guard: adjustment % does not belong to order %', NEW.commission_adjustment_id,
            NEW.order_id USING ERRCODE = '23514';
        END IF;
        IF adj.authorized_by_user_id <> NEW.authorized_by_user_id THEN
          RAISE EXCEPTION 'Commission guard: credit authorizer does not match adjustment' USING ERRCODE = '23514';
        END IF;
        SELECT * INTO atr FROM referral_attributions WHERE id = adj.referral_attribution_id;
        IF NOT FOUND OR atr.order_id <> NEW.order_id OR atr.promoter_id <> NEW.promoter_id THEN
          RAISE EXCEPTION 'Commission guard: credit promoter does not match adjustment''s attribution'
            USING ERRCODE = '23514';
        END IF;
        SELECT COALESCE(SUM(amount_cents), 0) INTO total_credit FROM promoter_commission_entries
          WHERE commission_adjustment_id = adj.id AND kind = 4;
        IF total_credit + NEW.amount_cents > adj.authorized_credit_cents THEN
          RAISE EXCEPTION 'Commission guard: adjustment % credit exceeds authorized budget', adj.id
            USING ERRCODE = '23514';
        END IF;
        IF adj.dispute_id IS NOT NULL THEN
          SELECT * INTO dis FROM disputes WHERE id = adj.dispute_id;
          IF NOT FOUND OR dis.order_id <> NEW.order_id OR dis.loss_reversed_at IS NULL THEN
            RAISE EXCEPTION 'Commission guard: adjustment %''s late-win dispute is not resolved on this order', adj.id
              USING ERRCODE = '23514';
          END IF;
        END IF;
        RETURN NEW;
      END IF;

      RAISE EXCEPTION 'Commission guard: unknown kind %', NEW.kind USING ERRCODE = '23514';
    END;
    $$;
    DROP TRIGGER IF EXISTS promoter_commission_entries_sale_ownership ON promoter_commission_entries;
    DROP TRIGGER IF EXISTS promoter_commission_entries_v2_guard ON promoter_commission_entries;
    CREATE TRIGGER promoter_commission_entries_v2_guard BEFORE INSERT ON promoter_commission_entries
      FOR EACH ROW EXECUTE FUNCTION hafapass_commission_entry_v2_guard();
    -- p1.14 same-order integrity: refuse a sale-effect journal row whose
    -- refund/dispute/attribution/promoter crosses orders.
    CREATE OR REPLACE FUNCTION hafapass_commission_sale_effect_same_order_guard() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      atr referral_attributions%ROWTYPE;
      ref_order bigint;
      dis_order bigint;
    BEGIN
      IF NEW.refund_id IS NOT NULL THEN
        SELECT order_id INTO ref_order FROM refunds WHERE id = NEW.refund_id;
        IF ref_order IS NULL OR ref_order <> NEW.order_id THEN
          RAISE EXCEPTION 'Commission sale-effect: refund % does not belong to order %', NEW.refund_id, NEW.order_id
            USING ERRCODE = '23514';
        END IF;
      END IF;
      IF NEW.dispute_id IS NOT NULL THEN
        SELECT order_id INTO dis_order FROM disputes WHERE id = NEW.dispute_id;
        IF dis_order IS NULL OR dis_order <> NEW.order_id THEN
          RAISE EXCEPTION 'Commission sale-effect: dispute % does not belong to order %', NEW.dispute_id, NEW.order_id
            USING ERRCODE = '23514';
        END IF;
      END IF;
      SELECT * INTO atr FROM referral_attributions WHERE id = NEW.referral_attribution_id;
      IF NOT FOUND OR atr.order_id <> NEW.order_id OR atr.promoter_id <> NEW.promoter_id THEN
        RAISE EXCEPTION 'Commission sale-effect: attribution/promoter does not match this order'
          USING ERRCODE = '23514';
      END IF;
      RETURN NEW;
    END;
    $$;
    DROP TRIGGER IF EXISTS promoter_commission_sale_effects_same_order ON promoter_commission_sale_effects;
    CREATE TRIGGER promoter_commission_sale_effects_same_order BEFORE INSERT ON promoter_commission_sale_effects
      FOR EACH ROW EXECUTE FUNCTION hafapass_commission_sale_effect_same_order_guard();
    -- p1.14 same-order integrity on adjustments: the scoped
    -- `reconciliation_exception_id` must belong to the same order (when
    -- carrying an order link).
    CREATE OR REPLACE FUNCTION hafapass_commission_adjustment_same_order_guard() RETURNS trigger
    LANGUAGE plpgsql AS $$
    DECLARE
      excp_order bigint;
    BEGIN
      IF NEW.reconciliation_exception_id IS NOT NULL THEN
        SELECT order_id INTO excp_order FROM reconciliation_exceptions WHERE id = NEW.reconciliation_exception_id;
        -- `IS DISTINCT FROM` treats NULL as a distinct value: a direct writer
        -- cannot attach an exception whose `order_id` is NULL (or whose row is
        -- missing) to a `promoter_commission_adjustment` either.
        IF excp_order IS DISTINCT FROM NEW.order_id THEN
          RAISE EXCEPTION 'Commission adjustment: exception % does not belong to order %', NEW.reconciliation_exception_id, NEW.order_id
            USING ERRCODE = '23514';
        END IF;
      END IF;
      RETURN NEW;
    END;
    $$;
    DROP TRIGGER IF EXISTS promoter_commission_adjustments_same_order ON promoter_commission_adjustments;
    CREATE TRIGGER promoter_commission_adjustments_same_order BEFORE INSERT ON promoter_commission_adjustments
      FOR EACH ROW EXECUTE FUNCTION hafapass_commission_adjustment_same_order_guard();
    -- p1.14 append-only enforcement at the database level. The AppendOnlyRecord
    -- mixin only covers Rails callbacks; these triggers refuse every UPDATE
    -- and DELETE for every writer, including raw SQL and `update_all`.
    DROP TRIGGER IF EXISTS promoter_commission_entries_append_only ON promoter_commission_entries;
    CREATE TRIGGER promoter_commission_entries_append_only BEFORE UPDATE OR DELETE ON promoter_commission_entries
      FOR EACH ROW EXECUTE FUNCTION hafapass_append_only();
    DROP TRIGGER IF EXISTS promoter_commission_sale_effects_append_only ON promoter_commission_sale_effects;
    CREATE TRIGGER promoter_commission_sale_effects_append_only BEFORE UPDATE OR DELETE ON promoter_commission_sale_effects
      FOR EACH ROW EXECUTE FUNCTION hafapass_append_only();
    DROP TRIGGER IF EXISTS promoter_commission_adjustments_append_only ON promoter_commission_adjustments;
    CREATE TRIGGER promoter_commission_adjustments_append_only BEFORE UPDATE OR DELETE ON promoter_commission_adjustments
      FOR EACH ROW EXECUTE FUNCTION hafapass_append_only();
    -- Only the confirmed synthetic-data purge may TRUNCATE these tables; it
    -- sets the same transaction-scoped `hafapass.audit_truncate` opt-in used
    -- by audit_logs/never_fulfilled_captures.
    DROP TRIGGER IF EXISTS promoter_commission_entries_no_truncate ON promoter_commission_entries;
    CREATE TRIGGER promoter_commission_entries_no_truncate BEFORE TRUNCATE ON promoter_commission_entries
      FOR EACH STATEMENT EXECUTE FUNCTION hafapass_append_only_truncate();
    DROP TRIGGER IF EXISTS promoter_commission_sale_effects_no_truncate ON promoter_commission_sale_effects;
    CREATE TRIGGER promoter_commission_sale_effects_no_truncate BEFORE TRUNCATE ON promoter_commission_sale_effects
      FOR EACH STATEMENT EXECUTE FUNCTION hafapass_append_only_truncate();
    DROP TRIGGER IF EXISTS promoter_commission_adjustments_no_truncate ON promoter_commission_adjustments;
    CREATE TRIGGER promoter_commission_adjustments_no_truncate BEFORE TRUNCATE ON promoter_commission_adjustments
      FOR EACH STATEMENT EXECUTE FUNCTION hafapass_append_only_truncate();
  SQL

end
