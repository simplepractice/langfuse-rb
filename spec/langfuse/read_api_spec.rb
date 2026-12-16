# frozen_string_literal: true

RSpec.describe Langfuse::ReadApi do
  let(:base_url) { "https://cloud.langfuse.com" }
  let(:api_client) do
    Langfuse::ApiClient.new(
      public_key: "pk_test_123",
      secret_key: "sk_test_456",
      base_url: base_url,
      timeout: 10
    )
  end

  let(:client) do
    config = Langfuse::Config.new do |c|
      c.public_key = "pk_test_123"
      c.secret_key = "sk_test_456"
      c.base_url = base_url
    end
    Langfuse::Client.new(config)
  end

  let(:from_time) { Time.utc(2026, 7, 1, 0, 0, 0) }
  let(:to_time) { Time.utc(2026, 7, 2, 0, 0, 0) }

  def stub_json_get(path, query:, body:, status: 200)
    stub_request(:get, "#{base_url}#{path}")
      .with(query: query)
      .to_return(
        status: status,
        body: body.to_json,
        headers: { "Content-Type" => "application/json" }
      )
  end

  describe "#list_observations" do
    let(:observations_response) do
      {
        "data" => [
          { "id" => "obs-1", "traceId" => "trace-1", "type" => "GENERATION" },
          { "id" => "obs-2", "traceId" => "trace-1", "type" => "SPAN" }
        ],
        "meta" => { "cursor" => "bmV4dC1wYWdl", "limit" => 50 }
      }
    end

    context "with a bounded read" do
      before do
        stub_json_get(
          "/api/public/v2/observations",
          query: { fromStartTime: from_time.iso8601, toStartTime: to_time.iso8601 },
          body: observations_response
        )
      end

      it "preserves the full data and meta envelope" do
        result = api_client.list_observations(from_start_time: from_time, to_start_time: to_time)
        expect(result["data"].size).to eq(2)
        expect(result.dig("meta", "cursor")).to eq("bmV4dC1wYWdl")
      end

      it "serializes Time bounds to ISO 8601" do
        api_client.list_observations(from_start_time: from_time, to_start_time: to_time)
        expect(
          a_request(:get, "#{base_url}/api/public/v2/observations")
            .with(query: { fromStartTime: from_time.iso8601, toStartTime: to_time.iso8601 })
        ).to have_been_made.once
      end

      it "passes pre-formatted string bounds through unchanged" do
        api_client.list_observations(
          from_start_time: from_time.iso8601, to_start_time: to_time.iso8601
        )
        expect(
          a_request(:get, "#{base_url}/api/public/v2/observations")
            .with(query: { fromStartTime: from_time.iso8601, toStartTime: to_time.iso8601 })
        ).to have_been_made.once
      end
    end

    context "with filters and field selection" do
      let(:query) do
        {
          fromStartTime: from_time.iso8601, toStartTime: to_time.iso8601,
          fields: "core,basic,usage", cursor: "Y3Vyc29y", limit: "100",
          type: "GENERATION", userId: "user-1", name: "chat", level: "ERROR",
          parentObservationId: "parent-1", isRootObservation: "true",
          sessionId: "session-1", version: "1.0", expandMetadata: "key1,key2"
        }
      end

      before do
        stub_json_get(
          "/api/public/v2/observations",
          query: hash_including(query),
          body: observations_response
        )
      end

      it "maps snake_case keywords to camelCase query params" do
        api_client.list_observations(
          from_start_time: from_time, to_start_time: to_time,
          fields: "core,basic,usage", cursor: "Y3Vyc29y", limit: 100,
          type: "GENERATION", user_id: "user-1", name: "chat", level: "ERROR",
          parent_observation_id: "parent-1", is_root_observation: true,
          environment: %w[production staging], session_id: "session-1",
          version: "1.0", expand_metadata: "key1,key2"
        )
        expect(
          a_request(:get, "#{base_url}/api/public/v2/observations")
            .with(query: hash_including(query))
        ).to have_been_made.once
      end

      it "encodes environments as repeated query keys" do
        captured_query = nil
        stubs = Faraday::Adapter::Test::Stubs.new
        stubs.get("/api/public/v2/observations") do |request|
          captured_query = request.url.query
          [200, { "Content-Type" => "application/json" }, observations_response.to_json]
        end
        connection = Faraday.new(base_url) do |faraday|
          faraday.response :json, content_type: /\bjson$/
          faraday.adapter :test, stubs
        end
        allow(api_client).to receive(:connection).and_return(connection)

        api_client.list_observations(
          from_start_time: from_time,
          to_start_time: to_time,
          environment: %w[production staging]
        )

        environment_pairs = URI.decode_www_form(captured_query)
                               .select { |key, _value| key.start_with?("environment") }

        expect(environment_pairs).to eq(
          [%w[environment production], %w[environment staging]]
        )
      end
    end

    context "with a structured filter" do
      let(:filter_json) { '[{"type":"string","column":"id","operator":"=","value":"obs-1"}]' }

      before do
        stub_json_get(
          "/api/public/v2/observations",
          query: hash_including(filter: filter_json),
          body: observations_response
        )
      end

      it "passes the filter JSON through to the query string" do
        api_client.list_observations(
          from_start_time: from_time, to_start_time: to_time, filter: filter_json
        )
        expect(
          a_request(:get, "#{base_url}/api/public/v2/observations")
            .with(query: hash_including(filter: filter_json))
        ).to have_been_made.once
      end
    end

    context "when logical root status is false" do
      before do
        stub_json_get(
          "/api/public/v2/observations",
          query: {
            fromStartTime: from_time.iso8601,
            toStartTime: to_time.iso8601,
            isRootObservation: "false"
          },
          body: observations_response
        )
      end

      it "preserves false in the query params" do
        api_client.list_observations(
          from_start_time: from_time,
          to_start_time: to_time,
          is_root_observation: false
        )

        expect(
          a_request(:get, "#{base_url}/api/public/v2/observations")
            .with(query: hash_including(isRootObservation: "false"))
        ).to have_been_made.once
      end
    end

    context "with a trace-scoped read" do
      before do
        stub_json_get(
          "/api/public/v2/observations",
          query: { traceId: "trace-1" },
          body: observations_response
        )
      end

      it "allows omitting start-time bounds when trace_id is provided" do
        result = api_client.list_observations(trace_id: "trace-1")
        expect(result["data"].size).to eq(2)
      end
    end

    context "with an unbounded read" do
      it "rejects a read with no bounds and no trace_id" do
        expect { api_client.list_observations }
          .to raise_error(ArgumentError, /from_start_time and to_start_time are required/)
      end

      it "rejects a read missing one bound" do
        expect { api_client.list_observations(from_start_time: from_time) }
          .to raise_error(ArgumentError, /from_start_time and to_start_time are required/)
      end

      it "rejects a blank trace_id as absent" do
        expect { api_client.list_observations(trace_id: "  ") }
          .to raise_error(ArgumentError, /from_start_time and to_start_time are required/)
      end

      it "rejects blank string bounds as absent" do
        expect { api_client.list_observations(from_start_time: "", to_start_time: "") }
          .to raise_error(ArgumentError, /from_start_time and to_start_time are required/)
      end

      it "rejects false bounds as absent" do
        expect { api_client.list_observations(from_start_time: false, to_start_time: false) }
          .to raise_error(ArgumentError, /from_start_time and to_start_time are required/)
      end

      it "rejects truthy non-string trace ids as absent" do
        expect { api_client.list_observations(trace_id: []) }
          .to raise_error(ArgumentError, /from_start_time and to_start_time are required/)
      end

      it "rejects truthy non-time bounds as absent" do
        expect { api_client.list_observations(from_start_time: [], to_start_time: {}) }
          .to raise_error(ArgumentError, /from_start_time and to_start_time are required/)
      end

      it "does not issue an HTTP request" do
        expect { api_client.list_observations }.to raise_error(ArgumentError)

        expect(a_request(:get, "#{base_url}/api/public/v2/observations")).not_to have_been_made
      end
    end

    context "when authentication fails" do
      before do
        stub_json_get(
          "/api/public/v2/observations",
          query: hash_including({}),
          body: { message: "Unauthorized" },
          status: 401
        )
      end

      it "raises UnauthorizedError" do
        expect { api_client.list_observations(from_start_time: from_time, to_start_time: to_time) }
          .to raise_error(Langfuse::UnauthorizedError)
      end
    end

    context "when Langfuse v4 is unavailable" do
      before do
        stub_json_get(
          "/api/public/v2/observations",
          query: hash_including({}),
          body: { message: "Not found" },
          status: 404
        )
      end

      it "raises NotFoundError rather than falling back to legacy endpoints" do
        expect { api_client.list_observations(from_start_time: from_time, to_start_time: to_time) }
          .to raise_error(Langfuse::NotFoundError)
        expect(a_request(:get, "#{base_url}/api/public/traces")).not_to have_been_made
      end
    end
  end

  describe "#query_metrics" do
    let(:metrics_query) do
      {
        view: "observations",
        metrics: [{ measure: "count", aggregation: "count" }],
        fromTimestamp: from_time.iso8601,
        toTimestamp: to_time.iso8601
      }
    end
    let(:metrics_response) { { "data" => [{ "count_count" => "42" }] } }

    before do
      stub_json_get(
        "/api/public/v2/metrics",
        query: { query: JSON.generate(metrics_query) },
        body: metrics_response
      )
    end

    it "JSON-encodes a Hash query into the query parameter" do
      result = api_client.query_metrics(query: metrics_query)
      expect(result["data"]).to eq([{ "count_count" => "42" }])
    end

    it "passes a pre-encoded JSON string through unchanged" do
      api_client.query_metrics(query: JSON.generate(metrics_query))
      expect(
        a_request(:get, "#{base_url}/api/public/v2/metrics")
          .with(query: { query: JSON.generate(metrics_query) })
      ).to have_been_made.once
    end

    it "rejects non-Hash, non-String queries" do
      expect { api_client.query_metrics(query: [1, 2]) }
        .to raise_error(ArgumentError, /query must be a Hash or JSON String/)
    end

    context "when authentication fails" do
      before do
        stub_json_get(
          "/api/public/v2/metrics",
          query: hash_including({}),
          body: { message: "Unauthorized" },
          status: 401
        )
      end

      it "raises UnauthorizedError" do
        expect { api_client.query_metrics(query: metrics_query) }
          .to raise_error(Langfuse::UnauthorizedError)
      end
    end
  end

  describe "#list_scores" do
    let(:scores_response) do
      {
        "data" => [
          { "id" => "score-1", "name" => "quality", "dataType" => "NUMERIC", "value" => 0.85 },
          { "id" => "score-2", "name" => "passed", "dataType" => "BOOLEAN", "value" => true },
          { "id" => "score-3", "name" => "output", "dataType" => "CORRECTION", "value" => "fixed output" }
        ],
        "meta" => { "cursor" => "bmV4dA", "limit" => 50 }
      }
    end

    context "with a successful response" do
      before do
        stub_json_get(
          "/api/public/v3/scores",
          query: hash_including({}),
          body: scores_response
        )
      end

      it "preserves the full data and meta envelope" do
        result = api_client.list_scores
        expect(result["data"].size).to eq(3)
        expect(result.dig("meta", "cursor")).to eq("bmV4dA")
      end

      it "preserves polymorphic score values" do
        values = api_client.list_scores["data"].map { |score| score["value"] }
        expect(values).to eq([0.85, true, "fixed output"])
      end
    end

    context "with filters" do
      let(:query) do
        {
          limit: "25", cursor: "Y3Vyc29y", fields: "subject,details",
          id: "score-1,score-2", name: "quality", source: "API",
          dataType: "CORRECTION", environment: "production",
          configId: "cfg-1", queueId: "queue-1", authorUserId: "user-1",
          traceId: "trace-1", observationId: "obs-1",
          fromTimestamp: from_time.iso8601, toTimestamp: to_time.iso8601
        }
      end

      before do
        stub_json_get("/api/public/v3/scores", query: query, body: scores_response)
      end

      it "maps snake_case keywords to camelCase query params" do
        api_client.list_scores(
          limit: 25, cursor: "Y3Vyc29y", fields: "subject,details",
          id: "score-1,score-2", name: "quality", source: "API",
          data_type: "CORRECTION", environment: "production",
          config_id: "cfg-1", queue_id: "queue-1", author_user_id: "user-1",
          trace_id: "trace-1", observation_id: "obs-1",
          from_timestamp: from_time, to_timestamp: to_time
        )
        expect(
          a_request(:get, "#{base_url}/api/public/v3/scores").with(query: query)
        ).to have_been_made.once
      end
    end

    context "with numeric value bounds" do
      before do
        stub_json_get(
          "/api/public/v3/scores",
          query: { dataType: "NUMERIC", valueMin: "0.5", valueMax: "1" },
          body: scores_response
        )
      end

      it "sends valueMin and valueMax" do
        api_client.list_scores(data_type: "NUMERIC", value_min: 0.5, value_max: 1)
        expect(
          a_request(:get, "#{base_url}/api/public/v3/scores")
            .with(query: { dataType: "NUMERIC", valueMin: "0.5", valueMax: "1" })
        ).to have_been_made.once
      end
    end

    context "when authentication fails" do
      before do
        stub_json_get(
          "/api/public/v3/scores",
          query: hash_including({}),
          body: { message: "Unauthorized" },
          status: 401
        )
      end

      it "raises UnauthorizedError" do
        expect { api_client.list_scores }.to raise_error(Langfuse::UnauthorizedError)
      end
    end
  end

  describe "#each_observation_page" do
    def stub_page(cursor:, limit:, ids:, next_cursor: nil)
      stub_json_get(
        "/api/public/v2/observations",
        query: { traceId: "trace", fields: "core", limit: limit.to_s, cursor: cursor }.compact,
        body: { data: ids.map { |id| { id: id } }, meta: { cursor: next_cursor }.compact }
      )
    end

    it "yields short and empty pages until the cursor is absent" do
      stub_page(cursor: nil, limit: 50, ids: [1], next_cursor: "a")
      stub_page(cursor: "a", limit: 50, ids: [], next_cursor: "b")
      stub_page(cursor: "b", limit: 50, ids: [2])

      pages = []
      client.each_observation_page(trace_id: "trace", fields: "core") { |page| pages << page }
      expect(pages.map { |page| page["data"].size }).to eq([1, 0, 1])
    end

    it "rejects malformed pages before yielding with or without a row budget" do
      invalid = [{}, { data: nil }, { data: Array.new(51) }, { data: [], meta: [] }, { data: [], meta: { cursor: 42 } }]
      invalid.each do |body|
        stub_json_get("/api/public/v2/observations", query: { traceId: "trace", limit: "50" }, body: body)
        [nil, 50].each do |budget|
          pages = client.each_observation_page(trace_id: "trace", max_items: budget)
          expect { pages.next }.to raise_error(Langfuse::ApiError, /observation page/i)
        end
      end
    end

    it "fetches only the first matching page when chained lazily" do
      stub_page(cursor: nil, limit: 50, ids: [1], next_cursor: "a")
      scan = client.each_observation_page(trace_id: "trace", fields: "core")
      expect(scan.lazy.select { |page| page["data"].any? }.first["data"]).to eq([{ "id" => 1 }])
      expect(a_request(:get, %r{/observations})).to have_been_made.once
    end

    it "rejects a repeated continuation cursor instead of retrying an empty page indefinitely" do
      stub_page(cursor: nil, limit: 2, ids: [1], next_cursor: "a")
      stub_page(cursor: "a", limit: 1, ids: [], next_cursor: "a")
      pages = client.each_observation_page(trace_id: "trace", fields: "core", limit: 2, max_items: 2)

      expect(pages.next["data"]).to eq([{ "id" => 1 }])
      expect { pages.next }.to raise_error(Langfuse::ApiError, /cursor/)
      expect(a_request(:get, %r{/observations})).to have_been_made.twice
    end

    it "requests only the remaining rows and resumes from the unmodified cursor" do
      stub_page(cursor: "start", limit: 2, ids: [1, 2], next_cursor: "a")
      stub_page(cursor: "a", limit: 1, ids: [], next_cursor: "b")
      stub_page(cursor: "b", limit: 1, ids: [3], next_cursor: "c")
      scan = client.each_observation_page(trace_id: "trace", fields: "core", limit: 2, max_items: 3, cursor: "start")
      expect(scan).to be_an(Enumerator)
      expect(a_request(:get, %r{/observations})).not_to have_been_made
      pages = scan.to_a
      expect(pages.flat_map { |page| page["data"] }.map { |row| row["id"] }).to eq([1, 2, 3])
      cursor = pages.last.dig("meta", "cursor")
      expect(cursor).to eq("c")

      stub_page(cursor: "c", limit: 50, ids: [4], next_cursor: "")
      resumed = client.each_observation_page(trace_id: "trace", fields: "core", cursor: cursor)
      expect(resumed.to_a.last["data"]).to eq([{ "id" => 4 }])
    end

    it "sets the timeout per request and leaves the connections unchanged" do
      stub_page(cursor: nil, limit: 50, ids: [1])
      connections = [client.api_client.connection, client.api_client.send(:scan_connection)]
      original = connections.map { |connection| connection.options.timeout }
      timeouts = []
      connections.each do |connection|
        allow(connection).to receive(:run_request).and_wrap_original do |method, *args, &block|
          method.call(*args) do |request|
            block.call(request)
            timeouts << request.options.timeout
          end
        end
      end
      client.each_observation_page(trace_id: "trace", fields: "core").first
      client.each_observation_page(trace_id: "trace", fields: "core", timeout: 2.5).first
      client.each_observation_page(trace_id: "trace", fields: "core", timeout: nil).first
      client.list_observations(trace_id: "trace", fields: "core", limit: 50)
      expect(timeouts).to eq([60, 2.5, client.config.timeout, client.config.timeout])
      expect(connections.map { |connection| connection.options.timeout }).to eq(original)
    end

    it "sends a timed-out page once and leaves other retries unchanged" do
      slow = { query: hash_including(traceId: "slow") }
      timed_out = stub_request(:get, %r{/v2/observations}).with(slow).to_raise(Net::ReadTimeout)
      [{}, { timeout: nil }].each do |options|
        expect { client.each_observation_page(trace_id: "slow", **options).to_a }
          .to raise_error(Langfuse::ApiError, /HTTP request failed/)
      end
      expect { client.list_observations(trace_id: "slow", timeout: 2) }.to raise_error(Langfuse::ApiError)
      expect(timed_out).to have_been_made.times(3)

      expect { client.list_observations(trace_id: "slow") }.to raise_error(Langfuse::ApiError)
      expect(timed_out).to have_been_made.times(6)
    end

    it "keeps connection-failure retries and status handling for scan pages" do
      refused = stub_request(:get, %r{/v2/observations}).with(query: hash_including(traceId: "down"))
                                                        .to_raise(Errno::ECONNREFUSED)
      expect { client.each_observation_page(trace_id: "down").to_a }.to raise_error(Langfuse::ApiError)
      expect(refused).to have_been_made.times(3)

      busy = stub_request(:get, %r{/v2/observations}).with(query: hash_including(traceId: "busy"))
                                                     .to_return(status: 503, body: "{}")
      expect { client.list_observations(trace_id: "busy") }.to raise_error(Langfuse::ApiError, /503/)
      plain_attempts = WebMock::RequestRegistry.instance.times_executed(busy.request_pattern)
      expect { client.each_observation_page(trace_id: "busy").to_a }.to raise_error(Langfuse::ApiError, /503/)
      expect(busy).to have_been_made.times(plain_attempts * 2)
    end

    it "rejects invalid request timeouts before fetching single pages or scans" do
      [0, -1, "60", false, Float::NAN, Float::INFINITY, Complex(1, 1)].each do |timeout|
        expect { client.list_observations(trace_id: "trace", timeout: timeout) }
          .to raise_error(ArgumentError, /timeout/)
        expect { client.each_observation_page(trace_id: "trace", timeout: timeout) }
          .to raise_error(ArgumentError, /timeout/)
      end
    end

    it "treats an empty starting cursor as the first page" do
      stub_page(cursor: nil, limit: 50, ids: [1])
      expect(client.each_observation_page(trace_id: "trace", fields: "core", cursor: "").to_a.size).to eq(1)
      expect(a_request(:get, %r{/observations}).with(query: hash_including("cursor"))).not_to have_been_made
    end

    it "rejects missing bounds and unknown filters before returning an Enumerator" do
      expect { client.each_observation_page }.to raise_error(ArgumentError, /from_start_time/)
      expect { client.each_observation_page(from_start_time: from_time) }.to raise_error(ArgumentError, /to_start_time/)
      expect { client.each_observation_page(trace_id: "trace", bogus: 1, max_items: 0) }
        .to raise_error(ArgumentError, "unknown keyword: :bogus")
      expect { client.each_observation_page(trace_id: "trace", bogus: 1, other: 2) { nil } }
        .to raise_error(ArgumentError, "unknown keywords: :bogus, :other")
      expect(a_request(:get, %r{/observations})).not_to have_been_made
    end

    it "validates query bounds without fetching when the budget is zero" do
      expect(client.each_observation_page(trace_id: "trace", max_items: 0).to_a).to be_empty
      expect(client.each_observation_page(from_start_time: from_time, to_start_time: to_time, max_items: 0).to_a)
        .to be_empty
      expect { client.each_observation_page(max_items: 0) }.to raise_error(ArgumentError, /from_start_time/)
      expect { client.each_observation_page(from_start_time: from_time, max_items: 0) { nil } }
        .to raise_error(ArgumentError, /to_start_time/)
      expect(a_request(:get, %r{/observations})).not_to have_been_made
    end

    it "rejects unbounded scans and invalid options" do
      expect { client.each_observation_page }.to raise_error(ArgumentError, /from_start_time/)
      [{ limit: 0 }, { limit: 1001 }, { max_items: -1 }, { max_items: 0.5 }].each do |options|
        expect { client.each_observation_page(trace_id: "trace", **options) }.to raise_error(ArgumentError)
      end
    end

    it "propagates a later fetch error after yielding earlier pages" do
      stub_page(cursor: nil, limit: 50, ids: [1], next_cursor: "a")
      stub_json_get("/api/public/v2/observations",
                    query: { traceId: "trace", fields: "core", limit: "50", cursor: "a" }, body: {}, status: 401)
      pages = client.each_observation_page(trace_id: "trace", fields: "core")
      first = pages.next
      expect(first["data"].size).to eq(1)
      expect { pages.next }.to raise_error(Langfuse::UnauthorizedError)

      stub_page(cursor: "a", limit: 50, ids: [2])
      resumed = client.each_observation_page(trace_id: "trace", fields: "core", cursor: first.dig("meta", "cursor"))
      expect(resumed.next["data"]).to eq([{ "id" => 2 }])
    end
  end

  describe "Client delegation" do
    before do
      stub_request(:get, %r{#{base_url}/api/public/(v2/observations|v2/metrics|v3/scores)})
        .to_return(
          status: 200,
          body: { "data" => [], "meta" => {} }.to_json,
          headers: { "Content-Type" => "application/json" }
        )
    end

    it "exposes list_observations on the flat client API" do
      client.list_observations(from_start_time: from_time, to_start_time: to_time)
      expect(a_request(:get, %r{/api/public/v2/observations})).to have_been_made.once
    end

    it "exposes query_metrics on the flat client API" do
      client.query_metrics(query: { view: "observations" })
      expect(a_request(:get, %r{/api/public/v2/metrics})).to have_been_made.once
    end

    it "exposes list_scores on the flat client API" do
      client.list_scores(trace_id: "trace-1")
      expect(a_request(:get, %r{/api/public/v3/scores})).to have_been_made.once
    end
  end
end
