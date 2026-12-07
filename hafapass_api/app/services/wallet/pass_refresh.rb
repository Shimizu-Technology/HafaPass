# frozen_string_literal: true

module Wallet
  # Operator bulk refresh for saved Apple/Google Wallet passes when locale
  # rollout flags (`HAFAPASS_ENABLED_LOCALES`, `HAFAPASS_MACHINE_TRANSLATION`)
  # are enabled or rolled back. Fans out `Wallet::PassSync.event_changed` only
  # for events with matching saved `WalletPass` records.
  class PassRefresh
    class InvalidOptionError < ArgumentError; end

    POSITIVE_INTEGER_PATTERN = /\A[1-9]\d*\z/

    Result = Data.define(:dry_run, :event_ids, :locales, :matched_event_ids, :pass_counts, :enqueued_event_ids) do
      def total_passes
        pass_counts.values.sum
      end
    end

    def self.from_env(env = ENV)
      new(
        event_ids: parse_event_ids(env),
        locales: parse_locales(env),
        dry_run: parse_dry_run(env)
      )
    end

    def self.call(...)
      new(...).call
    end

    def self.parse_dry_run(env)
      return false unless env.key?("DRY_RUN")

      case env["DRY_RUN"].to_s.strip.downcase
      when "true" then true
      when "false" then false
      else
        raise InvalidOptionError, 'DRY_RUN must be "true" or "false"'
      end
    end

    def self.parse_event_ids(env)
      return nil unless env.key?("EVENT_IDS")

      tokens = env["EVENT_IDS"].to_s.split(",", -1).map(&:strip)
      if tokens.empty? || tokens.any? { |token| !token.match?(POSITIVE_INTEGER_PATTERN) }
        raise InvalidOptionError, "EVENT_IDS must be a comma-separated list of positive integers"
      end

      tokens.map(&:to_i).uniq.sort
    end

    def self.parse_locales(env)
      return nil unless env.key?("LOCALES")

      tokens = env["LOCALES"].to_s.split(",", -1).map(&:strip)
      invalid = tokens.reject { |token| AppLocale::TRANSLATION_TARGETS.include?(token) }
      if tokens.empty? || invalid.any?
        raise InvalidOptionError,
          "LOCALES must be comma-separated supported non-English locales (#{AppLocale::TRANSLATION_TARGETS.join(', ')})"
      end

      tokens.uniq.sort
    end

    def initialize(event_ids: nil, locales: nil, dry_run: false)
      @event_ids = validate_event_ids(event_ids)
      @locales = validate_locales(locales)
      @dry_run = validate_dry_run(dry_run)
    end

    def call
      pass_counts = matching_passes_scope.group("tickets.event_id").count
      matched_event_ids = pass_counts.keys.sort
      enqueued_event_ids = []

      unless @dry_run
        Event.where(id: matched_event_ids).order(:id).find_each do |event|
          enqueued_event_ids << event.id if Wallet::PassSync.event_changed(event, locales: @locales)
        end
      end

      Result.new(
        dry_run: @dry_run,
        event_ids: @event_ids,
        locales: @locales,
        matched_event_ids: matched_event_ids,
        pass_counts: pass_counts,
        enqueued_event_ids: enqueued_event_ids
      )
    end

    private

    def matching_passes_scope
      if @locales.nil?
        scope = WalletPass.joins(:ticket)
        return @event_ids.nil? ? scope : scope.where(tickets: { event_id: @event_ids })
      end

      scoped = WalletPass.joins(ticket: :order)
      scoped = scoped.where(tickets: { event_id: @event_ids }) unless @event_ids.nil?
      scoped.where(provider: "google").or(scoped.where(provider: "apple", orders: { locale: @locales }))
    end

    def validate_dry_run(value)
      return value if value == true || value == false

      raise InvalidOptionError, 'DRY_RUN must be "true" or "false"'
    end

    def validate_event_ids(values)
      return nil if values.nil?

      ids = Array(values)
      if ids.empty? || ids.any? { |id| !id.is_a?(Integer) || id <= 0 }
        raise InvalidOptionError, "EVENT_IDS must be a comma-separated list of positive integers"
      end

      ids.uniq.sort
    end

    def validate_locales(values)
      return nil if values.nil?

      codes = Array(values).map(&:to_s)
      if codes.empty? || codes.any? { |code| !AppLocale::TRANSLATION_TARGETS.include?(code) }
        raise InvalidOptionError,
          "LOCALES must be comma-separated supported non-English locales (#{AppLocale::TRANSLATION_TARGETS.join(', ')})"
      end

      codes.uniq.sort
    end
  end
end
