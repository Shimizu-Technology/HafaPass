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

  def isolated_pool(max_threads)
    Concurrent::ThreadPoolExecutor.new(min_threads: 0, max_threads: max_threads, max_queue: 0, idletime: 600).tap { |pool| pools << pool }
  end

  after do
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

  it "runs a call on the job's thread when no pool thread takes it, and never on the pool afterwards" do
    stub_const("ParallelProviderCalls::START_TIMEOUT_SECONDS", 0.2)
    pool = isolated_pool(1)
    release = Concurrent::Event.new
    pool.post { release.wait(5) } # the only pool thread stays busy
    ran_on = Concurrent::Array.new

    results = runner.in_parallel(%i[a b], pool: pool) do |item|
      ran_on << [item, Thread.current]
      item
    end
    release.set
    pool.shutdown
    pool.wait_for_termination(5)

    expect(results).to eq([[:a, nil], [:b, nil]])
    expect(ran_on).to contain_exactly([:a, Thread.current], [:b, Thread.current])
  end

  it "makes a new pool in a forked process" do
    parent = ParallelProviderCalls.pool
    allow(Process).to receive(:pid).and_return(Process.pid + 1)

    child = ParallelProviderCalls.pool
    expect(child).not_to equal(parent)
    expect(ParallelProviderCalls.pool).to equal(child)
  end

  describe "database connections", :non_transactional do
    self.use_transactional_tests = false

    it "returns every pool thread's connection" do
      ActiveRecord::Base.connection.select_value("SELECT 1")
      busy_before = ActiveRecord::Base.connection_pool.stat[:busy]

      results = runner.in_parallel([1, 2, 3], pool: isolated_pool(3)) { ActiveRecord::Base.connection.select_value("SELECT 1") }

      expect(results.map(&:first)).to eq([1, 1, 1])
      expect(ActiveRecord::Base.connection_pool.stat[:busy]).to eq(busy_before)
    end
  end
end
