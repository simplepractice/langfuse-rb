# frozen_string_literal: true

require "delegate"
require "spec_helper"

RSpec.describe Langfuse::BatchedEvaluation do
  let(:client) { Langfuse.client }
  let(:evaluator) { ->(output:, **) { { name: "length", value: output.size } } }
  let(:options) { { evaluators: [evaluator], trace_id: "trace", limit: 3 } }
  let(:writes) { [] }
  let(:headers) { { "Content-Type" => "application/json" } }

  def page(ids, cursor: nil, after: nil, status: 200)
    rows = ids.map { |id| { traceId: "trace", id: id, output: "stored-#{id}" } }
    query = { traceId: "trace", fields: "core,basic,io,metadata", limit: "3", cursor: cursor }.compact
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

  it "keeps an unconfirmed write retryable when telemetry is disabled" do
    page(["a"])
    Langfuse.configuration.tracing_enabled = false
    result = client.run_batched_evaluation(**options)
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
