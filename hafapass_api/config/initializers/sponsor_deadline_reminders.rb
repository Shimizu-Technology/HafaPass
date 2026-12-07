# frozen_string_literal: true

Rails.application.config.to_prepare do
  MessageDeliveryJob.register_template_eligibility(Sponsors::DeadlineReminders::TEMPLATE,
    Sponsors::DeadlineReminders.method(:delivery_gate))
end
