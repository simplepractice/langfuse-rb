# frozen_string_literal: true

require "opentelemetry/exporter/otlp"

module Langfuse
  # Bound serialized OTLP requests after masking. Reuse the upstream encoder and
  # transport so the bytes checked here are exactly the bytes handed to gzip.
  #
  # @api private
  class SizeLimitedOtlpExporter < OpenTelemetry::Exporter::OTLP::Exporter
    # Upstream instance state that the size checks read. None of it is public API.
    UPSTREAM_STATE = %i[@timeout @shutdown @metrics_reporter].freeze
    private_constant :UPSTREAM_STATE

    # Build the size-limited exporter, or the plain upstream exporter when the
    # installed opentelemetry-exporter-otlp no longer has the private encoder
    # and transport that the size checks reuse. An unlimited export loses less
    # than an exporter that fails every batch. Keywords other than +max_bytes+
    # and +logger+ are upstream OTLP exporter options.
    #
    # @param max_bytes [Integer] Maximum uncompressed protobuf request size
    # @param logger [Logger] Destination for size diagnostics
    # @return [SizeLimitedOtlpExporter, OpenTelemetry::Exporter::OTLP::Exporter]
    # @raise [ArgumentError] for invalid OTLP options
    def self.build(max_bytes:, logger:, **)
      exporter = new(max_bytes: max_bytes, logger: logger, **)
      return exporter if exporter.upstream_compatible?

      logger.warn(
        "Langfuse cannot limit OTLP request size with opentelemetry-exporter-otlp " \
        "#{OpenTelemetry::Exporter::OTLP::VERSION}: its encoder or transport changed. " \
        "Exporting without otel_max_batch_size_bytes."
      )
      OpenTelemetry::Exporter::OTLP::Exporter.new(**)
    end

    # Keywords other than +max_bytes+ and +logger+ are upstream OTLP exporter
    # options, forwarded unchanged.
    #
    # @param max_bytes [Integer] Maximum uncompressed protobuf request size
    # @param logger [Logger] Destination for size diagnostics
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
      oversized = []
      deadline = monotonic_time + (timeout || @timeout)
      export_if_fits(span_data, deadline, oversized) || export_split(span_data, deadline, oversized)
    ensure
      warn_oversized(oversized)
    end

    # Check the private upstream encoder, transport, and state used by #export.
    #
    # @return [Boolean] true when this exporter can measure and send its own requests
    def upstream_compatible?
      accepts?(:encode) && accepts?(:send_bytes, keyword: :timeout) &&
        UPSTREAM_STATE.all? { |name| instance_variable_defined?(name) } &&
        @timeout.is_a?(Numeric) && @metrics_reporter.respond_to?(:add_to_counter)
    end

    private

    # True when the method takes one positional argument plus, at most, the
    # named keyword. Signatures widened by a prepended patch still pass.
    # @api private
    def accepts?(name, keyword: nil)
      return false unless respond_to?(name, true)

      kinds = method(name).parameters.group_by(&:first).transform_values { |pairs| pairs.map(&:last) }
      one_positional?(kinds) && only_keyword?(kinds, keyword)
    end

    def one_positional?(kinds)
      required = kinds.fetch(:req, []).size
      required <= 1 && (required + kinds.fetch(:opt, []).size >= 1 || kinds.key?(:rest))
    end

    def only_keyword?(kinds, keyword)
      return false unless (kinds.fetch(:keyreq, []) - [keyword]).empty?

      keyword.nil? || kinds.key?(:keyrest) || kinds.values_at(:key, :keyreq).flatten.include?(keyword)
    end

    # Return nil only for a batch that needs splitting. Keep the large encoded
    # request out of scope while building smaller payloads.
    # @api private
    def export_if_fits(spans, deadline, oversized)
      bytes = encode_before_deadline(spans, deadline)
      return FAILURE unless bytes
      return deliver(bytes, spans.size, deadline) if bytes.bytesize <= @max_bytes

      drop_oversized(bytes.bytesize, oversized) if spans.one?
    end

    # ExportTraceServiceRequest contains only repeated resource_spans. Protobuf
    # concatenation appends these entries without changing span order, so a
    # large outlier is serialized just once more after the initial size check.
    # @api private
    def export_split(spans, deadline, oversized)
      payload = "".b
      count = 0
      spans.each do |span|
        bytes = encode_before_deadline([span], deadline)
        return FAILURE unless bytes
        next drop_oversized(bytes.bytesize, oversized) if bytes.bytesize > @max_bytes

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

    def drop_oversized(size, oversized)
      @metrics_reporter.add_to_counter("langfuse.otlp_exporter.oversized_spans", increment: 1)
      oversized << size
      SUCCESS
    end

    # One line per export call, however many spans it dropped. Sizes only:
    # span names and payloads can hold the data that masking removes.
    # @api private
    def warn_oversized(sizes)
      return if sizes.empty?

      @logger.warn(
        "Langfuse skipped #{sizes.size} oversized OTLP span(s) " \
        "(largest #{sizes.max} bytes, limit #{@max_bytes} bytes)"
      )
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
