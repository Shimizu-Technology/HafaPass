# frozen_string_literal: true

module RosterImports
  # Removes exact verified staged rows across an event's previews using a real,
  # verified deletion PrivacyRequest plus an exact official reference (Member ID
  # or source-scoped Registration Number) securely bound to the subject/event.
  # Never accepts naked row IDs or email/name alone, supports documented manual
  # verification for no-email subjects and guest siblings, records only opaque
  # internal case/target metadata for restore reconciliation, and makes zero
  # commerce (orders/tickets/deliveries/suppression) writes.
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
    MANUAL_VERIFICATION_BASES = %w[guardian_authority_verified official_registry_verified].freeze
    ALLOWED_CASE_STATUSES = %w[verified partially_completed].freeze
    CONTROL_CHAR_REGEX = /[\u0000-\u001F\u007F]/

    Result = Data.define(
      :privacy_request_id,
      :reference_type,
      :source_scope,
      :verification_basis,
      :erased_row_count,
      :invalidated_preview_ids,
      :erased_row_ids
    )

    def self.call(**)
      new(**).call
    end

    def initialize(event:, privacy_request_id:, reference_type:, reference_value:, actor:,
      source_scope: nil, manual_verification: false, verification_basis: nil, request: nil, at: nil)
      @event = event
      @privacy_request_id = Integer(privacy_request_id.to_s.strip, 10, exception: false)
      @reference_type = reference_type.is_a?(String) ? reference_type : reference_type.to_s
      @reference_value = reference_value
      @source_scope = source_scope.nil? ? nil : source_scope.to_s.strip.presence
      @manual_verification = (manual_verification == true || manual_verification == "true")
      @verification_basis = verification_basis.nil? ? nil : verification_basis.to_s.strip.presence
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
        matched_emails = target_rows.filter_map { |row| row.email.to_s.strip.downcase.presence }.uniq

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

        recorded_basis = verify_subject_binding!(case_emails: case_emails, matched_emails: matched_emails)

        now = at || Time.current
        target_row_ids = target_rows.map(&:id)
        erased_count = RosterImportRow.where(event_id: locked_event.id, id: target_row_ids).delete_all

        affected_preview_ids = target_rows.map(&:roster_import_preview_id).uniq
        affected_previews = locked_previews.select { |p| affected_preview_ids.include?(p.id) }
        affected_previews.each do |preview|
          preview.status = "invalidated"
          preview.invalidated_at = now
          preview.invalidation_reason = "individual_erasure"
          preview.revision += 1
          preview.recompute_counts!
        end

        AuditLogger.record!(
          action: "roster_import.staged_rows_erased",
          auditable: locked_event,
          actor: actor,
          organization: locked_org,
          event: locked_event,
          metadata: {
            privacy_request_id: locked_case.id,
            reference_type: reference_type,
            source_scope: effective_scope,
            verification_basis: recorded_basis,
            erased_row_count: erased_count,
            invalidated_preview_count: affected_previews.size,
            invalidated_preview_ids: affected_previews.map(&:id),
            erased_row_ids: target_row_ids
          }.compact,
          request: request
        )

        Result.new(
          privacy_request_id: locked_case.id,
          reference_type: reference_type,
          source_scope: effective_scope,
          verification_basis: recorded_basis,
          erased_row_count: erased_count,
          invalidated_preview_ids: affected_previews.map(&:id),
          erased_row_ids: target_row_ids
        )
      end
    end

    private

    attr_reader :event, :privacy_request_id, :reference_type, :reference_value, :source_scope,
      :manual_verification, :verification_basis, :actor, :request, :at

    def validate_inputs!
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

      if manual_verification || verification_basis.present?
        unless manual_verification && MANUAL_VERIFICATION_BASES.include?(verification_basis)
          raise Error.new(
            "Documented manual verification requires manual_verification=true and an allowlisted verification_basis.",
            code: "invalid_verification_basis"
          )
        end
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
        .filter_map { |email| email.to_s.strip.downcase.presence }
        .uniq
    end

    def verify_subject_binding!(case_emails:, matched_emails:)
      foreign_emails = matched_emails - case_emails
      if foreign_emails.any?
        raise Error.new(
          "Matched staged rows belong to a different email address than the verified privacy case.",
          code: "subject_mismatch"
        )
      end

      if matched_emails.empty?
        unless manual_verification && MANUAL_VERIFICATION_BASES.include?(verification_basis)
          raise Error.new(
            "Matched staged rows have no email address; documented manual verification is required for no-email subjects.",
            code: "manual_verification_required"
          )
        end

        return verification_basis
      end

      manual_verification ? verification_basis : "verified_case_email"
    end
  end
end
