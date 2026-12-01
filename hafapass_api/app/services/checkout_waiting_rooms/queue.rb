# frozen_string_literal: true

module CheckoutWaitingRooms
  class Queue
    VISITOR_ID = /\A[0-9a-f]{64}\z/
    ADMISSION_TTL = Commerce::OrderCreator::HOLD_DURATION + 5.minutes
    PRESENCE_TTL = 60.seconds
    HEARTBEAT_INTERVAL = 15.seconds
    DEFAULT_NETWORK_LIMIT = 1_000
    DEFAULT_RETURN_GRACE = 15.minutes
    POSITION_SCAN_LIMIT = 1_000
    STALE_RETIRE_SCAN_LIMIT = 1_000
    NETWORK_LIMIT_CODE = "waiting_room_network_limit"
    ACTIVE_VISITOR_INDEX = :checkout_waiting_room_current_visitor

    class NetworkLimit < StandardError; end

    def self.return_grace
      seconds = Integer(ENV["HAFAPASS_WAITING_ROOM_RETURN_GRACE_SECONDS"], exception: false)
      seconds && seconds >= PRESENCE_TTL.to_i ? seconds.seconds : DEFAULT_RETURN_GRACE
    end

    def self.compute_position_frontier_id(room)
      room.current_entries.waiting.order(:id).offset(POSITION_SCAN_LIMIT - 1).limit(1).pick(:id)
    end

    def self.retire_stale_entries!(room, at: Time.current, limit: STALE_RETIRE_SCAN_LIMIT)
      cutoff = at - return_grace
      head = room.current_entries.waiting.order(:id).limit(limit).select(:id, :last_seen_at, :created_at)
      candidate_ids = CheckoutWaitingRoomEntry.from(head, :head)
        .where("COALESCE(last_seen_at, created_at) <= ?", cutoff)
        .pluck(:id)
      return 0 if candidate_ids.empty?

      locked_ids = room.current_entries.waiting.where(id: candidate_ids)
        .where("COALESCE(last_seen_at, created_at) <= ?", cutoff)
        .order(:id).lock("FOR NO KEY UPDATE SKIP LOCKED").ids
      return 0 if locked_ids.empty?

      room.current_entries.where(id: locked_ids).update_all(retired_at: at, updated_at: at)
    end

    def self.sweep_stale_entries!(room, at: Time.current, batch_size: STALE_RETIRE_SCAN_LIMIT, max_batches: 50)
      cutoff = at - return_grace
      retired_total = 0
      cursor_id = 0

      max_batches.times do
        batch = room.current_entries.waiting.where("id > ?", cursor_id).order(:id).limit(batch_size)
          .pluck(:id, :last_seen_at, :created_at)
        break if batch.empty?

        cursor_id = batch.last[0]
        stale_ids = batch.filter_map do |id, last_seen_at, created_at|
          id if (last_seen_at || created_at) <= cutoff
        end
        next if stale_ids.empty?

        CheckoutWaitingRoomEntry.transaction(requires_new: true) do
          locked_ids = room.current_entries.waiting.where(id: stale_ids)
            .where("COALESCE(last_seen_at, created_at) <= ?", cutoff)
            .order(:id).lock("FOR NO KEY UPDATE SKIP LOCKED").ids
          next if locked_ids.empty?

          retired_total += room.current_entries.where(id: locked_ids).update_all(retired_at: at, updated_at: at)
        end
      end

      if retired_total.positive?
        CheckoutWaitingRoom.transaction(requires_new: true) do
          locked_room = CheckoutWaitingRoom.where(id: room.id, generation: room.generation)
            .lock("FOR NO KEY UPDATE SKIP LOCKED").first
          locked_room&.update!(position_frontier_id: compute_position_frontier_id(locked_room))
        end
      end

      retired_total
    end

    def initialize(event:, visitor_id:, ip_digest:)
      @event = event
      @visitor_digest = Digest::SHA256.hexdigest(visitor_id)
      @ip_digest = ip_digest
    end

    def status(join: false)
      return disabled unless enabled?

      room = CheckoutWaitingRoom.find_by(event_id: event.id)
      return disabled unless room

      now = Time.current
      entry = current_entry(room)
      entry = join!(room) if join && needs_entry?(entry, now)
      return rejoin(room, entry) if needs_entry?(entry, now)

      if entry.admitted_at.nil?
        entry = refresh_presence(room, entry, now)
        return rejoin(room, entry) if needs_entry?(entry, now)

        if entry.admitted_at.nil? && (room.next_admission_at.nil? || room.next_admission_at <= now)
          room, entry = issue_due(room, entry)
        end
      end

      if entry.available_admission?
        result("admitted", admission_token: Admission.token_for(entry), expires_at: entry.expires_at.iso8601(3),
          expires_in_seconds: [(entry.expires_at - Time.current).floor, 0].max)
      elsif entry.admitted_at.nil?
        position = position_in_room(room, entry, now)
        result("waiting", position: position, poll_after: poll_after(position || POSITION_SCAN_LIMIT, room),
          sales_open_at: room.sales_open_at&.iso8601(3))
      else
        rejoin(room, entry)
      end
    end

    private

    attr_reader :event, :visitor_digest, :ip_digest

    def disabled
      { status: "disabled", slug: event.slug }
    end

    def enabled?
      Admission.required?(event)
    end

    def result(status, **details)
      { status: status, title: event.title, slug: event.slug }.merge(details)
    end

    def current_entry(room)
      room.current_entries.find_by(visitor_digest: visitor_digest, retired_at: nil)
    end

    def needs_entry?(entry, at)
      return true unless entry
      return !entry.available_admission?(at) if entry.admitted_at

      entry.retired_at.present? || entry.last_presence_at <= at - return_grace
    end

    def rejoin(room, entry)
      place_lost = entry.present? ||
        room.current_entries.where(visitor_digest: visitor_digest).where.not(retired_at: nil).exists?
      result("rejoin", place_lost: place_lost)
    end

    def return_grace
      self.class.return_grace
    end

    def join!(room)
      with_network_lock(room, ip_digest) do
        now = Time.current
        entry = current_entry(room)
        next entry unless needs_entry?(entry, now)

        ensure_network_capacity!(room, ip_digest, now)
        entry&.update!(retired_at: now)
        room.current_entries.insert_all(
          [{ visitor_digest: visitor_digest, ip_digest: ip_digest, last_seen_at: now }],
          unique_by: ACTIVE_VISITOR_INDEX
        )
        current_entry(room)
      end
    end

    def with_network_lock(room, network)
      CheckoutWaitingRoomEntry.transaction(requires_new: true) do
        Commerce::CheckoutLock.with_timeout do
          # Match the cap's room, generation and network without locking the room.
          connection = CheckoutWaitingRoomEntry.connection
          key = Digest::SHA256.digest("waiting-room/#{room.id}/#{room.generation}/#{network}").unpack1("q>")
          connection.execute("SELECT pg_advisory_xact_lock(#{connection.quote(key)}) IS NULL")
          yield
        end
      end
    end

    def ensure_network_capacity!(room, network, now)
      live = room.current_entries.where(ip_digest: network, retired_at: nil, consumed_at: nil)
        .where("expires_at > :now OR (admitted_at IS NULL AND COALESCE(last_seen_at, created_at) > :cutoff)",
          now: now, cutoff: now - PRESENCE_TTL)
      limit = Integer(ENV["HAFAPASS_WAITING_ROOM_LIVE_ENTRIES_PER_IP"], exception: false)
      limit = DEFAULT_NETWORK_LIMIT unless limit&.positive?
      raise NetworkLimit if live.limit(limit).count >= limit
    end

    def refresh_presence(room, entry, now)
      return entry if entry.last_presence_at > now - HEARTBEAT_INTERVAL

      if entry.last_presence_at <= now - PRESENCE_TTL
        return with_network_lock(room, entry.ip_digest) do
          entry = current_entry(room)
          next entry if needs_entry?(entry, now) || entry.admitted_at || entry.last_presence_at > now - PRESENCE_TTL

          ensure_network_capacity!(room, entry.ip_digest, now)
          entry.update!(last_seen_at: now)
          entry
        end
      end

      CheckoutWaitingRoomEntry.transaction(requires_new: true) do
        Commerce::CheckoutLock.with_timeout do
          updated = CheckoutWaitingRoomEntry.waiting.where(id: entry.id)
            .where("COALESCE(last_seen_at, created_at) > ? AND COALESCE(last_seen_at, created_at) <= ?",
              now - PRESENCE_TTL, now - HEARTBEAT_INTERVAL).update_all(last_seen_at: now)
          updated.positive? ? entry : current_entry(room)
        end
      end
    end

    def position_in_room(room, entry, now)
      return nil if room.position_frontier_id && entry.id > room.position_frontier_id

      # Bound the scan even if many abandoned entries remain in the FIFO index.
      ahead = room.current_entries.waiting.where(id: ...entry.id).order(id: :desc)
        .limit(POSITION_SCAN_LIMIT).select(:last_seen_at, :created_at)
      scanned, present = CheckoutWaitingRoomEntry.from(ahead, :ahead).pick(
        Arel.sql("COUNT(*)"),
        Arel.sql("COUNT(*) FILTER (WHERE COALESCE(last_seen_at, created_at) > ?)", now - PRESENCE_TTL)
      )
      present + 1 if scanned < POSITION_SCAN_LIMIT
    end

    def issue_due(room, entry)
      CheckoutWaitingRoom.transaction(requires_new: true) do
        # Key share from an inserting join can coexist with the issuer.
        issuing_room = CheckoutWaitingRoom.where(id: room.id, generation: room.generation)
          .where("next_admission_at IS NULL OR next_admission_at <= ?", Time.current)
          .lock("FOR NO KEY UPDATE SKIP LOCKED").first
        next [room, entry] unless issuing_room

        current_event = Event.find(issuing_room.event_id)
        next [room, entry] unless Admission.required?(current_event)

        issued_ids = issue_under_lock!(issuing_room, current_event)
        [issuing_room, issued_ids.include?(entry.id) ? entry.reload : entry]
      end
    end

    def issue_under_lock!(room, current_event)
      at = Time.current
      self.class.retire_stale_entries!(room, at: at)
      current_event.ticket_types.load
      open, opens_at = sale_window(current_event, at)
      unless open
        room.update!(sales_open_at: opens_at, next_admission_at: [opens_at, at + 5.seconds].compact.min,
          position_frontier_id: self.class.compute_position_frontier_id(room))
        return []
      end

      ids = room.current_entries.waiting.recently_seen(at - PRESENCE_TTL).order(:id)
        .limit(room.admissions_per_second).lock("FOR NO KEY UPDATE SKIP LOCKED").ids
      room.current_entries.where(id: ids).update_all(admitted_at: at, expires_at: at + ADMISSION_TTL, updated_at: at)
      room.update!(next_admission_at: at + 1.second, sales_open_at: nil,
        position_frontier_id: self.class.compute_position_frontier_id(room))
      ids
    end

    def sale_window(current_event, at)
      return [false, nil] unless current_event.sales_open?(at: at)

      types = current_event.ticket_types
      return [true, nil] if types.any? { |type| type.on_sale?(at: at) }

      [false, types.filter_map { |type| type.sales_start_at if type.sales_start_at&.>(at) }.min]
    end

    def poll_after(position, room)
      delay = (position.to_f / room.admissions_per_second / 3).clamp(2, 15)
      if room.sales_open_at&.future?
        delay = [delay, [room.sales_open_at - Time.current, 2].max].min
      end
      (delay + rand).round(2)
    end
  end
end
