# frozen_string_literal: true

require "spec_helper"

RSpec.describe Langfuse::ExperimentRunner do
  let(:client) do
    instance_double(
      Langfuse::Client, config: Langfuse.configuration, project_id: "project",
                        experiment_url: nil, flush_scores: nil, create_score: nil
    )
  end
  let(:items) { Array.new(6) { |i| { input: i } } }

  def runner(**options)
    described_class.new(client: client, name: "order", items: items, **options)
  end

  it "keeps default callbacks on the caller thread" do
    result = runner(task: ->(_) { Thread.current }).execute
    expect(result.item_results.map(&:output).uniq).to eq([Thread.current])
  end

  it "handles an empty dataset" do
    result = runner(items: [], task: :input.to_proc).execute(max_concurrency: 3)
    expect(result.item_results).to be_empty
  end

  it "overlaps at most two tasks and aggregates once in input order after workers exit" do
    lock = Mutex.new
    active = peak = 0
    workers = []
    ready = Queue.new
    release = Queue.new
    task = lambda do |item|
      lock.synchronize do
        workers << Thread.current
        active += 1
        peak = [peak, active].max
      end
      # The first item cannot finish until a second worker has finished item 1.
      ready << true if item.input.zero?
      raise "no overlap" if item.input == 1 && !ready.pop(timeout: 5)
      raise "no progress" if item.input.zero? && !release.pop(timeout: 5)

      release << true if item.input == 2
      item.input
    ensure
      lock.synchronize { active -= 1 }
    end
    aggregate = lambda do |item_results:|
      expect(workers.uniq.size).to eq(2)
      expect(workers).to all(satisfy { |worker| !worker.alive? })
      expect(item_results.map(&:output)).to eq((0...6).to_a)
      { name: "count", value: item_results.size }
    end
    result = runner(task: task, run_evaluators: [aggregate]).execute(max_concurrency: 2)
    expect(peak).to eq(2)
    expect(result.item_results.map(&:output)).to eq((0...6).to_a)
    expect(result.run_evaluations.map(&:value)).to eq([6])
  end

  it "isolates active spans, keeps failures in place and scores only successful items" do
    task = lambda do |item|
      raise IOError if item.input == 1

      context = OpenTelemetry::Trace.current_span.context
      [context.hex_trace_id, context.hex_span_id]
    end
    evaluator = ->(input:, **) { { name: "index", value: input } }
    result = runner(task: task, evaluators: [evaluator]).execute(max_concurrency: 3)

    expect(result.item_results[1].error).to be_a(IOError)
    expect(result.item_results.map(&:trace_id).uniq.size).to eq(6)
    expect(client).to have_received(:create_score).exactly(5).times
    result.successes.each do |row|
      expect(row.output).to eq([row.trace_id, row.observation_id])
      expect(client).to have_received(:create_score).with(
        hash_including(trace_id: row.trace_id, observation_id: row.observation_id, value: row.item.input)
      )
    end
  end

  it "joins the other workers before propagating an unexpected failure" do
    started = Queue.new
    sibling = nil
    release = Queue.new
    task = lambda do |item|
      if item.input.zero?
        sibling = started.pop(timeout: 5)
        release << true
        raise LoadError, "missing dependency"
      end
      started << Thread.current
      release.pop(timeout: 5) if item.input == 1
      Thread.current
    end
    expect do
      runner(items: items.take(2), task: task).execute(max_concurrency: 10)
    end.to raise_error(LoadError, "missing dependency")
    expect(sibling).to be_a(Thread)
    expect(sibling).not_to be_alive
  end
end
