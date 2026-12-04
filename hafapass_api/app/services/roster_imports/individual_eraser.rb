# frozen_string_literal: true

require "securerandom"
require "time"

module RosterImports
  # Removes exact verified staged rows across an event's previews using a real,
  # verified deletion PrivacyRequest bound to the exact official subject
  # reference (Member ID or source-scoped Registration Number).
  #
  # Subject binding rules:
  # - Never accepts naked row IDs, email/name-only selectors, or request-supplied
  #   manual_verification / verification_basis self-attestation flags.
  # - When the verified PrivacyRequest carries an explicit, reviewable digest
  #   binding in result["roster_subject_binding"], the requested event,
  #   reference_type, source_scope, and HMAC digest must match it exactly.
  # - Without an explicit persisted binding on the case, erasure proceeds ONLY
  #   for an unambiguous single-subject verified-email control where every
  #   matched row has an email in the case's verified emails AND no other staged
  #   row in the event shares any of those case emails.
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
      verified_case_email
    ].freeze
    MANUAL_AUTHORITY_BASES = %w[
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
      :evidence_chunk_count
    )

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

      expected_chunks = logs.first.metadata["evidence_chunk_count"].to_i
      expected_row_count = logs.first.metadata["erased_row_count"].to_i
      expected_preview_count = logs.first.metadata["invalidated_preview_count"].to_i

      sorted_chunks = logs.sort_by { |log| log.metadata["evidence_chunk_index"].to_i }
      chunk_indices = sorted_chunks.map { |log| log.metadata["evidence_chunk_index"].to_i }
      row_ids = sorted_chunks.flat_map { |log| Array(log.metadata["erased_row_ids"]) }
      preview_ids = sorted_chunks.flat_map { |log| Array(log.metadata["invalidated_preview_ids"]) }

      complete = expected_chunks.positive? &&
        chunk_indices == (1..expected_chunks).to_a &&
        row_ids.size == expected_row_count &&
        preview_ids.size == expected_preview_count

      {
        erasure_operation_id: erasure_operation_id.to_s,
        privacy_request_id: logs.first.metadata["privacy_request_id"],
        evidence_chunk_count: expected_chunks,
        erased_row_count: expected_row_count,
        invalidated_preview_count: expected_preview_count,
        erased_row_ids: row_ids,
        invalidated_preview_ids: preview_ids,
        complete: complete
      }
    end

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
        locked_event = Event.lock("FOR NO KEY UPDATE").find(event.id)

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

        candidate_scope = if reference_type == "member_id"
          RosterImportRow.where(event_id: locked_event.id, member_id_digest: target_digest)
        else
          RosterImportRow.where(
            event_id: locked_event.id,
            source_scope: effective_scope,
            registration_number_digest: target_digest
          )
        end

        candidate_preview_ids = candidate_scope.distinct.order(:roster_import_preview_id).pluck(:roster_import_preview_id)
        if candidate_preview_ids.empty?
          raise Error.new(
            "No staged roster rows matched the verified official reference for this event.",
            code: "no_matching_rows",
            status: :not_found
          )
        end

        locked_previews = RosterImportPreview.where(id: candidate_preview_ids, event_id: locked_event.id)
          .order(:id)
          .lock("FOR UPDATE")
          .to_a

        target_rows = candidate_scope.where(roster_import_preview_id: locked_previews.map(&:id))
          .order(:id)
          .lock("FOR UPDATE")
          .to_a

        if target_rows.empty?
          raise Error.new(
            "No staged roster rows matched the verified official reference for this event.",
            code: "no_matching_rows",
            status: :not_found
          )
        end

        case_emails = case_verified_emails(locked_case)
        matched_emails = target_rows.filter_map { |row| normalize_email(row.email) }.uniq

        if LegalHoldGuard.subject_scope_held?(
          organization: locked_org,
          event: locked_event,
          user_id: locked_case.user_id,
          order_id: locked_case.order_id,
          emails: case_emails + matched_emails
        )
          raise Error.new(
            "Event, organization, or subject is under an active legal hold.",
            code: "legal_hold",
            status: :conflict
          )
        end

        verify_unambiguous_alias_group!(locked_event: locked_event, target_rows: target_rows)

        binding_info = verify_subject_binding!(
          locked_case: locked_case,
          locked_event: locked_event,
          effective_scope: effective_scope,
          target_digest: target_digest,
          target_rows: target_rows,
          case_emails: case_emails,
          matched_emails: matched_emails
        )

        now = at || Time.current
        target_row_ids = target_rows.map(&:id)
        erased_count = RosterImportRow.where(event_id: locked_event.id, id: target_row_ids).delete_all

        affected_preview_ids = target_rows.map(&:roster_import_preview_id).uniq.sort
        affected_previews = locked_previews.select { |p| affected_preview_ids.include?(p.id) }
        affected_previews.each do |preview|
          preview.status = "invalidated"
          preview.invalidated_at = now
          preview.invalidation_reason = "individual_erasure"
          preview.revision += 1
          preview.recompute_counts!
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
          target_row_ids: target_row_ids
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
          evidence_chunk_count: evidence_chunk_count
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

    # Fails closed if matched rows belong to a conflicting alias group, have
    # disagreeing partner digests (within or across previews in the event), or
    # present distinct participant names under the same digest.
    def verify_unambiguous_alias_group!(locked_event:, target_rows:)
      if target_rows.any? { |row| row.reason_code == "conflicting_aliases" }
        raise Error.new(
          "Matched staged rows belong to a conflicting alias group; resolve identity conflict before erasure.",
          code: "conflicting_alias_group",
          status: :conflict
        )
      end

      member_digests = target_rows.filter_map(&:member_id_digest).uniq
      if member_digests.size > 1
        raise Error.new(
          "Matched staged rows disagree on Member ID digest; refusing ambiguous erasure.",
          code: "conflicting_alias_group",
          status: :conflict
        )
      end

      reg_digests_by_scope = {}
      target_rows.group_by(&:source_scope).each do |scope, rows|
        digests = rows.filter_map(&:registration_number_digest).uniq
        if digests.size > 1
          raise Error.new(
            "Matched staged rows disagree on same-source Registration Number digest; refusing ambiguous erasure.",
            code: "conflicting_alias_group",
            status: :conflict
          )
        end
        reg_digests_by_scope[scope] = digests.first if digests.any?
      end

      # Check cross-preview partner-digest conflicts across the event under lock.
      target_member_digest = member_digests.first
      if target_member_digest.present?
        partner_rows = RosterImportRow.where(event_id: locked_event.id, member_id_digest: target_member_digest)
          .select(:id, :source_scope, :member_id_digest, :registration_number_digest, :reason_code)
          .to_a
        assert_consistent_partner_rows!(partner_rows, expected_member_digest: target_member_digest, expected_reg_by_scope: reg_digests_by_scope)
      end

      reg_digests_by_scope.each do |scope, reg_digest|
        partner_rows = RosterImportRow.where(
          event_id: locked_event.id,
          source_scope: scope,
          registration_number_digest: reg_digest
        ).select(:id, :source_scope, :member_id_digest, :registration_number_digest, :reason_code).to_a
        assert_consistent_partner_rows!(partner_rows, expected_member_digest: target_member_digest, expected_reg_by_scope: { scope => reg_digest })
      end

      distinct_names = target_rows.filter_map { |row| normalize_name(row.display_name) }.uniq
      if distinct_names.size > 1
        raise Error.new(
          "Matched staged rows carry multiple distinct participant names; refusing ambiguous erasure.",
          code: "ambiguous_subject_match",
          status: :conflict
        )
      end
    end

    def assert_consistent_partner_rows!(partner_rows, expected_member_digest:, expected_reg_by_scope:)
      if partner_rows.any? { |row| row.reason_code == "conflicting_aliases" }
        raise Error.new(
          "Matched official reference is linked to a conflicting alias group in this event; refusing erasure.",
          code: "conflicting_alias_group",
          status: :conflict
        )
      end

      partner_members = partner_rows.filter_map(&:member_id_digest).uniq
      if partner_members.size > 1 || (expected_member_digest.present? && partner_members.any? { |d| d != expected_member_digest })
        raise Error.new(
          "Matched official reference conflicts with another Member ID in this event; refusing erasure.",
          code: "conflicting_alias_group",
          status: :conflict
        )
      end

      partner_rows.group_by(&:source_scope).each do |scope, rows|
        partner_regs = rows.filter_map(&:registration_number_digest).uniq
        expected_reg = expected_reg_by_scope[scope]
        if partner_regs.size > 1 || (expected_reg.present? && partner_regs.any? { |d| d != expected_reg })
          raise Error.new(
            "Matched official reference conflicts with another Registration Number in this event; refusing erasure.",
            code: "conflicting_alias_group",
            status: :conflict
          )
        end
      end
    end

    def verify_subject_binding!(locked_case:, locked_event:, effective_scope:, target_digest:, target_rows:, case_emails:, matched_emails:)
      foreign_emails = matched_emails - case_emails
      if foreign_emails.any?
        raise Error.new(
          "Matched staged rows belong to a different email address than the verified privacy case.",
          code: "subject_mismatch"
        )
      end

      case_result = locked_case.result.is_a?(Hash) ? locked_case.result : {}
      if case_result.key?(SUBJECT_BINDING_KEY)
        return verify_persisted_case_binding!(
          binding_data: case_result[SUBJECT_BINDING_KEY],
          locked_event: locked_event,
          effective_scope: effective_scope,
          target_digest: target_digest,
          target_rows: target_rows,
          matched_emails: matched_emails
        )
      end

      # Without an explicit persisted binding on the verified privacy case,
      # erasure is ONLY allowed for an unambiguous single-subject verified-email
      # control: every matched row has a verified case email AND no other staged
      # row in the event shares any verified case email.
      if matched_emails.empty? || target_rows.any? { |row| normalize_email(row.email).nil? }
        raise Error.new(
          "Matched staged rows include no-email entries; an explicit, reviewable subject binding on the verified privacy case is required.",
          code: "subject_binding_required"
        )
      end

      target_id_set = target_rows.map(&:id).to_set
      case_email_set = case_emails.to_set
      shared_address_conflict = false

      RosterImportRow.where(event_id: locked_event.id).where.not(email: nil)
        .select(:id, :email)
        .find_each do |row|
          next if target_id_set.include?(row.id)

          row_email = normalize_email(row.email)
          if row_email && case_email_set.include?(row_email)
            shared_address_conflict = true
            break
          end
        end

      if shared_address_conflict
        raise Error.new(
          "The verified privacy case email is shared across additional staged rows in this event; record an explicit subject binding on the privacy case before erasure.",
          code: "subject_binding_required",
          status: :conflict
        )
      end

      {
        binding_mode: "unambiguous_verified_email",
        verification_basis: "verified_case_email",
        binding_verified_by_id: nil
      }
    end

    def verify_persisted_case_binding!(binding_data:, locked_event:, effective_scope:, target_digest:, target_rows:, matched_emails:)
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

      if bound_basis == "verified_case_email" && (matched_emails.empty? || target_rows.any? { |row| normalize_email(row.email).nil? })
        raise Error.new(
          "Email-based subject binding cannot erase rows without a verified email address.",
          code: "subject_binding_mismatch"
        )
      end

      if matched_emails.empty? && !MANUAL_AUTHORITY_BASES.include?(bound_basis)
        raise Error.new(
          "No-email staged rows require guardian or official registry authority verification on the privacy case binding.",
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
      effective_scope:, binding_info:, erased_count:, affected_preview_ids:, target_row_ids:)
      row_chunks = target_row_ids.each_slice(AUDIT_ID_CHUNK_SIZE).to_a
      preview_chunks = affected_preview_ids.each_slice(AUDIT_ID_CHUNK_SIZE).to_a
      total_chunks = [row_chunks.size, preview_chunks.size, 1].max

      total_chunks.times do |idx|
        chunk_row_ids = row_chunks[idx] || []
        chunk_preview_ids = preview_chunks[idx] || []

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
            erased_row_ids: chunk_row_ids
          }.compact,
          request: request
        )
      end

      total_chunks
    end
  end
end
