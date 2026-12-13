# frozen_string_literal: true

module AgeRestrictions
  class Acknowledgement
    class InvalidError < StandardError; end

    MAX_SCOPE_ENTRIES = 100
    MAX_DISCLOSURE_VERSION_LENGTH = 64
    VALID_MIN_AGES = [18, 21].freeze

    class << self
      def normalize(raw, max_scope_entries: MAX_SCOPE_ENTRIES)
        return nil if raw.nil? || raw == ""

        hash = coerce_hash(raw)
        return nil if hash.empty?

        confirmed = fetch_key(hash, "confirmed")
        return nil if [false, "false", nil, ""].include?(confirmed)
        unless [true, "true"].include?(confirmed)
          raise InvalidError, "Age acknowledgement confirmation is invalid"
        end

        raw_scope = fetch_key(hash, "scope")
        unless raw_scope.is_a?(Array)
          raise InvalidError, "Age acknowledgement scope must be an array"
        end
        if raw_scope.size > max_scope_entries
          raise InvalidError, "Age acknowledgement scope exceeds the maximum number of entries"
        end

        by_pair = {}
        raw_scope.each do |raw_entry|
          entry = normalize_entry(raw_entry)
          pair_key = [entry.fetch("selling_ticket_type_id"), entry.fetch("admission_event_id")]
          if by_pair.key?(pair_key)
            if by_pair[pair_key] != entry
              raise InvalidError, "Age acknowledgement contains conflicting duplicate entries"
            end
          else
            by_pair[pair_key] = entry
          end
        end

        {
          "confirmed" => true,
          "scope" => by_pair.keys.sort.map { |key| by_pair.fetch(key) }
        }
      end

      private

      def coerce_hash(value)
        if defined?(ActionController::Parameters) && value.is_a?(ActionController::Parameters)
          value.to_unsafe_h
        elsif value.is_a?(Hash)
          value
        else
          raise InvalidError, "Age acknowledgement must be an object"
        end
      end

      def fetch_key(hash, key)
        return hash[key] if hash.key?(key)

        sym = key.to_sym
        hash[sym] if hash.key?(sym)
      end

      def normalize_entry(raw_entry)
        entry = coerce_hash(raw_entry)
        selling_ticket_type_id = parse_positive_integer(fetch_key(entry, "selling_ticket_type_id"), "selling_ticket_type_id")
        admission_event_id = parse_positive_integer(fetch_key(entry, "admission_event_id"), "admission_event_id")
        min_age = parse_positive_integer(fetch_key(entry, "min_age"), "min_age")
        unless VALID_MIN_AGES.include?(min_age)
          raise InvalidError, "Age acknowledgement min_age is invalid"
        end
        rule_version = parse_positive_integer(fetch_key(entry, "rule_version"), "rule_version")
        disclosure_version = parse_disclosure_version(fetch_key(entry, "disclosure_version"))

        {
          "admission_event_id" => admission_event_id,
          "disclosure_version" => disclosure_version,
          "min_age" => min_age,
          "rule_version" => rule_version,
          "selling_ticket_type_id" => selling_ticket_type_id
        }
      end

      def parse_positive_integer(value, field_name)
        parsed = case value
        when Integer
          value
        when String
          raise InvalidError, "Age acknowledgement #{field_name} is invalid" unless value.match?(/\A[1-9]\d*\z/)

          value.to_i
        else
          raise InvalidError, "Age acknowledgement #{field_name} is invalid"
        end
        raise InvalidError, "Age acknowledgement #{field_name} is invalid" unless parsed.positive?

        parsed
      end

      def parse_disclosure_version(value)
        unless value.is_a?(String)
          raise InvalidError, "Age acknowledgement disclosure_version is invalid"
        end
        normalized = value.strip
        if normalized.empty? || normalized.length > MAX_DISCLOSURE_VERSION_LENGTH
          raise InvalidError, "Age acknowledgement disclosure_version is invalid"
        end

        normalized
      end
    end
  end
end
