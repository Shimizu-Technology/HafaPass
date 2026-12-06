# frozen_string_literal: true

module OrganizerFees
  # Records an event's organizer fee agreement. Saving keeps it a draft that
  # charges nothing; the written organizer assent, the approved terms revision,
  # the covered sales period and the agreed assisted days are recorded on the
  # draft. Activation is a separate, audited step that records the activation
  # approval and freezes the agreement for good.
  #
  # Assent is bound to the terms it was given for: a save that changes a term
  # without new assent evidence clears the recorded assent, so activation
  # needs fresh assent. The evidence is the assent reference: a term change
  # keeps assent only with a new reference in the same save, and a new assent
  # time alone is refused rather than left pointing at the earlier
  # reference. Every audit entry records the reference and who recorded it,
  # so a replaced or cleared reference stays on record. Activation names the
  # draft revision the approver reviewed and is refused if the draft changed
  # since, and it rechecks the assisted days against the event's dates as
  # they are now.
  #
  # Locks (docs/LOCKING.md, "Organizer fees"): organization FOR NO KEY UPDATE
  # → event FOR NO KEY UPDATE → agreement, like the other payout paths.
  class AgreementManager
    class AgreementError < StandardError; end

    MIN_REFERENCE_LENGTH = 10
    EDITABLE = %i[cash_ticket_fee_cents assisted_day_rate_cents assisted_days invoice_due_days terms_revision
      covered_sales_starts_at covered_sales_ends_at organizer_assent_at organizer_assent_reference].freeze
    ASSENT = %w[organizer_assent_at organizer_assent_reference].freeze

    def self.save_draft!(**)
      new(**).save_draft!
    end

    def self.activate!(**)
      new(**).activate!
    end

    def initialize(event:, actor:, attributes: {}, approval_reference: nil, reviewed_revision: nil, request: nil)
      @event = event
      @actor = actor
      @attributes = attributes.to_h.symbolize_keys.slice(*EDITABLE)
      @approval_reference = approval_reference.to_s.strip.presence
      @reviewed_revision = reviewed_revision.to_s.strip.presence
      @request = request
    end

    def save_draft!
      authorize!
      with_locks do |agreement|
        raise AgreementError, "This agreement is active and can no longer be changed" if agreement&.status_active?

        agreement ||= event.build_organizer_fee_agreement(organization: event.organization, created_by_user: actor)
        before = snapshot(agreement)
        agreement.assign_attributes(normalized_attributes)
        assent_cleared = false
        terms_changed = (agreement.changed & OrganizerFeeAgreement::TERMS).any?
        new_reference = agreement.organizer_assent_reference_changed?
        if terms_changed && !new_reference && agreement.organizer_assent_reference.present? &&
            agreement.organizer_assent_at_changed?
          raise AgreementError, "The terms changed: record the organizer's assent reference for the new terms " \
            "with its time, or clear the assent"
        end
        if (agreement.changed & ASSENT).any?
          agreement.assent_recorded_by_user_id = actor.id
        elsif terms_changed && agreement.organizer_assent_at_was.present?
          agreement.assign_attributes(organizer_assent_at: nil, organizer_assent_reference: nil,
            assent_recorded_by_user_id: nil)
          assent_cleared = true
        end
        validate_assisted_days!(agreement)
        agreement.save!
        audit!("organizer_fees.agreement_saved", agreement, before: before, metadata: { assent_cleared: assent_cleared })
        agreement
      end
    rescue ActiveRecord::RecordInvalid => e
      raise AgreementError, e.record.errors.full_messages.to_sentence
    end

    def activate!
      authorize!
      if approval_reference.to_s.length < MIN_REFERENCE_LENGTH
        raise AgreementError, "Record where the activation approval was given (at least #{MIN_REFERENCE_LENGTH} characters)"
      end
      raise AgreementError, BackupWithholding::TIN_WARNING unless BackupWithholding.safe_text?(approval_reference)

      with_locks do |agreement|
        raise AgreementError, "Save the organizer fee agreement before activating it" unless agreement
        raise AgreementError, "This agreement is already active" if agreement.status_active?
        if reviewed_revision && reviewed_revision != agreement.revision
          raise AgreementError, "The draft changed after you reviewed it; reload and review it before activating"
        end

        missing = missing_for_activation(agreement)
        raise AgreementError, "Record #{missing.to_sentence} before activating" if missing.any?

        validate_assisted_days!(agreement)

        before = snapshot(agreement)
        agreement.update!(status: :active, activation_approved_at: Time.current,
          activation_approval_reference: approval_reference, activation_approved_by_user: actor)
        audit!("organizer_fees.agreement_activated", agreement, before: before)
        agreement
      end
    rescue ActiveRecord::RecordInvalid => e
      raise AgreementError, e.record.errors.full_messages.to_sentence
    end

    private

    attr_reader :event, :actor, :attributes, :approval_reference, :reviewed_revision, :request

    def authorize!
      raise AgreementError, "Administrator access is required" unless actor&.persisted? && actor.admin?
    end

    def with_locks
      OrganizerFeeAgreement.transaction do
        event.organization.lock!("FOR NO KEY UPDATE")
        event.lock!("FOR NO KEY UPDATE")
        agreement = OrganizerFeeAgreement.lock.find_by(event_id: event.id)
        if agreement && agreement.organization_id != event.organization_id
          raise AgreementError, "This agreement belongs to another organization"
        end

        yield agreement
      end
    end

    def missing_for_activation(agreement)
      missing = []
      missing << "the approved terms revision" if agreement.terms_revision.blank?
      if agreement.covered_sales_starts_at.blank? || agreement.covered_sales_ends_at.blank?
        missing << "the covered sales period"
      end
      if agreement.organizer_assent_at.blank? || agreement.organizer_assent_reference.to_s.strip.length < MIN_REFERENCE_LENGTH
        missing << "the organizer's written assent"
      end
      missing
    end

    def normalized_attributes
      attributes.each_with_object({}) do |(key, value), result|
        result[key] = case key
        when :assisted_days then parse_dates(value)
        when :covered_sales_starts_at, :covered_sales_ends_at, :organizer_assent_at then parse_time(key, value)
        when :terms_revision, :organizer_assent_reference then text(key, value)
        else whole_number(key, value)
        end
      end
    end

    def parse_dates(value)
      Array(value).compact_blank.map do |date|
        Date.iso8601(date.to_s)
      rescue Date::Error
        raise AgreementError, "Assisted days must be dates like 2027-01-30"
      end.uniq.sort
    end

    def parse_time(key, value)
      return nil if value.blank?

      EventTimeParser.call(value.to_s, timezone: event.event_time_zone.tzinfo.name)
    rescue EventTimeParser::ParseError
      raise AgreementError, "#{key.to_s.humanize} must be a date and time"
    end

    def text(key, value)
      text = value.to_s.strip.presence
      raise AgreementError, BackupWithholding::TIN_WARNING unless BackupWithholding.safe_text?(text)
      raise AgreementError, "#{key.to_s.humanize} is too long" if text.to_s.length > 1_000

      text
    end

    def whole_number(key, value)
      raise AgreementError, "#{key.to_s.humanize} must be whole cents" unless value.to_s.strip.match?(/\A\d+\z/)

      value.to_i
    end

    # Agreed days are event days in the event's own time zone.
    def validate_assisted_days!(agreement)
      dates = agreement.assisted_dates
      return if dates.empty?

      zone = event.event_time_zone
      first = event.starts_at&.in_time_zone(zone)&.to_date
      last = (event.effective_ends_at || event.starts_at)&.in_time_zone(zone)&.to_date
      return if first && last && dates.all? { |date| date.between?(first, last) }

      raise AgreementError, "Assisted days must fall on the event's own dates (#{[first, last].compact.uniq.map(&:iso8601).join(" to ")}, #{zone.tzinfo.name})"
    end

    def snapshot(agreement)
      agreement.attributes.slice("status", "cash_ticket_fee_cents", "assisted_day_rate_cents", "invoice_due_days",
        "terms_revision", "covered_sales_starts_at", "covered_sales_ends_at", "organizer_assent_at",
        "organizer_assent_reference", "assent_recorded_by_user_id")
        .merge("assisted_days" => agreement.assisted_dates.map(&:iso8601))
    end

    def audit!(action, agreement, before:, metadata: {})
      AuditLogger.record!(action: action, auditable: agreement, actor: actor, organization: event.organization,
        event: event, before_data: before, after_data: snapshot(agreement),
        metadata: metadata.merge(agreement_id: agreement.id, revision: agreement.revision), request: request)
    end
  end
end
