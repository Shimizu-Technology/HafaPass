# frozen_string_literal: true

class DispatchEventNoticeJob < ApplicationJob
  queue_as :emails

  retry_on StandardError, wait: :polynomially_longer, attempts: 5

  def perform(dispatch_id)
    dispatch = EventNoticeDispatch.find_by(id: dispatch_id)
    return unless dispatch

    dispatch.with_lock("FOR NO KEY UPDATE") do
      next if dispatch.dispatched_at?

      if (change = dispatch.event_change)
        EmailService.send_event_change_notifications_async(change) unless change.superseded_notice?
      else
        EmailService.send_event_update_notifications_async(dispatch.event_update)
      end
      # Recipient rows and this marker commit together. ApplicationJob queues
      # after commit, and RuntimeRecovery covers both stages of the outbox.
      dispatch.update!(dispatched_at: Time.current)
    end
  end
end
