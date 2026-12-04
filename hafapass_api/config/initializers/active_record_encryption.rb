# frozen_string_literal: true

require_relative "../encryption_configuration"

# Only local environments may use public, stable fallback keys.
EncryptionConfiguration.keys(environment: Rails.env)&.each do |name, value|
  Rails.application.config.active_record.encryption.public_send("#{name}=", value)
end

Rails.application.config.after_initialize do
  if ActiveModel::Type::Boolean.new.cast(ENV["HAFAPASS_ENCRYPTED_DELIVERY_WRITES"]) &&
      !EncryptionConfiguration.usable?(environment: Rails.env)
    raise "Active Record encryption keys must be usable when HAFAPASS_ENCRYPTED_DELIVERY_WRITES is enabled"
  end
end
