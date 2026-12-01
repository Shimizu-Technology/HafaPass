# frozen_string_literal: true

# Server-side cache for unauthenticated public event listing and detail JSON.
#
# Entries live in each process's bounded MemoryStore (config/environments/
# production.rb) for at most EventsController::PUBLIC_CACHE_TTL. Cached values
# carry a shared generation stored in PostgreSQL, so an inventory transition
# seen by one Puma worker invalidates the entries of every worker on their next
# read:
#
# - a checkout that takes the last unit of a ticket type, price tier, event
#   capacity or included pass night;
# - inventory coming back from exhaustion (a hold released or promptly expired
#   when it reopens a sold-out ticket type, price tier, event capacity or
#   included pass night; a ticket cancelled or refunded; a waitlist offer
#   issued or ended);
# - an organizer saving a ticket type, price tier or event availability field.
#
# Bumps run after the outermost transaction commits, so a reader that sees the
# new generation also sees the committed inventory. Checkout never trusts this
# cache: it always re-reads inventory under its locks.
module PublicEventCache
  GENERATION_NAME = "public_events"
  PENDING_TRANSACTIONS_KEY = :hafapass_public_event_cache_pending_transactions

  module_function

  # HAFAPASS_PUBLIC_EVENT_CACHE=off is the rollback switch; anything else
  # (including unset) keeps the cache on wherever Rails.cache stores data.
  def enabled?
    !%w[off false 0 disabled].include?(ENV.fetch("HAFAPASS_PUBLIC_EVENT_CACHE", "on").strip.downcase)
  end

  # One round trip for both parts of the cache version.
  def key_version
    row = ApplicationRecord.with_connection do |connection|
      connection.select_rows(<<~SQL.squish).first
        SELECT (SELECT updated_at FROM site_settings ORDER BY id ASC LIMIT 1),
               (SELECT value FROM public_cache_generations WHERE name = #{connection.quote(GENERATION_NAME)})
      SQL
    end
    [row&.first, row&.last.to_i]
  end

  def generation
    key_version.last
  end

  def bump_pending_for_current_transaction?
    transaction = ApplicationRecord.with_connection(&:current_transaction)
    return false unless transaction.open? && transaction.joinable?

    bump_pending_for_transaction?(transaction)
  end

  # Queues one bump for the enclosing transaction; later calls while that
  # transaction is still open are no-ops, so cancelling or refunding N tickets
  # in one transaction writes the generation row once, not N times.
  #
  # Entries are keyed per transaction so a rolled-back savepoint clears only
  # its own entry without disturbing its parent. When the outermost joinable
  # transaction commits, all surviving entries on that connection flush once:
  # an unconditional bump short-circuits any queued conditional predicates.
  # Outside a transaction it bumps immediately.
  def bump_after_commit!
    return unless enabled?

    transaction = ApplicationRecord.with_connection(&:current_transaction)
    return bump! unless transaction.open? && transaction.joinable?

    entry = pending_entry_for(transaction)
    entry[:unconditional] = true
    entry[:predicates].clear
  end

  # Defers an inventory-reopen check until after the enclosing transaction
  # commits so read queries never run under checkout/cancel/expiry row locks.
  # Short-circuits immediately when an unconditional bump is already pending
  # for the transaction; outside a transaction evaluates and bumps right away.
  def bump_after_commit_if!(&predicate)
    return unless enabled?
    return unless block_given?

    transaction = ApplicationRecord.with_connection(&:current_transaction)
    unless transaction.open? && transaction.joinable?
      bump! if evaluate_predicate(predicate)
      return
    end

    return if bump_pending_for_transaction?(transaction)

    entry = pending_entry_for(transaction)
    return if entry[:unconditional]

    entry[:predicates] << predicate
  end

  def bump!
    return unless enabled?

    ApplicationRecord.with_connection do |connection|
      connection.exec_update(<<~SQL.squish, "PublicEventCache Bump")
        INSERT INTO public_cache_generations (name, value, created_at, updated_at)
        VALUES (#{connection.quote(GENERATION_NAME)}, 1, NOW(), NOW())
        ON CONFLICT (name) DO UPDATE
          SET value = public_cache_generations.value + 1, updated_at = NOW()
      SQL
    end
  rescue ActiveRecord::ActiveRecordError => e
    # A missed bump leaves a public page stale for at most one TTL; never fail
    # the request or job that changed inventory.
    Rails.logger.warn({ event: "public_event_cache_bump_failed", error_class: e.class.name }.to_json)
  end

  def pending_transactions
    ActiveSupport::IsolatedExecutionState[PENDING_TRANSACTIONS_KEY] ||= {}.compare_by_identity
  end
  private_class_method :pending_transactions

  def bump_pending_for_transaction?(transaction)
    entries = ActiveSupport::IsolatedExecutionState[PENDING_TRANSACTIONS_KEY]
    return false if entries.blank?

    entries.any? do |tx, entry|
      entry[:unconditional] && entry[:connection].equal?(transaction.connection) && tx.open?
    end
  end
  private_class_method :bump_pending_for_transaction?

  def pending_entry_for(transaction)
    entries = pending_transactions
    # Drop any orphaned entries whose connection is no longer in a transaction.
    entries.delete_if { |_, entry| !entry[:connection].transaction_open? }

    existing = entries[transaction]
    return existing if existing

    connection = transaction.connection
    entry = { connection: connection, unconditional: false, predicates: [] }
    entries[transaction] = entry

    transaction.after_rollback do
      entries.delete(transaction)
    end
    transaction.after_commit do
      flush_committed_entries!(entries, transaction, connection)
    end

    entry
  end
  private_class_method :pending_entry_for

  def flush_committed_entries!(entries, transaction, connection)
    return unless entries.key?(transaction)

    unconditional = false
    predicates = []
    entries.delete_if do |_, entry|
      next false unless entry[:connection].equal?(connection)

      unconditional ||= entry[:unconditional]
      predicates.concat(entry[:predicates]) unless unconditional
      true
    end

    return unless enabled?

    if unconditional
      bump!
    elsif predicates.any? { |predicate| evaluate_predicate(predicate) }
      bump!
    end
  end
  private_class_method :flush_committed_entries!

  def evaluate_predicate(predicate)
    predicate.call
  rescue ActiveRecord::ActiveRecordError => e
    Rails.logger.warn({ event: "public_event_cache_check_failed", error_class: e.class.name }.to_json)
    false
  end
  private_class_method :evaluate_predicate
end
