# frozen_string_literal: true

class RosterImportRow < ApplicationRecord
  OUTCOMES = %w[ready repeated excluded review invalid].freeze
  EMAIL_CHOICES = %w[use_email issue_without_email needs_resolution none].freeze
  REASON_CODES = %w[
    missing_email
    invalid_email
    duplicate_member_id
    duplicate_registration_number
    conflicting_aliases
    possible_duplicate_name_email
    status_excluded
    status_unknown
    missing_name
    name_too_long
    control_characters
  ].freeze

  belongs_to :roster_import_preview
  belongs_to :event

  encrypts :display_name
  encrypts :email

  validates :row_number, numericality: { only_integer: true, greater_than_or_equal_to: 1 }
  validates :outcome, inclusion: { in: OUTCOMES }
  validates :email_choice, inclusion: { in: EMAIL_CHOICES }
  validates :source_scope, inclusion: { in: RosterImportPreview::SOURCE_SCOPES }
  validates :reason_code, inclusion: { in: REASON_CODES }, allow_nil: true
  validates :member_id_digest, length: { is: 64 }, allow_nil: true
  validates :registration_number_digest, length: { is: 64 }, allow_nil: true
  validates :duplicate_of_row_number, numericality: { only_integer: true, greater_than_or_equal_to: 1 }, allow_nil: true

  def resolvable_for_no_email?
    %w[missing_email invalid_email].include?(reason_code) &&
      %w[review ready].include?(outcome) &&
      email.nil?
  end
end
