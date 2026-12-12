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
      export_batches([span_data], monotonic_time + (timeout || @timeout))
    end

    private

    def export_batches(pending, deadline)
      until pending.empty?
        return FAILURE unless remaining_time(deadline).positive?

        batch = pending.pop
        bytes = encode(batch)
        remaining = remaining_time(deadline)
        return FAILURE unless bytes && remaining.positive?

        if bytes.bytesize > @max_bytes
          split_or_drop(batch, bytes.bytesize, pending)
          next
        end

        result = send_bytes(bytes, timeout: remaining)
        return result unless result == SUCCESS

        @metrics_reporter.add_to_counter("langfuse.otlp_exporter.sent_spans", increment: batch.size)
      end
      SUCCESS
    end

    def split_or_drop(batch, size, pending)
      if batch.size > 1
        midpoint = batch.size / 2
        pending.push(batch.drop(midpoint), batch.take(midpoint))
      else
        @metrics_reporter.add_to_counter("langfuse.otlp_exporter.oversized_spans", increment: 1)
        @logger.warn("Langfuse skipped one oversized OTLP span (#{size} bytes, limit #{@max_bytes} bytes)")
      end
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
