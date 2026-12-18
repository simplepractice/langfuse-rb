# frozen_string_literal: true

require "spec_helper"

RSpec.describe Langfuse do
  def current_ids
    [described_class.current_trace_id, described_class.current_observation_id]
  end

  it "ignores an invalid context and does not activate manual observations" do
    manual = described_class.start_observation("manual")
    expect(current_ids).to eq([nil, nil])
    described_class.update_current_observation(output: "ignored")
    expect(manual.otel_span.to_span_data.attributes).not_to have_key("langfuse.observation.output")
  ensure
    manual&.end
  end

  it "returns nil IDs when tracing is disabled even with a valid external span" do
    described_class.configuration.tracing_enabled = false
    OpenTelemetry.tracer_provider.tracer("external").in_span("operation") do
      expect(current_ids).to eq([nil, nil])
    end
  end

  it "restores the parent after a child raises and clears the root on exit" do
    described_class.observe("root") do |root|
      expect do
        root.start_observation("child") do |child|
          expect(current_ids).to eq([root.trace_id, child.id])
          raise IOError
        end
      end.to raise_error(IOError)
      expect(current_ids).to eq([root.trace_id, root.id])
    end
    expect(current_ids).to eq([nil, nil])
  end

  it "uses the generation's type and masking without updating the parent" do
    described_class.configuration.mask = ->(data:) { data == "private" ? "masked" : data }
    described_class.observe("root") do |root|
      root.start_observation("child", as_type: :generation) do |child|
        described_class.update_current_observation(output: "private", metadata: { source: "cache" })
        attributes = child.otel_span.to_span_data.attributes
        expect(attributes).to include("langfuse.observation.type" => "generation",
                                      "langfuse.observation.metadata.source" => "cache")
        expect(attributes.fetch("langfuse.observation.output")).to include("masked")
      end
      expect(root.otel_span.to_span_data.attributes).not_to have_key("langfuse.observation.output")
    end
  end

  it "reads external span IDs without writing through to the enclosing observation" do
    described_class.observe("root") do |root|
      OpenTelemetry.tracer_provider.tracer("external").in_span("operation") do |span|
        expect(current_ids).to eq([root.trace_id, span.context.hex_span_id])
        described_class.update_current_observation(output: "ignored")
      end
      expect(root.otel_span.to_span_data.attributes).not_to have_key("langfuse.observation.output")
    end
  end

  it "isolates overlapping observations on different threads" do
    described_class.observe("outer") do |outer|
      other = Thread.new do
        described_class.observe("other") do |inner|
          described_class.update_current_observation(output: "other")
          [current_ids, [inner.trace_id, inner.id]]
        end
      end
      actual, expected = other.value
      expect(actual).to eq(expected)
      expect(actual.first).not_to eq(outer.trace_id)
      expect(current_ids).to eq([outer.trace_id, outer.id])
      expect(outer.otel_span.to_span_data.attributes).not_to have_key("langfuse.observation.output")
    end
  end
end
