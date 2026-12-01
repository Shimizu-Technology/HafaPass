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
  # A call no pool thread has picked up by then runs on the job's own thread
  # instead. The pool queues work it cannot start (when the system refuses a
  # new thread it keeps the task with no worker to run it), and waiting on
  # that forever would stall the job's queue.
  START_TIMEOUT_SECONDS = 15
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
  #
  # Each call is claimed exactly once: by a pool thread when it starts, or by
  # this thread after START_TIMEOUT_SECONDS, which then runs it inline. A call
  # claimed here never runs on the pool later.
  def in_parallel(items, pool: ParallelProviderCalls.pool, &block)
    return items.map { |item| capture { yield(item) } } if items.size <= 1

    sentry_scope = Sentry.get_current_scope&.dup
    audit_context = AuditContext.attributes
    calls = items.map do |item|
      claim = Concurrent::AtomicBoolean.new(false)
      future = Concurrent::Promises.future_on(pool) do
        next unless claim.make_true

        begin
          capture do
            Sentry.with_scope do |scope|
              scope&.update_from_scope(sentry_scope) if sentry_scope
              Rails.application.executor.wrap { AuditContext.set(audit_context) { block.call(item) } }
            end
          end
        ensure
          ActiveRecord::Base.connection_pool.release_connection
        end
      end
      [claim, future]
    end

    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + START_TIMEOUT_SECONDS
    results = ActiveSupport::Dependencies.interlock.permit_concurrent_loads do
      calls.map do |claim, future|
        future.wait([deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC), 0].max)
        claim.make_true ? :inline : future.value!
      end
    end
    if results.include?(:inline)
      Rails.logger.warn("[ParallelProviderCalls] #{results.count(:inline)} provider call(s) got no pool thread " \
        "within #{START_TIMEOUT_SECONDS}s; running them on the job's thread")
    end
    results.each_with_index.map { |result, index| result == :inline ? capture { yield(items[index]) } : result }
  end

  def capture
    [yield, nil]
  rescue StandardError => e
    [nil, e]
  end
end
