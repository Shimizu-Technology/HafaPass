# frozen_string_literal: true

module RosterImports
  # Resolves canonical event-scoped participants from official HMAC alias digests
  # (cross-source Member ID and source-scoped Gi / No-Gi Registration Number)
  # without ever merging distinct people who happen to share a name or email.
  module ParticipantMatcher
    Match = Data.define(:state, :participant, :reason_code)

    module_function

    def match(event_id:, source_scope:, member_id_digest:, registration_number_digest:)
      member_alias = if member_id_digest.present?
        RosterParticipantAlias.active_aliases.find_by(
          event_id: event_id,
          alias_kind: "member_id",
          alias_digest: member_id_digest
        )
      end

      reg_alias = if registration_number_digest.present? && RosterImportPreview::SOURCE_SCOPES.include?(source_scope.to_s)
        RosterParticipantAlias.active_aliases.find_by(
          event_id: event_id,
          alias_kind: "registration_number",
          source_scope: source_scope.to_s,
          alias_digest: registration_number_digest
        )
      end

      if member_alias && reg_alias && member_alias.roster_participant_id != reg_alias.roster_participant_id
        return Match.new(state: :conflict, participant: nil, reason_code: "conflicting_aliases")
      end

      participant_id = member_alias&.roster_participant_id || reg_alias&.roster_participant_id
      return Match.new(state: :none, participant: nil, reason_code: nil) unless participant_id

      participant = RosterParticipant.find(participant_id)

      # Verify partner slot does not conflict with an existing different official alias on this participant.
      if member_id_digest.present? && member_alias.nil?
        existing_member = participant.aliases.active_aliases.find_by(alias_kind: "member_id")
        if existing_member && existing_member.alias_digest != member_id_digest
          return Match.new(state: :conflict, participant: nil, reason_code: "conflicting_aliases")
        end
      end

      if registration_number_digest.present? && reg_alias.nil? && RosterImportPreview::SOURCE_SCOPES.include?(source_scope.to_s)
        existing_reg = participant.aliases.active_aliases.find_by(
          alias_kind: "registration_number",
          source_scope: source_scope.to_s
        )
        if existing_reg && existing_reg.alias_digest != registration_number_digest
          return Match.new(state: :conflict, participant: nil, reason_code: "conflicting_aliases")
        end
      end

      Match.new(state: :matched, participant: participant, reason_code: nil)
    end

    # Batch lookup for PreviewBuilder (under the Event lock) to classify rows
    # against already-committed participants without N+1 queries.
    def preload_index(event_id:)
      aliases = RosterParticipantAlias.active_aliases.where(event_id: event_id)
        .pluck(:roster_participant_id, :alias_kind, :source_scope, :alias_digest)

      participant_ids = aliases.map(&:first).uniq
      participants_by_id = if participant_ids.empty?
        {}
      else
        RosterParticipant.where(id: participant_ids).pluck(:id, :issuance_status).to_h
      end

      by_member = {}
      by_reg = {}
      member_by_participant = {}
      reg_by_participant = {}

      aliases.each do |participant_id, kind, scope, digest|
        if kind == "member_id"
          by_member[digest] = participant_id
          member_by_participant[participant_id] = digest
        else
          by_reg[[scope, digest]] = participant_id
          reg_by_participant[[participant_id, scope]] = digest
        end
      end

      {
        participants_by_id: participants_by_id,
        by_member: by_member,
        by_reg: by_reg,
        member_by_participant: member_by_participant,
        reg_by_participant: reg_by_participant
      }
    end

    def match_from_index(index, source_scope:, member_id_digest:, registration_number_digest:)
      member_pid = member_id_digest.present? ? index[:by_member][member_id_digest] : nil
      reg_pid = registration_number_digest.present? ? index[:by_reg][[source_scope.to_s, registration_number_digest]] : nil

      if member_pid && reg_pid && member_pid != reg_pid
        return { state: :conflict, participant_id: nil, issuance_status: nil }
      end

      pid = member_pid || reg_pid
      return { state: :none, participant_id: nil, issuance_status: nil } unless pid

      if member_id_digest.present? && member_pid.nil?
        existing_member = index[:member_by_participant][pid]
        if existing_member && existing_member != member_id_digest
          return { state: :conflict, participant_id: nil, issuance_status: nil }
        end
      end

      if registration_number_digest.present? && reg_pid.nil?
        existing_reg = index[:reg_by_participant][[pid, source_scope.to_s]]
        if existing_reg && existing_reg != registration_number_digest
          return { state: :conflict, participant_id: nil, issuance_status: nil }
        end
      end

      { state: :matched, participant_id: pid, issuance_status: index[:participants_by_id][pid] }
    end

    def attach_aliases!(participant:, organization:, event:, source_scope:, member_id_digest:,
      registration_number_digest:, member_id_value: nil, registration_number_value: nil)
      archive_updates = {}

      if member_id_digest.present?
        existing_member = participant.aliases.active_aliases.find_by(alias_kind: "member_id")
        if existing_member.nil?
          RosterParticipantAlias.create!(
            organization: organization,
            event: event,
            roster_participant: participant,
            alias_kind: "member_id",
            source_scope: nil,
            alias_digest: member_id_digest,
            active: true
          )
        end
        if member_id_value.present? && participant.asjjf_member_id.blank?
          archive_updates[:asjjf_member_id] = member_id_value
        end
      end

      if registration_number_digest.present? && RosterImportPreview::SOURCE_SCOPES.include?(source_scope.to_s)
        scope_str = source_scope.to_s
        existing_reg = participant.aliases.active_aliases.find_by(
          alias_kind: "registration_number",
          source_scope: scope_str
        )
        if existing_reg.nil?
          RosterParticipantAlias.create!(
            organization: organization,
            event: event,
            roster_participant: participant,
            alias_kind: "registration_number",
            source_scope: scope_str,
            alias_digest: registration_number_digest,
            active: true
          )
        end
        if registration_number_value.present?
          field = scope_str == "gi" ? :asjjf_gi_registration_number : :asjjf_no_gi_registration_number
          archive_updates[field] = registration_number_value if participant.public_send(field).blank?
        end
      end

      participant.update!(archive_updates) if archive_updates.any?
    end
  end
end
