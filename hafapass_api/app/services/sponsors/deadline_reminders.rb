# frozen_string_literal: true

module Sponsors
  # The 24-hour package deadline reminder for a sponsor contact. It supports the
  # organizer-run package slice and never carries a claim link or token.
  module DeadlineReminders
    ENV_FLAG = "HAFAPASS_SPONSOR_DEADLINE_REMINDERS_ENABLED"
    TEMPLATE = "sponsor_deadline_reminder"
    AUDIT_ACTION = "sponsor_package.deadline_reminder_queued"
    WINDOW = 24.hours

    module_function

    # Off unless the exact string "true" is set, in every environment.
    def enabled?(env: ENV)
      env[ENV_FLAG] == "true"
    end

    def due(at: Time.current)
      SponsorPackage.open.where(reminder_24h_sent_at: nil)
        .where("sponsor_packages.claim_deadline_at > ? AND sponsor_packages.claim_deadline_at <= ?", at, at + WINDOW)
        .where("sponsor_packages.created_at <= sponsor_packages.claim_deadline_at - interval '24 hours'")
        .joins(:sponsor).where.not(sponsors: { contact_email: nil }).where(sponsors: { retention_anonymized_at: nil })
        .order(:claim_deadline_at, :id)
    end

    # One reminder per package deadline. Extending the deadline clears the stamp,
    # so the new deadline gets its own key and at most one reminder.
    def idempotency_key(package, deadline: package.claim_deadline_at)
      "sponsor-deadline-reminder/#{package.id}/#{deadline_value(deadline)}"
    end

    def deadline_value(deadline)
      deadline.utc.iso8601(6)
    end

    def contact_email(sponsor)
      return nil if sponsor.nil? || sponsor.retention_anonymized_at.present?

      email = sponsor.contact_email.to_s.strip.downcase.presence
      email unless email.nil? || MessageDelivery.placeholder_email?(email)
    end

    # Standalone packages use their event. A series package uses its earliest
    # linked selling event, breaking ties by event ID. Undated events sort last.
    def reminder_event(package, events)
      return events.find { |event| event.id == package.event_id } if package.event_id

      line_event_ids = package.lines.map(&:event_id)
      events.select { |event| line_event_ids.include?(event.id) }
        .min_by { |event| [event.starts_at ? 0 : 1, event.starts_at || Time.at(0), event.id] }
    end

    def skip_reason(package, at:)
      return :not_open unless package.open?
      return :already_sent if package.reminder_24h_sent_at.present?
      return :deadline_passed if package.claim_deadline_at <= at
      return :not_due if package.claim_deadline_at > at + WINDOW
      return :recently_created if package.created_at > package.claim_deadline_at - WINDOW
      return :missing_contact if contact_email(package.sponsor).nil?

      nil
    end

    # Journals the stamp, delivery and audit in one transaction under
    # organization FOR KEY SHARE → selling events by ID FOR KEY SHARE → package
    # FOR NO KEY UPDATE. The caller enqueues the delivery after commit.
    def journal!(package_id, at: Time.current)
      Passes::Locking.with_lock_retry do
        SponsorPackage.transaction do
          package = SponsorPackage.find(package_id)
          package.organization.lock!("FOR KEY SHARE")
          event_ids = selling_event_ids(package)
          events = Event.where(id: event_ids).order(:id).lock("FOR KEY SHARE").to_a
          package.lock!("FOR NO KEY UPDATE")
          if selling_event_ids(package) != event_ids
            raise Passes::Locking::LockSetChanged, "Sponsor package events changed while acquiring locks"
          end

          reason = skip_reason(package, at: at)
          next [reason, nil] if reason

          event = reminder_event(package, events)
          next [:no_selling_event, nil] unless event

          delivery = EmailService.journal_sponsor_deadline_reminder(package, event: event,
            recipient: contact_email(package.sponsor), key: idempotency_key(package))
          package.update!(reminder_24h_sent_at: at)
          # A lost stamp reuses the journaled delivery, which already has its audit.
          if delivery.previously_new_record?
            AuditLogger.record!(action: AUDIT_ACTION, auditable: package, event: event, source: "system",
              after_data: { claim_deadline_at: package.claim_deadline_at },
              metadata: { message_delivery_id: delivery.id, event_id: event.id })
          end
          [:journaled, delivery]
        end
      end
    end

    def selling_event_ids(package)
      ids = package.event_id ? [package.event_id] : package.lines.reorder(:event_id).distinct.pluck(:event_id)
      ids.uniq.sort
    end

    # MessageDeliveryJob calls this before preparation and before every dispatch
    # or retry. A queued reminder is cancelled once it no longer matches the
    # package, including when the switch is turned off.
    def delivery_gate(delivery)
      reason = delivery_ineligibility_reason(delivery)
      reason ? { allowed: false, status: :cancelled, reason: reason } : true
    end

    def delivery_ineligibility_reason(delivery, at: Time.current)
      return "Sponsor deadline reminders are disabled" unless enabled?

      package = SponsorPackage.find_by(id: delivery.sponsor_package_id)
      return "Sponsor package no longer exists" unless package
      return "Sponsor package is no longer open" unless package.open?
      return "Sponsor package deadline has passed" if package.claim_deadline_at <= at
      if delivery.metadata["claim_deadline_at"] != deadline_value(package.claim_deadline_at)
        return "Sponsor package deadline changed"
      end
      return "Sponsor contact email changed" if contact_email(package.sponsor) != delivery.recipient

      nil
    end
  end
end
