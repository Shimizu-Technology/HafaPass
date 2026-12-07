# frozen_string_literal: true

# Locale-coverage-aware bounded backfill for public Event and TicketType
# organizer text, with an offline zero-request / zero-write dry-run mode.
class TranslationBackfill
  class AbortError < StandardError; end

  POSITIVE_INTEGER_PATTERN = /\A[1-9]\d*\z/
  CHARS_PER_TOKEN = 4.0

  UnitPlan = Struct.new(:event, :record_plans, keyword_init: true)
  RecordPlan = Struct.new(:record, :locales, :missing_pairs, :withheld_fields, :source_chars, :estimated_tokens, keyword_init: true)
  CollectionResult = Struct.new(:units, :inspected_eligible_events, :skipped_events, keyword_init: true)
  SkippedEvent = Struct.new(:event_id, :reason, keyword_init: true)

  def initialize(env: ENV, output: $stdout)
    @env = env
    @output = output
  end

  def run
    dry_run = parse_dry_run(@env["DRY_RUN"])
    event_ids = parse_event_ids(@env["EVENT_IDS"])
    limit = parse_limit(@env["LIMIT"])
    target_locales, explicit_locales = parse_locales(@env["LOCALES"])

    unless dry_run || GtTranslationService.enabled?
      raise AbortError, "Set HAFAPASS_MACHINE_TRANSLATION=true, GT_API_KEY and GT_PROJECT_ID first."
    end

    if target_locales.empty?
      raise AbortError, "No target locales enabled in HAFAPASS_ENABLED_LOCALES; " \
        "set HAFAPASS_ENABLED_LOCALES or pass LOCALES=ja (for preview or DRY_RUN=true estimate)."
    end

    validate_requested_locales!(target_locales, event_ids) if explicit_locales && !dry_run

    collection = collect_units(target_locales, explicit_locales, event_ids, limit, dry_run: dry_run)

    if dry_run
      report_dry_run(collection, target_locales, explicit_locales, event_ids, limit)
    else
      execute_live(collection, target_locales, event_ids, limit)
    end
  end

  private

  def parse_dry_run(raw)
    return false if raw.nil?

    case raw.to_s.strip.downcase
    when "true", "1" then true
    when "false", "0" then false
    else
      raise AbortError, "DRY_RUN must be true, false, 1, or 0."
    end
  end

  def parse_event_ids(raw)
    return nil if raw.nil?

    tokens = raw.to_s.split(",", -1).map(&:strip)
    if tokens.empty? || tokens.any? { |token| !POSITIVE_INTEGER_PATTERN.match?(token) }
      raise AbortError, "EVENT_IDS must be a comma-separated list of positive integers."
    end

    tokens.map(&:to_i).uniq
  end

  def parse_limit(raw)
    return nil if raw.nil?

    token = raw.to_s.strip
    raise AbortError, "LIMIT must be a positive integer." unless POSITIVE_INTEGER_PATTERN.match?(token)

    token.to_i
  end

  def parse_locales(raw)
    if raw.nil?
      return [AppLocale.enabled - [AppLocale::DEFAULT], false]
    end

    tokens = raw.to_s.split(",", -1).map(&:strip)
    if tokens.empty? || tokens.any?(&:empty?)
      raise AbortError, "LOCALES must be a non-empty comma-separated list of target locales (#{AppLocale::TRANSLATION_TARGETS.join(', ')})."
    end

    unsupported = []
    source_locales = []
    normalized = []
    tokens.each do |token|
      code = AppLocale.normalize(token)
      if code.nil?
        unsupported << token
      elsif code == AppLocale::DEFAULT
        source_locales << token
      elsif AppLocale::TRANSLATION_TARGETS.include?(code)
        normalized << code
      else
        unsupported << token
      end
    end

    if unsupported.any?
      raise AbortError, "LOCALES contains unsupported locale(s): #{unsupported.join(', ')} (supported targets: #{AppLocale::TRANSLATION_TARGETS.join(', ')})."
    end
    if source_locales.any?
      raise AbortError, "LOCALES cannot include English source locale (#{source_locales.join(', ')})."
    end

    [normalized.uniq, true]
  end

  def configured_allowed_targets
    targets = GtTranslationService.event_allowlist.any? ? (AppLocale.enabled | AppLocale.preview_locales) : AppLocale.enabled
    targets - [AppLocale::DEFAULT]
  end

  def validate_requested_locales!(locales, event_ids)
    allowed = configured_allowed_targets
    disallowed = locales - allowed
    if disallowed.any?
      if (disallowed & AppLocale.preview_locales).any? && GtTranslationService.event_allowlist.empty?
        raise AbortError, "Requested locale(s) #{disallowed.join(', ')} are configured only as preview locales; " \
          "set HAFAPASS_MACHINE_TRANSLATION_EVENT_IDS or add them to HAFAPASS_ENABLED_LOCALES."
      end

      allowed_label = allowed.empty? ? "none" : allowed.join(", ")
      raise AbortError, "Requested locale(s) #{disallowed.join(', ')} are not allowed target locales (allowed: #{allowed_label})."
    end

    return unless event_ids

    disallowed_events = event_ids.each_with_object({}) do |event_id, invalid|
      missing = locales - AppLocale.machine_translation_targets(event_id)
      invalid[event_id] = missing if missing.any?
    end
    return if disallowed_events.empty?

    details = disallowed_events.map { |id, missing| "Event##{id} (#{missing.join(', ')})" }.join("; ")
    raise AbortError, "Requested locale(s) are not allowed target locales for selected event(s): #{details}."
  end

  def collect_units(target_locales, explicit_locales, event_ids, limit, dry_run:)
    scope = Event.includes(:organizer_profile, :ticket_types)
    return collect_explicit_event_units(scope, event_ids, target_locales, explicit_locales, limit, dry_run: dry_run) if event_ids

    units = []
    inspected_eligible_events = 0
    scope.find_each(batch_size: 100) do |event|
      next unless event.machine_translation_dispatch_allowed?

      inspected_eligible_events += 1
      record_plans = build_record_plans(event, target_locales, explicit_locales, dry_run: dry_run)
      next if record_plans.empty?

      units << UnitPlan.new(event: event, record_plans: record_plans)
      break if limit && units.size >= limit
    end

    CollectionResult.new(
      units: units,
      inspected_eligible_events: inspected_eligible_events,
      skipped_events: []
    )
  end

  def collect_explicit_event_units(scope, event_ids, target_locales, explicit_locales, limit, dry_run:)
    events_by_id = scope.where(id: event_ids).index_by(&:id)
    units = []
    inspected_eligible_events = 0
    skipped_events = []

    event_ids.each do |event_id|
      event = events_by_id[event_id]
      unless event
        skipped_events << SkippedEvent.new(event_id: event_id, reason: "not_found")
        next
      end

      unless event.machine_translation_eligible?
        skipped_events << SkippedEvent.new(event_id: event_id, reason: "ineligible_status")
        next
      end

      unless GtTranslationService.event_allowed?(event.id)
        skipped_events << SkippedEvent.new(event_id: event_id, reason: "outside_allowlist")
        next
      end

      inspected_eligible_events += 1
      record_plans = build_record_plans(event, target_locales, explicit_locales, dry_run: dry_run)

      if record_plans.empty?
        reason = skip_reason_for_empty_unit(event, target_locales, explicit_locales, dry_run: dry_run)
        skipped_events << SkippedEvent.new(event_id: event_id, reason: reason)
      elsif limit && units.size >= limit
        skipped_events << SkippedEvent.new(event_id: event_id, reason: "limit_reached")
      else
        units << UnitPlan.new(event: event, record_plans: record_plans)
      end
    end

    CollectionResult.new(
      units: units,
      inspected_eligible_events: inspected_eligible_events,
      skipped_events: skipped_events
    )
  end

  def build_record_plans(event, target_locales, explicit_locales, dry_run:)
    record_plans = []
    event_plan = inspect_record(event, target_locales, explicit_locales, dry_run: dry_run)
    record_plans << event_plan if event_plan

    event.ticket_types.sort_by(&:id).each do |ticket_type|
      ticket_plan = inspect_record(ticket_type, target_locales, explicit_locales, dry_run: dry_run)
      record_plans << ticket_plan if ticket_plan
    end

    record_plans
  end

  def skip_reason_for_empty_unit(event, target_locales, explicit_locales, dry_run:)
    eligible_records = [event] + event.ticket_types.select(&:machine_translation_dispatch_allowed?)
    return "fresh_pending" if eligible_records.any? { |record| fresh_pending?(record) }

    unless dry_run && explicit_locales
      allowed_targets = AppLocale.machine_translation_targets(event.machine_translation_event_id)
      return "no_target_locales" if (allowed_targets & target_locales).empty?
    end

    "already_complete"
  end

  def inspect_record(record, requested_locales, explicit_locales, dry_run:)
    return nil unless record.machine_translation_dispatch_allowed?
    return nil if fresh_pending?(record)

    allowed_targets = AppLocale.machine_translation_targets(record.machine_translation_event_id)
    record_locales = dry_run && explicit_locales ? requested_locales : (requested_locales & allowed_targets)
    return nil if record_locales.empty?

    missing_pairs = []
    withheld_fields = []
    unrecorded_withheld = false
    source_chars = 0
    estimated_tokens = 0

    record.translatable_field_names.each do |field|
      text = record[field].to_s
      next if text.blank?

      if GtTranslationService.contact_details?(text)
        withheld_fields << field
        unrecorded_withheld = true unless record.machine_translation_withheld?(field)
        next
      end

      stripped_chars = text.strip.length
      record_locales.each do |locale|
        next if record.machine_translation_current?(field, text, record.translations, locales: [locale])

        missing_pairs << [locale, field]
        source_chars += stripped_chars
        estimated_tokens += estimate_tokens(stripped_chars)
      end
    end

    needs_status_reconciliation = missing_pairs.empty? && !unrecorded_withheld &&
      stale_status_reconcilable?(record, record_locales, allowed_targets)

    return nil if missing_pairs.empty? && !unrecorded_withheld && !needs_status_reconciliation

    RecordPlan.new(
      record: record,
      locales: record_locales,
      missing_pairs: missing_pairs,
      withheld_fields: withheld_fields,
      source_chars: source_chars,
      estimated_tokens: estimated_tokens
    )
  end

  def fresh_pending?(record)
    record.translation_status == "pending" &&
      record.translation_requested_at.present? &&
      record.translation_requested_at >= Translatable::STUCK_PENDING_AFTER.ago
  end

  def stale_status_reconcilable?(record, record_locales, allowed_targets)
    return false if allowed_targets.empty? || (allowed_targets - record_locales).any?

    expected = record.translation_complete? ? "translated" : (record.translation_resolved? ? "withheld" : nil)
    expected.present? && record.translation_status != expected
  end

  def estimate_tokens(chars)
    chars.zero? ? 0 : (chars / CHARS_PER_TOKEN).ceil
  end

  def dispatch_status_label
    return "enabled" if GtTranslationService.enabled?

    reasons = []
    reasons << "HAFAPASS_MACHINE_TRANSLATION=false" unless AppLocale.machine_translation_enabled?
    reasons << "GT credentials missing" unless GtTranslationService.configured?
    "disabled (#{reasons.join(', ')})"
  end

  def report_dry_run(collection, target_locales, explicit_locales, event_ids, limit)
    units = collection.units
    record_plans = units.flat_map(&:record_plans)
    event_records = record_plans.count { |plan| plan.record.is_a?(Event) }
    ticket_type_records = record_plans.count { |plan| plan.record.is_a?(TicketType) }
    missing_pair_count = record_plans.sum { |plan| plan.missing_pairs.size }
    withheld_field_count = record_plans.sum { |plan| plan.withheld_fields.size }
    total_chars = record_plans.sum(&:source_chars)
    total_tokens = record_plans.sum(&:estimated_tokens)
    unconfigured = explicit_locales ? (target_locales - configured_allowed_targets) : []

    @output.puts "Mode: DRY RUN (no HTTP requests, no database writes)"
    @output.puts "Machine translation dispatch: #{dispatch_status_label}"
    @output.puts "Target locales: #{target_locales.join(', ')}"
    if unconfigured.any?
      @output.puts "Note: locale(s) #{unconfigured.join(', ')} not currently enabled/previewed; dry-run estimate only"
    end
    @output.puts "Event IDs filter: #{event_ids ? event_ids.join(', ') : 'all'}"
    @output.puts "Limit: #{limit ? "#{limit} event unit(s)" : 'none'}"
    @output.puts "Eligible events inspected: #{collection.inspected_eligible_events}"
    @output.puts "Eligible incomplete event units: #{units.size}"
    @output.puts "Eligible incomplete records: #{record_plans.size} (events: #{event_records}, ticket_types: #{ticket_type_records})"
    @output.puts "Missing (locale, field) pairs: #{missing_pair_count}"
    @output.puts "Withheld contact-details fields: #{withheld_field_count}"
    @output.puts "Estimated source tokens (per-(locale, field) text only, excluding JSON/context overhead): #{total_tokens} (#{total_chars} chars)"
    print_skipped_events(collection.skipped_events)
    @output.puts "Dry run complete."
  end

  def execute_live(collection, target_locales, event_ids, limit)
    units = collection.units
    record_plans = units.flat_map(&:record_plans)
    event_records = record_plans.count { |plan| plan.record.is_a?(Event) }
    ticket_type_records = record_plans.count { |plan| plan.record.is_a?(TicketType) }

    @output.puts "Target locales: #{target_locales.join(', ')}"
    @output.puts "Event IDs filter: #{event_ids ? event_ids.join(', ') : 'all'}"
    @output.puts "Limit: #{limit ? "#{limit} event unit(s)" : 'none'}"
    @output.puts "Selected: #{units.size} event unit(s), #{record_plans.size} record(s) (events: #{event_records}, ticket_types: #{ticket_type_records})"
    print_skipped_events(collection.skipped_events)

    # Runs the job's work directly (not perform_now), so a General Translation
    # error is reported here instead of being swallowed into a queued retry.
    job = TranslateRecordJob.new
    failures = 0

    units.each do |unit|
      unit.record_plans.each do |plan|
        record = plan.record
        requested_at = record.translation_requested_at
        source_digests = record.translatable_field_names.index_with { |field| Translatable.digest(record[field]) }
        job.perform(record.class.name, record.id, nil, false, requested_at, source_digests, plan.locales)
        status = record.reload.translation_status
        succeeded = record_succeeded?(record, status, plan.locales)
        failures += 1 unless succeeded
        @output.puts "  #{format_record_outcome(record, status, plan.locales, succeeded)}"
      rescue ActiveRecord::RecordNotFound
        @output.puts "  #{record.class.name}##{record.id} skipped (deleted mid-run)"
      rescue GtTranslationService::Unavailable => e
        raise AbortError, "General Translation is unavailable (#{e.message}); nothing more was sent. Re-run later."
      rescue GtTranslationService::TranslationError => e
        failures += 1
        mark_record_failed(record, requested_at, plan.locales)
        @output.puts "  #{record.class.name}##{record.id} failed: #{e.message}"
      end
    end

    raise AbortError, "#{failures} record(s) need translation; re-run to retry them." if failures.positive?

    @output.puts "Done."
  end

  def print_skipped_events(skipped_events)
    return if skipped_events.empty?

    @output.puts "Skipped requested event IDs: #{skipped_events.size}"
    skipped_events.each do |skipped|
      @output.puts "  Event##{skipped.event_id}: #{skipped.reason}"
    end
  end

  def format_record_outcome(record, status, locales, succeeded)
    if succeeded && status == "untranslated"
      "#{record.class.name}##{record.id} covered [#{locales.join(', ')}] (status: #{status}; other target locales pending)"
    else
      "#{record.class.name}##{record.id} #{status}"
    end
  end

  def mark_record_failed(record, requested_at, locales)
    record.with_lock do
      if record.translation_requested_at == requested_at && !record.translation_complete?(record.translations, locales: locales)
        record.update_column(:translation_status, "failed")
      end
    end
  rescue ActiveRecord::RecordNotFound
    nil
  end

  def record_succeeded?(record, status, locales)
    record.translation_resolved?(record.translations, locales: locales) &&
      %w[translated withheld untranslated].include?(status)
  end
end
