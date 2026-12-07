# frozen_string_literal: true

class ValidateSponsorClaimConstraints < ActiveRecord::Migration[8.1]
  def up
    validate_foreign_key :orders, :sponsor_claims
    safety_assured do
      execute "ALTER TABLE orders VALIDATE CONSTRAINT orders_sponsor_claim_fields_together"
    end
  end

  def down
    # Validation is non-destructive; nothing to undo.
  end
end
