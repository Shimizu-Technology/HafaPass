# frozen_string_literal: true

require "rails_helper"

RSpec.describe ParallelProviderCalls do
  let(:caller_class) do
    Class.new do
      include ParallelProviderCalls
      public :in_parallel
    end
  end
  let(:runner) { caller_class.new }
  let(:pools) { [] }
  let(:release) { Concurrent::Event.new }

  def isolated_pool(max_threads)
    Concurrent::ThreadPoolExecutor.new(min_threads: max_threads, max_threads: max_threads, max_queue: 0, idletime: 600).tap { |pool| pools << pool }
  end

  after do
    release.set
    pools.each do |pool|
      pool.shutdown
      pool.wait_for_termination(5)
    end
  end

  it "returns [value, error] per item in order and keeps one item on the calling thread" do
    results = runner.in_parallel([3, 1, 2]) do |n|
      sleep(n * 0.01)
      raise ArgumentError, "two" if n == 2

      n * 10
    end

    expect(results.map(&:first)).to eq([30, 10, nil])
    expect(results.map(&:last).compact.map(&:message)).to eq(["two"])
    expect(runner.in_parallel([:only]) { Thread.current }).to eq([[Thread.current, nil]])
  end

  it "runs repeated batches on the pool's threads instead of new ones" do
    pool = isolated_pool(4)
    seen = Concurrent::Set.new
    5.times { runner.in_parallel([1, 2, 3, 4], pool: pool) { seen << Thread.current } }

    expect(seen.size).to be_between(1, 4)
    expect(seen).not_to include(Thread.current)
  end

  def synchronous_pool(max_threads, min_threads: max_threads)
    Concurrent::ThreadPoolExecutor.new(min_threads: min_threads, max_threads: max_threads, max_queue: 0, synchronous: true,
      fallback_policy: :abort, idletime: 600).tap { |pool| pools << pool }
  end

  it "rejects calls no thread can start at once, and never runs them later" do
    pool = synchronous_pool(1)
    pool.post { release.wait } # the only thread stays busy until released
    ran = Concurrent::Array.new

    results = runner.in_parallel(%i[a b], pool: pool) { |item| ran << item }
    release.set
    pool.shutdown
    expect(pool.wait_for_termination(5)).to be(true)

    expect(results.map(&:first)).to eq([nil, nil])
    expect(results.map(&:last)).to all(be_a(ParallelProviderCalls::Unavailable))
    expect(ran).to be_empty
  end

  it "rejects calls when the system refuses a new thread" do
    pool = synchronous_pool(4, min_threads: 0)
    allow(Thread).to receive(:new).and_raise(ThreadError, "can't create Thread: Resource temporarily unavailable")

    results = runner.in_parallel(%i[a b], pool: pool) { |item| item }

    expect(results.map(&:last)).to all(be_a(ParallelProviderCalls::Unavailable))
    expect(pool.queue_length).to eq(0)
  end

  it "re-raises an exception that isn't a StandardError, as Thread#value did" do
    expect { runner.in_parallel([1, 2], pool: isolated_pool(2)) { raise NoMemoryError, "boom" } }
      .to raise_error(NoMemoryError, "boom")
  end

  it "makes a new pool in a forked process; the pool never queues and never retires a thread" do
    expect(ParallelProviderCalls.pool.synchronous).to be(true)
    expect(ParallelProviderCalls.pool.min_length).to eq(ParallelProviderCalls.pool.max_length)
    parent = ParallelProviderCalls.pool
    parent_pid = Process.pid
    child = nil
    begin
      allow(Process).to receive(:pid).and_return(parent_pid + 1)

      child = ParallelProviderCalls.pool
      expect(child).not_to equal(parent)
      expect(ParallelProviderCalls.pool).to equal(child)
    ensure
      ParallelProviderCalls::POOL_MUTEX.synchronize do
        ParallelProviderCalls.instance_variable_set(:@pool, parent)
        ParallelProviderCalls.instance_variable_set(:@pool_pid, parent_pid)
      end
      if child && !child.equal?(parent)
        child.shutdown
        child.wait_for_termination(5)
      end
    end
  end

  describe "database connections", :non_transactional do
    self.use_transactional_tests = false

    it "returns every pool thread's connection" do
      pool = ActiveRecord::Base.connection_pool
      pool.reap
      ActiveRecord::Base.connection.select_value("SELECT 1")
      busy_before = pool.stat[:busy]
      workers = [pool.size - busy_before, 3].min
      expect(workers).to be >= 2

      worker_threads = Concurrent::Set.new
      results = runner.in_parallel(Array.new(workers, 1), pool: isolated_pool(workers)) do
        worker_threads << Thread.current
        ActiveRecord::Base.connection.select_value("SELECT 1")
      end

      expect(results.map(&:first)).to eq(Array.new(workers, 1))
      expect(worker_threads).not_to be_empty
      expect(pool.connections.none? { |conn| conn.in_use? && worker_threads.include?(conn.owner) }).to be(true)
      expect(pool.stat[:busy]).to eq(busy_before)
    end
  end
end
