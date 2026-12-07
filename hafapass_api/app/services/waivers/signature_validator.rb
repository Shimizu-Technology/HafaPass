# frozen_string_literal: true

module Waivers
  class SignatureValidator
    class ValidationError < StandardError
      attr_reader :code

      def initialize(message = nil, code: "waiver_validation_failed")
        @code = code || "waiver_validation_failed"
        super(message)
      end
    end

    MAX_NAME_LENGTH = 120
    MAX_RELATIONSHIP_LENGTH = 80
    MAX_EXPECTED_WAIVER_IDS = 100

    # Normalizes optional form-load required waiver IDs for advisory stale-form
    # error classification only. Preserves an explicit empty array ([]) while
    # ignoring omitted or malformed values (returns nil).
    def self.normalize_expected_required_waiver_ids(raw)
      return nil unless raw.is_a?(Array)
      return nil if raw.length > MAX_EXPECTED_WAIVER_IDS

      ids = raw.map do |value|
        id = if value.is_a?(Integer)
          value
        elsif value.is_a?(String) && value.match?(/\A[1-9]\d*\z/)
          value.to_i
        end
        return nil unless id&.positive?

        id
      end
      ids.uniq.sort
    end

    def self.validate!(waiver:, entry:, event:, fallback_participant_name: nil, at: Time.current)
      new(waiver: waiver, entry: entry, event: event, fallback_participant_name: fallback_participant_name, at: at).validate!
    end

    def initialize(waiver:, entry:, event:, fallback_participant_name:, at:)
      @waiver = waiver
      @entry = entry || {}
      @event = event
      @fallback_participant_name = fallback_participant_name
      @at = at
    end

    def validate!
      raw_version = read(:version)
      version = raw_version.is_a?(String) || raw_version.is_a?(Numeric) ? raw_version.to_s : ""
      if version.blank?
        raise ValidationError.new("You must accept the current version of #{waiver.title}", code: "waiver_validation_failed")
      end
      unless ActiveSupport::SecurityUtils.secure_compare(waiver.version, version)
        raise ValidationError.new("You must accept the current version of #{waiver.title}", code: "waiver_version_mismatch")
      end

      participant_name = text_value(:participant_name) || fallback_participant_name.to_s.squish.presence
      raise ValidationError, "Enter the participant's full name for #{waiver.title}" if participant_name.blank?
      raise ValidationError, "Participant name for #{waiver.title} is too long" if participant_name.length > MAX_NAME_LENGTH

      is_minor = ActiveModel::Type::Boolean.new.cast(read(:is_minor)) == true
      if is_minor
        validate_minor_signature!(participant_name)
      else
        validate_adult_signature!(participant_name)
      end
    end

    private

    attr_reader :waiver, :entry, :event, :fallback_participant_name, :at

    def validate_adult_signature!(participant_name)
      signed_name = text_value(:signed_name)
      raise ValidationError, "Type the participant's full name to sign #{waiver.title}" if signed_name.blank?
      raise ValidationError, "Signature for #{waiver.title} is too long" if signed_name.length > MAX_NAME_LENGTH

      {
        "event_waiver_id" => waiver.id,
        "version" => waiver.version,
        "content_digest" => waiver.content_digest,
        "participant_name" => participant_name,
        "signed_name" => signed_name,
        "is_minor" => false,
        "minor_age" => nil,
        "minor_date_of_birth" => nil,
        "guardian_name" => nil,
        "guardian_signed_name" => nil,
        "guardian_relationship" => nil
      }
    end

    def validate_minor_signature!(participant_name)
      guardian_name = text_value(:guardian_name)
      guardian_signed_name = text_value(:guardian_signed_name) || text_value(:signed_name)
      guardian_relationship = text_value(:guardian_relationship)

      raise ValidationError, "Enter the parent or guardian's full name for #{waiver.title}" if guardian_name.blank?
      raise ValidationError, "Guardian name for #{waiver.title} is too long" if guardian_name.length > MAX_NAME_LENGTH
      raise ValidationError, "Enter the parent or guardian's relationship for #{waiver.title}" if guardian_relationship.blank?
      raise ValidationError, "Guardian relationship for #{waiver.title} is too long" if guardian_relationship.length > MAX_RELATIONSHIP_LENGTH
      raise ValidationError, "Type the parent or guardian's full name to sign #{waiver.title}" if guardian_signed_name.blank?
      raise ValidationError, "Guardian signature for #{waiver.title} is too long" if guardian_signed_name.length > MAX_NAME_LENGTH

      minor_age = nil
      minor_dob = nil

      case waiver.collect_minor_age_mode
      when "age"
        raw_age = read(:minor_age)
        age = Integer(raw_age.to_s.strip, 10, exception: false)
        unless age && age.between?(0, 17)
          raise ValidationError.new("Enter the minor's age (0 to 17) for #{waiver.title}", code: "waiver_minor_age_invalid")
        end
        minor_age = age
      when "dob"
        raw_dob = read(:minor_date_of_birth).to_s.strip
        parsed = begin
          Date.iso8601(raw_dob)
        rescue ArgumentError
          nil
        end
        raise ValidationError.new("Enter a valid date of birth for #{waiver.title}", code: "waiver_minor_dob_invalid") unless parsed

        ref_date = at.in_time_zone(event.timezone.presence || "Pacific/Guam").to_date
        if parsed > ref_date || parsed.advance(years: 18) <= ref_date
          raise ValidationError.new("Date of birth must be under 18 for #{waiver.title}", code: "waiver_minor_dob_invalid")
        end
        minor_dob = parsed.iso8601
      end

      {
        "event_waiver_id" => waiver.id,
        "version" => waiver.version,
        "content_digest" => waiver.content_digest,
        "participant_name" => participant_name,
        "signed_name" => guardian_signed_name,
        "is_minor" => true,
        "minor_age" => minor_age,
        "minor_date_of_birth" => minor_dob,
        "guardian_name" => guardian_name,
        "guardian_signed_name" => guardian_signed_name,
        "guardian_relationship" => guardian_relationship
      }
    end

    def read(key)
      return entry[key] if entry.key?(key)
      return entry[key.to_s] if entry.key?(key.to_s)

      nil
    end

    def text_value(key)
      value = read(key)
      return nil if value.nil?
      raise ValidationError, "Waiver signature fields must be text" unless value.is_a?(String)

      value.squish.presence
    end
  end
end
