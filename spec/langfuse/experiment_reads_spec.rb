# frozen_string_literal: true

RSpec.describe Langfuse::ExperimentReads do
  let(:client) { Langfuse.client }
  let(:base_url) { "#{Langfuse.configuration.base_url}/api/public" }
  let(:start) { Time.utc(2026, 7, 1, 0, 0, 0, 123_456) }
  let(:page) { { "data" => [{ "id" => "entry" }], "meta" => { "cursor" => "next" } } }

  it "passes time bounds, experiment filters, cursor and score limit through the flat client" do
    query = {
      fromStartTime: "2026-07-01T00:00:00.123456Z", toStartTime: "2026-07-02T00:00:00Z",
      fields: "core,scores", id: "a,b", name: "daily", datasetId: "d", scoreLimit: "4",
      limit: "2", cursor: "last", filter: "[]"
    }
    stub_request(:get, "#{base_url}/experiments")
      .with(query: query)
      .to_return(body: page.to_json, headers: { "Content-Type" => "application/json" })

    response = client.list_experiments(
      from_start_time: start, to_start_time: "2026-07-02T00:00:00Z", id: "a,b", name: "daily",
      dataset_id: "d", fields: "core,scores", cursor: "last", limit: 2, score_limit: 4, filter: "[]"
    )
    expect(response).to eq(page)
  end

  it "maps item-specific filters and omits an optional upper bound" do
    query = {
      fromStartTime: "2026-07-01T00:00:00Z", experimentId: "a", experimentItemId: "b",
      experimentName: "daily", datasetId: "d", cursor: "last", fields: "io,scores",
      limit: "3", scoreLimit: "2", filter: "[]"
    }
    stub_request(:get, "#{base_url}/experiment-items")
      .with(query: query)
      .to_return(body: page.to_json, headers: { "Content-Type" => "application/json" })

    response = client.list_experiment_items(
      from_start_time: start.iso8601, experiment_id: "a", experiment_item_id: "b", experiment_name: "daily",
      dataset_id: "d", fields: "io,scores", limit: 3, score_limit: 2, cursor: "last", filter: "[]"
    )
    expect(response).to eq(page)
  end

  %i[list_experiments list_experiment_items].each do |method|
    it "preserves both fractional bounds for a zoned time proxy in #{method}" do
      # Model ActiveSupport::TimeWithZone without requiring Rails in the SDK.
      proxy = Struct.new(:to_time) do
        def is_a?(type) = type == Time || super
        def iso8601 = to_time.iso8601
      end
      from = proxy.new(start.getlocal("-07:00"))
      to = proxy.new((start + 60).getlocal("-07:00"))
      path = method == :list_experiments ? "experiments" : "experiment-items"
      query = { fromStartTime: "2026-07-01T00:00:00.123456Z", toStartTime: "2026-07-01T00:01:00.123456Z" }
      request = stub_request(:get, "#{base_url}/#{path}")
                .with(query: query)
                .to_return(body: page.to_json, headers: { "Content-Type" => "application/json" })

      client.public_send(method, from_start_time: from, to_start_time: to)
      expect(request).to have_been_requested.once
    end

    it "accepts DateTime and time-like bounds for #{method} without changing their instants" do
      from = DateTime.iso8601("2026-07-01T02:00:00.123456+02:00")
      to = Struct.new(:iso8601).new("2026-07-02T00:00:00Z")
      path = method == :list_experiments ? "experiments" : "experiment-items"
      stub_request(:get, "#{base_url}/#{path}")
        .with(query: { fromStartTime: start.iso8601(6), toStartTime: to.iso8601 })
        .to_return(body: page.to_json, headers: { "Content-Type" => "application/json" })

      expect(client.public_send(method, from_start_time: from, to_start_time: to)).to eq(page)
    end

    it "requires a lower bound for #{method} even when filtering by dataset" do
      expect { client.public_send(method, dataset_id: "dataset") }.to raise_error(ArgumentError)
      [nil, false, " "].each do |invalid|
        expect { client.public_send(method, from_start_time: invalid) }.to raise_error(ArgumentError)
      end
    end

    it "rejects bounds without a time and offset for #{method} before any request" do
      [Date.new(2026, 7, 1), "2026-07-01", "2026-07-01T00:00:00", 1_782_864_000].each do |invalid|
        expect { client.public_send(method, from_start_time: invalid) }
          .to raise_error(ArgumentError, /time and UTC offset/)
        expect { client.public_send(method, from_start_time: start, to_start_time: invalid) }
          .to raise_error(ArgumentError, /plain Date is not accepted/)
      end
      expect(WebMock).not_to have_requested(:get, /experiment/)
    end
  end

  # Rows verified against Langfuse Cloud: only an uppercase T, Z or +HH:MM offsets are accepted there.
  {
    "2026-12-15T10:00:00Z" => "2026-12-15T10:00:00Z",
    "2026-12-15T10:00:00z" => "2026-12-15T10:00:00Z",
    "2026-12-15t10:00:00Z" => "2026-12-15T10:00:00Z",
    "2026-12-15T10:00:00+00:00" => "2026-12-15T10:00:00+00:00",
    "2026-12-15T10:00:00-00:00" => "2026-12-15T10:00:00-00:00",
    "2026-12-15T10:00:00+00" => "2026-12-15T10:00:00+00:00",
    "2026-12-15T10:00:00+0000" => "2026-12-15T10:00:00+00:00",
    "2026-12-15T10:00:00+01" => "2026-12-15T10:00:00+01:00",
    "2026-12-15T10:00:00+0100" => "2026-12-15T10:00:00+01:00",
    "2026-12-15T10:00:00-08:00" => "2026-12-15T10:00:00-08:00",
    "2026-12-15T10:00:00+14:00" => "2026-12-15T10:00:00+14:00",
    "2026-12-15T10:00Z" => "2026-12-15T10:00:00Z",
    "2026-12-15T10:00+0100" => "2026-12-15T10:00:00+01:00",
    "2026-12-15T10:00:00.1Z" => "2026-12-15T10:00:00.1Z",
    "2026-12-15T10:00:00.123456789Z" => "2026-12-15T10:00:00.123456789Z",
    "2026-12-15T10:00:00.123456+0100" => "2026-12-15T10:00:00.123456+01:00"
  }.each do |written, sent|
    it "sends the string bound #{written} as #{sent}" do
      stub_request(:get, "#{base_url}/experiments").with(query: { fromStartTime: sent, toStartTime: sent })
                                                   .to_return(body: page.to_json)
      stub_request(:get, "#{base_url}/experiment-items").with(query: { fromStartTime: sent })
                                                        .to_return(body: page.to_json)

      client.list_experiments(from_start_time: written, to_start_time: written)
      client.list_experiment_items(from_start_time: Struct.new(:iso8601).new(written))
      expect(WebMock).to have_requested(:get, /experiment/).twice
    end
  end

  [
    "2026-12-15 10:00:00Z", "2026-12-15T10Z", "2026-12-15T10:00:00,123Z", "2026-12-15T24:00:00Z",
    "2026-12-15T23:59:60Z", "2026-12-15T25:00:00Z", "2026-12-15T10:60:00Z", "2026-13-15T10:00:00Z",
    "2026-02-30T10:00:00Z", "2026-W51-2T10:00:00Z", "2026-349T10:00:00Z", "20261215T100000Z",
    "2026-12-15T10:00:00+24:00", "2026-12-15T10:00:00+01:60", "2026-12-15T10:00:00+1",
    " 2026-12-15T10:00:00Z", "2026-12-15T10:00:00Z\n", "+002026-12-15T10:00:00Z", "yesterday"
  ].each do |invalid|
    it "rejects the string bound #{invalid.inspect} before any request" do
      expect { client.list_experiments(from_start_time: invalid) }.to raise_error(ArgumentError, /Experiment bounds/)
      expect { client.list_experiment_items(from_start_time: start, to_start_time: invalid) }
        .to raise_error(ArgumentError, /Experiment bounds/)
      expect(WebMock).not_to have_requested(:get, /experiment/)
    end
  end

  it "keeps Time, DateTime and zoned time instants with microsecond precision" do
    zoned = Class.new(Time).new(2026, 7, 1, 2, 0, Rational(123_456, 1_000_000), "+02:00")
    [start, start.getlocal("-08:00"), DateTime.iso8601("2026-07-01T02:00:00.123456+02:00"), zoned].each do |value|
      stub = stub_request(:get, "#{base_url}/experiments")
             .with(query: { fromStartTime: "2026-07-01T00:00:00.123456Z" }).to_return(body: page.to_json)
      client.list_experiments(from_start_time: value)
      expect(stub).to have_been_requested.once
      WebMock.reset!
    end
  end

  it "propagates API errors" do
    stub_request(:get, %r{/api/public/experiment-items}).to_return(status: 401)
    expect { client.list_experiment_items(from_start_time: start) }.to raise_error(Langfuse::UnauthorizedError)
  end
end
