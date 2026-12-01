# frozen_string_literal: true

module CheckoutWaitingRooms
  class Queue
    VISITOR_ID = /\A[0-9a-f]{64}\z/
    ADMISSION_TTL = Commerce::OrderCreator::HOLD_DURATION + 5.minutes
    class AdmissionRequired < StandardError; end

    def self.lock_admission!(event:, token:)
      raise AdmissionRequired if token.blank? || !token.is_a?(String) || token.bytesize > 512

      entry_id, room_id, generation = verifier.verified(token)
      raise AdmissionRequired unless entry_id

      # Admin settings and checkout share the event lock. The queue issuer
      # locks only its own room row. A consumed token cannot enter twice.
      room = CheckoutWaitingRoom.find_by(event_id: event.id, id: room_id, generation: generation)
      entry = room&.current_entries&.lock("FOR NO KEY UPDATE")&.find_by(id: entry_id)
      raise AdmissionRequired unless entry&.available_admission?

      entry
    end

    def self.verifier
      Rails.application.message_verifier("checkout-waiting-room")
    end

    def initialize(event:, visitor_id:)
      @event = event
      @visitor_digest = Digest::SHA256.hexdigest(visitor_id)
    end

    def status(join: false)
      return { status: "disabled", slug: event.slug } unless event.checkout_waiting_room_enabled?

      room = CheckoutWaitingRoom.find_by(event_id: event.id)
      return { status: "disabled", slug: event.slug } unless room

      entry = current_entry(room)
      if join && needs_entry?(entry, Time.current)
        entry = join!(room)
        return { status: "disabled", slug: event.slug } unless entry
      end
      return result("rejoin") if needs_entry?(entry, Time.current)

      if entry.admitted_at.nil? && (room.next_admission_at.nil? || room.next_admission_at <= Time.current)
        issue_due!(room)
        entry.reload
      end

      if entry.available_admission?
        payload = [entry.id, entry.checkout_waiting_room_id, entry.generation]
        token = self.class.verifier.generate(payload, expires_at: entry.expires_at)
        result("admitted", admission_token: token, expires_at: entry.expires_at.iso8601(3),
          expires_in_seconds: [(entry.expires_at - Time.current).floor, 0].max)
      elsif entry.admitted_at.nil?
        ahead = room.current_entries.waiting.where(id: ...entry.id).count
        result("waiting", position: ahead + 1)
      else
        result("rejoin")
      end
    end

    private

    attr_reader :event, :visitor_digest

    def result(status, **details)
      { status: status, title: event.title, slug: event.slug }.merge(details)
    end

    def current_entry(room)
      room.current_entries.find_by(visitor_digest: visitor_digest, retired_at: nil)
    end

    def needs_entry?(entry, at)
      entry.nil? || (entry.admitted_at.present? && !entry.available_admission?(at))
    end

    def enabled?
      Event.where(id: event.id).pick(:checkout_waiting_room_enabled)
    end

    def join!(room)
      # Serialize arrival with the issuer. The entry ID then reflects the
      # committed arrival order even when several buyers press Buy together.
      room.with_lock do
        next unless enabled?

        now = Time.current
        entry = current_entry(room)
        if needs_entry?(entry, now)
          entry&.update!(retired_at: now)
          entry = room.current_entries.create!(visitor_digest: visitor_digest)
        end
        issue_under_lock!(room) if room.next_admission_at.nil? || room.next_admission_at <= now
        entry.reload
      end
    end

    def issue_due!(room)
      CheckoutWaitingRoom.transaction do
        # Only one poller may issue a batch. Concurrent status readers keep
        # their most recent result instead of waiting for this row.
        issuing_room = CheckoutWaitingRoom.where(id: room.id, generation: room.generation)
          .where("next_admission_at IS NULL OR next_admission_at <= ?", Time.current)
          .lock("FOR UPDATE SKIP LOCKED").first
        issue_under_lock!(issuing_room) if issuing_room && enabled?
      end
    end

    def issue_under_lock!(room)
      ids = room.current_entries.waiting.order(:id).limit(room.admissions_per_second).ids
      return if ids.empty?

      at = Time.current
      room.current_entries.where(id: ids).update_all(admitted_at: at, expires_at: at + ADMISSION_TTL, updated_at: at)
      room.update!(next_admission_at: at + 1.second)
    end
  end
end
