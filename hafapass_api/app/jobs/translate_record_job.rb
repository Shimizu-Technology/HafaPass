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

  def perform(class_name, record_id, fields = nil, force = false, requested_at = nil, source_digests = nil)
    record = find_record(class_name, record_id)
    return unless record

    names = fields ? record.translatable_field_names & Array(fields).map(&:to_s) : record.translatable_field_names
    unless source_digests
      # Jobs queued before the dispatch snapshot was added keep their first
      # attempt's ownership and field digests when Active Job serializes a retry.
      return if enqueued_at && record.translation_requested_at && record.translation_requested_at > enqueued_at

      requested_at ||= record.translation_requested_at
      source_digests = names.index_with { |field| Translatable.digest(record[field]) }
      self.arguments = [class_name, record_id, fields, force, requested_at, source_digests]
    end

    return reset_pending(record, requested_at) unless dispatch_allowed?(record)

    sources = names.select { |field| source_digests[field] == Translatable.digest(record[field]) }
      .index_with { |field| record[field].to_s }
    results = request_translations(record, sources, force, requested_at)
    store(record, sources, results, requested_at) if results
  rescue ActiveRecord::RecordNotFound
    # The record or its parent was removed while the job was running.
    nil
  end

  def settle(status, error)
    class_name, record_id, _, _, requested_at, source_digests = arguments
    record = find_record(class_name, record_id)
    Rails.logger.warn("[TranslateRecordJob] #{class_name}##{record_id} #{status}: #{error.message}")
    return unless record && source_digests

    record.with_lock do
      next unless record.translation_status == "pending" && record.translation_requested_at == requested_at

      unless dispatch_allowed?(record)
        clear_pending(record, requested_at)
        next
      end

      current_fields = record.translatable_field_names.select do |field|
        source_digests[field] == Translatable.digest(record[field])
      end
      record.update_column(:translation_status, completion_status(record, current_fields, record.translations, status))
    end
  rescue ActiveRecord::RecordNotFound
    nil
  end

  private

  def find_record(class_name, record_id)
    return unless TRANSLATABLE_CLASSES.include?(class_name)

    class_name.constantize.find_by(id: record_id)
  end

  def dispatch_allowed?(record)
    GtTranslationService.enabled? && record.machine_translation_dispatch_allowed? &&
      AppLocale.machine_translation_targets(record.machine_translation_event_id).any?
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
  def request_translations(record, sources, force, requested_at)
    service = GtTranslationService.new
    AppLocale.machine_translation_targets(record.machine_translation_event_id).each_with_object({}) do |locale, results|
      allowed = record.class.uncached do
        record.reload
        dispatch_allowed?(record)
      end
      unless allowed
        reset_pending(record, requested_at)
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
      unless dispatch_allowed?(record)
        clear_pending(record, requested_at)
        next
      end

      previous_translations = record.translations
      merged = previous_translations.is_a?(Hash) ? previous_translations.deep_dup : {}
      current_fields = []
      sources.each do |field, source|
        current = record[field].to_s
        next if current != source

        current_fields << field
        if current.blank?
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

      attributes = { translations: merged }
      if record.translation_requested_at == requested_at
        attributes[:translation_status] = completion_status(record, current_fields, merged)
      elsif record.translation_status != "pending" && record.translation_complete?(merged)
        attributes[:translation_status] = "translated"
      end
      translations_changed = merged != previous_translations
      changed_wallet_locales = translations_changed ? wallet_title_change_locales(record, previous_translations, merged) : []
      record.update_columns(attributes)
      PublicEventCache.bump_after_commit! if translations_changed
      if changed_wallet_locales.any?
        ActiveRecord.after_all_transactions_commit do
          Wallet::PassSync.event_changed(record, locales: changed_wallet_locales)
        end
      end
    end
  end

  def wallet_title_change_locales(record, previous_translations, new_translations)
    return [] unless record.is_a?(Event)

    record.wallet_localized_title_change_locales_for(
      previous_translations: previous_translations,
      new_translations: new_translations
    )
  end

  def completion_status(record, current_fields, merged, failure_status = "failed")
    return "translated" if record.translation_complete?(merged)

    resolved = record.translatable_field_names.select do |field|
      record[field].blank? || record.machine_translation_withheld?(field, merged) ||
        record.machine_translation_current?(field, record[field], merged)
    end
    return "withheld" if resolved.size == record.translatable_field_names.size
    return "untranslated" if (current_fields - resolved).empty?

    failure_status
  end
end
