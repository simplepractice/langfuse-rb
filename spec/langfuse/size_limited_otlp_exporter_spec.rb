# frozen_string_literal: true

RSpec.describe Langfuse::SizeLimitedOtlpExporter do
  let(:logger) { instance_double(Logger, warn: nil) }
  let(:endpoint) { "https://example.test/api/public/otel/v1/traces" }
  let(:tracer) { OpenTelemetry::SDK::Trace::TracerProvider.new.tracer("test") }
  let(:bodies) { [] }

  before do
    stub_request(:post, endpoint).to_return do |request|
      bodies << Zlib.gunzip(request.body)
      { status: 200, body: "" }
    end
  end

  def span(name, value = "雪" * 400)
    span = tracer.start_span(name, attributes: { "payload" => value })
    span.finish
    span.to_span_data
  end

  def exporter(limit, metrics_reporter: nil)
    described_class.new(max_bytes: limit, logger: logger, endpoint: endpoint, compression: "gzip",
                        metrics_reporter: metrics_reporter)
  end

  def encoded_size(spans)
    exporter(1).send(:encode, spans).bytesize
  end

  it "sends an exact fit as one request" do
    batch = [span("first"), span("second")]
    size = encoded_size(batch)
    expect(exporter(size).export(batch)).to eq(OpenTelemetry::SDK::Trace::Export::SUCCESS)
    expect(bodies.map(&:bytesize)).to eq([size])
  end

  it "splits a request one byte over the limit and preserves order" do
    batch = [span("first"), span("second")]
    limit = encoded_size(batch) - 1
    exporter(limit).export(batch)
    expect(bodies.map(&:bytesize)).to all(be <= limit)
    expect(bodies.size).to eq(2)
    expect(bodies.first).to include("first")
    expect(bodies.last).to include("second")
  end

  it "skips only oversized singletons without logging their payload or name" do
    batch = [span("first"), span("private-name", "sensitive" * 100_000), span("third")]
    exporter(2000).export(batch)
    expect(bodies.size).to eq(2)
    expect(bodies.first).to include("first")
    expect(bodies.last).to include("third")
    expect(logger).to have_received(:warn).with(/oversized.*limit 2000 bytes/).once
    expect(logger).not_to have_received(:warn).with(/private-name|sensitive/)
  end

  it "measures four-byte characters in bytes and keeps them intact across a split" do
    rocket = "🚀" * 300
    family = "👨‍👩‍👧‍👦🔥" * 40
    batch = [span("rocket", rocket), span("family", family)]
    limit = encoded_size(batch) - 1

    expect(exporter(limit).export(batch)).to eq(OpenTelemetry::SDK::Trace::Export::SUCCESS)

    expect(bodies.map(&:bytesize)).to eq(batch.map { |one| encoded_size([one]) })
    expect(bodies.first.bytesize).to be > rocket.bytesize
    values = bodies.map do |body|
      request = Opentelemetry::Proto::Collector::Trace::V1::ExportTraceServiceRequest.decode(body)
      request.resource_spans.first.scope_spans.first.spans.first.attributes.first.value.string_value
    end
    expect(values).to eq([rocket, family])
  end

  it "drops a span whose character count fits but whose byte size does not" do
    rocket = "🚀" * 300
    limit = rocket.bytesize - 1

    expect(limit).to be > rocket.length
    exporter(limit).export([span("rocket", rocket)])

    expect(bodies).to be_empty
    expect(logger).to have_received(:warn).with(/skipped 1 oversized OTLP span.*limit #{limit} bytes/).once
  end

  it "logs one size summary per export while counting every oversized span" do
    reporter = class_spy(OpenTelemetry::SDK::Trace::Export::MetricsReporter)
    batch = [span("private-a", "a" * 3000), span("kept"), span("private-b", "b" * 9000), span("private-c", "c" * 5000)]
    largest = encoded_size([batch[2]])

    expect(exporter(2000, metrics_reporter: reporter).export(batch)).to eq(OpenTelemetry::SDK::Trace::Export::SUCCESS)

    expect(bodies.size).to eq(1)
    expect(logger).to have_received(:warn).once
    expect(logger).to have_received(:warn)
      .with("Langfuse skipped 3 oversized OTLP span(s) (largest #{largest} bytes, limit 2000 bytes)")
    expect(reporter).to have_received(:add_to_counter)
      .with("langfuse.otlp_exporter.oversized_spans", increment: 1).exactly(3).times
  end

  it "still reports oversized spans when a later request fails" do
    limited = exporter(2000)
    allow(limited).to receive(:send_bytes).and_return(OpenTelemetry::SDK::Trace::Export::FAILURE)

    result = limited.export([span("large", "x" * 5000), span("first"), span("second")])

    expect(result).to eq(OpenTelemetry::SDK::Trace::Export::FAILURE)
    expect(logger).to have_received(:warn).with(/skipped 1 oversized OTLP span/).once
  end

  it "encodes a large outlier at most twice and packs the surviving spans in order" do
    limited = exporter(4000)
    keep = Array.new(16) { |i| span("row-#{i}", "雪" * 20) }
    large = span("outlier", "x" * 100_000)
    batch = keep.dup.insert(7, large)
    outlier_encodes = 0
    allow(limited).to receive(:encode).and_wrap_original do |method, spans|
      outlier_encodes += 1 if spans.include?(large)
      method.call(spans)
    end

    expect(limited.export(batch)).to eq(OpenTelemetry::SDK::Trace::Export::SUCCESS)
    expect(outlier_encodes).to be <= 2
    expect(bodies.size).to be_between(1, keep.size - 1)
    expect(bodies.map(&:bytesize)).to all(be <= 4000)
    decoded = bodies.flat_map do |body|
      request = Opentelemetry::Proto::Collector::Trace::V1::ExportTraceServiceRequest.decode(body)
      request.resource_spans.flat_map { |resource| resource.scope_spans.flat_map { |scope| scope.spans.map(&:name) } }
    end
    expect(decoded).to eq(keep.map(&:name))
  end

  it "shares a single timeout budget across split requests" do
    limited = exporter(2000)
    allow(limited).to receive(:monotonic_time) { bodies.empty? ? 0 : 3 }
    expect(limited.export([span("first"), span("second")], timeout: 2)).to eq(OpenTelemetry::SDK::Trace::Export::FAILURE)
    expect(bodies.size).to eq(1)
  end

  it "stops splitting once encoding consumes the budget" do
    limited = exporter(1)
    now = 0
    allow(limited).to receive(:monotonic_time) { now }
    allow(limited).to receive(:encode).and_wrap_original do |method, batch|
      now += 3
      method.call(batch)
    end

    result = limited.export([span("first"), span("second")], timeout: 2)

    expect(result).to eq(OpenTelemetry::SDK::Trace::Export::FAILURE)
    expect(limited).to have_received(:encode).once
    expect(logger).not_to have_received(:warn)
    expect(bodies).to be_empty
  end

  it "propagates transport failure without resending a successful prefix" do
    reporter = class_spy(OpenTelemetry::SDK::Trace::Export::MetricsReporter)
    limited = exporter(2000, metrics_reporter: reporter)
    allow(limited).to receive(:send_bytes).and_return(OpenTelemetry::SDK::Trace::Export::SUCCESS,
                                                      OpenTelemetry::SDK::Trace::Export::FAILURE)
    result = limited.export([span("first"), span("second"), span("third")])
    expect(result).to eq(OpenTelemetry::SDK::Trace::Export::FAILURE)
    expect(limited).to have_received(:send_bytes).twice
    expect(reporter).to have_received(:add_to_counter).with("langfuse.otlp_exporter.sent_spans", increment: 1).once
  end

  it "stops sending split requests if shutdown finishes between them" do
    limited = exporter(2000)
    allow(limited).to receive(:send_bytes).and_wrap_original do |method, bytes, timeout:|
      method.call(bytes, timeout: timeout).tap { limited.shutdown }
    end

    result = limited.export([span("first"), span("second")])

    expect(result).to eq(OpenTelemetry::SDK::Trace::Export::FAILURE)
    expect(bodies.size).to eq(1)
    expect(bodies.first).to include("first")
  end

  it "does not export after shutdown" do
    limited = exporter(2000)
    limited.shutdown
    expect(limited.export([span("late")])).to eq(OpenTelemetry::SDK::Trace::Export::FAILURE)
    expect(bodies).to be_empty
  end

  describe ".build" do
    let(:options) { { max_bytes: 1, logger: logger, endpoint: endpoint, compression: "gzip" } }

    # Simulate an opentelemetry-exporter-otlp release that changed its private API.
    upstream_changes = {
      "the encoder is gone" => proc { undef_method :encode },
      "the transport is gone" => proc { undef_method :send_bytes },
      "the encoder takes other arguments" => proc { define_method(:encode) { |spans, resource| [spans, resource] } },
      "the transport takes no timeout" => proc { define_method(:send_bytes) { |bytes| bytes } },
      "the transport requires another keyword" => proc do
        define_method(:send_bytes) { |bytes, timeout:, retries:| [bytes, timeout, retries] }
      end,
      "the timeout state is gone" => proc do
        define_method(:initialize) { |**options| super(**options).tap { remove_instance_variable(:@timeout) } }
      end,
      "the metrics reporter state is gone" => proc do
        define_method(:initialize) { |**options| super(**options).tap { @metrics_reporter = nil } }
      end
    }

    it "limits requests when the installed exporter has the expected private API" do
      expect(described_class.build(**options)).to be_instance_of(described_class)
      expect(logger).not_to have_received(:warn)
    end

    upstream_changes.each do |change, definition|
      it "falls back to the unlimited upstream exporter when #{change}" do
        fallback = Class.new(described_class, &definition).build(**options)
        batch = [span("first"), span("second")]
        version = Regexp.escape(OpenTelemetry::Exporter::OTLP::VERSION)

        expect(fallback).to be_instance_of(OpenTelemetry::Exporter::OTLP::Exporter)
        expect(fallback.export(batch)).to eq(OpenTelemetry::SDK::Trace::Export::SUCCESS)
        expect(bodies.map(&:bytesize)).to eq([encoded_size(batch)])
        expect(logger).to have_received(:warn)
          .with(/cannot limit OTLP request size with opentelemetry-exporter-otlp #{version}/).once
      end
    end

    it "accepts a transport that takes arbitrary keywords" do
      compatible = Class.new(described_class) do
        define_method(:send_bytes) { |bytes, **options| super(bytes, **options) }
      end
      expect(compatible.build(**options)).to be_instance_of(compatible)
      expect(logger).not_to have_received(:warn)
    end
  end
end
