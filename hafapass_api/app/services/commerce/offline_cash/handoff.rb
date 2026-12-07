# frozen_string_literal: true

module Commerce
  module OfflineCash
    # The explicit stop-and-handoff endpoint. The authenticated device
    # declares that local sales are disabled and submits a sealed journal
    # digest for whatever is already queued. A matching replay returns the
    # prior acknowledgement without releasing stock again, including after a
    # manager void.
    class Handoff
      MAX_ENTRIES = OfflineCashPack::MAX_HANDOFF_ENTRIES
      DIGEST_SHAPE = OfflineCashPack::HANDOFF_DIGEST_SHAPE

      Result = Struct.new(:pack, :replayed, keyword_init: true)

      def self.call(pack:, actor:, device_id:, journal_digest:, journal_entries:)
        raise WrongDevice unless pack.device_id == device_id.to_s
        raise Invalid unless DIGEST_SHAPE.match?(journal_digest.to_s)

        entries = Array(journal_entries).map(&:to_s)
        raise Invalid if entries.size > MAX_ENTRIES
        raise Invalid unless entries.all? { |value| value.length.between?(1, 128) }

        OfflineCash.with_door_locks(pack.event, actor) do
          permissions = OrganizationAuthorization.permissions_for(user: actor, organization: pack.event.organization, event: pack.event)
          raise Forbidden unless permissions[:box_office]

          pack.reload
          if pack.handoff_confirmed?
            raise Conflict unless pack.handoff_journal_digest == journal_digest
            next Result.new(pack: pack, replayed: true)
          end

          # The cashier after a manager void is allowed through without
          # releasing stock a second time; the void already returned it.
          release_reservations_if_open!(pack)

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

      def self.release_reservations_if_open!(pack)
        return if pack.closed_at

        Commerce::OfflineCash::PackManager.send(:release_reservations!, pack)
      end
      private_class_method :release_reservations_if_open!
    end
  end
end
