# frozen_string_literal: true

# Runs a job's provider (Stripe) network steps in parallel threads. Used by
# ExpireInventoryHoldsJob and ProviderCancelFollowUpJob; every transaction
# that locks an event or an order stays on the job's own thread.
module ParallelProviderCalls
  private

  # Returns [value, error] per item, in order. One item runs inline. Worker
  # threads carry the job's Sentry scope (job tags) and AuditContext, which
  # are per thread; the executor resets AuditContext, so it is set inside.
  def in_parallel(items)
    return items.map { |item| capture { yield(item) } } if items.size <= 1

    sentry_scope = Sentry.get_current_scope&.dup
    audit_context = AuditContext.attributes
    threads = items.map do |item|
      Thread.new do
        capture do
          Sentry.with_scope do |scope|
            scope&.update_from_scope(sentry_scope) if sentry_scope
            Rails.application.executor.wrap { AuditContext.set(audit_context) { yield(item) } }
          end
        end
      ensure
        ActiveRecord::Base.connection_pool.release_connection
      end
    end
    ActiveSupport::Dependencies.interlock.permit_concurrent_loads { threads.map(&:value) }
  end

  def capture
    [yield, nil]
  rescue StandardError => e
    [nil, e]
  end
end
