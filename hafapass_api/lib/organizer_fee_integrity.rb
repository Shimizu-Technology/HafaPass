# frozen_string_literal: true

# Database guards for organizer-paid fees (cash-ticket fee and assisted event
# days). The organizer fee entries are the one durable record of what was
# charged, credited, deducted from card proceeds, invoiced and collected by
# hand, so the database keeps them append-only and ties every row to its
# event's organization:
#
#   - an active agreement is frozen: no edit or delete, so a later settings
#     change cannot restate covered sales or finalized statements;
#   - an agreement and its entries always belong to the event's organization;
#   - entries and finance's unit reconciliations are append-only;
#     corrections are new, audited rows; a reconciliation belongs to a return
#     on its agreement's event, and a correction supersedes a decision on the
#     same return;
#   - a balance adjustment of an organizer fee kind exists only with the fee
#     entry that accounts for it (checked at commit);
#   - no balance adjustment a fee entry cites (an organizer fee deduction or
#     credit, or a manual debit cited as a fee collection) is ever reversed
#     through the generic reversal path, which would leave the entry claiming
#     money that no longer moved.
module OrganizerFeeIntegrity
  ADJUSTMENT_KINDS = %w[organizer_fee_deduction organizer_fee_credit].freeze
  AGREEMENT_ACTIVE_STATUS = 1
  ADJUSTMENT_POSTED_STATUS = 1
  SENTINEL_TRIGGER = %w[organizer_fee_entries_append_only organizer_fee_entries].freeze

  SQL = <<~SQL.freeze
    CREATE OR REPLACE FUNCTION hafapass_organizer_fee_agreement_guard() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF TG_OP IN ('UPDATE', 'DELETE') AND OLD.status = #{AGREEMENT_ACTIVE_STATUS} THEN
        RAISE EXCEPTION 'An active organizer fee agreement cannot be changed; record an audited correction'
          USING ERRCODE = '23514';
      END IF;
      IF TG_OP = 'DELETE' THEN
        RETURN OLD;
      END IF;
      IF NOT EXISTS (SELECT 1 FROM events WHERE id = NEW.event_id AND organization_id = NEW.organization_id) THEN
        RAISE EXCEPTION 'An organizer fee agreement must belong to its event''s organization' USING ERRCODE = '23514';
      END IF;
      RETURN NEW;
    END;
    $$;
    DROP TRIGGER IF EXISTS organizer_fee_agreements_guard ON organizer_fee_agreements;
    CREATE TRIGGER organizer_fee_agreements_guard BEFORE INSERT OR UPDATE OR DELETE ON organizer_fee_agreements
      FOR EACH ROW EXECUTE FUNCTION hafapass_organizer_fee_agreement_guard();
    CREATE OR REPLACE FUNCTION hafapass_organizer_fee_entry_owner() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1 FROM organizer_fee_agreements agreements
        JOIN events ON events.id = agreements.event_id
        WHERE agreements.id = NEW.organizer_fee_agreement_id AND agreements.event_id = NEW.event_id
          AND agreements.organization_id = NEW.organization_id AND events.organization_id = NEW.organization_id
      ) THEN
        RAISE EXCEPTION 'An organizer fee entry must belong to its agreement''s event and organization'
          USING ERRCODE = '23514';
      END IF;
      IF NEW.balance_adjustment_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM balance_adjustments
        WHERE id = NEW.balance_adjustment_id AND event_id = NEW.event_id AND organization_id = NEW.organization_id
          AND status = #{ADJUSTMENT_POSTED_STATUS} AND reversal_of_id IS NULL
      ) THEN
        RAISE EXCEPTION 'An organizer fee entry may only cite a posted, unreversed balance adjustment on its own event'
          USING ERRCODE = '23514';
      END IF;
      RETURN NEW;
    END;
    $$;
    DROP TRIGGER IF EXISTS organizer_fee_entries_owner ON organizer_fee_entries;
    CREATE TRIGGER organizer_fee_entries_owner BEFORE INSERT ON organizer_fee_entries
      FOR EACH ROW EXECUTE FUNCTION hafapass_organizer_fee_entry_owner();
    DROP TRIGGER IF EXISTS organizer_fee_entries_append_only ON organizer_fee_entries;
    CREATE TRIGGER organizer_fee_entries_append_only BEFORE UPDATE OR DELETE ON organizer_fee_entries
      FOR EACH ROW EXECUTE FUNCTION hafapass_append_only();
    CREATE OR REPLACE TRIGGER organizer_fee_entries_no_truncate BEFORE TRUNCATE ON organizer_fee_entries
      FOR EACH STATEMENT EXECUTE FUNCTION hafapass_append_only_truncate();
    DROP TRIGGER IF EXISTS organizer_fee_unit_reconciliations_append_only ON organizer_fee_unit_reconciliations;
    CREATE TRIGGER organizer_fee_unit_reconciliations_append_only BEFORE UPDATE OR DELETE ON organizer_fee_unit_reconciliations
      FOR EACH ROW EXECUTE FUNCTION hafapass_append_only();
    CREATE OR REPLACE TRIGGER organizer_fee_unit_reconciliations_no_truncate BEFORE TRUNCATE ON organizer_fee_unit_reconciliations
      FOR EACH STATEMENT EXECUTE FUNCTION hafapass_append_only_truncate();
    CREATE OR REPLACE FUNCTION hafapass_organizer_fee_reconciliation_owner() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF NOT EXISTS (
        SELECT 1 FROM refunds
        JOIN orders ON orders.id = refunds.order_id
        JOIN organizer_fee_agreements agreements ON agreements.event_id = orders.event_id
        WHERE refunds.id = NEW.refund_id AND agreements.id = NEW.organizer_fee_agreement_id
      ) THEN
        RAISE EXCEPTION 'An organizer fee unit reconciliation must be for a return on its agreement''s event'
          USING ERRCODE = '23514';
      END IF;
      IF NEW.supersedes_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM organizer_fee_unit_reconciliations
        WHERE id = NEW.supersedes_id AND refund_id = NEW.refund_id
          AND organizer_fee_agreement_id = NEW.organizer_fee_agreement_id
      ) THEN
        RAISE EXCEPTION 'A corrected organizer fee unit reconciliation must supersede a decision on the same return'
          USING ERRCODE = '23514';
      END IF;
      RETURN NEW;
    END;
    $$;
    DROP TRIGGER IF EXISTS organizer_fee_unit_reconciliations_owner ON organizer_fee_unit_reconciliations;
    CREATE TRIGGER organizer_fee_unit_reconciliations_owner BEFORE INSERT ON organizer_fee_unit_reconciliations
      FOR EACH ROW EXECUTE FUNCTION hafapass_organizer_fee_reconciliation_owner();
    CREATE OR REPLACE FUNCTION hafapass_organizer_fee_adjustment_guard() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF TG_OP = 'UPDATE' THEN
        IF NEW.status IS DISTINCT FROM OLD.status AND OLD.kind IN (#{ADJUSTMENT_KINDS.map { |kind| "'#{kind}'" }.join(", ")}) THEN
          RAISE EXCEPTION 'Organizer fee adjustments cannot be reversed; record an organizer fee correction'
            USING ERRCODE = '23514';
        END IF;
        IF NEW.status IS DISTINCT FROM OLD.status AND EXISTS (
          SELECT 1 FROM organizer_fee_entries WHERE balance_adjustment_id = OLD.id
        ) THEN
          RAISE EXCEPTION 'An adjustment cited by organizer fees cannot be reversed; record an organizer fee correction'
            USING ERRCODE = '23514';
        END IF;
        RETURN NEW;
      END IF;
      IF NEW.reversal_of_id IS NOT NULL AND EXISTS (
        SELECT 1 FROM balance_adjustments
        WHERE id = NEW.reversal_of_id AND kind IN (#{ADJUSTMENT_KINDS.map { |kind| "'#{kind}'" }.join(", ")})
      ) THEN
        RAISE EXCEPTION 'Organizer fee adjustments cannot be reversed; record an organizer fee correction'
          USING ERRCODE = '23514';
      END IF;
      IF NEW.reversal_of_id IS NOT NULL AND EXISTS (
        SELECT 1 FROM organizer_fee_entries WHERE balance_adjustment_id = NEW.reversal_of_id
      ) THEN
        RAISE EXCEPTION 'An adjustment cited by organizer fees cannot be reversed; record an organizer fee correction'
          USING ERRCODE = '23514';
      END IF;
      RETURN NEW;
    END;
    $$;
    DROP TRIGGER IF EXISTS balance_adjustments_organizer_fee_guard ON balance_adjustments;
    CREATE TRIGGER balance_adjustments_organizer_fee_guard BEFORE INSERT OR UPDATE OF status ON balance_adjustments
      FOR EACH ROW EXECUTE FUNCTION hafapass_organizer_fee_adjustment_guard();
    CREATE OR REPLACE FUNCTION hafapass_organizer_fee_adjustment_entry() RETURNS trigger
    LANGUAGE plpgsql AS $$
    BEGIN
      IF NOT EXISTS (SELECT 1 FROM organizer_fee_entries WHERE balance_adjustment_id = NEW.id) THEN
        RAISE EXCEPTION 'An organizer fee adjustment needs the organizer fee entry that accounts for it'
          USING ERRCODE = '23514';
      END IF;
      RETURN NULL;
    END;
    $$;
    DROP TRIGGER IF EXISTS balance_adjustments_organizer_fee_entry ON balance_adjustments;
    CREATE CONSTRAINT TRIGGER balance_adjustments_organizer_fee_entry AFTER INSERT ON balance_adjustments
      DEFERRABLE INITIALLY DEFERRED FOR EACH ROW
      WHEN (NEW.kind IN (#{ADJUSTMENT_KINDS.map { |kind| "'#{kind}'" }.join(", ")}))
      EXECUTE FUNCTION hafapass_organizer_fee_adjustment_entry();
  SQL

  DOWN_SQL = <<~SQL.freeze
    DROP TRIGGER IF EXISTS balance_adjustments_organizer_fee_entry ON balance_adjustments;
    DROP TRIGGER IF EXISTS balance_adjustments_organizer_fee_guard ON balance_adjustments;
    DROP FUNCTION IF EXISTS hafapass_organizer_fee_adjustment_entry();
    DROP FUNCTION IF EXISTS hafapass_organizer_fee_adjustment_guard();
    DROP FUNCTION IF EXISTS hafapass_organizer_fee_reconciliation_owner() CASCADE;
    DROP FUNCTION IF EXISTS hafapass_organizer_fee_entry_owner() CASCADE;
    DROP FUNCTION IF EXISTS hafapass_organizer_fee_agreement_guard() CASCADE;
  SQL

  module SchemaDump
    private

    def tables(stream)
      super
      trigger, table = SENTINEL_TRIGGER
      return unless @connection.data_source_exists?(table)
      return unless @connection.select_value(
        "SELECT EXISTS (SELECT 1 FROM pg_trigger WHERE tgname = '#{trigger}' AND tgrelid = '#{table}'::regclass)"
      )

      stream.puts "  execute <<~SQL"
      OrganizerFeeIntegrity::SQL.each_line { |line| stream.puts(line.strip.empty? ? "" : "    #{line}") }
      stream.puts "  SQL"
      stream.puts
    end
  end
end
