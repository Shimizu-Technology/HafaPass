# frozen_string_literal: true

class AddVoidedAtToOfflineCashPacks < ActiveRecord::Migration[8.0]
  def change
    add_column :offline_cash_packs, :voided_at, :datetime
  end
end
