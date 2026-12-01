# frozen_string_literal: true

# Validates Waivers v2 check constraints and foreign keys added unvalidated in
# 20261202200000 so existing rows are checked without blocking writes.
class ValidateWaiversV2Constraints < ActiveRecord::Migration[8.1]
  CONSTRAINTS = {
    event_waivers: %w[event_waivers_collect_minor_age_mode_valid],
    tickets: %w[tickets_waiver_generation_non_negative],
    waiver_acceptances: %w[
      waiver_acceptances_signing_method_valid
      waiver_acceptances_holder_generation_non_negative
      waiver_acceptances_pass_admission_number_positive
      waiver_acceptances_minor_age_range
    ]
  }.freeze

  def up
    CONSTRAINTS.each do |table, names|
      names.each { |name| validate_check_constraint table, name: name }
    end
    validate_foreign_key :waiver_acceptances, :tickets
    validate_foreign_key :waiver_acceptances, :waiver_signing_links
  end

  def down
    # Validation cannot be undone; constraints remain until 20261202200000 rolls back.
  end
end
