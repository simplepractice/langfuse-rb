# frozen_string_literal: true

require "delegate"
require "spec_helper"

RSpec.describe Langfuse::BatchedEvaluation do
  let(:client) { Langfuse.client }
  let(:evaluator) { ->(output:, **) { { name: "length", value: output.size } } }
  let(:options) { { evaluators: [evaluator], trace_id: "trace", limit: 3 } }
  let(:writes) { [] }
  let(:headers) { { "Content-Type" => "application/json" } }

  def page(ids, cursor: nil, after: nil, status: 200, limit: 3)
    rows = ids.map { |id| { traceId: "trace", id: id, output: "stored-#{id}" } }
    query = { traceId: "trace", fields: "core,basic,io,metadata", limit: limit.to_s, cursor: cursor }.compact
    stub_request(:get, "https://cloud.langfuse.com/api/public/v2/observations")
      .with(query: query)
      .to_return(status: status, body: { data: rows, meta: { cursor: after } }.to_json, headers: headers)
  end

  def accept_scores(fail_at: nil)
    stub_request(:post, "https://cloud.langfuse.com/api/public/scores").to_return do |request|
      writes << JSON.parse(request.body).fetch(0)
      body = writes.size == fail_at ? {} : { message: "Accepted" }
      { status: 202, body: body.to_json, headers: headers }
    end
  end

  it "follows short and empty pages and scores the original observations without tracing" do
    page(["one"], after: "a")
    page([], cursor: "a", after: "b")
    page(["two"], cursor: "b")
    accept_scores
    expect(Langfuse).not_to receive(:observe)

    result = client.run_batched_evaluation(**options)
    expect(result.failures).to be_empty
    expect(result.items_processed).to eq(2)
    expect(result.scores_created).to eq(2)
    expect(result.resume_token).to be_nil
    expect(writes.map { |s| s.values_at("traceId", "observationId", "value") })
      .to eq([["trace", "one", 10], ["trace", "two", 10]])
  end

  it "caps work within a page and replays a saved token with stable score IDs and timestamps" do
    page(%w[a b c], after: "next")
    last = page(["d"], cursor: "next")
    accept_scores
    first = client.run_batched_evaluation(**options, max_items: 1)
    expect(first.items_processed).to eq(1)
    expect(first.resume_token).not_to include("stored-a")
    expect(last).not_to have_been_requested

    2.times do
      result = client.run_batched_evaluation(**options, resume_from: first.resume_token)
      expect(result.items_processed).to eq(3)
      expect(result.resume_token).to be_nil
    end
    expect(writes.map { |s| s["observationId"] }).to eq(%w[a b c d b c d])
    expect(writes.first(4).map { |s| s["id"] }.uniq.size).to eq(4)
    expect(writes.last(3)).to eq(writes[1, 3])
  end

  it "resumes at the failed row when a score in an array is not acknowledged" do
    page(%w[a b c])
    accept_scores(fail_at: 4)
    scores = lambda do |**|
      [Langfuse::Evaluation.new(name: "quality", value: 1), { "name" => "other", "value" => 0 }]
    end
    args = options.merge(evaluators: [scores])
    partial = client.run_batched_evaluation(**args)
    expect(partial.items_processed).to eq(1)
    expect(partial.scores_created).to eq(3)
    expect(partial.failures.first.observation_id).to eq("b")
    expect(partial.failures.first.error).to be_a(Langfuse::BatchDeliveryError)

    resumed = client.run_batched_evaluation(**args, resume_from: partial.resume_token)
    expect(resumed.items_processed).to eq(2)
    expect(resumed.resume_token).to be_nil
    expect(writes.map { |s| s["observationId"] }).to eq(%w[a a b b b b c c])
    expect(writes[2, 2]).to eq(writes[4, 2])
    expect(writes[2]["id"]).not_to eq(writes[3]["id"])
  end

  it "stops on mapper failure and protects the original IDs from mapper mutation" do
    page(%w[a b])
    accept_scores
    partial = client.run_batched_evaluation(**options) do |row|
      raise ArgumentError, "missing output" if row["id"] == "b"

      row["id"].replace("other")
      { output: "mapped" }
    end
    expect(partial.failures.first.error).to be_an(ArgumentError)
    expect(writes.first).to include("observationId" => "a", "value" => 6)
    result = client.run_batched_evaluation(**options, resume_from: partial.resume_token)
    expect(result.items_processed).to eq(1)
    expect(writes.last["observationId"]).to eq("b")
  end

  it "resumes at the unread cursor after a fetch error" do
    first = page(["a"], after: "next")
    page([], cursor: "next", status: 400)
    accept_scores
    partial = client.run_batched_evaluation(**options)
    expect(partial.failures.first.error).to be_a(Langfuse::ApiError)
    page(["b"], cursor: "next", after: "")
    result = client.run_batched_evaluation(**options, resume_from: partial.resume_token)
    expect(result.resume_token).to be_nil
    expect(first).to have_been_requested.once
    expect(writes.map { |s| s["observationId"] }).to eq(%w[a b])
  end

  it "carries confirmations across short pages and a failed restart without running them again" do
    page(%w[a b c])
    accept_scores
    first = client.run_batched_evaluation(**options, max_items: 2)
    page(["a"], after: "short")
    page([], cursor: "short", after: "empty")
    page([], cursor: "empty", status: 400)
    second = client.run_batched_evaluation(**options, resume_from: first.resume_token)
    expect(second.items_processed).to eq(0)
    expect(second.failures.first.error).to be_a(Langfuse::ApiError)

    page(%w[b c], cursor: "empty")
    mapped = []
    last = client.run_batched_evaluation(**options, resume_from: second.resume_token, max_items: 1) do |row|
      mapped << row.fetch("id")
      { output: row.fetch("output") }
    end
    expect(mapped).to eq(["c"])
    expect(last.resume_token).to be_nil
    expect(writes.map { |s| s["observationId"] }).to eq(%w[a b c])
  end

  it "retries only the unacknowledged row after reducing the page size" do
    page(%w[a b c])
    accept_scores(fail_at: 3)
    first = client.run_batched_evaluation(**options)
    expect(first.items_processed).to eq(2)
    page(["a"], limit: 1, after: "a")
    page(["b"], limit: 1, cursor: "a", after: "b")
    page(["c"], limit: 1, cursor: "b")
    resumed = client.run_batched_evaluation(**options, limit: 1, resume_from: first.resume_token)
    expect(resumed.items_processed).to eq(1)
    expect(resumed.scores_created).to eq(1)
    expect(writes.map { |s| s["observationId"] }).to eq(%w[a b c c])
    expect(writes.last).to eq(writes[2])
  end

  it "stops exactly on a page boundary without prefetching" do
    page(%w[a b c], after: "next")
    last = page(%w[d e f], cursor: "next")
    accept_scores
    first = client.run_batched_evaluation(**options, max_items: 3)
    expect(first.resume_token).not_to be_nil
    expect(last).not_to have_been_requested
    result = client.run_batched_evaluation(**options, max_items: 3, resume_from: first.resume_token)
    expect(result.resume_token).to be_nil
    expect(writes.map { |s| s["observationId"] }).to eq(%w[a b c d e f])
  end

  it "distinguishes same-name scores across positions, evaluators and runs while replaying stable writes" do
    page(["a"])
    accept_scores
    score = ->(**) { [{ name: "quality", value: 1 }, { name: "quality", value: 0 }] }
    args = options.merge(evaluators: [score, score])
    start = client.run_batched_evaluation(**args, max_items: 0).resume_token
    allow(Time).to receive(:now).and_return(Time.now + 60)
    [start, start, nil].each do |token|
      result = client.run_batched_evaluation(**args, resume_from: token)
      expect(result.scores_created).to eq(4)
    end
    expect(writes.first(4)).to eq(writes[4, 4])
    expect(writes.map { |s| s.fetch("id") }.uniq.size).to eq(8)
    expect(writes.first.fetch("timestamp")).not_to eq(writes.last.fetch("timestamp"))
  end

  it "rejects a checkpoint when fields, evaluator count or project change" do
    token = client.run_batched_evaluation(**options, max_items: 0).resume_token
    [{ fields: "core" }, { evaluators: [evaluator, evaluator] }].each do |change|
      expect do
        client.run_batched_evaluation(**options, **change, resume_from: token)
      end.to raise_error(ArgumentError, /resume_from/)
    end
    client.config.public_key = "other"
    expect do
      client.run_batched_evaluation(**options, resume_from: token)
    end.to raise_error(ArgumentError, /resume_from/)
  end

  it "accepts omitted optional filters forwarded as nil" do
    token = client.run_batched_evaluation(**options, max_items: 0).resume_token
    page([])
    result = client.run_batched_evaluation(**options, filter: nil, cursor: nil, resume_from: token)
    expect(result.failures).to be_empty
  end

  it "returns a checkpoint on a first-page failure and rejects non-hash mappings" do
    page([], status: 400)
    first = client.run_batched_evaluation(**options)
    expect(first.failures.first.trace_id).to be_nil
    expect(first.failures.first.error).to be_a(Langfuse::ApiError)
    expect(first.resume_token).not_to be_nil
    page(["x"])
    resumed = client.run_batched_evaluation(**options, resume_from: first.resume_token) { :invalid }
    expect(resumed.failures.first.error).to be_an(ArgumentError)
    expect(resumed.failures.first.observation_id).to eq("x")
    expect(resumed.resume_token).not_to be_nil
  end

  it "fails before reading or invoking callbacks when scoring is disabled and resumes when enabled" do
    request = page(["a"])
    accept_scores
    Langfuse.configuration.tracing_enabled = false
    start = client.run_batched_evaluation(**options, max_items: 0)
    expect(start.failures).to be_empty
    expect(start.resume_token).not_to be_nil
    allow(evaluator).to receive(:call).and_call_original
    result = client.run_batched_evaluation(**options, resume_from: start.resume_token) { raise "unexpected mapping" }
    expect(evaluator).not_to have_received(:call)
    expect(result.items_processed).to eq(0)
    expect(result.scores_created).to eq(0)
    expect(result.resume_token).not_to be_nil
    expect(result.failures.first.error).to be_a(Langfuse::ConfigurationError)
    expect(request).not_to have_been_requested

    Langfuse.configuration.tracing_enabled = true
    resumed = client.run_batched_evaluation(**options, resume_from: result.resume_token)
    expect(evaluator).to have_received(:call).once
    expect(resumed.scores_created).to eq(1)
    expect(request).to have_been_requested.once
  end

  it "keeps the row retryable if the evaluator disables telemetry" do
    page(["a"])
    disable = lambda do |**|
      Langfuse.configuration.tracing_enabled = false
      { name: "length", value: 8 }
    end
    result = client.run_batched_evaluation(**options, evaluators: [disable])
    expect(result.items_processed).to eq(0)
    expect(result.scores_created).to eq(0)
    expect(result.resume_token).not_to be_nil
    expect(result.failures.first.error).to be_a(Langfuse::ApiError)
  end

  it "distinguishes an omitted evaluation from an invalid result" do
    page(%w[a b])
    evaluate = ->(output:, **) { :unsupported if output == "stored-b" }
    result = client.run_batched_evaluation(**options, evaluators: [evaluate])
    expect(result.items_processed).to eq(1)
    expect(result.scores_created).to eq(0)
    expect(result.failures.first.observation_id).to eq("b")
    expect(result.failures.first.error).to be_an(ArgumentError)
  end

  it "returns a reusable start token with a zero budget and rejects changed bounds" do
    first = client.run_batched_evaluation(**options, max_items: 0)
    expect(first.items_processed).to eq(0)
    expect do
      client.run_batched_evaluation(**options, trace_id: "elsewhere", resume_from: first.resume_token)
    end.to raise_error(ArgumentError, /resume_from/)
    page(["x"])
    accept_scores
    expect(client.run_batched_evaluation(**options, resume_from: first.resume_token).items_processed).to eq(1)
  end

  it "resumes date and time wrappers using exactly the bounds sent to the API" do
    start = DateTime.iso8601("2026-01-01T00:00:00.123456Z")
    finish = SimpleDelegator.new(Time.utc(2026, 1, 2, 0, 0, 0, 654_321))
    bounds = { from_start_time: start, to_start_time: finish, evaluators: [evaluator] }
    token = client.run_batched_evaluation(**bounds, max_items: 0).resume_token
    expect do
      client.run_batched_evaluation(**bounds, from_start_time: start + Rational(1, 86_400_000), resume_from: token)
    end.to raise_error(ArgumentError, /resume_from/)

    wire = { from_start_time: start.to_time.iso8601(6), to_start_time: finish.to_time.iso8601(6) }
    stub_request(:get, "https://cloud.langfuse.com/api/public/v2/observations")
      .with(query: hash_including(fromStartTime: wire[:from_start_time], toStartTime: wire[:to_start_time]))
      .to_return(status: 200, body: { data: [] }.to_json, headers: headers)
    result = client.run_batched_evaluation(**wire, evaluators: [evaluator], resume_from: token, timeout: 30)
    expect(result.failures).to be_empty
  end

  it "retries evaluator failures without advancing past the affected observation" do
    page(["a"])
    args = options.merge(evaluators: [->(**) { raise IOError }])
    result = client.run_batched_evaluation(**args)
    expect(result.failures.first.error).to be_an(IOError)
    expect(result.items_processed).to eq(0)
    accept_scores
    resumed = client.run_batched_evaluation(**options, resume_from: result.resume_token)
    expect(resumed.scores_created).to eq(1)
    expect(writes.first["observationId"]).to eq("a")
  end

  it "rejects invalid or unbounded jobs before reading observations" do
    [{ trace_id: nil }, { evaluators: [] }, { max_items: -1 }, { resume_from: "broken" },
     { filter: "[]" }, { cursor: "unsafe" }, { limit: 0 }].each do |override|
      expect { client.run_batched_evaluation(**options, **override) }.to raise_error(ArgumentError)
    end
  end
end
