# frozen_string_literal: true

class AddAuthorizationStartedAtToScannerDevices < ActiveRecord::Migration[8.1]
  def change
    add_column :scanner_devices, :authorization_started_at, :datetime
  end
end
