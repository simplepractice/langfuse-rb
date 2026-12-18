# frozen_string_literal: true

RSpec.describe "Dataset versions and schemas" do
  let(:client) { Langfuse.client }
  let(:api) { "#{Langfuse.configuration.base_url}/api/public" }
  let(:headers) { { "Content-Type" => "application/json" } }
  let(:version) { "2026-05-03T09:30:00.123456Z" }
  let(:dataset) do
    {
      id: "dataset", name: "example", items: [{ id: "latest" }],
      inputSchema: { type: "string" }, expectedOutputSchema: { type: "boolean" }
    }
  end

  def stub_items(page:, pages:, limit: 50, **filters)
    body = {
      data: [
        { id: "row-#{page}", datasetId: "dataset", input: "original",
          version: "2026-04-01T00:00:00Z", updatedAt: "2026-05-04T00:00:00Z" }
      ],
      meta: { totalPages: pages }
    }
    query = { datasetName: "example", page: page.to_s, limit: limit.to_s, version: version, **filters }
    stub_request(:get, "#{api}/dataset-items").with(query: query).to_return(body: body.to_json, headers: headers)
  end

  it "sends JSON Schemas and exposes both on create and fetch" do
    stub_request(:post, "#{api}/v2/datasets")
      .with(body: dataset.slice(:name, :inputSchema, :expectedOutputSchema))
      .to_return(status: 201, body: dataset.to_json, headers: headers)
    stub_request(:get, "#{api}/v2/datasets/example").to_return(body: dataset.to_json, headers: headers)

    created = client.create_dataset(name: "example", input_schema: { type: "string" },
                                    expected_output_schema: { type: "boolean" })
    [created, client.get_dataset("example")].each do |response|
      expect(response.input_schema).to eq("type" => "string")
      expect(response.expected_output_schema).to eq("type" => "boolean")
      expect(response.version).to be_nil
      expect(response.items.first.id).to eq("latest")
    end
  end

  it "surfaces schema rejection from the API" do
    stub_request(:post, "#{api}/v2/datasets").to_return(
      status: 400, body: { message: "Invalid input schema" }.to_json, headers: headers
    )
    expect { client.create_dataset(name: "example", input_schema: { type: "bad" }) }
      .to raise_error(Langfuse::ApiError, /Invalid input schema/)
  end

  it "ignores latest embedded items and uses one frozen UTC snapshot for every page" do
    stub_request(:get, "#{api}/v2/datasets/example").to_return(body: dataset.to_json, headers: headers)
    requests = (1..2).map { |page| stub_items(page: page, pages: 2) }
    timestamp = Time.iso8601("2026-05-03T11:30:00.123456+02:00")
    pinned = client.get_dataset("example", version: timestamp)
    expect(timestamp.utc_offset).to eq(7200)
    expect(timestamp).not_to be_frozen
    expect(pinned.version).not_to equal(timestamp)
    expect(pinned.version).to be_frozen
    expect(pinned.version.iso8601(6)).to eq(version)
    expect(pinned.items.map(&:id)).to eq(%w[row-1 row-2])
    expect(pinned.items.map(&:dataset_version)).to all(eq(pinned.version))
    expect(pinned.items.first.version).to eq(Time.utc(2026, 4, 1))
    expect(pinned.items.first.updated_at).to eq(Time.utc(2026, 5, 4))
    expect(requests).to all(have_been_requested.once)
  end

  it "accepts a frozen timestamp without changing its offset" do
    timestamp = Time.iso8601("2026-05-03T11:30:00.123456+02:00").freeze
    expect(Langfuse::DatasetVersion.select(timestamp).time.iso8601(6)).to eq(version)
    expect(timestamp.utc_offset).to eq(7200)
  end

  it "does not freeze the UTC value cached by a zoned time" do
    # ActiveSupport::TimeWithZone returns its cached Time from getutc.
    timestamp = Time.iso8601("2026-05-03T11:30:00.123456+02:00")
    cached = timestamp.getutc
    allow(timestamp).to receive(:getutc).and_return(cached)

    snapshot = Langfuse::DatasetVersion.select(timestamp).time
    expect(snapshot).to eq(cached)
    expect(snapshot).to be_frozen
    expect(cached).not_to be_frozen
  end

  it "preserves source filters and page selection with a timestamp string" do
    stub_items(page: 2, pages: 3, limit: 1, sourceTraceId: "trace", sourceObservationId: "observation")
    items = client.list_dataset_items(
      dataset_name: "example", version: "2026-05-03T04:30:00.123456-05:00", page: 2, limit: 1,
      source_trace_id: "trace", source_observation_id: "observation"
    )
    expect(items.map(&:id)).to eq(["row-2"])
  end

  it "rejects malformed, leap-second or timezone-free versions before issuing requests" do
    invalid_versions = [
      "", "invalid", "2026-02-30T09:30:00Z", "2026-05-03T09:30:00", 42, false,
      "2026-05-03T09:30:00+25:00", "2026-05-03T09:30:00-04:61", "2026-05-03T24:00:00Z",
      "2026-05-03T09:30:60Z", "2016-12-31T23:59:60.123Z"
    ]
    invalid_versions.each do |invalid|
      expect { client.get_dataset("example", version: invalid) }.to raise_error(ArgumentError, /version/)
      expect { client.list_dataset_items(dataset_name: "example", version: invalid) }
        .to raise_error(ArgumentError, /version/)
    end
  end

  it "accepts the current instant and rejects future snapshots before requests or tasks" do
    now = Time.iso8601(version)
    allow(Time).to receive(:now).and_return(now)
    expect(Langfuse::DatasetVersion.select(version).time).to eq(now)

    future = (now + 1).getlocal("+02:00").iso8601(6)
    expect { client.get_dataset("example", version: future) }.to raise_error(ArgumentError, /future/)
    expect { client.list_dataset_items(dataset_name: "example", version: now + 1) }
      .to raise_error(ArgumentError, /future/)
    expect do
      client.run_experiment(name: "check", data: [{ input: "local" }], dataset_version: future,
                            task: ->(_) { raise "unexpected task" })
    end.to raise_error(ArgumentError, /future/)
    expect(a_request(:any, /./)).not_to have_been_made
  end

  it "keeps an accepted version when the clock moves backwards between pages" do
    now = Time.iso8601(version)
    allow(Time).to receive(:now) { now }
    (1..2).each { |page| stub_items(page: page, pages: 2) }
    allow(client.api_client).to receive(:list_dataset_items_paginated).and_wrap_original do |method, **options|
      method.call(**options).tap { now -= 60 }
    end

    items = client.list_dataset_items(dataset_name: "example", version: version)
    expect(items.map(&:id)).to eq(%w[row-1 row-2])
    expect(items.map { |item| Langfuse::DatasetVersion.format(item.dataset_version) }).to eq([version, version])
    expect { client.get_dataset("example", version: version) }.to raise_error(ArgumentError, /future/)
  end

  describe "when the clock moves backwards after snapshot selection" do
    let(:instant) { Time.iso8601(version) }

    before do
      allow(Time).to receive(:now).and_return(instant)
      stub_items(page: 1, pages: 1)
    end

    it "loads a pinned dataset but checks the clock on a new selection" do
      stub_request(:get, "#{api}/v2/datasets/example").to_return(body: dataset.to_json, headers: headers)
      pinned = client.get_dataset("example", version: version)
      allow(Time).to receive(:now).and_return(instant - 60)

      expect(pinned.items.first.dataset_version).to eq(instant)
      expect { client.list_dataset_items(dataset_name: "example", version: pinned.version) }
        .to raise_error(ArgumentError, /future/)
    end

    it "keeps the snapshot when delegating a single page to the API client" do
      allow(client.api_client).to receive(:list_dataset_items).and_wrap_original do |method, **options|
        allow(Time).to receive(:now).and_return(instant - 60)
        method.call(**options)
      end

      items = client.list_dataset_items(dataset_name: "example", version: version, page: 1, limit: 50)
      expect(items.first.dataset_version).to eq(instant)
    end

    it "runs a named experiment using the snapshot selected before fetching items" do
      stub_request(:get, "#{api}/projects").to_return(body: '{"data":[{"id":"project"}]}', headers: headers)
      allow(client).to receive(:list_dataset_items).and_wrap_original do |method, **options|
        allow(Time).to receive(:now).and_return(instant - 60)
        method.call(**options)
      end

      result = client.run_experiment(name: "named", dataset_name: "example", dataset_version: version,
                                     task: :dataset_version.to_proc)
      expect(result.item_results.first.output).to eq(instant)
    end

    it "links a completed task and a manual trace with the original timestamp" do
      item = client.list_dataset_items(dataset_name: "example", version: version).first
      link = stub_request(:post, "#{api}/dataset-run-items")
             .with(body: hash_including("datasetVersion" => version))
             .to_return(status: 201, body: "{}", headers: headers)

      output = item.run(run_name: "traced") do
        allow(Time).to receive(:now).and_return(instant - 60)
        "done"
      end
      item.link(trace_id: "trace", run_name: "manual")

      expect(output).to eq("done")
      expect(link).to have_been_requested.twice
      expect { client.create_dataset_run_item(dataset_item_id: item.id, run_name: "new", dataset_version: instant) }
        .to raise_error(ArgumentError, /future/)
    end
  end

  it "records the pinned timestamp on experiment roots and leaves children unversioned" do
    stub_request(:get, "#{api}/v2/datasets/example").to_return(body: dataset.to_json, headers: headers)
    stub_request(:get, "#{api}/projects").to_return(body: '{"data":[{"id":"project"}]}', headers: headers)
    stub_items(page: 1, pages: 1)
    key = "langfuse.experiment.item.version"
    root_versions = []
    child_versions = []
    task = lambda do |item|
      root_versions << OpenTelemetry::Trace.current_span.attributes[key]
      Langfuse.observe("child") { |child| child_versions << child.otel_span.attributes[key] }
      item.input
    end
    pinned = client.get_dataset("example", version: version)
    pinned.run_experiment(name: "wrapper", task: task)
    client.run_experiment(name: "named", dataset_name: "example", dataset_version: version, task: task)
    client.run_experiment(name: "local", data: [{ input: "local" }], task: task)

    expect(root_versions).to eq([version, version, nil])
    expect(child_versions).to eq([nil, nil, nil])
  end

  it "keeps the selected snapshot on explicit legacy links and traced item runs" do
    stub_items(page: 1, pages: 1)
    item = client.list_dataset_items(dataset_name: "example", version: version).first
    link = stub_request(:post, "#{api}/dataset-run-items")
           .with(body: hash_including("datasetVersion" => version, "datasetItemId" => "row-1"))
           .to_return(status: 201, body: "{}", headers: headers)

    item.link(trace_id: "trace", run_name: "manual")
    item.run(run_name: "traced") { "done" }

    expect(link).to have_been_requested.twice
  end

  describe "Marshal compatibility" do
    # Keep the original clientless Marshal dumps from langfuse-rb 0.12.4.
    def released_dump(name)
      path = File.expand_path("../fixtures/marshal/#{name}_0_12_4.marshal", __dir__)
      Marshal.load(File.binread(path)) # rubocop:disable Security/MarshalLoad
    end

    it "reads items from datasets that 0.12.4 serialized, with and without a populated cache" do
      %w[populated unpopulated].each do |name|
        restored = released_dump(name)
        lists = Array.new(4) { Thread.new { restored.items } }.map(&:value)

        expect(lists.map { |items| items.map(&:id) }).to all(eq(["row-1"]))
        expect(lists).to all(equal(restored.items))
        expect(restored.version).to be_nil
        expect(restored.input_schema).to be_nil
      end
      expect(released_dump("empty").items).to eq([])
    end

    it "reads a dataset item that 0.12.4 serialized" do
      item = released_dump("item")

      expect(item).to have_attributes(id: "row-1", input: "original", version: nil, dataset_version: nil)
      expect(item).to be_active
    end

    it "keeps the plain object layout so that 0.12.4 can read new dumps" do
      original = Langfuse::DatasetClient.new(JSON.parse(dataset.to_json), version: Time.iso8601(version))
      restored = Marshal.load(Marshal.dump(original))

      expect(original).not_to respond_to(:marshal_dump)
      expect(original.instance_variables.map { |name| original.instance_variable_get(name) })
        .not_to include(a_kind_of(Mutex))
      expect(restored).to have_attributes(name: "example", input_schema: { "type" => "string" },
                                          version: Time.iso8601(version))
      expect { restored.items }.to raise_error(ArgumentError, /client is required/)
    end

    it "loads each page once across concurrent calls on the same dataset" do
      pages = (1..2).map { |page| stub_items(page: page, pages: 2) }
      fetched = Langfuse::DatasetClient.new(dataset.transform_keys(&:to_s), client: client, version: version)
      start = Queue.new
      readers = Array.new(8) { Thread.new { start.pop && fetched.items } }
      readers.size.times { start << true }
      lists = readers.map(&:value)

      expect(pages).to all(have_been_requested.once)
      expect(lists).to all(equal(fetched.items))
    end

    it "releases the item lock after a failed request" do
      fetched = Langfuse::DatasetClient.new(dataset.transform_keys(&:to_s), client: client, version: version)
      stub_request(:get, %r{/dataset-items}).to_return(status: 400, body: "{}")
      expect { fetched.items }.to raise_error(Langfuse::ApiError)

      stub_items(page: 1, pages: 1)
      expect(fetched.items.map(&:id)).to eq(["row-1"])
    end
  end

  describe "dataset_version with data" do
    let(:recorded) { [] }
    let(:task) do
      lambda do |item|
        recorded << OpenTelemetry::Trace.current_span.attributes["langfuse.experiment.item.version"]
        item.input
      end
    end

    def dataset_item(dataset_version: nil)
      row = { "id" => "row", "datasetId" => "dataset", "input" => "original" }
      Langfuse::DatasetItemClient.new(row, client: client, dataset_version: dataset_version)
    end

    before do
      stub_request(:get, "#{api}/projects").to_return(body: '{"data":[{"id":"project"}]}', headers: headers)
    end

    def run_with(data, dataset_version)
      client.run_experiment(name: "check", data: data, task: task, dataset_version: dataset_version)
    end

    it "rejects a dataset item that was not read at a snapshot before any task or request" do
      expect { run_with([{ input: "local" }, dataset_item], version) }.to raise_error(
        ArgumentError, /cannot be recorded for dataset item row .*list_dataset_items\(dataset_name:, version:\)/
      )
      expect(recorded).to be_empty
      expect(a_request(:any, /./)).not_to have_been_made
    end

    it "leaves local rows unversioned" do
      run_with([{ input: "local" }], version)

      expect(recorded).to eq([nil])
    end

    it "accepts versions in the millisecond that selected the items and records the snapshot that was read" do
      pinned = dataset_item(dataset_version: Time.iso8601(version))
      ["2026-05-03T09:30:00.123456Z", "2026-05-03T09:30:00.123000Z", "2026-05-03T11:30:00.123999+02:00"].each do |same|
        run_with([pinned], same)
      end

      expect(recorded).to eq([version, version, version])
    end

    it "rejects versions in another millisecond, by truncation and not by rounding" do
      pinned = dataset_item(dataset_version: Time.iso8601(version))
      ["2026-05-03T09:30:00.124000Z", "2026-05-03T09:30:00.122999Z", Time.iso8601(version) + 1].each do |other|
        expect { run_with([pinned], other) }.to raise_error(
          ArgumentError, /differs from the snapshot .* dataset item row .*Omit dataset_version/
        )
      end
      expect { run_with([], "2026-05-03") }.to raise_error(ArgumentError, /version must be a Time/)
      expect(recorded).to be_empty
      expect(a_request(:any, /./)).not_to have_been_made
    end
  end
end
