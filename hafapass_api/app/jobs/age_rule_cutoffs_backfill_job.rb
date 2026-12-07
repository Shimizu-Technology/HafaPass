# frozen_string_literal: true

# Resumable baseline backfill wrapper. The job re-enqueues itself after each
# bounded slice and stops once no more admission events are above the cursor.
# Operators seed historical evidence (event+type pairs with an effective
# timestamp) through `evidence_keys_and_rows`; absent evidence falls back to
# preexisting_unknown with null `effective_at`.
class AgeRuleCutoffsBackfillJob < ApplicationJob
  queue_as :default

  def perform(organization_id:, starting_after: 0, batch_size: nil, historical_evidence: {})
    organization = Organization.find_by(id: organization_id)
    return unless organization

    effective_batch_size = batch_size || AgeRuleCutoffs::Backfill::DEFAULT_BATCH
    progress = AgeRuleCutoffs::Backfill.run!(
      organization: organization,
      starting_after: starting_after,
      batch_size: effective_batch_size,
      historical_evidence: decode_evidence(historical_evidence)
    )
    return if progress.processed_event_ids.empty?
    # The final partial batch returns fewer ids than the size cap; no need to
    # re-enqueue a tail that would process zero events.
    return if progress.processed_event_ids.size < effective_batch_size

    self.class.perform_later(
      organization_id: organization.id,
      starting_after: progress.last_event_id,
      batch_size: batch_size,
      historical_evidence: historical_evidence
    )
  end

  private

  # Jobs serialize symbol-keyed tuples poorly; the public contract accepts
  # string tuple keys like "<event_id>:<ticket_type_id>" and maps them back.
  def decode_evidence(evidence)
    (evidence || {}).each_with_object({}) do |(key, value), out|
      out[key.to_s] = value.is_a?(Hash) ? value.transform_keys(&:to_s) : value
    end
  end
end
