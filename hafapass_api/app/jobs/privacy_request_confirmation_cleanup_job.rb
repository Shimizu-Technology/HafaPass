# frozen_string_literal: true

class PrivacyRequestConfirmationCleanupJob < ApplicationJob
  queue_as :default

  retry_on StandardError, wait: :polynomially_longer, attempts: 5

  def perform(privacy_request_id)
    privacy_request = PrivacyRequest.find_by(id: privacy_request_id)
    return unless privacy_request

    PrivacyRequestProcessor.finish_confirmation_cleanup!(privacy_request)
  end
end
