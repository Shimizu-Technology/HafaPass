# frozen_string_literal: true

Rails.application.config.to_prepare do
  age_gate = ->(delivery, phase: :prepare) do
    change = EventChange.find_by(id: delivery.metadata.to_h["event_change_id"])
    return { allowed: false, status: :cancelled, reason: "Missing event change" } unless change
    return { allowed: false, status: :cancelled, reason: "Change not an age restriction change" } unless change.change_type == "age_restriction_changed"

    if AgeRuleCutoffs::NoticeEligibility.eligible?(delivery, change)
      { allowed: true }
    else
      { allowed: false, status: :cancelled, reason: "Recipient no longer holds an affected admission" }
    end
  end

  MessageDeliveryJob.register_template_eligibility("age_restriction_notice", age_gate)
  MessageDeliveryJob.register_template_eligibility("pass_age_restriction_notice", age_gate)
end
