# frozen_string_literal: true

require "opentelemetry/exporter/otlp"

module Langfuse
  # Bound serialized OTLP requests after masking. Reuse the upstream encoder and
  # transport so the bytes checked here are exactly the bytes handed to gzip.
  #
  # @api private
  class SizeLimitedOtlpExporter < OpenTelemetry::Exporter::OTLP::Exporter
    # @param max_bytes [Integer] Maximum uncompressed protobuf request size
    # @param logger [Logger] Destination for size diagnostics
    # @param options [Hash] OTLP exporter options
    # @return [SizeLimitedOtlpExporter]
    # @raise [ArgumentError] for invalid OTLP options
    def initialize(max_bytes:, logger:, **)
      super(**)
      @max_bytes = max_bytes
      @logger = logger
    end

    # @param span_data [Array<OpenTelemetry::SDK::Trace::SpanData>] Masked spans
    # @param timeout [Numeric, nil] Shared time budget for the complete batch
    # @return [Integer] OTLP result code. A local size drop is a filter, not a transport failure.
    # @raise [StandardError] if the underlying exporter raises
    def export(span_data, timeout: nil)
      deadline = monotonic_time + (timeout || @timeout)
      export_if_fits(span_data, deadline) || export_split(span_data, deadline)
    end

    private

    # Return nil only for a batch that needs splitting. Keep the large encoded
    # request out of scope while building smaller payloads.
    # @api private
    def export_if_fits(spans, deadline)
      bytes = encode_before_deadline(spans, deadline)
      return FAILURE unless bytes
      return deliver(bytes, spans.size, deadline) if bytes.bytesize <= @max_bytes

      drop_oversized(bytes.bytesize) if spans.one?
    end

    # ExportTraceServiceRequest contains only repeated resource_spans. Protobuf
    # concatenation appends these entries without changing span order, so a
    # large outlier is serialized just once more after the initial size check.
    # @api private
    def export_split(spans, deadline)
      payload = "".b
      count = 0
      spans.each do |span|
        bytes = encode_before_deadline([span], deadline)
        return FAILURE unless bytes
        next drop_oversized(bytes.bytesize) if bytes.bytesize > @max_bytes

        if payload.bytesize + bytes.bytesize > @max_bytes
          result = deliver(payload, count, deadline)
          return result unless result == SUCCESS

          payload = "".b
          count = 0
        end
        payload << bytes
        count += 1
      end
      count.zero? ? SUCCESS : deliver(payload, count, deadline)
    end

    def encode_before_deadline(spans, deadline)
      return unless remaining_time(deadline).positive?

      bytes = encode(spans)
      bytes if remaining_time(deadline).positive?
    end

    def deliver(bytes, count, deadline)
      remaining = remaining_time(deadline)
      return FAILURE unless remaining.positive?

      result = send_bytes(bytes, timeout: remaining)
      @metrics_reporter.add_to_counter("langfuse.otlp_exporter.sent_spans", increment: count) if result == SUCCESS
      result
    end

    def drop_oversized(size)
      @metrics_reporter.add_to_counter("langfuse.otlp_exporter.oversized_spans", increment: 1)
      @logger.warn("Langfuse skipped one oversized OTLP span (#{size} bytes, limit #{@max_bytes} bytes)")
      SUCCESS
    end

    # A timed-out processor shutdown can close the transport while encoding
    # or between requests. Treat shutdown as an exhausted send budget.
    # @api private
    def remaining_time(deadline)
      @shutdown ? 0 : deadline - monotonic_time
    end

    def monotonic_time
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end
  end
end
