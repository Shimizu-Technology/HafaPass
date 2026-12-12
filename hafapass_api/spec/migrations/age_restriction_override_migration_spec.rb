# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Age restriction override migrations", :non_transactional do
  self.use_transactional_tests = false

  let(:connection) { ActiveRecord::Base.connection }
  let(:migration_context) { ActiveRecord::MigrationContext.new(Rails.root.join("db/migrate")) }

  after do
    begin
      migration_context.migrate
    rescue => e
      Rails.logger.warn("[Migration spec restore] #{e.message}")
    end
  end

  it "migrates down both versions and back up without schema drift" do
    expect(column_exists?("ticket_types", "age_restriction_override")).to be true

    migration_context.migrate(20261204032200)

    expect(column_exists?("ticket_types", "age_restriction_override")).to be false

    migration_context.migrate

    expect(column_exists?("ticket_types", "age_restriction_override")).to be true
    expect(constraint_valid?("ticket_types", "ticket_types_age_restriction_override_valid")).to be true
  end

  private

  def column_exists?(table, column)
    connection.column_exists?(table.to_sym, column.to_sym)
  end

  def constraint_valid?(table, name)
    result = connection.select_value(<<~SQL)
      SELECT convalidated FROM pg_constraint
      WHERE conrelid = '#{table}'::regclass AND conname = '#{name}'
    SQL
    result == true
  end
end
