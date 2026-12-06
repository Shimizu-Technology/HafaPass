# frozen_string_literal: true

require "csv"
require "set"

module RosterImports
  # Validates a bounded UTF-8 CSV upload and column mapping server-side,
  # classifies rows (ready, repeated, excluded, review, invalid), computes
  # purpose-scoped keyed HMAC alias digests, holds all material alias conflicts
  # without attaching unseen conflicting IDs to earlier rows, and stages only
  # allowlisted fields under the event lock with zero commerce writes.
  class PreviewBuilder
    class ValidationError < StandardError
      attr_reader :code

      def initialize(message, code: "validation_error")
        super(message)
        @code = code
      end
    end

    CONTROL_CHAR_REGEX = /[\u0000-\u001F\u007F]/
    RESERVED_PLACEHOLDER_DOMAIN = "@hafapass.invalid"
    LOCAL_PART_ATEXT = "[a-z0-9!#$%&'*+/=?^_`{|}~-]"
    EMAIL_REGEX = /\A#{LOCAL_PART_ATEXT}+(?:\.#{LOCAL_PART_ATEXT}+)*@[a-z0-9-]+(?:\.[a-z0-9-]+)+\z/
    DOMAIN_LABEL_REGEX = /\A[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\z/

    def self.call(**)
      new(**).call
    end

    def initialize(organization:, event:, actor:, uploaded_file:, source_scope:, mapping:,
      accepted_statuses: [], eligible_only_confirmed: false, request: nil, at: nil)
      @organization = organization
      @event = event
      @actor = actor
      @uploaded_file = uploaded_file
      @source_scope = source_scope.is_a?(String) ? source_scope : source_scope.to_s
      @mapping = mapping
      @accepted_statuses = Array(accepted_statuses).map { |s| s.to_s.strip }.reject(&:empty?).uniq
      # Accept ONLY explicit true / "true" for no-status eligible-only confirmation.
      @eligible_only_confirmed = (eligible_only_confirmed == true || eligible_only_confirmed == "true")
      @request = request
      @at = at
    end

    def call
      ensure_prerequisites!
      parsed_mapping = validate_mapping!

      staged_rows = nil
      TempSpool.with_request_file(uploaded_file) do |io|
        staged_rows = parse_and_classify(io, parsed_mapping)
      end

      persist_preview!(parsed_mapping, staged_rows)
    rescue TempSpool::InvalidFileError => e
      raise ValidationError.new(e.message, code: e.code)
    rescue CSV::MalformedCSVError
      raise ValidationError.new(
        "CSV could not be parsed due to malformed quoting or line structure. Re-export as standard UTF-8 CSV and try again.",
        code: "malformed_csv"
      )
    ensure
      TempSpool.cleanup_uploaded_tempfile(uploaded_file)
    end

    private

    attr_reader :organization, :event, :actor, :uploaded_file, :source_scope, :mapping,
      :accepted_statuses, :eligible_only_confirmed, :request, :at

    def ensure_prerequisites!
      unless Config.intake_enabled?
        raise Config::FeatureDisabledError, "Roster import intake is currently disabled for this environment."
      end

      unless Config.encryption_configured?
        raise Config::MissingSecretError, "Active Record encryption must be configured before staging private roster data."
      end

      # Verify HMAC secret before doing work so misconfigured prod/staging fails closed cleanly.
      Config.alias_secret!
    end

    def validate_mapping!
      unless self.mapping.is_a?(Hash)
        raise ValidationError.new("Column mapping must be an object.", code: "invalid_mapping")
      end
      mapping = self.mapping.transform_keys(&:to_s)

      unless RosterImportPreview::SOURCE_SCOPES.include?(source_scope)
        raise ValidationError.new("Choose Gi or No-Gi as the file source.", code: "invalid_source_scope")
      end

      name_mode = mapping["name_mode"].to_s.presence || "full"
      unless RosterImportPreview::NAME_MODES.include?(name_mode)
        raise ValidationError.new("Name mapping mode must be full or split.", code: "invalid_name_mode")
      end

      name_order = mapping["name_order"].to_s.presence || "given_first"
      unless RosterImportPreview::NAME_ORDERS.include?(name_order)
        raise ValidationError.new("Split name display order must be given_first or family_first.", code: "invalid_name_order")
      end

      full_name_col = parse_optional_col(mapping["full_name_column"])
      given_name_col = parse_optional_col(mapping["given_name_column"])
      family_name_col = parse_optional_col(mapping["family_name_column"])

      if name_mode == "full"
        if full_name_col.nil?
          raise ValidationError.new("Map the required full name column before previewing.", code: "missing_name_mapping")
        end
      elsif given_name_col.nil? || family_name_col.nil?
        raise ValidationError.new("Map both given name and family name columns for split names.", code: "missing_name_mapping")
      end

      email_col = parse_optional_col(mapping["email_column"])
      member_id_col = parse_optional_col(mapping["member_id_column"])
      registration_number_col = parse_optional_col(mapping["registration_number_column"])
      status_col = parse_optional_col(mapping["status_column"])

      if status_col.nil? && !eligible_only_confirmed
        raise ValidationError.new(
          "Without a status column, confirm that this file contains eligible participants only.",
          code: "eligible_only_confirmation_required"
        )
      end

      if status_col.present? && accepted_statuses.empty?
        raise ValidationError.new(
          "Select at least one accepted registration status value to include.",
          code: "accepted_statuses_required"
        )
      end

      {
        name_mode: name_mode,
        name_order: name_order,
        full_name_col: full_name_col,
        given_name_col: given_name_col,
        family_name_col: family_name_col,
        email_col: email_col,
        member_id_col: member_id_col,
        registration_number_col: registration_number_col,
        status_col: status_col
      }
    end

    def parse_optional_col(value)
      return nil if value.nil? || value.to_s.strip.empty?

      idx = Integer(value.to_s.strip, 10, exception: false)
      if idx.nil? || idx.negative? || idx >= Config::MAX_COLUMNS
        raise ValidationError.new("Mapped column index is out of bounds.", code: "invalid_column_index")
      end

      idx
    end

    def parse_and_classify(io, parsed_mapping)
      csv = CSV.new(io, headers: false, liberal_parsing: false)
      header_row = csv.shift
      if header_row.nil? || header_row.empty?
        raise ValidationError.new("CSV file is missing a header row.", code: "missing_headers")
      end

      column_count = header_row.size
      if column_count > Config::MAX_COLUMNS
        raise ValidationError.new(
          "CSV has #{column_count} columns, exceeding the #{Config::MAX_COLUMNS}-column limit.",
          code: "too_many_columns"
        )
      end

      validate_mapped_indices_within_headers!(parsed_mapping, column_count)

      accepted_set = accepted_statuses.to_set
      state = {
        member_rows: Hash.new { |h, k| h[k] = [] },
        reg_rows: Hash.new { |h, k| h[k] = [] },
        conflicted_member_digests: Set.new,
        conflicted_reg_digests: Set.new,
        seen_name_email_keys: {}
      }
      rows = []
      data_row_number = 0

      while (raw_row = csv.shift)
        next if raw_row.nil?

        if raw_row.size > Config::MAX_COLUMNS
          raise ValidationError.new(
            "A row exceeds the #{Config::MAX_COLUMNS}-column limit.",
            code: "too_many_columns"
          )
        end

        next if raw_row.all? { |cell| cell.nil? || cell.strip.empty? }

        data_row_number += 1
        if data_row_number > Config::MAX_DATA_ROWS
          raise ValidationError.new(
            "CSV exceeds the #{Config::MAX_DATA_ROWS} data-row limit. Split the export into smaller files.",
            code: "too_many_rows"
          )
        end

        rows << classify_row(
          raw_row: raw_row,
          row_number: data_row_number,
          parsed_mapping: parsed_mapping,
          accepted_set: accepted_set,
          state: state
        )
      end

      if rows.empty?
        raise ValidationError.new("CSV contains a header row but no participant data rows.", code: "no_data_rows")
      end

      rows
    end

    def validate_mapped_indices_within_headers!(parsed_mapping, column_count)
      %i[full_name_col given_name_col family_name_col email_col member_id_col registration_number_col status_col].each do |key|
        idx = parsed_mapping[key]
        next if idx.nil?

        if idx >= column_count
          raise ValidationError.new("A mapped column index exceeds the file's column count.", code: "column_index_out_of_range")
        end
      end
    end

    def classify_row(raw_row:, row_number:, parsed_mapping:, accepted_set:, state:)
      display_name, name_error = extract_display_name(raw_row, parsed_mapping)
      email_mapped = parsed_mapping[:email_col].present?
      raw_email = cell_at(raw_row, parsed_mapping[:email_col])
      raw_member_id = cell_at(raw_row, parsed_mapping[:member_id_col])
      raw_reg_num = cell_at(raw_row, parsed_mapping[:registration_number_col])
      raw_status = cell_at(raw_row, parsed_mapping[:status_col])

      member_id_invalid = contains_control_chars?(raw_member_id)
      reg_num_invalid = contains_control_chars?(raw_reg_num)
      member_digest = member_id_invalid ? nil : safe_digest { AliasDigest.member_id(event_id: event.id, raw_value: raw_member_id) }
      reg_digest = if reg_num_invalid
        nil
      else
        safe_digest { AliasDigest.registration_number(event_id: event.id, source_scope: source_scope, raw_value: raw_reg_num) }
      end

      # 1. Invalid name / control characters
      if name_error
        return build_row_attrs(
          row_number: row_number,
          outcome: "invalid",
          reason_code: name_error,
          display_name: nil,
          email: nil,
          raw_email: raw_email,
          email_mapped: email_mapped,
          email_choice: "none",
          member_id_digest: member_digest,
          registration_number_digest: reg_digest
        )
      end

      trimmed_status = raw_status.to_s.strip

      # 2. Control characters in IDs or status (retain digests for valid identifiers independently)
      if member_id_invalid || reg_num_invalid || contains_control_chars?(trimmed_status)
        return build_row_attrs(
          row_number: row_number,
          outcome: "invalid",
          reason_code: "control_characters",
          display_name: display_name,
          email: nil,
          raw_email: raw_email,
          email_mapped: email_mapped,
          email_choice: "none",
          member_id_digest: member_digest,
          registration_number_digest: reg_digest
        )
      end

      # 3. Status filtering (if status column mapped)
      if parsed_mapping[:status_col].present?
        unless accepted_set.include?(trimmed_status)
          reason = trimmed_status.empty? ? "status_unknown" : "status_excluded"
          return build_row_attrs(
            row_number: row_number,
            outcome: "excluded",
            reason_code: reason,
            display_name: display_name,
            email: nil,
            raw_email: raw_email,
            email_mapped: email_mapped,
            email_choice: "none",
            member_id_digest: member_digest,
            registration_number_digest: reg_digest
          )
        end
      end

      # 4. Validate email (never persist invalid raw email strings!)
      valid_email, email_error = validate_email(raw_email)

      # 5. Within-file identity / repeat / conflict resolution
      existing_member_rows = member_digest ? state[:member_rows][member_digest] : []
      existing_reg_rows = reg_digest ? state[:reg_rows][reg_digest] : []
      first_member_row = existing_member_rows.first
      first_reg_row = existing_reg_rows.first

      conflict_ref = detect_alias_conflict(
        row_number: row_number,
        member_digest: member_digest,
        reg_digest: reg_digest,
        existing_member_rows: existing_member_rows,
        existing_reg_rows: existing_reg_rows,
        state: state
      )

      if conflict_ref
        row = build_row_attrs(
          row_number: row_number,
          outcome: "review",
          reason_code: "conflicting_aliases",
          display_name: display_name,
          email: valid_email,
          raw_email: raw_email,
          email_mapped: email_mapped,
          email_choice: valid_email ? "use_email" : "needs_resolution",
          member_id_digest: member_digest,
          registration_number_digest: reg_digest,
          duplicate_of_row_number: conflict_ref
        )
        # Never attach an unseen conflicting identifier to an earlier row;
        # record the row only under its own digests so later collisions are caught too.
        state[:member_rows][member_digest] << row if member_digest
        state[:reg_rows][reg_digest] << row if reg_digest
        return row
      end

      if first_member_row
        owner_row_number = canonical_owner_row_number(first_member_row)
        row = build_row_attrs(
          row_number: row_number,
          outcome: "repeated",
          reason_code: "duplicate_member_id",
          display_name: display_name,
          email: valid_email,
          raw_email: raw_email,
          email_mapped: email_mapped,
          email_choice: "none",
          member_id_digest: member_digest,
          registration_number_digest: reg_digest,
          duplicate_of_row_number: owner_row_number
        )
        state[:member_rows][member_digest] << row
        state[:reg_rows][reg_digest] << row if reg_digest
        return row
      end

      if first_reg_row
        owner_row_number = canonical_owner_row_number(first_reg_row)
        row = build_row_attrs(
          row_number: row_number,
          outcome: "repeated",
          reason_code: "duplicate_registration_number",
          display_name: display_name,
          email: valid_email,
          raw_email: raw_email,
          email_mapped: email_mapped,
          email_choice: "none",
          member_id_digest: member_digest,
          registration_number_digest: reg_digest,
          duplicate_of_row_number: owner_row_number
        )
        state[:reg_rows][reg_digest] << row
        state[:member_rows][member_digest] << row if member_digest
        return row
      end

      # Check name + email review clue (never auto-merged; two people can share name/contact)
      if valid_email
        name_email_key = "#{display_name.unicode_normalize(:nfc).downcase}\u0000#{valid_email}"
        if (clue_row = state[:seen_name_email_keys][name_email_key])
          row = build_row_attrs(
            row_number: row_number,
            outcome: "review",
            reason_code: "possible_duplicate_name_email",
            display_name: display_name,
            email: valid_email,
            raw_email: raw_email,
            email_mapped: email_mapped,
            email_choice: "use_email",
            member_id_digest: member_digest,
            registration_number_digest: reg_digest,
            duplicate_of_row_number: clue_row
          )
          state[:member_rows][member_digest] << row if member_digest
          state[:reg_rows][reg_digest] << row if reg_digest
          return row
        end
        state[:seen_name_email_keys][name_email_key] = row_number
      end

      # 6. Missing or invalid email stays in review until fresh CSV or explicit issue_without_email
      row = if email_error
        build_row_attrs(
          row_number: row_number,
          outcome: "review",
          reason_code: email_error,
          display_name: display_name,
          email: nil,
          raw_email: raw_email,
          email_mapped: email_mapped,
          email_choice: "needs_resolution",
          member_id_digest: member_digest,
          registration_number_digest: reg_digest
        )
      else
        # 7. Ready row
        build_row_attrs(
          row_number: row_number,
          outcome: "ready",
          reason_code: nil,
          display_name: display_name,
          email: valid_email,
          raw_email: raw_email,
          email_mapped: email_mapped,
          email_choice: "use_email",
          member_id_digest: member_digest,
          registration_number_digest: reg_digest
        )
      end

      state[:member_rows][member_digest] << row if member_digest
      state[:reg_rows][reg_digest] << row if reg_digest
      row
    end

    def detect_alias_conflict(row_number:, member_digest:, reg_digest:, existing_member_rows:, existing_reg_rows:, state:)
      first_member_row = existing_member_rows.first
      first_reg_row = existing_reg_rows.first

      # 1. Digest already marked conflicted by an earlier material conflict
      member_conflicted = member_digest && state[:conflicted_member_digests].include?(member_digest)
      reg_conflicted = reg_digest && state[:conflicted_reg_digests].include?(reg_digest)
      if member_conflicted || reg_conflicted
        hold_alias_group!(member_digest, reg_digest, state: state, conflict_row_number: row_number)
        return first_member_row&.fetch(:row_number) || first_reg_row&.fetch(:row_number) || row_number
      end

      # 2. Split owner collision: Member ID and Registration Number belong to different owners
      if first_member_row && first_reg_row &&
          canonical_owner_row_number(first_member_row) != canonical_owner_row_number(first_reg_row)
        hold_alias_group!(member_digest, reg_digest, state: state, conflict_row_number: row_number)
        return first_member_row[:row_number]
      end

      # 3. Matching Member ID paired with a DIFFERENT same-source Registration Number
      if first_member_row && reg_digest.present?
        conflicting_reg_on_member = existing_member_rows.any? do |r|
          r[:registration_number_digest].present? && r[:registration_number_digest] != reg_digest
        end
        if conflicting_reg_on_member
          hold_alias_group!(member_digest, reg_digest, state: state, conflict_row_number: row_number)
          return first_member_row[:row_number]
        end
      end

      # 4. Matching Registration Number paired with a DIFFERENT Member ID
      if first_reg_row && member_digest.present?
        conflicting_member_on_reg = existing_reg_rows.any? do |r|
          r[:member_id_digest].present? && r[:member_id_digest] != member_digest
        end
        if conflicting_member_on_reg
          hold_alias_group!(member_digest, reg_digest, state: state, conflict_row_number: row_number)
          return first_reg_row[:row_number]
        end
      end

      nil
    end

    def canonical_owner_row_number(row)
      if row[:outcome] == "repeated" && row[:duplicate_of_row_number].present?
        row[:duplicate_of_row_number]
      else
        row[:row_number]
      end
    end

    def hold_alias_group!(member_digest, reg_digest, state:, conflict_row_number:)
      pending = [[:member, member_digest], [:reg, reg_digest]]
      while (alias_key = pending.pop)
        kind, digest = alias_key
        next unless digest && state.fetch(:"conflicted_#{kind}_digests").add?(digest)

        state.fetch(:"#{kind}_rows").fetch(digest, []).each do |target|
          target[:outcome] = "review"
          target[:reason_code] = "conflicting_aliases"
          target[:duplicate_of_row_number] ||= conflict_row_number
          target[:email_choice] = target[:email].present? ? "use_email" : "needs_resolution"
          pending << [:member, target[:member_id_digest]] << [:reg, target[:registration_number_digest]]
        end
      end
    end

    def extract_display_name(raw_row, parsed_mapping)
      if parsed_mapping[:name_mode] == "full"
        raw = cell_at(raw_row, parsed_mapping[:full_name_col])
        return [nil, "control_characters"] if contains_control_chars?(raw)

        name = raw.to_s.strip
        return [nil, "missing_name"] if name.empty?
        return [nil, "name_too_long"] if name.length > Config::MAX_NAME_LENGTH

        [name, nil]
      else
        raw_given = cell_at(raw_row, parsed_mapping[:given_name_col])
        raw_family = cell_at(raw_row, parsed_mapping[:family_name_col])
        return [nil, "control_characters"] if contains_control_chars?(raw_given) || contains_control_chars?(raw_family)

        given = raw_given.to_s.strip
        family = raw_family.to_s.strip
        parts = parsed_mapping[:name_order] == "family_first" ? [family, given] : [given, family]
        parts.reject!(&:empty?)
        return [nil, "missing_name"] if parts.empty?

        joined = parts.join(" ")
        return [nil, "name_too_long"] if joined.length > Config::MAX_NAME_LENGTH

        [joined, nil]
      end
    end

    def validate_email(raw_email)
      return [nil, "missing_email"] if raw_email.nil?

      trimmed = raw_email.to_s.strip
      return [nil, "missing_email"] if trimmed.empty?
      return [nil, "invalid_email"] if contains_control_chars?(trimmed)
      return [nil, "invalid_email"] if trimmed.length > Config::MAX_EMAIL_LENGTH

      downcased = trimmed.downcase
      return [nil, "invalid_email"] if downcased.end_with?(RESERVED_PLACEHOLDER_DOMAIN)
      return [nil, "invalid_email"] unless EMAIL_REGEX.match?(downcased)
      domain = downcased.split("@", 2).last
      return [nil, "invalid_email"] unless domain.split(".").all? { |label| DOMAIN_LABEL_REGEX.match?(label) }

      [downcased, nil]
    end

    def contains_control_chars?(value)
      value.present? && CONTROL_CHAR_REGEX.match?(value.to_s)
    end

    def safe_digest
      yield
    end

    def cell_at(raw_row, col_index)
      return nil if col_index.nil?

      raw_row[col_index]
    end

    def build_row_attrs(row_number:, outcome:, reason_code:, display_name:, email:, raw_email:, email_choice:,
      member_id_digest:, registration_number_digest:, email_mapped: true, duplicate_of_row_number: nil)
      contact_hold_state, contact_hold_digest = contact_hold_evidence(
        raw_email: raw_email,
        staged_email: email,
        email_mapped: email_mapped
      )
      {
        event_id: event.id,
        row_number: row_number,
        outcome: outcome,
        reason_code: reason_code,
        display_name: display_name,
        email: email,
        email_choice: email_choice,
        contact_hold_state: contact_hold_state,
        contact_hold_digest: contact_hold_digest,
        source_scope: source_scope,
        member_id_digest: member_id_digest,
        registration_number_digest: registration_number_digest,
        duplicate_of_row_number: duplicate_of_row_number
      }
    end

    def contact_hold_evidence(raw_email:, staged_email:, email_mapped:)
      return ["present", nil] if staged_email.present?
      return ["unknown", nil] unless email_mapped

      normalized_source = AliasDigest.normalize_contact_email(raw_email)
      return ["absent", nil] if normalized_source.nil?

      digest = safe_digest { AliasDigest.contact_hold_email(event_id: event.id, raw_value: normalized_source) }
      ["suppressed", digest]
    end

    def persist_preview!(parsed_mapping, staged_rows)
      counts = Hash.new(0)
      staged_rows.each { |r| counts[r[:outcome]] += 1 }

      ActiveRecord::Base.transaction do
        # Lock order per design-athlete-import.md §5: Organization (FOR NO KEY UPDATE) -> Event (FOR NO KEY UPDATE)
        locked_org = Organization.lock("FOR NO KEY UPDATE").find(organization.id)
        locked_event = Event.lock("FOR NO KEY UPDATE").find(event.id)
        unless locked_event.organization_id == locked_org.id
          raise ValidationError.new("Event does not belong to the authorized organization.", code: "tenant_mismatch")
        end

        unless OrganizationAuthorization.allowed?(user: actor, organization: locked_org, permission: :manage_attendees, event: locked_event)
          raise ValidationError.new("You do not have permission to preview roster imports for this event.", code: "forbidden")
        end

        # Evaluate effective clock and deadlines AFTER acquiring the event lock so
        # an event that ended during lock wait can never create an already-expired preview.
        now = at || Time.current
        expires_at = Config.draft_expires_at(event: locked_event, at: now)
        roster_deadline_at = Config.roster_deadline_at(event: locked_event, at: now)

        if expires_at <= now
          raise ValidationError.new(
            "This event has already ended; new participant CSV previews cannot be created after event end.",
            code: "event_ended"
          )
        end

        if roster_deadline_at < expires_at
          raise ValidationError.new(
            "Event roster retention deadline is invalid for this preview.",
            code: "invalid_deadline"
          )
        end

        preview = RosterImportPreview.create!(
          organization: locked_org,
          event: locked_event,
          created_by: actor,
          source_scope: source_scope,
          status: "previewed",
          revision: 1,
          eligible_only_confirmed: eligible_only_confirmed,
          has_status_column: parsed_mapping[:status_col].present?,
          name_mode: parsed_mapping[:name_mode],
          name_order: parsed_mapping[:name_order],
          accepted_status_count: accepted_statuses.size,
          total_rows: staged_rows.size,
          ready_count: counts["ready"],
          repeated_count: counts["repeated"],
          excluded_count: counts["excluded"],
          review_count: counts["review"],
          invalid_count: counts["invalid"],
          no_email_count: 0,
          expires_at: expires_at,
          roster_deadline_at: roster_deadline_at,
          created_at: now,
          updated_at: now
        )

        # ActiveRecord::InsertAll applies ActiveRecord::Encryption via each attribute's
        # EncryptedAttributeType automatically, so pass plaintext values once.
        records = staged_rows.map do |attrs|
          {
            roster_import_preview_id: preview.id,
            event_id: attrs[:event_id],
            row_number: attrs[:row_number],
            outcome: attrs[:outcome],
            reason_code: attrs[:reason_code],
            display_name: attrs[:display_name],
            email: attrs[:email],
            email_choice: attrs[:email_choice],
            contact_hold_state: attrs[:contact_hold_state],
            contact_hold_digest: attrs[:contact_hold_digest],
            source_scope: attrs[:source_scope],
            member_id_digest: attrs[:member_id_digest],
            registration_number_digest: attrs[:registration_number_digest],
            duplicate_of_row_number: attrs[:duplicate_of_row_number],
            created_at: now,
            updated_at: now
          }
        end

        records.each_slice(250) do |batch|
          RosterImportRow.insert_all!(batch)
        end

        AuditLogger.record!(
          action: "roster_import.preview_created",
          auditable: preview,
          actor: actor,
          organization: locked_org,
          event: locked_event,
          metadata: {
            source_scope: source_scope,
            total_rows: preview.total_rows,
            ready_count: preview.ready_count,
            repeated_count: preview.repeated_count,
            excluded_count: preview.excluded_count,
            review_count: preview.review_count,
            invalid_count: preview.invalid_count
          },
          request: request
        )

        preview
      end
    end
  end
end
