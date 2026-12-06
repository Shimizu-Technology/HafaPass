# frozen_string_literal: true

require "securerandom"
require "time"

module RosterImports
  # Removes exact verified staged rows across an event's previews using a real,
  # verified deletion PrivacyRequest bound to the exact starting official subject
  # reference (Member ID or source-scoped Registration Number). Includes all rows
  # connected by an unambiguous group of official alias digests.
  #
  # Subject binding rules:
  # - Never accepts naked row IDs, email/name-only selectors, or request-supplied
  #   manual_verification / verification_basis self-attestation flags.
  # - When the verified PrivacyRequest carries an explicit, reviewable digest
  #   binding in result["roster_subject_binding"], the requested event,
  #   reference_type, source_scope, and HMAC digest must match it exactly.
  # - A verified mailbox is insufficient to identify an official roster subject.
  # - Always fails closed on conflicting alias groups, partner-digest conflicts,
  #   or ambiguous multi-person matches.
  # - Records complete, untruncated opaque restore evidence in atomic chunks
  #   within AuditSanitizer's 200-entry array limit, and makes zero commerce
  #   (orders/tickets/deliveries/suppression) writes.
  class IndividualEraser
    class Error < StandardError
      attr_reader :code, :status

      def initialize(message, code: "erasure_error", status: :unprocessable_entity)
        super(message)
        @code = code
        @status = status
      end
    end

    REFERENCE_TYPES = %w[member_id registration_number].freeze
    SUBJECT_BINDING_KEY = "roster_subject_binding"
    SUBJECT_BINDING_FIELDS = %w[
      event_id
      reference_type
      source_scope
      reference_digest
      verification_basis
      verified_by_id
      verified_at
    ].freeze
    ALLOWED_BINDING_BASES = %w[
      guardian_authority_verified
      official_registry_verified
    ].freeze
    ALLOWED_CASE_STATUSES = %w[verified partially_completed].freeze
    CONTROL_CHAR_REGEX = /[\u0000-\u001F\u007F]/
    DIGEST_HEX_REGEX = /\A[0-9a-f]{64}\z/
    AUDIT_ID_CHUNK_SIZE = 200

    Result = Data.define(
      :erasure_operation_id,
      :privacy_request_id,
      :reference_type,
      :source_scope,
      :binding_mode,
      :verification_basis,
      :erased_row_count,
      :invalidated_preview_ids,
      :erased_row_ids,
      :evidence_chunk_count,
      :erased_participant_count,
      :erased_manual_request_count
    )

    ParticipantHoldSubject = Data.define(:event_id, :email, :contact_hold_state, :contact_hold_digest)

    # Builds an explicit, digest-only subject binding hash suitable for storage
    # in PrivacyRequest#result["roster_subject_binding"] without raw external IDs.
    def self.build_subject_binding(event:, reference_type:, reference_value:, verified_by:,
      verification_basis:, source_scope: nil, verified_at: Time.current)
      ref_type = reference_type.to_s
      unless REFERENCE_TYPES.include?(ref_type)
        raise Error.new("Invalid reference_type for subject binding.", code: "invalid_reference_type")
      end
      unless ALLOWED_BINDING_BASES.include?(verification_basis.to_s)
        raise Error.new("Invalid verification_basis for subject binding.", code: "invalid_subject_binding")
      end
      unless verified_by.is_a?(User) && verified_by.staff?
        raise Error.new("Subject binding requires an admin or support verifier.", code: "invalid_subject_binding")
      end

      effective_scope = ref_type == "registration_number" ? source_scope.to_s.strip.presence : nil
      if ref_type == "registration_number" && !RosterImportPreview::SOURCE_SCOPES.include?(effective_scope)
        raise Error.new("source_scope ('gi' or 'no_gi') is required for registration_number binding.", code: "invalid_source_scope")
      elsif ref_type == "member_id" && source_scope.present?
        raise Error.new("source_scope must be omitted for member_id binding.", code: "unexpected_source_scope")
      end

      if reference_value.nil? || reference_value.to_s.match?(CONTROL_CHAR_REGEX) ||
          AliasDigest.normalize_identifier(reference_value).nil?
        raise Error.new("An exact official reference_value is required.", code: "reference_value_required")
      end

      digest = if ref_type == "member_id"
        AliasDigest.member_id(event_id: event.id, raw_value: reference_value)
      else
        AliasDigest.registration_number(event_id: event.id, source_scope: effective_scope, raw_value: reference_value)
      end

      {
        "event_id" => Integer(event.id),
        "reference_type" => ref_type,
        "source_scope" => effective_scope,
        "reference_digest" => digest,
        "verification_basis" => verification_basis.to_s,
        "verified_by_id" => Integer(verified_by.id),
        "verified_at" => verified_at.utc.iso8601
      }
    end

    # Reconstructs complete opaque restore evidence across all audit chunks for
    # an erasure operation (used during restore reconciliation and lost-response recovery).
    def self.reconstruct_evidence(event_id:, erasure_operation_id:)
      logs = AuditLog.where(action: "roster_import.staged_rows_erased", event_id: event_id)
        .where("metadata ->> 'erasure_operation_id' = ?", erasure_operation_id.to_s)
        .order(:id)
        .to_a
      return nil if logs.empty?

      evidence_from_chunks(logs.map(&:metadata))
    end

    def self.evidence_from_chunks(chunks)
      first = chunks.first
      expected_chunks = first["evidence_chunk_count"]
      expected_row_count = first["erased_row_count"]
      expected_preview_count = first["invalidated_preview_count"]
      expected_participant_count = first.fetch("erased_participant_count", 0)
      shared_fields = %w[erasure_operation_id privacy_request_id evidence_chunk_count erased_row_count invalidated_preview_count]
      sorted_chunks = chunks.sort_by { |chunk| chunk["evidence_chunk_index"].to_i }
      chunk_indices = sorted_chunks.pluck("evidence_chunk_index")
      row_ids = sorted_chunks.flat_map { |chunk| Array(chunk["erased_row_ids"]) }
      preview_ids = sorted_chunks.flat_map { |chunk| Array(chunk["invalidated_preview_ids"]) }
      participant_ids = sorted_chunks.flat_map { |chunk| Array(chunk["erased_participant_ids"]) }.uniq

      rows_valid = if expected_row_count.zero? && expected_participant_count.to_i.positive?
        row_ids.empty? && preview_ids.empty? && expected_preview_count.zero?
      else
        audit_ids_complete?(row_ids, expected_row_count) && audit_ids_complete?(preview_ids, expected_preview_count)
      end
      participants_valid = if expected_participant_count.to_i.zero?
        participant_ids.empty?
      else
        audit_ids_complete?(participant_ids, expected_participant_count)
      end

      complete = expected_chunks.is_a?(Integer) && expected_chunks == chunks.size &&
        chunk_indices == (1..expected_chunks).to_a &&
        sorted_chunks.all? do |chunk|
          chunk.slice(*shared_fields) == first.slice(*shared_fields) &&
            audit_chunk_ids_valid?(chunk["erased_row_ids"], chunk["chunk_erased_row_count"]) &&
            audit_chunk_ids_valid?(chunk["invalidated_preview_ids"], chunk["chunk_invalidated_preview_count"])
        end
      complete &&= rows_valid && participants_valid

      {
        erasure_operation_id: first["erasure_operation_id"],
        privacy_request_id: first["privacy_request_id"],
        evidence_chunk_count: expected_chunks,
        erased_row_count: expected_row_count,
        invalidated_preview_count: expected_preview_count,
        erased_row_ids: row_ids,
        invalidated_preview_ids: preview_ids,
        erased_participant_ids: participant_ids,
        complete: complete
      }
    end

    def self.audit_chunk_ids_valid?(ids, count)
      ids.is_a?(Array) && count == ids.size && count <= AUDIT_ID_CHUNK_SIZE
    end

    def self.audit_ids_complete?(ids, count)
      ids.any? && ids.size == count && ids.uniq.size == count &&
        ids.all? { |id| id.is_a?(Integer) && id.positive? }
    end
    private_class_method :audit_chunk_ids_valid?, :audit_ids_complete?

    def self.call(**)
      new(**).call
    end

    def initialize(event:, privacy_request_id:, reference_type:, reference_value:, actor:,
      source_scope: nil, manual_verification: nil, verification_basis: nil, request: nil, at: nil)
      @event = event
      @privacy_request_id = Integer(privacy_request_id.to_s.strip, 10, exception: false)
      @reference_type = reference_type.is_a?(String) ? reference_type : reference_type.to_s
      @reference_value = reference_value
      @source_scope = source_scope.nil? ? nil : source_scope.to_s.strip.presence
      @request_manual_verification = manual_verification
      @request_verification_basis = verification_basis
      @actor = actor
      @request = request
      @at = at
    end

    def call
      validate_inputs!
      Config.alias_secret!

      # Lock order matching PrivacyRequestProcessor and docs/LOCKING.md:
      # LegalHold.with_retention_lock -> PrivacyRequest -> Organization (FOR NO KEY UPDATE)
      # -> Event (FOR NO KEY UPDATE) -> RosterImportPreview (FOR UPDATE, asc ID)
      # -> RosterImportRow (FOR UPDATE, asc ID). Takes no commerce write locks.
      LegalHold.with_retention_lock(organization_id: event.organization_id) do
        locked_case = PrivacyRequest.lock("FOR NO KEY UPDATE").find_by(id: privacy_request_id)
        if locked_case.nil?
          raise Error.new("Verified privacy request not found.", code: "privacy_request_not_found", status: :not_found)
        end

        validate_privacy_case!(locked_case)

        locked_org = Organization.lock("FOR NO KEY UPDATE").find(event.organization_id)
        locked_event = Event.lock("FOR NO KEY UPDATE").find_by!(id: event.id, organization_id: locked_org.id)

        if locked_case.order_id.present?
          case_order = Order.find_by(id: locked_case.order_id)
          if case_order.nil? || case_order.event_id != locked_event.id
            raise Error.new(
              "Order-scoped privacy case is not bound to this event.",
              code: "privacy_request_event_mismatch",
              status: :unprocessable_entity
            )
          end
        end

        effective_scope = reference_type == "registration_number" ? source_scope : nil
        target_digest = compute_target_digest(locked_event.id, effective_scope)

        binding_info = verify_subject_binding!(
          locked_case: locked_case,
          locked_event: locked_event,
          effective_scope: effective_scope,
          target_digest: target_digest
        )

        preview_scope = RosterImportPreview.where(event: locked_event, organization: locked_org)
        row_scope = RosterImportRow.where(event: locked_event, roster_import_preview_id: preview_scope.select(:id))
        locked_previews, target_rows, target_participant = lock_alias_group!(
          locked_event: locked_event,
          preview_scope: preview_scope,
          row_scope: row_scope,
          starting_slot: effective_scope || :member_id,
          target_digest: target_digest
        )

        case_emails = case_verified_emails(locked_case)
        matched_emails = target_rows.filter_map { |row| normalize_email(row.email) }
        if target_participant&.contact_email.present?
          matched_emails << normalize_email(target_participant.contact_email)
        end
        matched_emails = matched_emails.compact.uniq

        hold_rows = target_rows.dup
        if target_participant
          hold_rows << ParticipantHoldSubject.new(
            event_id: target_participant.event_id,
            email: target_participant.contact_email,
            contact_hold_state: target_participant.contact_hold_state,
            contact_hold_digest: target_participant.contact_hold_digest
          )
        end

        participant_order_held = target_participant&.active_order_id.present? &&
          LegalHold.active.where(scope_type: "order", scope_value: target_participant.active_order_id.to_s).exists?

        if participant_order_held || LegalHoldGuard.subject_scope_held?(
          organization: locked_org,
          event: locked_event,
          user_id: locked_case.user_id,
          order_id: locked_case.order_id,
          emails: case_emails + matched_emails,
          rows: hold_rows
        )
          raise Error.new(
            "Event, organization, or subject is under an active legal hold.",
            code: "legal_hold",
            status: :conflict
          )
        end

        verify_unambiguous_names!(target_rows, target_participant)

        if (matched_emails - case_emails).any?
          raise Error.new(
            "Matched staged rows belong to a different email address than the verified privacy case.",
            code: "subject_mismatch"
          )
        end

        now = at || Time.current
        target_row_ids = target_rows.map(&:id)
        erased_count = if target_row_ids.any?
          count = row_scope.where(id: target_row_ids).delete_all
          raise_alias_group_changed! unless count == target_row_ids.size
          count
        else
          0
        end

        affected_preview_ids = locked_previews.map(&:id)
        locked_previews.each do |preview|
          preview.status = "invalidated"
          preview.invalidated_at = now
          preview.invalidation_reason = "individual_erasure"
          preview.revision += 1
          preview.recompute_counts!
        end

        erased_participant_ids = []
        erased_manual_request_count = 0
        if target_participant
          participant_tickets = RosterParticipantTicket
            .where(roster_participant_id: target_participant.id)
            .order(:id)
            .lock("FOR UPDATE")
            .to_a
          active_ids = participant_tickets.filter_map(&:active_message_delivery_id)
          participant_tickets.each do |pt|
            pt.update_columns(
              roster_participant_id: nil,
              confirmation_state: "erased",
              status: "erased",
              erased_at: now,
              # Organizer-supplied references may name the participant.
              confirmation_release_reference: nil,
              last_correction_reference: nil,
              active_message_delivery_id: nil,
              updated_at: now
            )
          end
          cancel_pending_participant_deliveries!(participant_tickets, active_ids: active_ids, now: now)

          manual_requests = RosterManualRequest
            .where(roster_participant_id: target_participant.id)
            .order(:id)
            .lock("FOR UPDATE")
            .to_a
          manual_requests.each do |req|
            # Scrub the keyed payload digest with an uncorrelated random 64-hex
            # token while preserving idempotency_key_digest so replays still
            # return 410 erased_manual_result.
            req.update_columns(
              roster_participant_id: nil,
              request_digest: SecureRandom.hex(32),
              status: "erased",
              erased_at: now,
              updated_at: now
            )
          end
          erased_manual_request_count = manual_requests.size

          RosterCommitRunItem.where(roster_participant_id: target_participant.id)
            .update_all(roster_participant_id: nil, updated_at: now)
          RosterImportRow.where(matched_participant_id: target_participant.id)
            .update_all(matched_participant_id: nil, updated_at: now)
          RosterParticipantAlias.where(roster_participant_id: target_participant.id).delete_all
          deleted_participants = RosterParticipant.where(id: target_participant.id).delete_all
          raise_alias_group_changed! unless deleted_participants == 1
          erased_participant_ids << target_participant.id
        end

        erasure_operation_id = SecureRandom.uuid
        evidence_chunk_count = record_chunked_audit_evidence!(
          erasure_operation_id: erasure_operation_id,
          locked_case: locked_case,
          locked_org: locked_org,
          locked_event: locked_event,
          effective_scope: effective_scope,
          binding_info: binding_info,
          erased_count: erased_count,
          affected_preview_ids: affected_preview_ids,
          target_row_ids: target_row_ids,
          erased_participant_ids: erased_participant_ids,
          erased_manual_request_count: erased_manual_request_count
        )

        Result.new(
          erasure_operation_id: erasure_operation_id,
          privacy_request_id: locked_case.id,
          reference_type: reference_type,
          source_scope: effective_scope,
          binding_mode: binding_info[:binding_mode],
          verification_basis: binding_info[:verification_basis],
          erased_row_count: erased_count,
          invalidated_preview_ids: affected_preview_ids,
          erased_row_ids: target_row_ids,
          evidence_chunk_count: evidence_chunk_count,
          erased_participant_count: erased_participant_ids.size,
          erased_manual_request_count: erased_manual_request_count
        )
      end
    end

    private

    attr_reader :event, :privacy_request_id, :reference_type, :reference_value, :source_scope,
      :request_manual_verification, :request_verification_basis, :actor, :request, :at

    def validate_inputs!
      if !request_manual_verification.nil? && request_manual_verification != false && request_manual_verification != "false" && request_manual_verification != ""
        raise Error.new(
          "Request-supplied manual_verification flags cannot establish subject binding. Record an explicit subject binding on the verified privacy case.",
          code: "request_self_verification_disallowed"
        )
      end

      if request_verification_basis.present?
        raise Error.new(
          "Request-supplied verification_basis cannot establish subject binding. Record an explicit subject binding on the verified privacy case.",
          code: "request_self_verification_disallowed"
        )
      end

      if privacy_request_id.nil? || privacy_request_id <= 0
        raise Error.new(
          "A verified privacy_request_id is required for individual staging erasure.",
          code: "privacy_request_required"
        )
      end

      unless REFERENCE_TYPES.include?(reference_type)
        raise Error.new(
          "An exact official reference_type ('member_id' or 'registration_number') is required.",
          code: "invalid_reference_type"
        )
      end

      if reference_value.nil? || reference_value.to_s.match?(CONTROL_CHAR_REGEX) ||
          AliasDigest.normalize_identifier(reference_value).nil?
        raise Error.new(
          "An exact official reference_value is required; never erase by shared email or name alone.",
          code: "reference_value_required"
        )
      end

      if reference_type == "registration_number"
        unless RosterImportPreview::SOURCE_SCOPES.include?(source_scope)
          raise Error.new(
            "source_scope ('gi' or 'no_gi') is required when searching by registration_number.",
            code: "invalid_source_scope"
          )
        end
      elsif source_scope.present?
        raise Error.new(
          "source_scope must be omitted when searching by cross-source member_id.",
          code: "unexpected_source_scope"
        )
      end
    end

    def validate_privacy_case!(privacy_request)
      unless privacy_request.kind == "deletion"
        raise Error.new(
          "Individual staging erasure requires a deletion privacy request.",
          code: "invalid_privacy_request_kind"
        )
      end

      unless privacy_request.verified? &&
          ALLOWED_CASE_STATUSES.include?(privacy_request.status) &&
          privacy_request.retention_anonymized_at.nil?
        raise Error.new(
          "The privacy request must be verified through an approved verification path before staging erasure.",
          code: "unverified_privacy_request"
        )
      end
    end

    def compute_target_digest(event_id, effective_scope)
      if reference_type == "member_id"
        AliasDigest.member_id(event_id: event_id, raw_value: reference_value)
      else
        AliasDigest.registration_number(
          event_id: event_id,
          source_scope: effective_scope,
          raw_value: reference_value
        )
      end
    end

    def case_verified_emails(privacy_request)
      (Array(privacy_request.verified_emails) + [privacy_request.requester_email])
        .filter_map { |email| normalize_email(email) }
        .uniq
    end

    def normalize_email(value)
      value.to_s.strip.downcase.presence
    end

    def normalize_name(value)
      value.to_s.unicode_normalize(:nfc).downcase.gsub(/\s+/, " ").strip.presence
    end

    def lock_alias_group!(locked_event:, preview_scope:, row_scope:, starting_slot:, target_digest:)
      # The event lock fences preview enrollment and participant alias writes
      # while we discover all affected previews, rows, and canonical participant.
      candidates, participant_id = discover_alias_group!(locked_event, row_scope, starting_slot, target_digest)
      if candidates.empty? && participant_id.nil?
        raise Error.new(
          "No staged roster rows or roster participant records matched the verified official reference for this event.",
          code: "no_matching_rows",
          status: :not_found
        )
      end

      preview_ids = candidates.values.map(&:first).uniq.sort
      row_ids = candidates.keys.sort
      previews = if preview_ids.any?
        found = preview_scope.where(id: preview_ids).order(:id).lock("FOR UPDATE").to_a
        raise_alias_group_changed! unless found.map(&:id) == preview_ids
        found
      else
        []
      end

      rows = if row_ids.any?
        found = row_scope.where(id: row_ids, roster_import_preview_id: preview_ids).order(:id).lock("FOR UPDATE").to_a
        raise_alias_group_changed! unless found.map(&:id) == row_ids
        found
      else
        []
      end

      participant = if participant_id
        found = RosterParticipant.where(id: participant_id, event_id: locked_event.id).lock("FOR UPDATE").first
        raise_alias_group_changed! unless found
        found
      end

      rediscovered_candidates, rediscovered_pid = discover_alias_group!(locked_event, row_scope, starting_slot, target_digest)
      unless rediscovered_candidates == candidates && rediscovered_pid == participant_id
        raise_alias_group_changed!
      end

      [previews, rows, participant]
    end

    def discover_alias_group!(locked_event, row_scope, starting_slot, target_digest)
      digests = { starting_slot => target_digest }
      pending = [starting_slot]
      candidates = {}
      matched_participant_id = nil
      expanded_participants = Set.new

      # Only one digest is allowed in each slot (member, Gi registration, No-Gi
      # registration). Query each discovered slot once across both staged rows
      # and canonical participant aliases.
      unverified_links = []
      RosterImportRow.uncached do
        while (slot = pending.shift)
          digest = digests.fetch(slot)

          # 1. Expand through canonical participant aliases (active aliases for this event)
          alias_query = if slot == :member_id
            RosterParticipantAlias.active_aliases.where(
              event_id: locked_event.id,
              alias_kind: "member_id",
              alias_digest: digest
            )
          else
            RosterParticipantAlias.active_aliases.where(
              event_id: locked_event.id,
              alias_kind: "registration_number",
              source_scope: slot,
              alias_digest: digest
            )
          end

          alias_query.pluck(:roster_participant_id).uniq.each do |pid|
            if matched_participant_id && matched_participant_id != pid
              raise_conflicting_alias_group!
            end
            matched_participant_id = pid

            next unless expanded_participants.add?(pid)

            RosterParticipantAlias.active_aliases
              .where(event_id: locked_event.id, roster_participant_id: pid)
              .pluck(:alias_kind, :source_scope, :alias_digest)
              .each do |kind, scope, partner_digest|
                partner_slot = kind == "member_id" ? :member_id : scope
                if digests.key?(partner_slot)
                  raise_conflicting_alias_group! unless digests[partner_slot] == partner_digest
                else
                  raise_conflicting_alias_group! unless DIGEST_HEX_REGEX.match?(partner_digest)

                  digests[partner_slot] = partner_digest
                  pending << partner_slot
                end
              end
          end

          # 2. Expand through staged RosterImportRow records
          matching = if slot == :member_id
            row_scope.where(member_id_digest: digest)
          else
            row_scope.where(source_scope: slot, registration_number_digest: digest)
          end

          matching.pluck(
            :id, :roster_import_preview_id, :source_scope,
            :member_id_digest, :registration_number_digest,
            :reason_code, :outcome, :contact_hold_state
          ).each do |id, preview_id, scope, member_digest, registration_digest, reason, outcome, contact_hold_state|
            next if candidates.key?(id)

            if reason == "conflicting_aliases" || !RosterImportPreview::SOURCE_SCOPES.include?(scope)
              raise_conflicting_alias_group!
            end

            can_establish_alias = !%w[invalid excluded].include?(outcome) &&
              reason != "invalid_email" &&
              %w[present absent].include?(contact_hold_state)

            { member_id: member_digest, scope => registration_digest }.compact.each do |partner_slot, partner_digest|
              if digests.key?(partner_slot)
                raise_conflicting_alias_group! unless digests[partner_slot] == partner_digest
              elsif !can_establish_alias
                unverified_links << [partner_slot, partner_digest]
              else
                raise_conflicting_alias_group! unless DIGEST_HEX_REGEX.match?(partner_digest)

                digests[partner_slot] = partner_digest
                pending << partner_slot
              end
            end
            candidates[id] = [preview_id, scope, member_digest, registration_digest, reason, outcome, contact_hold_state]
          end
        end
      end
      raise_conflicting_alias_group! unless unverified_links.all? { |slot, digest| digests[slot] == digest }

      [candidates, matched_participant_id]
    end

    def raise_conflicting_alias_group!
      raise Error.new(
        "Matched staged rows belong to a conflicting alias group; resolve identity conflict before erasure.",
        code: "conflicting_alias_group",
        status: :conflict
      )
    end

    def raise_alias_group_changed!
      raise Error.new("Matched staged rows changed during erasure. Retry the verified request.",
        code: "alias_group_changed", status: :conflict)
    end

    # Closes the erased participant's pending confirmation sends in the erasure
    # transaction (participant ticket -> MessageDelivery lock order). A send
    # already holding its lease is past the dispatch gate and is left alone.
    def cancel_pending_participant_deliveries!(participant_tickets, now:, active_ids: [])
      return if participant_tickets.empty? && active_ids.empty?

      pt_ids = participant_tickets.map(&:id)
      scope = MessageDelivery.where(roster_participant_ticket_id: pt_ids)
      scope = scope.or(MessageDelivery.where(id: active_ids)) if active_ids.any?
      scope
        .where(status: %i[queued failed])
        .where("provider_id IS NULL OR provider_id ~ '^[[:space:]]*$'")
        .order(:id).lock("FOR UPDATE").to_a.each do |delivery|
          next if delivery.active_send_lease?(now)

          delivery.update_columns(status: MessageDelivery.statuses.fetch("cancelled"),
            last_error: "Roster participant was erased", send_lease_token: nil, send_lease_expires_at: nil,
            updated_at: now)
        end
    end

    def verify_unambiguous_names!(target_rows, target_participant = nil)
      names = target_rows.filter_map { |row| normalize_name(row.display_name) }
      names << normalize_name(target_participant.display_name) if target_participant&.display_name.present?
      distinct_names = names.compact.uniq
      if distinct_names.size > 1
        raise Error.new(
          "Matched staged rows carry multiple distinct participant names; refusing ambiguous erasure.",
          code: "ambiguous_subject_match",
          status: :conflict
        )
      end
    end

    def verify_subject_binding!(locked_case:, locked_event:, effective_scope:, target_digest:)
      case_result = locked_case.result.is_a?(Hash) ? locked_case.result : {}
      unless case_result.key?(SUBJECT_BINDING_KEY)
        raise Error.new(
          "An independently verified official subject reference must be bound to this privacy case before erasure.",
          code: "subject_binding_required",
          status: :conflict
        )
      end

      verify_persisted_case_binding!(
        binding_data: case_result[SUBJECT_BINDING_KEY],
        locked_event: locked_event,
        effective_scope: effective_scope,
        target_digest: target_digest
      )
    end

    def verify_persisted_case_binding!(binding_data:, locked_event:, effective_scope:, target_digest:)
      unless binding_data.is_a?(Hash)
        raise Error.new("Privacy case subject binding is malformed.", code: "invalid_subject_binding")
      end

      extra_keys = binding_data.keys.map(&:to_s) - SUBJECT_BINDING_FIELDS
      if extra_keys.any?
        raise Error.new("Privacy case subject binding contains disallowed fields.", code: "invalid_subject_binding")
      end

      bound_event_id = binding_data["event_id"]
      bound_ref_type = binding_data["reference_type"]
      bound_scope = binding_data["source_scope"]
      bound_digest = binding_data["reference_digest"]
      bound_basis = binding_data["verification_basis"]
      bound_verifier_id = binding_data["verified_by_id"]
      bound_verified_at = binding_data["verified_at"]

      unless bound_event_id.is_a?(Integer) && bound_event_id.positive? &&
          REFERENCE_TYPES.include?(bound_ref_type) &&
          bound_digest.is_a?(String) && DIGEST_HEX_REGEX.match?(bound_digest) &&
          ALLOWED_BINDING_BASES.include?(bound_basis) &&
          bound_verifier_id.is_a?(Integer) && bound_verifier_id.positive? &&
          bound_verified_at.is_a?(String) && parse_iso8601(bound_verified_at).present?
        raise Error.new("Privacy case subject binding is incomplete or invalid.", code: "invalid_subject_binding")
      end

      if bound_ref_type == "registration_number"
        unless RosterImportPreview::SOURCE_SCOPES.include?(bound_scope)
          raise Error.new("Privacy case subject binding has an invalid source_scope.", code: "invalid_subject_binding")
        end
      elsif !bound_scope.nil?
        raise Error.new("Privacy case subject binding must omit source_scope for member_id.", code: "invalid_subject_binding")
      end

      unless User.where(id: bound_verifier_id, role: [:admin, :support]).exists?
        raise Error.new("Privacy case subject binding verifier is not an authorized staff user.", code: "invalid_subject_binding")
      end

      digest_matches = ActiveSupport::SecurityUtils.secure_compare(bound_digest, target_digest)
      unless bound_event_id == locked_event.id &&
          bound_ref_type == reference_type &&
          bound_scope == effective_scope &&
          digest_matches
        raise Error.new(
          "Requested official reference does not match the subject bound to this verified privacy case.",
          code: "subject_binding_mismatch"
        )
      end

      {
        binding_mode: "case_subject_binding",
        verification_basis: bound_basis,
        binding_verified_by_id: bound_verifier_id
      }
    end

    def parse_iso8601(value)
      Time.iso8601(value)
    rescue ArgumentError
      nil
    end

    def record_chunked_audit_evidence!(erasure_operation_id:, locked_case:, locked_org:, locked_event:,
      effective_scope:, binding_info:, erased_count:, affected_preview_ids:, target_row_ids:,
      erased_participant_ids: [], erased_manual_request_count: 0)
      row_chunks = target_row_ids.each_slice(AUDIT_ID_CHUNK_SIZE).to_a
      preview_chunks = affected_preview_ids.each_slice(AUDIT_ID_CHUNK_SIZE).to_a
      total_chunks = [row_chunks.size, preview_chunks.size, 1].max

      total_chunks.times do |idx|
        chunk_row_ids = row_chunks[idx] || []
        chunk_preview_ids = preview_chunks[idx] || []
        chunk_participant_ids = idx.zero? ? erased_participant_ids : []

        AuditLogger.record!(
          action: "roster_import.staged_rows_erased",
          auditable: locked_event,
          actor: actor,
          organization: locked_org,
          event: locked_event,
          metadata: {
            erasure_operation_id: erasure_operation_id,
            privacy_request_id: locked_case.id,
            reference_type: reference_type,
            source_scope: effective_scope,
            binding_mode: binding_info[:binding_mode],
            verification_basis: binding_info[:verification_basis],
            binding_verified_by_id: binding_info[:binding_verified_by_id],
            evidence_chunk_index: idx + 1,
            evidence_chunk_count: total_chunks,
            erased_row_count: erased_count,
            chunk_erased_row_count: chunk_row_ids.size,
            invalidated_preview_count: affected_preview_ids.size,
            chunk_invalidated_preview_count: chunk_preview_ids.size,
            invalidated_preview_ids: chunk_preview_ids,
            erased_row_ids: chunk_row_ids,
            erased_participant_count: erased_participant_ids.size,
            erased_participant_ids: chunk_participant_ids,
            erased_manual_request_count: erased_manual_request_count
          }.compact,
          request: request
        )
      end

      total_chunks
    end
  end
end
