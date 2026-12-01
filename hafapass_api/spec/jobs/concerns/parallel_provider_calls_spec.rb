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

  it "reuses pool threads across calls instead of starting new ones" do
    seen = Concurrent::Set.new
    5.times { runner.in_parallel([1, 2, 3, 4]) { seen << Thread.current } }

    expect(seen.size).to be <= 4
    expect(seen).not_to include(Thread.current)
  end

  it "releases each pool thread's database connection" do
    connections = runner.in_parallel([1, 2]) { ActiveRecord::Base.connection.select_value("SELECT 1") }

    expect(connections.map(&:first)).to eq([1, 1])
    expect(ParallelProviderCalls.pool.length).to be >= 1
    expect(ActiveRecord::Base.connection_pool.stat[:busy]).to eq(1) # only the example's own connection
  end

  it "makes a new pool in a forked process" do
    parent = ParallelProviderCalls.pool
    allow(Process).to receive(:pid).and_return(Process.pid + 1)

    child = ParallelProviderCalls.pool
    expect(child).not_to equal(parent)
    expect(ParallelProviderCalls.pool).to equal(child)
  end
end
