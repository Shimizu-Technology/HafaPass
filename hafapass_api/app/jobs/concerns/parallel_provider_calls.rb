# frozen_string_literal: true

# Runs a job's provider (Stripe) network steps in parallel threads. Used by
# ExpireInventoryHoldsJob and ProviderCancelFollowUpJob; every transaction
# that locks an event or an order stays on the job's own thread.
#
# The threads come from one small pool per process and are reused. stripe-ruby
# keeps an HTTP connection per thread, so a warm thread reuses its open TLS
# connection. A new thread per call (the first version) left that connection,
# and the thread's malloc arena, behind for minutes: in the Dec 1 hosted rush
# test, memory climbed about 45 MB a minute while expiry ran
# (docs/qa/hosted-rush-2026-12-01).
module ParallelProviderCalls
  # Matches the jobs' MAX_PROVIDER_CONCURRENCY, so one capped batch never
  # waits for a thread. Idle threads stay this long, longer than a minute
  # between expiry runs, and then exit.
  POOL_SIZE = 16
  POOL_IDLE_SECONDS = 600
  POOL_MUTEX = Mutex.new

  # The pool for this process. Puma workers fork from a preloaded master and a
  # forked child has none of the parent's threads, so a pool made in another
  # process is replaced.
  def self.pool
    POOL_MUTEX.synchronize do
      unless @pool&.running? && @pool_pid == Process.pid
        @pool_pid = Process.pid
        @pool = Concurrent::ThreadPoolExecutor.new(name: "provider-calls", min_threads: 0, max_threads: POOL_SIZE,
          max_queue: 0, idletime: POOL_IDLE_SECONDS)
      end
      @pool
    end
  end

  private

  # Returns [value, error] per item, in order. One item runs inline. Pool
  # threads carry the job's Sentry scope (job tags) and AuditContext, which
  # are per thread; the executor resets AuditContext, so it is set inside.
  def in_parallel(items)
    return items.map { |item| capture { yield(item) } } if items.size <= 1

    sentry_scope = Sentry.get_current_scope&.dup
    audit_context = AuditContext.attributes
    futures = items.map do |item|
      Concurrent::Promises.future_on(ParallelProviderCalls.pool) do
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
    ActiveSupport::Dependencies.interlock.permit_concurrent_loads { futures.map(&:value!) }
  end

  def capture
    [yield, nil]
  rescue StandardError => e
    [nil, e]
  end
end
