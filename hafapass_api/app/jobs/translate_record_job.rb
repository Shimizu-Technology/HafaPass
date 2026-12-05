# frozen_string_literal: true

# Translates a record's changed organizer text and merges the results into its
# `translations`, one locale at a time. Safe to run twice: only locales missing
# a current translation are requested unless forced; a locale the service
# does not return keeps its existing translation; and a result is only stored
# if the English it was made from is still the saved text (a newer edit
# queues its own job).
class TranslateRecordJob < ApplicationJob
  queue_as :low

  TRANSLATABLE_CLASSES = %w[Event TicketType].freeze

  retry_on GtTranslationService::TranslationError, wait: :polynomially_longer, attempts: 4 do |job, error|
    job.settle("failed", error)
  end
  # Declared last so it wins over retry_on: no retries while out of credit.
  rescue_from(GtTranslationService::Unavailable) { |error| settle("unavailable", error) }

  def perform(class_name, record_id, fields = nil, force = false)
    record = find_record(class_name, record_id)
    return unless record
    @requested_at = record.translation_requested_at
    return reset_pending(record, @requested_at) unless dispatch_allowed?(record)

    names = fields ? record.translatable_field_names & Array(fields).map(&:to_s) : record.translatable_field_names
    sources = names.index_with { |field| record[field].to_s }
    results = request_translations(record, sources, force)

    store(record, sources, results, @requested_at) if results
  rescue ActiveRecord::RecordNotFound
    # The record or its parent was removed while the job was running.
    nil
  end

  # Final outcome after retries ran out (or the service is unavailable). A
  # translation another job already completed is never overwritten.
  def settle(status, error)
    record = find_record(arguments[0], arguments[1])
    Rails.logger.warn("[TranslateRecordJob] #{arguments[0]}##{arguments[1]} #{status}: #{error.message}")
    return unless record

    record.with_lock do
      next unless record.translation_status == "pending" && !record.translation_complete?
      next if record.translation_requested_at != @requested_at

      record.update_column(:translation_status, status)
    end
  end

  private

  def find_record(class_name, record_id)
    return unless TRANSLATABLE_CLASSES.include?(class_name)

    class_name.constantize.find_by(id: record_id)
  end

  def dispatch_allowed?(record)
    GtTranslationService.enabled? && record.machine_translation_dispatch_allowed?
  end

  def reset_pending(record, requested_at)
    record.with_lock { clear_pending(record, requested_at) }
  end

  def clear_pending(record, requested_at)
    return unless record.translation_status == "pending" && record.translation_requested_at == requested_at

    record.update_column(:translation_status, "untranslated")
  end

  # A newer edit owns the fields it changed. Untouched fields remain tied
  # to the initial English and can finish even when another field changes.
  def request_translations(record, sources, force)
    service = GtTranslationService.new
    AppLocale.machine_translation_targets(record.machine_translation_event_id).each_with_object({}) do |locale, results|
      allowed = record.class.uncached do
        record.reload
        dispatch_allowed?(record)
      end
      unless allowed
        reset_pending(record, @requested_at)
        return
      end

      fresh_sources = sources.keys.index_with { |field| record[field].to_s }
      next unless AppLocale.machine_translation_targets(record.machine_translation_event_id).include?(locale)

      needed = fresh_sources.select do |field, text|
        text == sources[field] && text.present? && !GtTranslationService.contact_details?(text) &&
          (force || !record.machine_translation_current?(field, text, locales: locale))
      end
      next if needed.empty?

      service.translate(needed, context: record.translation_context, locales: [locale]).each do |field, translated|
        (results[field] ||= {}).merge!(translated) if needed.key?(field)
      end
    end
  end

  def store(record, sources, results, requested_at)
    record.with_lock do
      unless dispatch_allowed?(record) && AppLocale.machine_translation_targets(record.machine_translation_event_id).any?
        clear_pending(record, requested_at)
        next
      end

      merged = record.translations.is_a?(Hash) ? record.translations.deep_dup : {}
      superseded = false
      sources.each do |field, source|
        current = record[field].to_s
        if current != source
          superseded = true
        elsif current.blank?
          merged.delete(field)
        elsif GtTranslationService.contact_details?(current)
          merged[field] = { Translatable::DIGEST_KEY => Translatable.digest(current), Translatable::WITHHELD_KEY => true }
        else
          digest = Translatable.digest(current)
          kept = merged[field].is_a?(Hash) && merged[field][Translatable::DIGEST_KEY] == digest &&
            !record.machine_translation_withheld?(field, merged) ? merged[field] : {}
          merged[field] = kept.merge(results.fetch(field, {})).merge(Translatable::DIGEST_KEY => digest)
        end
      end

      status = if record.translation_status == "pending" && record.translation_requested_at != requested_at
        record.translation_status
      else
        completion_status(record, sources, merged, superseded)
      end
      translations_changed = merged != record.translations
      record.update_columns(translations: merged, translation_status: status)
      PublicEventCache.bump_after_commit! if translations_changed
    end
  end

  def completion_status(record, sources, merged, superseded)
    return "translated" if record.translation_complete?(merged)

    resolved = record.translatable_field_names.select do |field|
      record[field].blank? || record.machine_translation_withheld?(field, merged) ||
        record.machine_translation_current?(field, record[field], merged)
    end
    return "withheld" if resolved.size == record.translatable_field_names.size
    return "untranslated" if superseded || (sources.keys - resolved).empty?

    "failed"
  end
end
