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
    caller = Thread.current
    result = runner(task: ->(_) { Thread.current.equal?(caller) }).execute
    expect(result.item_results.map(&:output)).to all(be(true))
  end

  it "validates the runner limit even for internal callers" do
    [0, -1, 1.5, nil].each do |limit|
      expect { runner(task: :input.to_proc).execute(max_concurrency: limit) }
        .to raise_error(ArgumentError, /max_concurrency/)
    end
  end

  %i[task evaluator].each do |callback|
    it "rejects incomplete results without aggregating when the #{callback} exits its worker" do
      aggregated = false
      aggregate = ->(**) { aggregated = true }
      task = lambda do |item|
        Thread.exit if callback == :task && item.input.zero?

        item.input
      end
      evaluator = ->(input:, **) { Thread.exit if callback == :evaluator && input.zero? }
      experiment = runner(task: task, evaluators: [evaluator], run_evaluators: [aggregate])

      expect { experiment.execute(max_concurrency: 2) }.to raise_error(Langfuse::Error, /worker exited/)
      expect(aggregated).to be(false)
    end
  end

  it "respects a caller that defers interrupts around the experiment" do
    ready = Queue.new
    release = Queue.new
    experiment = runner(task: lambda do |item|
      ready << true
      release.pop
      item.input
    end)
    completed = nil
    caller = Thread.new do
      Thread.handle_interrupt(Interrupt => :never) do
        completed = experiment.execute(max_concurrency: 2)
      end
    rescue Interrupt => e
      e
    end
    expect(ready.pop(timeout: 5)).to be(true)
    cancel = Interrupt.new("cancel")
    caller.raise(cancel)
    release.close

    expect(caller.join(5)).to eq(caller)
    expect(caller.value).to equal(cancel)
    expect(completed&.successes&.size).to eq(items.size)
  ensure
    release&.close
    caller&.join
  end

  it "waits for worker cleanup even when interrupted again during cancellation" do
    started = Queue.new
    cleaning = Queue.new
    release = Queue.new
    experiment = runner(task: lambda do |_item|
      started << Thread.current
      sleep
    ensure
      cleaning << true
      release.pop
    end)
    caller = Thread.new do
      experiment.execute(max_concurrency: 2)
    rescue Interrupt
      :cancelled
    end
    workers = Array.new(2) { started.pop(timeout: 5) }
    expect(workers).to all(be_a(Thread))
    caller.raise(Interrupt)
    2.times { expect(cleaning.pop(timeout: 5)).to be(true) }
    caller.raise(Interrupt)
    expect(caller.join(0.05)).to be_nil
    release.close
    expect(caller.join(5)).to eq(caller)
    expect(caller.value).to eq(:cancelled)
    expect(workers).to all(satisfy { |worker| !worker.alive? })
  ensure
    release&.close
    caller&.kill&.join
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

  it "inherits the caller's span and propagated attributes for each item" do
    task = lambda do |_item|
      span = OpenTelemetry::Trace.current_span.to_span_data
      [span.parent_span_id.unpack1("H*"), span.attributes["user.id"]]
    end

    Langfuse.observe("parent") do |parent|
      Langfuse.propagate_attributes(user_id: "caller") do
        result = runner(task: task).execute(max_concurrency: 2)
        expect(result.item_results.map(&:trace_id).uniq).to eq([parent.trace_id])
        expect(result.item_results.map(&:observation_id).uniq.size).to eq(items.size)
        expect(result.item_results.map(&:output).uniq).to eq([[parent.id, "caller"]])
        expect(OpenTelemetry::Trace.current_span).to equal(parent.otel_span)
      end
    end
  end

  it "delivers asynchronous task errors inside workers" do
    task = lambda do |item|
      if item.input.zero?
        worker = Thread.current
        Thread.new { worker.raise IOError, "deadline" }.join
      end
      item.input
    end
    result = runner(task: task).execute(max_concurrency: 2)

    expect(result.item_results.first.error).to be_an(IOError)
    expect(result.successes.map(&:output)).to eq([1, 2, 3, 4, 5])
  end

  it "cancels blocked workers and stops dispatch when the caller is interrupted" do
    started = Queue.new
    blocked = Queue.new
    experiment = runner(task: lambda do |_item|
      started << Thread.current
      blocked.pop
    end)
    caller = Thread.new do
      experiment.execute(max_concurrency: 2)
    rescue Interrupt => e
      e
    end
    workers = Array.new(2) { started.pop(timeout: 5) }
    expect(workers).to all(be_a(Thread))
    interrupt = Interrupt.new("cancel")
    caller.raise(interrupt)
    expect(caller.join(5)).to eq(caller)
    expect(caller.value).to equal(interrupt)
    expect(workers).to all(satisfy { |worker| !worker.alive? })
    expect(started).to be_empty
  ensure
    blocked.close
    caller&.join
  end

  it "stops dispatch before a failed task finishes trace cleanup" do
    started = Queue.new
    cleanup = Queue.new
    sibling = nil
    failure = LoadError.new("missing dependency")
    allow(Langfuse::TracedExecution).to receive(:call).and_wrap_original do |trace, **args|
      trace.call(**args)
    rescue LoadError
      # Hold the failing worker in trace cleanup until its sibling runs out of work.
      cleanup << true
      sibling.join(5)
      raise
    end
    task = lambda do |item|
      if item.input.zero?
        sibling = started.pop(timeout: 5)
        raise failure
      end

      started << Thread.current
      cleanup.pop(timeout: 5) if item.input == 1
      item.input
    end

    expect { runner(task: task).execute(max_concurrency: 2) }.to raise_error(failure)
    expect(started).to be_empty
    expect(sibling).not_to be_alive
  end

  it "stops dispatch while a failed evaluator unwinds its worker context" do
    started = Queue.new
    cleanup = Queue.new
    sibling = nil
    allow(OpenTelemetry::Context).to receive(:with_current).and_wrap_original do |attach, context, &block|
      attach.call(context, &block)
    rescue LoadError
      # Delay returning to the worker loop until its sibling has exhausted available work.
      cleanup << true
      sibling.join(5)
      raise
    end
    evaluator = lambda do |input:, **|
      if input.zero?
        sibling = started.pop(timeout: 5)
        raise LoadError, "missing evaluator"
      end

      started << Thread.current
      cleanup.pop(timeout: 5) if input == 1
      { name: "completed", value: input }
    end
    experiment = runner(task: :input.to_proc, evaluators: [evaluator])

    expect { experiment.execute(max_concurrency: 2) }.to raise_error(LoadError, "missing evaluator")
    expect(client).to have_received(:create_score).once.with(hash_including(name: "completed", value: 1))
    expect(started).to be_empty
  end

  it "finishes the claimed sibling and its score after observing a fatal failure" do
    started = Queue.new
    workers = []
    evaluator = ->(output:, **) { { name: "completed", value: output } }
    task = lambda do |item|
      gate = Queue.new
      started << gate
      raise LoadError, "missing dependency" if gate.pop(timeout: 5) == :fail

      item.input
    end
    experiment = runner(task: task, evaluators: [evaluator])

    # Park each worker inside its task. Release the sibling only when the caller
    # waits for it, after collecting the first worker's failure.
    allow(experiment).to receive(:start_worker).and_wrap_original do |start, *args|
      worker = start.call(*args)
      gate = started.pop(timeout: 5)
      action = workers.empty? ? :fail : :finish
      workers << worker
      allow(worker).to receive(:value).and_wrap_original do |wait|
        gate << action
        wait.call
      end
      worker
    end

    expect { experiment.execute(max_concurrency: 2) }.to raise_error(LoadError, "missing dependency")
    expect(client).to have_received(:create_score).once.with(hash_including(name: "completed", value: 1))
    expect(started).to be_empty
    expect(workers).to all(satisfy { |worker| !worker.alive? })
  end
end
