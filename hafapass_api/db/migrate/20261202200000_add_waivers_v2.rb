# frozen_string_literal: true

# Waivers v2: per-ticket participant acceptances with typed signatures and
# optional guardian consent, ticket-type scoping, sign-later links, and
# transfer-safe holder generations. Additive and safe for a rolling deploy:
# existing per-order acceptances remain valid and readable, and the previous
# release ignores the new columns and table. Indexes and constraint validations
# run in 20261202200100 and 20261202200200 so writes are never blocked.
class AddWaiversV2 < ActiveRecord::Migration[8.1]
  def change
    add_column :event_waivers, :ticket_type_ids, :jsonb, default: [], null: false
    add_column :event_waivers, :collect_minor_age_mode, :string, default: "none", null: false
    add_check_constraint :event_waivers,
      "collect_minor_age_mode IN ('none', 'age', 'dob')",
      name: "event_waivers_collect_minor_age_mode_valid", validate: false

    add_column :tickets, :waiver_generation, :integer, default: 0, null: false
    add_check_constraint :tickets,
      "waiver_generation >= 0",
      name: "tickets_waiver_generation_non_negative", validate: false

    add_column :waiver_acceptances, :ticket_id, :bigint
    add_column :waiver_acceptances, :holder_generation, :integer, default: 0, null: false
    add_column :waiver_acceptances, :pass_admission_number, :integer, default: 1, null: false
    add_column :waiver_acceptances, :participant_name, :string
    add_column :waiver_acceptances, :signed_name, :string
    add_column :waiver_acceptances, :is_minor, :boolean, default: false, null: false
    add_column :waiver_acceptances, :minor_age, :integer
    add_column :waiver_acceptances, :minor_date_of_birth, :date
    add_column :waiver_acceptances, :guardian_name, :string
    add_column :waiver_acceptances, :guardian_signed_name, :string
    add_column :waiver_acceptances, :guardian_relationship, :string
    add_column :waiver_acceptances, :ip_address, :string
    add_column :waiver_acceptances, :user_agent, :string
    add_column :waiver_acceptances, :signing_method, :string, default: "checkout", null: false
    add_column :waiver_acceptances, :retention_anonymized_at, :datetime

    add_foreign_key :waiver_acceptances, :tickets, validate: false
    add_check_constraint :waiver_acceptances,
      "signing_method IN ('checkout', 'sign_later_link', 'legacy_order')",
      name: "waiver_acceptances_signing_method_valid", validate: false
    add_check_constraint :waiver_acceptances,
      "holder_generation >= 0",
      name: "waiver_acceptances_holder_generation_non_negative", validate: false
    add_check_constraint :waiver_acceptances,
      "pass_admission_number >= 1",
      name: "waiver_acceptances_pass_admission_number_positive", validate: false
    add_check_constraint :waiver_acceptances,
      "minor_age IS NULL OR (minor_age >= 0 AND minor_age <= 17)",
      name: "waiver_acceptances_minor_age_range", validate: false

    create_table :waiver_signing_links do |t|
      t.references :ticket, null: false, foreign_key: true
      t.references :order, null: false, foreign_key: true
      t.references :event, null: false, foreign_key: true
      t.string :token_digest, null: false
      t.integer :token_version, null: false, default: 1
      t.string :token_salt, null: false
      t.integer :holder_generation, null: false, default: 0
      t.integer :pass_admission_number, null: false, default: 1
      t.string :recipient_email, null: false
      t.string :participant_name
      t.string :locale, null: false, default: "en"
      t.datetime :sent_at
      t.datetime :last_resent_at
      t.datetime :reminder_72h_sent_at
      t.datetime :reminder_24h_sent_at
      t.datetime :used_at
      t.datetime :revoked_at
      t.datetime :expires_at, null: false
      t.datetime :retention_anonymized_at
      t.timestamps
    end

    add_index :waiver_signing_links, :token_digest, unique: true
    add_index :waiver_signing_links, [:ticket_id, :holder_generation, :pass_admission_number],
      unique: true, where: "revoked_at IS NULL AND used_at IS NULL",
      name: "index_waiver_signing_links_active_per_ticket_generation"
    add_index :waiver_signing_links, [:event_id, :used_at, :revoked_at],
      name: "index_waiver_signing_links_on_event_active"
    add_check_constraint :waiver_signing_links, "holder_generation >= 0",
      name: "waiver_signing_links_holder_generation_non_negative"
    add_check_constraint :waiver_signing_links, "pass_admission_number >= 1",
      name: "waiver_signing_links_pass_admission_number_positive"
    add_check_constraint :waiver_signing_links, "token_version >= 1",
      name: "waiver_signing_links_token_version_positive"
    add_check_constraint :waiver_signing_links, "char_length(token_digest) = 64",
      name: "waiver_signing_links_token_digest_length"

    add_column :waiver_acceptances, :waiver_signing_link_id, :bigint
    add_column :waiver_acceptances, :signing_link_recipient_email, :string
    add_foreign_key :waiver_acceptances, :waiver_signing_links, validate: false
  end
end
