# frozen_string_literal: true

Rails.application.config.to_prepare do
  MessageDeliveryJob.register_template_eligibility("order_confirmation",
    ->(delivery, phase: :prepare) {
      order = delivery.order
      return { allowed: true } unless order&.source == Sponsors::ClaimService::SPONSOR_CLAIM_SOURCE

      if Sponsors::ClaimService.delivery_eligible?(order)
        { allowed: true }
      else
        { allowed: false, reason: "sponsor claim link revoked or policy disabled", status: :suppressed }
      end
    })
end
