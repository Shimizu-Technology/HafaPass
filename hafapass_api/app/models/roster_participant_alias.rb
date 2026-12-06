# frozen_string_literal: true

class RosterParticipantAlias < ApplicationRecord
  ALIAS_KINDS = %w[member_id registration_number].freeze

  belongs_to :organization
  belongs_to :event
  belongs_to :roster_participant

  validates :alias_kind, inclusion: { in: ALIAS_KINDS }
  validates :alias_digest, presence: true, length: { is: 64 }
  validate :source_scope_consistency

  scope :active_aliases, -> { where(active: true) }

  private

  def source_scope_consistency
    if alias_kind == "member_id"
      errors.add(:source_scope, "must be nil for member_id aliases") if source_scope.present?
    elsif alias_kind == "registration_number"
      unless RosterImportPreview::SOURCE_SCOPES.include?(source_scope)
        errors.add(:source_scope, "must be 'gi' or 'no_gi' for registration_number aliases")
      end
    end
  end
end
