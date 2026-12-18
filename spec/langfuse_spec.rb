# frozen_string_literal: true

require "spec_helper"
require "opentelemetry/sdk"

RSpec.describe Langfuse do
  before do
    described_class.reset!
    described_class.configure do |config|
      config.public_key = "pk_test"
      config.secret_key = "sk_test"
      config.base_url = "https://cloud.langfuse.com"
    end
  end

  it "has a version number" do
    expect(Langfuse::VERSION).not_to be_nil
  end

  describe ".configuration" do
    it "returns a Config instance" do
      expect(described_class.configuration).to be_a(Langfuse::Config)
    end

    it "memoizes the configuration" do
      config1 = described_class.configuration
      config2 = described_class.configuration
      expect(config1).to eq(config2)
    end

    it "enables the process-exit callback when it builds a configuration" do
      described_class.reset!
      expect(Langfuse::ExitHook).to receive(:enable).and_call_original

      described_class.configuration
    end

    it "does not re-enable the callback when it reads a cached configuration" do
      configuration = described_class.configuration
      Langfuse::ExitHook.disable
      expect(Langfuse::ExitHook).not_to receive(:enable)

      expect(described_class.configuration).to equal(configuration)
    end

    it "starts a new client lifecycle when configuration is replaced" do
      previous_client = described_class.client
      described_class.shutdown
      replacement = Langfuse::Config.new do |config|
        config.public_key = "replacement_pk"
        config.secret_key = "replacement_sk"
      end
      request = stub_request(:post, "https://cloud.langfuse.com/api/public/scores")
                .to_return(status: 202, body: { message: "Accepted" }.to_json,
                           headers: { "Content-Type" => "application/json" })

      described_class.configuration = replacement
      replacement_client = described_class.client
      replacement_client.create_score(name: "quality", value: 1)
      replacement_client.flush_scores

      expect(replacement_client).not_to equal(previous_client)
      expect(replacement_client.config).to equal(replacement)
      expect(request).to have_been_requested.once
    end
  end

  describe ".configure" do
    it "yields configuration" do
      expect { |b| described_class.configure(&b) }.to yield_with_args(Langfuse::Config)
    end

    it "allows setting configuration values" do
      described_class.configure do |config|
        config.public_key = "test_pk"
        config.secret_key = "test_sk"
        config.cache_ttl = 300
      end

      expect(described_class.configuration.public_key).to eq("test_pk")
      expect(described_class.configuration.secret_key).to eq("test_sk")
      expect(described_class.configuration.cache_ttl).to eq(300)
    end

    it "does not eagerly initialize tracing" do
      described_class.configure do |config|
        config.public_key = "test_pk"
        config.secret_key = "test_sk"
      end

      expect(Langfuse::OtelSetup.initialized?).to be false
    end
  end

  describe ".client" do
    before do
      described_class.configure do |config|
        config.public_key = "pk_test_123"
        config.secret_key = "sk_test_456"
        config.base_url = "https://cloud.langfuse.com"
      end
    end

    it "returns a Client instance" do
      expect(described_class.client).to be_a(Langfuse::Client)
    end

    it "memoizes the client" do
      client1 = described_class.client
      client2 = described_class.client
      expect(client1).to eq(client2)
    end

    it "shares one client when two threads first request it together" do
      started = Queue.new
      release = Queue.new
      allow(Langfuse::Client).to receive(:new).and_wrap_original do |build, config|
        started << true
        release.pop
        build.call(config)
      end

      first = Thread.new { described_class.client }
      expect(started.pop(timeout: 5)).to be(true)
      second = Thread.new { described_class.client }
      Timeout.timeout(5) { Thread.pass until second.status == "sleep" }
      release.close

      expect(first.value).to equal(second.value)
      expect(Langfuse::Client).to have_received(:new).once
    ensure
      release&.close
      [first, second].compact.each(&:join)
    end

    it "uses the global configuration" do
      client = described_class.client
      expect(client.config).to eq(described_class.configuration)
    end

    it "creates client with configured settings" do
      client = described_class.client
      expect(client.api_client.public_key).to eq("pk_test_123")
      expect(client.api_client.secret_key).to eq("sk_test_456")
      expect(client.api_client.base_url).to eq("https://cloud.langfuse.com")
    end
  end

  describe ".configured?" do
    it "returns true when the global client can be constructed" do
      expect(described_class.configured?).to be true
      expect { described_class.client }.not_to raise_error
    end

    {
      public_key: 123,
      secret_key: Object.new,
      base_url: [],
      timeout: "5",
      batch_size: nil,
      flush_interval: :ten,
      cache_ttl: "60",
      cache_max_size: false,
      cache_lock_timeout: [],
      cache_stale_ttl: "30",
      cache_refresh_threads: :five,
      cache_backend: :unknown,
      prompt_cache_observer: "callable",
      logger: Object.new
    }.each do |attribute, value|
      it "returns false when #{attribute} is #{value.inspect}" do
        described_class.configuration.public_send("#{attribute}=", value)

        expect(described_class.configured?).to be false
      end
    end

    it "returns false without raising when configuration construction fails" do
      described_class.reset!
      ENV["LANGFUSE_SAMPLE_RATE"] = "invalid"

      expect(described_class.configured?).to be false
    ensure
      ENV.delete("LANGFUSE_SAMPLE_RATE")
    end

    it "returns false when base_url is malformed" do
      described_class.configuration.base_url = "://bad"

      expect(described_class.configured?).to be false
    end

    it "does not access the network" do
      expect(described_class.configured?).to be true
      expect(a_request(:any, /.*/)).not_to have_been_made
    end

    it "does not treat tracing-only callbacks as client readiness" do
      described_class.configure do |config|
        config.should_export_span = "not callable"
        config.mask = "not callable"
        config.mask_otel_spans = "not callable"
      end

      expect(described_class.configured?).to be true
      expect { described_class.client }.not_to raise_error
    end
  end

  describe ".tracer_provider" do
    it "raises when tracing is not ready" do
      described_class.reset!
      described_class.configure do |config|
        config.public_key = nil
        config.secret_key = nil
        config.base_url = nil
      end

      expect { described_class.tracer_provider }.to raise_error(
        Langfuse::ConfigurationError,
        /Langfuse tracing is disabled/
      )
    end

    it "lazily initializes and returns the internal tracer provider" do
      described_class.configure do |config|
        config.public_key = "pk_test"
        config.secret_key = "sk_test"
        config.base_url = "https://cloud.langfuse.com"
      end

      provider = described_class.tracer_provider

      expect(provider).to be_a(OpenTelemetry::SDK::Trace::TracerProvider)
      expect(Langfuse::OtelSetup.tracer_provider).to equal(provider)
    end
  end

  describe ".reset!" do
    it "disables the process-exit callback" do
      expect(Langfuse::ExitHook).to receive(:disable).and_call_original

      described_class.reset!
    end

    it "resets configuration and client" do
      described_class.configure { |c| c.public_key = "test" }
      described_class.reset!

      expect(described_class.instance_variable_get(:@configuration)).to be_nil
      expect(described_class.instance_variable_get(:@client)).to be_nil
    end

    it "allows creating new configuration after reset" do
      described_class.configure { |c| c.public_key = "old_key" }
      described_class.reset!

      described_class.configure { |c| c.public_key = "new_key" }
      expect(described_class.configuration.public_key).to eq("new_key")
    end

    it "sets instance variables to nil" do
      described_class.configure do |c|
        c.public_key = "pk_test"
        c.secret_key = "sk_test"
        c.base_url = "https://cloud.langfuse.com"
      end
      # Create a client to set @client
      _client = described_class.client

      # Verify they're set before reset
      expect(described_class.instance_variable_get(:@configuration)).not_to be_nil
      expect(described_class.instance_variable_get(:@client)).not_to be_nil

      described_class.reset!

      expect(described_class.instance_variable_get(:@configuration)).to be_nil
      expect(described_class.instance_variable_get(:@client)).to be_nil
    end

    it "does not shut down an application-owned metrics reporter" do
      reporter = double("reporter with shutdown",
                        add_to_counter: nil, record_value: nil, observe_value: nil, shutdown: nil)
      described_class.configuration.metrics_reporter = reporter
      described_class.tracer_provider

      described_class.reset!
      reporter.add_to_counter("application.metric")

      expect(reporter).not_to have_received(:shutdown)
      expect(reporter).to have_received(:add_to_counter).with("application.metric")
    end
  end

  describe ".shutdown" do
    before do
      described_class.configure do |config|
        config.public_key = "pk_test"
        config.secret_key = "sk_test"
        config.base_url = "https://cloud.langfuse.com"
      end
    end

    it "calls OtelSetup.shutdown with timeout" do
      expect(Langfuse::ExitHook).to receive(:disable).and_call_original
      expect(Langfuse::OtelSetup).to receive(:shutdown).with(timeout: 30)
      described_class.shutdown
    end

    it "accepts custom timeout" do
      expect(Langfuse::OtelSetup).to receive(:shutdown).with(timeout: 10)
      described_class.shutdown(timeout: 10)
    end

    it "does not shut down an application-owned metrics reporter" do
      reporter = double("reporter with shutdown",
                        add_to_counter: nil, record_value: nil, observe_value: nil, shutdown: nil)
      described_class.configuration.metrics_reporter = reporter
      described_class.tracer_provider

      described_class.shutdown
      reporter.add_to_counter("application.metric")

      expect(reporter).not_to have_received(:shutdown)
      expect(reporter).to have_received(:add_to_counter).with("application.metric")
    end

    it "does not recreate configuration after reset" do
      described_class.reset!

      expect { described_class.shutdown }.not_to change {
        described_class.instance_variable_get(:@configuration)
      }.from(nil)
    end
  end

  describe "disabled telemetry" do
    before do
      described_class.reset!
      described_class.configure do |config|
        config.public_key = nil
        config.secret_key = nil
        config.tracing_enabled = false
      end
    end

    it "constructs a client without credentials" do
      expect(described_class.configured?).to be true
      expect { described_class.client }.not_to raise_error
    end

    it "uses non-recording spans and no-op scores without network requests" do
      observation = described_class.observe("disabled-operation")

      expect(observation.otel_span).not_to be_recording
      expect(described_class.create_score(name: nil, value: nil)).to be_nil
      expect(described_class.create_score!(name: nil, value: nil)).to be_nil
      expect(Langfuse::OtelSetup).not_to be_initialized
      expect(a_request(:any, /.*/)).not_to have_been_made
    end

    it "returns the no-op tracer provider" do
      provider = described_class.tracer_provider

      expect(provider).to be_a(OpenTelemetry::Trace::TracerProvider)
      expect(provider).not_to be_a(OpenTelemetry::SDK::Trace::TracerProvider)
    end

    it "stops traces and queued score delivery on an initialized SDK" do
      described_class.configure do |config|
        config.public_key = "pk_test"
        config.secret_key = "sk_test"
        config.tracing_enabled = true
      end
      initialized_client = described_class.client
      described_class.create_score(name: "queued-before-disable", value: 1)

      described_class.configure { |config| config.tracing_enabled = false }
      observation = described_class.observe("disabled-after-initialize")
      described_class.flush_scores

      expect(described_class.client).to equal(initialized_client)
      expect(observation.otel_span).not_to be_recording
      expect(a_request(:any, /.*/)).not_to have_been_made
    end
  end

  describe "OpenTelemetry SDK disablement" do
    it "keeps direct score ingestion active while trace export is disabled" do
      ENV["OTEL_SDK_DISABLED"] = "true"
      described_class.reset!
      described_class.configure do |config|
        config.public_key = "pk_test"
        config.secret_key = "sk_test"
      end
      stub_request(:post, "https://cloud.langfuse.com/api/public/scores")
        .to_return(status: 202, body: { message: "Accepted" }.to_json,
                   headers: { "Content-Type" => "application/json" })

      observation = described_class.observe("otel-disabled")
      described_class.create_score(name: "quality", value: 1)
      described_class.flush_scores

      expect(observation.otel_span).not_to be_recording
      expect(a_request(:post, "https://cloud.langfuse.com/api/public/scores")).to have_been_made.once
    ensure
      ENV.delete("OTEL_SDK_DISABLED")
      described_class.reset!
    end
  end

  describe ".propagate_attributes" do
    before do
      described_class.configure do |config|
        config.public_key = "pk_test"
        config.secret_key = "sk_test"
        config.base_url = "https://cloud.langfuse.com"
      end
    end

    it "delegates to Propagation.propagate_attributes" do
      expect(Langfuse::Propagation).to receive(:propagate_attributes).with(
        user_id: "user_123",
        session_id: nil,
        metadata: nil,
        version: nil,
        tags: nil,
        trace_name: nil,
        release: nil,
        environment: nil,
        skills_available: nil,
        attach_skills: nil,
        as_baggage: false
      ).and_call_original

      described_class.propagate_attributes(user_id: "user_123") do
        # Block should execute
      end
    end

    it "passes all parameters to Propagation" do
      expect(Langfuse::Propagation).to receive(:propagate_attributes).with(
        user_id: "user_123",
        session_id: "session_abc",
        metadata: { env: "test" },
        version: "v1.0",
        tags: ["tag1"],
        trace_name: "test-trace",
        release: "release-123",
        environment: "test",
        skills_available: [{ name: "summarize", version: 2 }],
        attach_skills: true,
        as_baggage: true
      ).and_call_original

      described_class.propagate_attributes(
        user_id: "user_123",
        session_id: "session_abc",
        metadata: { env: "test" },
        version: "v1.0",
        tags: ["tag1"],
        trace_name: "test-trace",
        release: "release-123",
        environment: "test",
        skills_available: [{ name: "summarize", version: 2 }],
        attach_skills: true,
        as_baggage: true
      ) do
        # Block should execute
      end
    end
  end

  describe ".create_score!" do
    it "forwards the full score kwarg set to client" do
      client = instance_double(Langfuse::Client)
      allow(described_class).to receive(:client).and_return(client)

      expect(client).to receive(:create_score!).with(
        name: "quality",
        value: 0.85,
        id: "score-123", timestamp: nil,
        trace_id: "trace-123",
        session_id: "session-123",
        observation_id: "observation-123",
        comment: "High quality",
        metadata: { source: "manual" },
        environment: "production",
        data_type: :numeric,
        dataset_run_id: "run-123",
        config_id: "cfg-123"
      ).and_return("score-123")

      result = described_class.create_score!(
        name: "quality",
        value: 0.85,
        id: "score-123", timestamp: nil,
        trace_id: "trace-123",
        session_id: "session-123",
        observation_id: "observation-123",
        comment: "High quality",
        metadata: { source: "manual" },
        environment: "production",
        data_type: :numeric,
        dataset_run_id: "run-123",
        config_id: "cfg-123"
      )

      expect(result).to eq("score-123")
    end

    it "propagates errors from client#create_score! instead of swallowing them" do
      client = instance_double(Langfuse::Client)
      allow(described_class).to receive(:client).and_return(client)
      allow(client).to receive(:create_score!).and_raise(Langfuse::ApiError, "API request failed (500): boom")

      expect do
        described_class.create_score!(name: "quality", value: 0.85, trace_id: "trace-123")
      end.to raise_error(Langfuse::ApiError, "API request failed (500): boom")
    end
  end

  describe ".create_trace_id" do
    it "delegates to TraceId.create with no seed" do
      trace_id = described_class.create_trace_id
      expect(trace_id).to match(/\A[0-9a-f]{32}\z/)
    end

    it "delegates to TraceId.create with a seed" do
      expect(described_class.create_trace_id(seed: "abc")).to eq(Langfuse::TraceId.create(seed: "abc"))
    end
  end

  describe ".start_observation" do
    it "creates a root span observation" do
      observation = described_class.start_observation("test-span", { input: { data: "test" } })
      expect(observation).to be_a(Langfuse::Span)
      expect(observation.type).to eq("span")
    end

    it "creates a root generation observation" do
      observation = described_class.start_observation("test-gen", { model: "gpt-4" }, as_type: :generation)
      expect(observation).to be_a(Langfuse::Generation)
      expect(observation.type).to eq("generation")
    end

    it "creates a root event observation" do
      observation = described_class.start_observation("test-event", {}, as_type: :event)
      expect(observation).to be_a(Langfuse::Event)
      expect(observation.type).to eq("event")
      # Events should be auto-ended
      expect(observation.otel_span.recording?).to be(false)
    end

    it "creates a root agent observation" do
      observation = described_class.start_observation("test-agent", { input: { task: "test" } }, as_type: :agent)
      expect(observation).to be_a(Langfuse::Agent)
      expect(observation.type).to eq("agent")
    end

    it "creates a root tool observation" do
      observation = described_class.start_observation("test-tool", { input: { query: "test" } }, as_type: :tool)
      expect(observation).to be_a(Langfuse::Tool)
      expect(observation.type).to eq("tool")
    end

    it "creates a root chain observation" do
      observation = described_class.start_observation("test-chain", { input: { query: "test" } }, as_type: :chain)
      expect(observation).to be_a(Langfuse::Chain)
      expect(observation.type).to eq("chain")
    end

    it "creates a root retriever observation" do
      observation = described_class.start_observation("test-retriever", { input: { query: "test" } },
                                                      as_type: :retriever)
      expect(observation).to be_a(Langfuse::Retriever)
      expect(observation.type).to eq("retriever")
    end

    it "creates a root evaluator observation" do
      observation = described_class.start_observation("test-evaluator", { input: { response: "test" } },
                                                      as_type: :evaluator)
      expect(observation).to be_a(Langfuse::Evaluator)
      expect(observation.type).to eq("evaluator")
    end

    it "creates a root guardrail observation" do
      observation = described_class.start_observation("test-guardrail", { input: { content: "test" } },
                                                      as_type: :guardrail)
      expect(observation).to be_a(Langfuse::Guardrail)
      expect(observation.type).to eq("guardrail")
    end

    it "creates a root embedding observation" do
      attrs = { input: { texts: ["test"] }, model: "text-embedding-ada-002" }
      observation = described_class.start_observation("test-embedding", attrs, as_type: :embedding)
      expect(observation).to be_a(Langfuse::Embedding)
      expect(observation.type).to eq("embedding")
    end

    it "creates a child observation with parent context" do
      parent = described_class.start_observation("parent", {})
      child = described_class.start_observation(
        "child",
        {},
        parent_span_context: parent.otel_span.context
      )

      expect(child).to be_a(Langfuse::Span)
      expect(child.trace_id).to eq(parent.trace_id)
      expect(child.otel_span.to_span_data.parent_span_id).to eq(parent.otel_span.context.span_id)
    end

    it "sets attributes on the observation" do
      observation = described_class.start_observation("test", {
                                                        input: { query: "test" },
                                                        output: { result: "success" },
                                                        metadata: { source: "api" }
                                                      })

      span_data = observation.otel_span.to_span_data
      expect(JSON.parse(span_data.attributes["langfuse.observation.input"])).to eq({ "query" => "test" })
      expect(JSON.parse(span_data.attributes["langfuse.observation.output"])).to eq({ "result" => "success" })
      expect(span_data.attributes["langfuse.observation.metadata.source"]).to eq("api")
    end

    context "with invalid observation types" do
      it "raises ArgumentError for invalid symbol type" do
        expect do
          described_class.start_observation("test", {}, as_type: :invalid)
        end.to raise_error(ArgumentError, /Invalid observation type: invalid/)
      end

      it "raises ArgumentError for invalid string type" do
        expect do
          described_class.start_observation("test", {}, as_type: "invalid")
        end.to raise_error(ArgumentError, /Invalid observation type: invalid/)
      end

      it "includes valid types in error message" do
        expect do
          described_class.start_observation("test", {}, as_type: :invalid)
        end.to raise_error(ArgumentError, /Valid types: .*span/)
      end

      it "raises ArgumentError for nil type" do
        expect do
          described_class.start_observation("test", {}, as_type: nil)
        end.to raise_error(ArgumentError, /Invalid observation type/)
      end

      it "accepts valid symbol types" do
        expect do
          described_class.start_observation("test", {}, as_type: :span)
          described_class.start_observation("test", {}, as_type: :generation)
          described_class.start_observation("test", {}, as_type: :event)
        end.not_to raise_error
      end

      it "accepts valid string types" do
        expect do
          described_class.start_observation("test", {}, as_type: "span")
          described_class.start_observation("test", {}, as_type: "generation")
          described_class.start_observation("test", {}, as_type: "event")
        end.not_to raise_error
      end
    end

    context "with a custom trace_id" do
      it "attaches the root observation to the provided trace ID" do
        trace_id = described_class.create_trace_id(seed: "root-seed")
        observation = described_class.start_observation("root", {}, trace_id: trace_id)

        expect(observation.trace_id).to eq(trace_id)
      end

      it "shares the trace ID with child observations created from the root" do
        trace_id = described_class.create_trace_id(seed: "shared-seed")
        root = described_class.start_observation("root", {}, trace_id: trace_id)
        child = root.start_observation("child")

        expect(child.trace_id).to eq(trace_id)
      end

      it "raises when both trace_id and parent_span_context are provided" do
        parent = described_class.start_observation("parent", {})
        expect do
          described_class.start_observation(
            "child", {},
            trace_id: described_class.create_trace_id(seed: "x"),
            parent_span_context: parent.otel_span.context
          )
        end.to raise_error(ArgumentError, /Cannot specify both trace_id and parent_span_context/)
      end

      it "raises ArgumentError for an invalid trace_id" do
        expect do
          described_class.start_observation("bad", {}, trace_id: "not-a-trace-id")
        end.to raise_error(ArgumentError, /Invalid trace_id/)
      end

      it "rejects the all-zero W3C invalid trace ID" do
        expect do
          described_class.start_observation("bad", {}, trace_id: "0" * 32)
        end.to raise_error(ArgumentError, /Invalid trace_id/)
      end
    end
  end

  describe ".observe" do
    it "warns once and uses a no-op tracer when tracing is not ready" do
      described_class.reset!
      logger = instance_double(Logger, warn: nil)
      described_class.configure do |config|
        config.public_key = nil
        config.secret_key = nil
        config.base_url = nil
        config.logger = logger
      end

      expect(logger).to receive(:warn).once.with(/Langfuse tracing is disabled/)

      first_result = described_class.observe("first") { :business_result }
      second = described_class.observe("second")

      expect(first_result).to eq(:business_result)
      expect(second.otel_span.recording?).to be(false)
    end

    it "uses a no-op tracer when configuration construction itself fails" do
      described_class.reset!
      ENV["LANGFUSE_SAMPLE_RATE"] = "invalid"
      allow(RSpec.configuration.test_logger).to receive(:warn)

      observation = nil
      expect { observation = described_class.observe("construction-failure") }.not_to raise_error
      expect(observation.otel_span.recording?).to be(false)
    ensure
      ENV.delete("LANGFUSE_SAMPLE_RATE")
    end

    it "traces when client-only configuration is invalid" do
      described_class.configuration.cache_backend = :unknown

      expect(described_class.configured?).to be false

      observation = described_class.observe("client-independent-tracing")

      expect(observation.otel_span.recording?).to be(true)
    ensure
      observation&.end
    end

    it "uses a no-op tracer when the custom logger contract is invalid" do
      described_class.configuration.logger = Object.new

      observation = nil
      expect { observation = described_class.observe("invalid-logger") }.not_to raise_error
      expect(observation.otel_span.recording?).to be(false)
    end

    it "uses a no-op tracer when base_url is malformed" do
      described_class.configuration.base_url = "://bad"

      observation = nil
      expect { observation = described_class.observe("malformed-base-url") }.not_to raise_error
      expect(observation.otel_span.recording?).to be(false)
    end

    it "creates and returns observation without block" do
      observation = described_class.observe("test", input: { data: "test" })
      expect(observation).to be_a(Langfuse::Span)
      expect(observation.otel_span.recording?).to be(true) # Not ended yet
    end

    it "auto-ends observation with block" do
      result = described_class.observe("test") do |obs|
        obs.update(input: { data: "test" })
        "block_result"
      end

      expect(result).to eq("block_result")
      # Observation should be ended
      # We can't directly check if the observation was ended, but the block should have executed
    end

    it "sets the active Langfuse trace claim in baggage" do
      trace_id = nil
      baggage_trace_id = nil

      described_class.observe("test") do |observation|
        trace_id = observation.trace_id
        baggage_trace_id = Langfuse::Propagation._get_langfuse_trace_id_from_baggage(
          OpenTelemetry::Context.current
        )
      end

      expect(baggage_trace_id).to eq(trace_id)
    end

    it "auto-ends events even without block" do
      observation = described_class.observe("test-event", {}, as_type: :event)
      expect(observation).to be_a(Langfuse::Event)
      expect(observation.otel_span.recording?).to be(false) # Auto-ended
    end

    it "supports different observation types" do
      span = described_class.observe("span-test", {}, as_type: :span)
      gen = described_class.observe("gen-test", { model: "gpt-4" }, as_type: :generation)
      event = described_class.observe("event-test", {}, as_type: :event)
      agent = described_class.observe("agent-test", { input: { task: "test" } }, as_type: :agent)
      tool = described_class.observe("tool-test", { input: { query: "test" } }, as_type: :tool)
      chain = described_class.observe("chain-test", { input: { query: "test" } }, as_type: :chain)
      retriever = described_class.observe("retriever-test", { input: { query: "test" } }, as_type: :retriever)
      evaluator = described_class.observe("evaluator-test", { input: { response: "test" } }, as_type: :evaluator)
      guardrail = described_class.observe("guardrail-test", { input: { content: "test" } }, as_type: :guardrail)
      embedding_attrs = { input: { texts: ["test"] }, model: "text-embedding-ada-002" }
      embedding = described_class.observe("embedding-test", embedding_attrs, as_type: :embedding)

      expect(span).to be_a(Langfuse::Span)
      expect(gen).to be_a(Langfuse::Generation)
      expect(event).to be_a(Langfuse::Event)
      expect(agent).to be_a(Langfuse::Agent)
      expect(tool).to be_a(Langfuse::Tool)
      expect(chain).to be_a(Langfuse::Chain)
      expect(retriever).to be_a(Langfuse::Retriever)
      expect(evaluator).to be_a(Langfuse::Evaluator)
      expect(guardrail).to be_a(Langfuse::Guardrail)
      expect(embedding).to be_a(Langfuse::Embedding)
    end

    context "with invalid observation types" do
      it "raises ArgumentError for invalid type" do
        expect do
          described_class.observe("test", {}, as_type: :invalid)
        end.to raise_error(ArgumentError, /Invalid observation type: invalid/)
      end

      it "raises ArgumentError for nil type" do
        expect do
          described_class.observe("test", {}, as_type: nil)
        end.to raise_error(ArgumentError, /Invalid observation type/)
      end
    end

    context "with a custom trace_id" do
      it "creates an observation attached to the custom trace ID" do
        trace_id = described_class.create_trace_id(seed: "observe-seed")
        captured = nil
        described_class.observe("root", trace_id: trace_id) { |obs| captured = obs.trace_id }

        expect(captured).to eq(trace_id)
      end

      it "propagates the trace ID to children started inside the block" do
        trace_id = described_class.create_trace_id(seed: "propagate-seed")
        child_trace_id = nil

        described_class.observe("root", trace_id: trace_id) do |root|
          root.start_observation("child") { |child| child_trace_id = child.trace_id }
        end

        expect(child_trace_id).to eq(trace_id)
      end

      it "raises ArgumentError for an invalid trace_id" do
        expect do
          described_class.observe("root", trace_id: "invalid") { |_| }
        end.to raise_error(ArgumentError, /Invalid trace_id/)
      end

      it "rejects the all-zero W3C invalid trace ID" do
        expect do
          described_class.observe("root", trace_id: "0" * 32) { |_| }
        end.to raise_error(ArgumentError, /Invalid trace_id/)
      end
    end

    context "when the block raises" do
      it "ends the observation and re-raises the exception" do
        observation_ref = nil

        expect do
          described_class.observe("boom") do |obs|
            observation_ref = obs
            raise "kaboom"
          end
        end.to raise_error(RuntimeError, "kaboom")

        # Ensure block ran — span is no longer recording
        expect(observation_ref.otel_span.recording?).to be(false)
      end

      it "marks a failed span with only the error class before ending it once" do
        span = nil
        expect do
          described_class.observe("lookup") do |obs|
            span = obs.otel_span
            expect(span).to receive(:finish).once.and_call_original
            raise ArgumentError, "private input"
          end
        end.to raise_error(ArgumentError, "private input")

        data = span.to_span_data
        expect(data.attributes).to include("langfuse.observation.level" => "ERROR",
                                           "langfuse.observation.status_message" => "ArgumentError")
        expect(data.status.code).to eq(OpenTelemetry::Trace::Status::ERROR)
        expect(data.status.description).to eq("ArgumentError")
        expect(Array(data.events)).to be_empty
        expect(data.attributes.to_s).not_to include("private input")
      end

      it "keeps the message private when an anonymous exception escapes a block" do
        exception = Class.new(StandardError).new("synthetic-private")
        span = nil

        expect do
          described_class.observe("lookup") do |obs|
            span = obs.otel_span
            raise exception
          end
        end.to raise_error(exception.class) { |raised| expect(raised).to equal(exception) }

        data = span.to_span_data
        expect(data.status.description).to eq("StandardError")
        expect(data.attributes.fetch("langfuse.observation.status_message")).to eq("StandardError")
        expect([data.attributes, data.events].inspect).not_to include("synthetic-private")
      end

      it "marks an escaping error while keeping explicit failure descriptions" do
        span = nil
        expect do
          described_class.observe("lookup", as_type: :generation) do |obs|
            span = obs.otel_span
            obs.update(level: "WARNING", status_message: "retry budget exhausted")
            span.status = OpenTelemetry::Trace::Status.error("upstream unavailable")
            raise IOError, "private input"
          end
        end.to raise_error(IOError)

        data = span.to_span_data
        expect(data.attributes).to include("langfuse.observation.level" => "ERROR",
                                           "langfuse.observation.status_message" => "retry budget exhausted")
        expect(data.status.description).to eq("upstream unavailable")
      end

      it "keeps an explicit OpenTelemetry OK status while marking the failed observation" do
        span = nil
        expect do
          described_class.observe("lookup") do |obs|
            span = obs.otel_span
            span.status = OpenTelemetry::Trace::Status.ok
            raise IOError
          end
        end.to raise_error(IOError)
        expect(span.to_span_data.status.code).to eq(OpenTelemetry::Trace::Status::OK)
        expect(span.to_span_data.attributes["langfuse.observation.level"]).to eq("ERROR")
      end

      it "preserves the exception chain when writing failure attributes raises" do
        cause = IOError.new("private")
        error = RuntimeError.new("wrapped")
        expect do
          described_class.observe("lookup") do |obs|
            allow(obs.otel_span).to receive(:set_attribute).and_raise("telemetry failure")
            raise error, cause: cause
          end
        end.to raise_error(RuntimeError) { |raised|
          expect(raised).to equal(error)
          expect(raised.cause).to equal(cause)
        }
      end

      it "leaves interrupts and nonlocal exits unmarked" do
        spans = []
        expect do
          described_class.observe("interrupted") do |obs|
            spans << obs.otel_span
            raise Interrupt
          end
        end.to raise_error(Interrupt)

        catch(:done) do
          described_class.observe("done") do |obs|
            spans << obs.otel_span
            throw :done
          end
        end
        spans.each do |span|
          expect(span).not_to be_recording
          expect(span.to_span_data.attributes).not_to have_key("langfuse.observation.level")
        end
      end

      it "leaves a recovering parent successful and returns its block value" do
        parent = child = nil
        result = described_class.observe("parent") do |root|
          parent = root.otel_span
          root.start_observation("lookup", as_type: :generation) do |generation|
            child = generation.otel_span
            raise IOError
          end
        rescue IOError
          :fallback
        end

        expect(result).to eq(:fallback)
        expect(child.to_span_data.status.code).to eq(OpenTelemetry::Trace::Status::ERROR)
        expect(child.to_span_data.attributes["langfuse.observation.level"]).to eq("ERROR")
        expect(parent.to_span_data.status).to be_ok
        expect(parent.to_span_data.attributes).not_to have_key("langfuse.observation.level")
      end

      it "preserves the original exception and backtrace if reporting fails" do
        error = ArgumentError.new("original")
        error.set_backtrace(["application.rb:42"])
        expect do
          described_class.observe("lookup") do |obs|
            expect(obs.otel_span).to receive(:status=).and_raise("telemetry failure")
            expect(obs.otel_span).to receive(:finish).once.and_call_original
            raise error
          end
        end.to raise_error(ArgumentError) { |raised|
          expect(raised).to equal(error)
          expect(raised.backtrace).to eq(["application.rb:42"])
        }
      end

      it "ends the observation even with a custom trace_id" do
        trace_id = described_class.create_trace_id(seed: "ensure-test")
        observation_ref = nil

        expect do
          described_class.observe("boom", trace_id: trace_id) do |obs|
            observation_ref = obs
            raise "kaboom"
          end
        end.to raise_error(RuntimeError, "kaboom")

        expect(observation_ref.trace_id).to eq(trace_id)
        expect(observation_ref.otel_span.recording?).to be(false)
      end

      it "does not mask the block exception when observation.end raises" do
        observation_ref = nil

        expect do
          described_class.observe("outer") do |obs|
            observation_ref = obs
            # Stub finish to raise after the block captures the ref
            allow(obs.otel_span).to receive(:finish).and_raise(RuntimeError, "end-boom")
            raise ArgumentError, "original"
          end
        end.to raise_error(ArgumentError, "original")
      end
    end
  end
end
