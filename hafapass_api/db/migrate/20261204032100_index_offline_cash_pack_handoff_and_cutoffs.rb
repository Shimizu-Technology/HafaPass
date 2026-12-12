# frozen_string_literal: true

# p1.07 adds the concurrent indexes that the fence and classifier rely on:
# unconfirmed packs by event/expiry for fence lookups, and ordered pair history
# on age_rule_cutoffs for the classifier's trusted-bounds walk.
class IndexOfflineCashPackHandoffAndCutoffs < ActiveRecord::Migration[8.1]
  disable_ddl_transaction!

  UNCONFIRMED_INDEX = "index_offline_cash_packs_on_unconfirmed_event_expiry"
  CUTOFF_HISTORY_INDEX = "index_age_rule_cutoffs_on_pair_ordered_history"

  def up
    # The fence query (`handoff_confirmed_at IS NULL AND expires_at > now`)
    # must cover closed-but-unconfirmed and voided-but-unconfirmed packs
    # (design-p1.md:122). A `closed_at IS NULL` predicate would exclude them
    # from the index and from the fence.
    repair_invalid!(:offline_cash_packs, UNCONFIRMED_INDEX)
    add_index :offline_cash_packs, [:event_id, :expires_at],
      where: "handoff_confirmed_at IS NULL",
      name: UNCONFIRMED_INDEX, algorithm: :concurrently, if_not_exists: true

    repair_invalid!(:age_rule_cutoffs, CUTOFF_HISTORY_INDEX)
    add_index :age_rule_cutoffs,
      [:admission_event_id, :selling_ticket_type_id, :effective_at],
      name: CUTOFF_HISTORY_INDEX, algorithm: :concurrently, if_not_exists: true
  end

  def down
    remove_index :offline_cash_packs, name: UNCONFIRMED_INDEX,
      algorithm: :concurrently, if_exists: true
    remove_index :age_rule_cutoffs, name: CUTOFF_HISTORY_INDEX,
      algorithm: :concurrently, if_exists: true
  end

  private

  # Recovery pattern from the admission expansion: a concurrent index can be
  # left behind as invalid by a cancelled run; clear it before retrying.
  def repair_invalid!(table, name)
    index = connection.indexes(table).find { |item| item.name == name }
    return unless index && !index.valid?

    remove_index table, name: name, algorithm: :concurrently, if_exists: true
  end
end
