# frozen_string_literal: true

module RosterImports
  # Consistent legal-hold check for roster staging discard, retention purge,
  # and verified individual staged erasure. Callers must hold
  # LegalHold.with_retention_lock(organization_id:) before invoking.
  module LegalHoldGuard
    DIGEST_HEX_REGEX = /\A[0-9a-f]{64}\z/

    module_function

    def event_scope_held?(organization: nil, event: nil, organization_id: nil, event_id: nil)
      org_id = organization&.id || organization_id
      ev_id = event&.id || event_id

      relation = LegalHold.none
      relation = relation.or(LegalHold.active.where(scope_type: "organization", scope_value: org_id.to_s)) if org_id.present?
      relation = relation.or(LegalHold.active.where(scope_type: "event", scope_value: ev_id.to_s)) if ev_id.present?
      relation.exists?
    end

    def subject_scope_held?(organization: nil, event: nil, organization_id: nil, event_id: nil,
      user_id: nil, order_id: nil, emails: [], rows: [])
      return true if event_scope_held?(
        organization: organization,
        event: event,
        organization_id: organization_id,
        event_id: event_id
      )

      normalized_emails = Array(emails).filter_map { |value| AliasDigest.normalize_contact_email(value) }.uniq
      relation = LegalHold.none
      relation = relation.or(LegalHold.active.where(scope_type: "user", scope_value: user_id.to_s)) if user_id.present?
      relation = relation.or(LegalHold.active.where(scope_type: "order", scope_value: order_id.to_s)) if order_id.present?
      if normalized_emails.any?
        relation = relation.or(LegalHold.active.where(scope_type: "buyer_email", scope_value: normalized_emails))
      end

      relation.exists? || rows_email_held?(rows, active_buyer_email_holds)
    end

    def active_buyer_email_holds
      LegalHold.active.where(scope_type: "buyer_email")
        .pluck(:scope_value)
        .filter_map { |value| AliasDigest.normalize_contact_email(value) }
        .to_set
    end

    def preview_email_held?(preview, held_emails = nil)
      rows = preview.rows.select(:id, :event_id, :email, :contact_hold_state, :contact_hold_digest).find_each
      rows_email_held?(rows, held_emails || active_buyer_email_holds)
    end

    def rows_email_held?(rows, email_set)
      return false if email_set.empty?

      digests_by_event = {}

      rows.each do |row|
        email = AliasDigest.normalize_contact_email(row.email)
        if email.present?
          return true if email_set.include?(email)

          next
        end

        case row.contact_hold_state
        when "absent"
          next
        when "suppressed"
          digest = row.contact_hold_digest
          return true if digest.blank? || !DIGEST_HEX_REGEX.match?(digest)

          event_digests = digests_by_event[row.event_id] ||= held_email_digests(event_id: row.event_id, email_set: email_set)
          return true if event_digests.include?(digest)
        else
          # Historical/unknown contact history (or inconsistent present row with
          # missing email): fail closed while any active buyer_email hold exists.
          return true
        end
      end

      false
    end

    def held_email_digests(event_id:, email_set:)
      email_set.each_with_object(Set.new) do |email, set|
        digest = AliasDigest.contact_hold_email(event_id: event_id, raw_value: email)
        set << digest if digest
      end
    end

    def preview_held?(organization:, event:, preview:, held_emails: nil)
      event_scope_held?(organization: organization, event: event) ||
        preview_email_held?(preview, held_emails)
    end
  end
end
