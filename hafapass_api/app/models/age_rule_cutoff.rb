# frozen_string_literal: true

# Append-only history of effective age rules for every direct and pass-child
# admission pair (admission event + selling ticket type). The classifier walks
# `pair_history` to decide whether a journal line's sale instant was pre- or
# post-cutoff. A row with `provenance: "preexisting_unknown"` and null
# `effective_at` records that an already-restricted rule existed at the first
# verified cutover, with no reliable instant for comparison.
class AgeRuleCutoff < ApplicationRecord
  PROVENANCES = %w[locked_edit historical_evidence preexisting_unknown].freeze

  belongs_to :admission_event, class_name: "Event"
  belongs_to :selling_ticket_type, class_name: "TicketType"

  validates :revision, numericality: { only_integer: true, greater_than: 0 }
  validates :previous_min_age, inclusion: { in: [0, 18, 21] }
  validates :current_min_age, inclusion: { in: [0, 18, 21] }
  validates :provenance, inclusion: { in: PROVENANCES }
  validates :observed_at, presence: true
  validate :effective_timestamp_matches_provenance

  scope :for_pair, lambda { |admission_event_id:, selling_ticket_type_id:|
    where(admission_event_id: admission_event_id, selling_ticket_type_id: selling_ticket_type_id)
  }

  # Ordered history for a sale-time trusted-bounds walk. The ambiguous
  # `preexisting_unknown` baseline sorts first so the classifier applies it as
  # the restricted baseline until a proven-effective cutoff later in the row set.
  def self.ordered_pair_history(admission_event_id:, selling_ticket_type_id:)
    for_pair(admission_event_id: admission_event_id, selling_ticket_type_id: selling_ticket_type_id)
      .order(Arel.sql("effective_at ASC NULLS FIRST, revision ASC"))
  end

  def tightening?
    current_min_age > previous_min_age && effective_at.present?
  end

  private

  def effective_timestamp_matches_provenance
    if provenance == "preexisting_unknown"
      errors.add(:effective_at, "must be null for a preexisting_unknown baseline") if effective_at.present?
      errors.add(:current_min_age, "must mark a known restriction for the baseline") if current_min_age.zero?
    else
      errors.add(:effective_at, "is required when the rule actually changed") if effective_at.blank?
      errors.add(:current_min_age, "must differ from previous_min_age for a known change") if current_min_age == previous_min_age
    end
  end
end
