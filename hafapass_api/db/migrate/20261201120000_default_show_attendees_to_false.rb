# frozen_string_literal: true

class DefaultShowAttendeesToFalse < ActiveRecord::Migration[8.1]
  def change
    change_column_default :events, :show_attendees, from: true, to: false
  end
end
