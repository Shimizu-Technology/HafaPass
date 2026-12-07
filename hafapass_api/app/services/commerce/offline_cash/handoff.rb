# frozen_string_literal: true

require "digest"

module Commerce
  module OfflineCash
    # The explicit stop-and-handoff endpoint. The authenticated device
    # declares that local sales are disabled and submits the sealed journal
    # (a bounded list of {uuid, digest} records) and the canonical digest
    # over that journal.
    #
    # Authorization matches `PackManager.close!` / `SyncSale`: the signed pack
    # token, the pack's seller identity and the device identity. The caller
    # does NOT need a live `:box_office` grant — the signed pack is enough.
    # That lets an original seller whose live permission was revoked still
    # confirm the stop on their own pack (`design-p1.md:122`).
    #
    # Replay is idempotent on `(journal_digest, journal_entries)`: a replay
    # with a different digest OR different entries conflicts (409).
    class Handoff
      MAX_ENTRIES = OfflineCashPack::MAX_HANDOFF_ENTRIES
      DIGEST_SHAPE = OfflineCashPack::HANDOFF_DIGEST_SHAPE
      ENTRY_UUID = /\A[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/i
      ENTRY_DIGEST = /\A[0-9a-f]{64}\z/

      Result = Struct.new(:pack, :replayed, keyword_init: true)

      def self.call(pack:, actor:, device_id:, journal_digest:, journal_entries:)
        raise WrongDevice unless pack.device_id == device_id.to_s
        raise Forbidden unless pack.seller_id == actor.id
        raise Invalid unless DIGEST_SHAPE.match?(journal_digest.to_s)

        entries = normalize_entries(journal_entries)
        raise Invalid if entries.size > MAX_ENTRIES

        # Canonical digest is SHA-256 of the sorted "uuid|digest" lines. Empty
        # journals use the explicit empty-journal digest (SHA-256 of "").
        expected = canonical_digest(entries)
        raise Invalid unless journal_digest.to_s == expected

        OfflineCash.with_door_locks(pack.event, actor) do
          pack.reload
          if pack.handoff_confirmed?
            same_digest = pack.handoff_journal_digest == journal_digest
            same_entries = Array(pack.handoff_journal_entries) == entries
            raise Conflict unless same_digest && same_entries

            next Result.new(pack: pack, replayed: true)
          end

          # The cashier after a manager void is allowed through without
          # releasing stock a second time; the void already returned it.
          release_reservations_if_releasable!(pack)

          now = Time.current
          pack.update!(
            handoff_confirmed_at: now,
            handoff_journal_digest: journal_digest,
            handoff_journal_entries: entries,
            closed_at: pack.closed_at || now
          )
          AuditLogger.record!(
            action: "box_office.offline_pack_handoff_confirmed",
            auditable: pack, event: pack.event, organization: pack.event.organization,
            actor: actor, outcome: "succeeded",
            metadata: { sales_location: pack.sales_location, entry_count: entries.size,
              after_void: pack.voided_at.present? },
            deduplication_key: "offline_cash_pack_handoff/#{pack.id}"
          )
          Result.new(pack: pack, replayed: false)
        end
      end

      # Each entry is a `{ "uuid" => <uuid>, "digest" => <64hex> }` record.
      # The controller receives them as nested-permit hashes; this normalizes
      # to string keys, shape-checks every entry, rejects duplicate UUIDs, and
      # sorts canonically so a reordered replay still matches the stored seal.
      def self.normalize_entries(entries)
        normalized = Array(entries).map do |entry|
          hash = if entry.is_a?(ActionController::Parameters)
            entry.permit(:uuid, :digest).to_h
          elsif entry.is_a?(Hash)
            entry.transform_keys(&:to_s)
          else
            raise Invalid
          end
          uuid = hash["uuid"].to_s
          digest = hash["digest"].to_s
          raise Invalid unless ENTRY_UUID.match?(uuid) && ENTRY_DIGEST.match?(digest)

          { "uuid" => uuid.downcase, "digest" => digest }
        end
        raise Invalid unless normalized.map { |entry| entry.fetch("uuid") }.uniq.size == normalized.size

        normalized.sort_by { |entry| [entry.fetch("uuid"), entry.fetch("digest")] }
      end

      def self.canonical_digest(entries)
        lines = entries.map { |entry| "#{entry.fetch('uuid')}|#{entry.fetch('digest')}" }.sort
        Digest::SHA256.hexdigest(lines.join("\n"))
      end

      # Per-record canonical SHA-256 shared with the device. Lines:
      #   pack_id|uuid|occurred_at|tendered_cents|change_cents|<sorted type:qty>
      # `occurred_at` is normalized to UTC millisecond ISO-8601
      # (`2026-12-02T01:30:00.123Z`), the exact shape of JS
      # `Date#toISOString`, and `uuid` is lowercased, so the browser and the
      # server hash identical bytes.
      def self.record_digest(pack_id:, uuid:, occurred_at:, tendered_cents:, change_cents:, line_items:)
        lines = Array(line_items).map { |item| "#{item.fetch(:ticket_type_id)}:#{item.fetch(:quantity)}" }.sort
        canonical = [pack_id, uuid.to_s.downcase, normalize_occurred_at(occurred_at), tendered_cents, change_cents,
          lines.join(",")].join("|")
        Digest::SHA256.hexdigest(canonical)
      end

      def self.normalize_occurred_at(value)
        time = value.respond_to?(:utc) ? value : Time.iso8601(value.to_s)
        time.utc.iso8601(3)
      end

      # The handoff releases reservations once. A manager void has already
      # released them (`PackManager.void!` sets `closed_at` + `voided_at` and
      # decrements reservations), so a post-void handoff leaves stock alone.
      # A legacy `close_offline_pack` also released reservations, so this
      # guard is intentionally conservative.
      def self.release_reservations_if_releasable!(pack)
        return if pack.closed_at

        Commerce::OfflineCash::PackManager.send(:release_reservations!, pack)
      end
      private_class_method :release_reservations_if_releasable!
      private_class_method :normalize_entries, :canonical_digest
    end
  end
end
