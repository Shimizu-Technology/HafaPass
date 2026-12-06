# frozen_string_literal: true

module RosterImports
  # Consistent legal-hold check for roster staging discard, retention purge,
  # and verified individual staged erasure. Callers must hold
  # LegalHold.with_retention_lock(organization_id:) before invoking.
  module LegalHoldGuard
    module_function

    def event_scope_held?(organization:, event:)
      LegalHold.active.where(scope_type: "organization", scope_value: organization.id.to_s)
        .or(LegalHold.active.where(scope_type: "event", scope_value: event.id.to_s))
        .exists?
    end

    def subject_scope_held?(organization:, event:, user_id: nil, order_id: nil, emails: [], rows: [])
      return true if event_scope_held?(organization: organization, event: event)

      normalized_emails = Array(emails).filter_map { |value| value.to_s.strip.downcase.presence }.uniq
      relation = LegalHold.none
      relation = relation.or(LegalHold.active.where(scope_type: "user", scope_value: user_id.to_s)) if user_id.present?
      relation = relation.or(LegalHold.active.where(scope_type: "order", scope_value: order_id.to_s)) if order_id.present?
      if normalized_emails.any?
        relation = relation.or(LegalHold.active.where(scope_type: "buyer_email", scope_value: normalized_emails))
      end

      relation.exists? || rows_email_held?(rows, active_buyer_email_holds)
    end

    def active_buyer_email_holds
      LegalHold.active.where(scope_type: "buyer_email").pluck(:scope_value).to_set
    end

    def preview_email_held?(preview, held_emails = nil)
      rows_email_held?(preview.rows.select(:id, :email).find_each, held_emails || active_buyer_email_holds)
    end

    def rows_email_held?(rows, email_set)
      return false if email_set.empty?

      # A filtered, unmapped or invalid contact was never retained. An email
      # hold cannot be ruled out for that row from the staged data.
      rows.each do |row|
        email = row.email.to_s.strip.downcase
        return true if email.empty? || email_set.include?(email)
      end

      false
    end

    def preview_held?(organization:, event:, preview:, held_emails: nil)
      event_scope_held?(organization: organization, event: event) ||
        preview_email_held?(preview, held_emails)
    end
  end
end
