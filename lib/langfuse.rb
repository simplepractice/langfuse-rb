# frozen_string_literal: true

require_relative "langfuse/version"
require_relative "langfuse/types"

# Langfuse Ruby SDK
#
# Official Ruby SDK for Langfuse, providing LLM tracing, observability,
# and prompt management capabilities.
#
# @example Global configuration (Rails initializer)
#   Langfuse.configure do |config|
#     config.public_key = ENV['LANGFUSE_PUBLIC_KEY']
#     config.secret_key = ENV['LANGFUSE_SECRET_KEY']
#     config.cache_ttl = 120
#   end
#
# @example Using the global client
#   client = Langfuse.client
#   prompt = client.get_prompt("greeting")
#
module Langfuse
  # Base error class for all Langfuse SDK errors
  class Error < StandardError; end

  # Raised when Langfuse configuration is invalid or incomplete
  class ConfigurationError < Error; end

  # Raised when a Langfuse API request fails
  class ApiError < Error; end

  # Describes whether a failed batch is safe to retry.
  #
  # @api private
  class BatchDeliveryError < ApiError
    # @param message [String] Delivery failure description
    # @param retryable [Boolean] Whether the complete batch can be retried
    def initialize(message, retryable:)
      @retryable = retryable
      super(message)
    end

    # @return [Boolean] whether the complete batch can be retried
    def retryable?
      @retryable
    end
  end

  # Raised when a requested resource is not found (HTTP 404)
  class NotFoundError < ApiError; end

  # Raised when API authentication fails (HTTP 401)
  class UnauthorizedError < ApiError; end

  # Default timeout (in seconds) for flushing traces during experiment runs.
  FLUSH_TIMEOUT = 5
end

require_relative "langfuse/config"
require_relative "langfuse/fork_safety"
require_relative "langfuse/exit_hook"
require_relative "langfuse/cache_constants"
require_relative "langfuse/prompt_cache"
require_relative "langfuse/prompt_fetch_result"
require_relative "langfuse/rails_cache_adapter"
require_relative "langfuse/prompt_cache_coordinator"
require_relative "langfuse/cache_warmer"
require_relative "langfuse/prompt_cache_events"
require_relative "langfuse/api_client"
require_relative "langfuse/span_filter"
require_relative "langfuse/sampling"
require_relative "langfuse/otel_span_masking"
require_relative "langfuse/otel_setup"
require_relative "langfuse/masking"
require_relative "langfuse/masking_exporter"
require_relative "langfuse/otel_attributes"
require_relative "langfuse/metadata_json"
require_relative "langfuse/metadata_encoding"
require_relative "langfuse/experiment_attributes"
require_relative "langfuse/skill_discovery"
require_relative "langfuse/skills"
require_relative "langfuse/propagation"
require_relative "langfuse/app_root_tracking"
require_relative "langfuse/span_processor"
require_relative "langfuse/observations"
require_relative "langfuse/trace_id"
require_relative "langfuse/score_value"
require_relative "langfuse/score_client"
require_relative "langfuse/prompt_renderer"
require_relative "langfuse/prompt_variables"
require_relative "langfuse/text_prompt_client"
require_relative "langfuse/chat_prompt_client"
require_relative "langfuse/timestamp_parser"
require_relative "langfuse/evaluation"
require_relative "langfuse/batched_evaluation"
require_relative "langfuse/experiment_item"
require_relative "langfuse/item_result"
require_relative "langfuse/experiment_result"
require_relative "langfuse/traced_execution"
require_relative "langfuse/dataset_client"
require_relative "langfuse/dataset_item_client"
require_relative "langfuse/experiment_runner"
require_relative "langfuse/client"

# rubocop:disable Metrics/ModuleLength
module Langfuse
  CLIENT_MUTEX = Mutex.new
  private_constant :CLIENT_MUTEX

  # rubocop:disable Metrics/ClassLength
  class << self
    # Set the global configuration object and start its process-exit lifecycle.
    #
    # @param configuration [Config] the global configuration object
    # @return [Config] the assigned configuration
    def configuration=(configuration)
      reset!
      ExitHook.enable
      @configuration = configuration
    end

    # Returns the global configuration object
    #
    # @return [Config] the global configuration
    def configuration
      @configuration ||= Config.new.tap { ExitHook.enable }
    end

    # Configure Langfuse globally
    #
    # @yield [Config] the configuration object
    # @return [Config] the configured configuration
    #
    # @example
    #   Langfuse.configure do |config|
    #     config.public_key = ENV['LANGFUSE_PUBLIC_KEY']
    #     config.secret_key = ENV['LANGFUSE_SECRET_KEY']
    #   end
    def configure
      yield(configuration)
      configuration
    end

    # Returns the global singleton client
    #
    # @return [Client] the global client instance
    def client
      # Concurrent first callers must enqueue scores on the same client.
      @client || CLIENT_MUTEX.synchronize { @client ||= Client.new(configuration) }
    end

    # Discover immediate, non-hidden skill directories containing a regular SKILL.md file.
    # Symlinks are followed. Optional langfuse-skills.lock records supply names and versions.
    # Discovery is local and does not verify skill contents against installation records.
    #
    # @param dir [String] Directory containing installed skill directories
    # @return [Array<Hash>] Skill references with :name and optional :version
    # @raise [ArgumentError, TypeError] if dir is not a valid filesystem path
    def discover_skills(dir:)
      SkillDiscovery.new(dir: dir, logger: configuration.logger).discover
    end

    # Check whether the local configuration can construct a client.
    #
    # This method does not access the network or validate credentials.
    #
    # @return [Boolean] true when the local configuration is valid
    def configured?
      config = configuration
      return config.valid? if config.telemetry_enabled?

      config.validate_telemetry_disabled!
      true
    rescue ConfigurationError
      # Reading `configuration` builds it from the environment, which can fail
      # on its own before there is anything to validate.
      false
    end

    # Return Langfuse's internal tracer provider for explicit global OpenTelemetry installation.
    #
    # @return [OpenTelemetry::SDK::Trace::TracerProvider, OpenTelemetry::Trace::TracerProvider]
    # @raise [ConfigurationError] if tracing configuration is invalid
    #
    # @example
    #   Langfuse.configure do |config|
    #     config.public_key = ENV["LANGFUSE_PUBLIC_KEY"]
    #     config.secret_key = ENV["LANGFUSE_SECRET_KEY"]
    #   end
    #
    #   OpenTelemetry.tracer_provider = Langfuse.tracer_provider
    def tracer_provider
      return noop_tracer_provider unless configuration.trace_export_enabled?

      OtelSetup.setup(configuration) unless OtelSetup.initialized?
      OtelSetup.tracer_provider
    rescue ConfigurationError => e
      raise ConfigurationError, tracing_disabled_message(e.message)
    end

    # Shutdown Langfuse and flush any pending traces and scores
    #
    # Normal process exit calls this automatically. Use it directly when the
    # application needs an earlier, explicit shutdown boundary.
    #
    # @param timeout [Integer] Timeout in seconds
    # @return [void]
    #
    # @example Explicit early shutdown
    #   Langfuse.shutdown
    #
    def shutdown(timeout: 30)
      ExitHook.disable
      client.shutdown if @client
      OtelSetup.shutdown(timeout: timeout)
    end

    # Force flush all pending traces
    #
    # @param timeout [Integer] Timeout in seconds
    # @return [void]
    def force_flush(timeout: 30)
      OtelSetup.force_flush(timeout: timeout)
    end

    # Propagate trace-level attributes to all spans created within this context.
    #
    # This method sets attributes on the currently active span AND automatically
    # propagates them to all new child spans created within the block. This is the
    # recommended way to set trace-level attributes like user_id, session_id, and metadata
    # dimensions that should be consistently applied across all observations in a trace.
    #
    # **IMPORTANT**: Call this as early as possible within your trace/workflow. Only the
    # currently active span and spans created after entering this context will have these
    # attributes. Pre-existing spans will NOT be retroactively updated.
    #
    # @param user_id [String, nil] User identifier (≤200 characters)
    # @param session_id [String, nil] Session identifier (≤200 characters)
    # @param metadata [Hash<String, Object>, nil] JSON-valued metadata (encoded values ≤200 characters)
    # @param version [String, nil] Version identifier (≤200 characters)
    # @param tags [Array<String>, nil] List of tags (each ≤200 characters)
    # @param trace_name [String, nil] Trace name (≤200 characters)
    # @param release [String, nil] Release identifier (≤200 characters)
    # @param environment [String, nil] Lowercase environment identifier (≤40 characters)
    # @param skills_available [Array<Hash>, nil] Skill references; replaces inherited skills, including when empty
    # @param attach_skills [Boolean, nil] Attach the configured catalog to new spans in this scope; nil inherits
    # @param as_baggage [Boolean] If true, propagates via OpenTelemetry baggage for cross-service propagation
    # @yield Block within which attributes are propagated
    # @return [Object] The result of the block
    # @raise [ArgumentError] if no block is given
    #
    # @example Basic usage
    #   Langfuse.propagate_attributes(user_id: "user_123", session_id: "session_abc") do
    #     Langfuse.observe("operation") do |span|
    #       # Current span has user_id and session_id
    #       span.start_observation("child") do |child|
    #         # Child span inherits user_id and session_id
    #       end
    #     end
    #   end
    #
    # @example With metadata and tags
    #   Langfuse.propagate_attributes(
    #     user_id: "user_123",
    #     metadata: { environment: "production", region: "us-east" },
    #     tags: ["api", "v2"]
    #   ) do
    #     # All spans inherit these attributes
    #   end
    #
    # @example Cross-service propagation
    #   Langfuse.propagate_attributes(
    #     user_id: "user_123",
    #     as_baggage: true
    #   ) do
    #     # Attributes propagate via HTTP headers
    #   end
    # rubocop:disable Metrics/ParameterLists
    def propagate_attributes(user_id: nil, session_id: nil, metadata: nil, version: nil, tags: nil,
                             trace_name: nil, release: nil, environment: nil, skills_available: nil,
                             attach_skills: nil, as_baggage: false, &)
      Propagation.propagate_attributes(
        user_id: user_id,
        session_id: session_id,
        metadata: metadata,
        version: version,
        tags: tags,
        trace_name: trace_name,
        release: release,
        environment: environment,
        skills_available: skills_available,
        attach_skills: attach_skills,
        as_baggage: as_baggage,
        &
      )
    end
    # rubocop:enable Metrics/ParameterLists

    # Create a score event and queue it for batching
    #
    # @param name [String] Score name (required)
    # @param value [Numeric, Integer, String] Score value (type depends on data_type)
    # @param id [String, nil] Score ID; reuse with timestamp when retrying
    # @param timestamp [Time, String, nil] Score time; defaults to now. Reuse with id when retrying.
    # @param trace_id [String, nil] Trace ID to associate with the score
    # @param session_id [String, nil] Session ID to associate with the score
    # @param observation_id [String, nil] Observation ID to associate with the score
    # @param comment [String, nil] Optional comment
    # @param metadata [Hash, nil] Optional metadata hash
    # @param environment [String, nil] Optional per-score environment override
    # @param data_type [Symbol] Data type (:numeric, :boolean, :categorical, :text, :correction)
    # @param dataset_run_id [String, nil] Optional dataset run ID to associate with the score
    # @param config_id [String, nil] Optional score config ID
    # @return [void]
    # @raise [ArgumentError] if validation fails
    #
    # @example Numeric score
    #   Langfuse.create_score(name: "quality", value: 0.85, trace_id: "abc123")
    #
    # @example Boolean score
    #   Langfuse.create_score(name: "passed", value: true, trace_id: "abc123", data_type: :boolean)
    #
    # @example Categorical score
    #   Langfuse.create_score(name: "category", value: "high", trace_id: "abc123", data_type: :categorical)
    # rubocop:disable Metrics/ParameterLists
    def create_score(name:, value:, id: nil, timestamp: nil, trace_id: nil, session_id: nil, observation_id: nil,
                     comment: nil, metadata: nil, environment: nil, data_type: :numeric,
                     dataset_run_id: nil, config_id: nil)
      client.create_score(
        name: name,
        value: value,
        id: id,
        timestamp: timestamp,
        trace_id: trace_id,
        session_id: session_id,
        observation_id: observation_id,
        comment: comment,
        metadata: metadata,
        environment: environment,
        data_type: data_type,
        dataset_run_id: dataset_run_id,
        config_id: config_id
      )
    end
    # rubocop:enable Metrics/ParameterLists

    # Create a score immediately through the Scores API. See {ScoreClient#create!}.
    #
    # @param name [String] Score name (required)
    # @param value [Numeric, Integer, String] Score value (type depends on data_type)
    # @param id [String, nil] Score ID; reuse with timestamp when retrying
    # @param timestamp [Time, String, nil] Score time; defaults to now. Reuse with id when retrying.
    # @param trace_id [String, nil] Trace ID to associate with the score
    # @param session_id [String, nil] Session ID to associate with the score
    # @param observation_id [String, nil] Observation ID to associate with the score
    # @param comment [String, nil] Optional comment
    # @param metadata [Hash, nil] Optional metadata hash
    # @param environment [String, nil] Optional per-score environment override
    # @param data_type [Symbol] Data type (:numeric, :boolean, :categorical, :text, :correction)
    # @param dataset_run_id [String, nil] Optional dataset run ID to associate with the score
    # @param config_id [String, nil] Optional score config ID
    # @return [String, nil] ID of the created score, or nil when telemetry is disabled
    # @raise [ArgumentError] if validation fails
    # @raise [UnauthorizedError] if authentication fails
    # @raise [ApiError] if the API request fails
    #
    # @example Reuse score identity when retrying
    #   feedback = { id: "feedback-abc123", timestamp: Time.now, name: "quality", value: 0.85, trace_id: "abc123" }
    #   Langfuse.create_score!(**feedback) # Reuse feedback when retrying.
    # rubocop:disable Metrics/ParameterLists
    def create_score!(name:, value:, id: nil, timestamp: nil, trace_id: nil, session_id: nil, observation_id: nil,
                      comment: nil, metadata: nil, environment: nil, data_type: :numeric,
                      dataset_run_id: nil, config_id: nil)
      client.create_score!(
        name: name,
        value: value,
        id: id,
        timestamp: timestamp,
        trace_id: trace_id,
        session_id: session_id,
        observation_id: observation_id,
        comment: comment,
        metadata: metadata,
        environment: environment,
        data_type: data_type,
        dataset_run_id: dataset_run_id,
        config_id: config_id
      )
    end
    # rubocop:enable Metrics/ParameterLists

    # Create a score for the currently active observation (from OTel span)
    #
    # Extracts observation_id and trace_id from the active OpenTelemetry span.
    #
    # @param name [String] Score name (required)
    # @param value [Numeric, Integer, String] Score value
    # @param comment [String, nil] Optional comment
    # @param metadata [Hash, nil] Optional metadata hash
    # @param data_type [Symbol] Data type (:numeric, :boolean, :categorical, :text, :correction)
    # @return [void]
    # @raise [ArgumentError] if no active span or validation fails
    #
    # @example
    #   Langfuse.observe("operation") do |obs|
    #     Langfuse.score_active_observation(name: "accuracy", value: 0.92)
    #   end
    def score_active_observation(name:, value:, comment: nil, metadata: nil, data_type: :numeric)
      client.score_active_observation(
        name: name,
        value: value,
        comment: comment,
        metadata: metadata,
        data_type: data_type
      )
    end

    # Create a score for the currently active trace (from OTel span)
    #
    # Extracts trace_id from the active OpenTelemetry span.
    #
    # @param name [String] Score name (required)
    # @param value [Numeric, Integer, String] Score value
    # @param comment [String, nil] Optional comment
    # @param metadata [Hash, nil] Optional metadata hash
    # @param data_type [Symbol] Data type (:numeric, :boolean, :categorical, :text, :correction)
    # @return [void]
    # @raise [ArgumentError] if no active span or validation fails
    #
    # @example
    #   Langfuse.observe("operation") do |obs|
    #     Langfuse.score_active_trace(name: "overall_quality", value: 5)
    #   end
    def score_active_trace(name:, value:, comment: nil, metadata: nil, data_type: :numeric)
      client.score_active_trace(
        name: name,
        value: value,
        comment: comment,
        metadata: metadata,
        data_type: data_type
      )
    end

    # Force flush all queued score events
    #
    # Sends all queued score events to the API immediately.
    #
    # @return [void]
    #
    # @example
    #   Langfuse.flush_scores
    def flush_scores
      client.flush_scores if @client
    end

    # Generate a trace ID (deterministic when seeded, random otherwise).
    #
    # Use this to correlate Langfuse traces with external identifiers. The
    # same seed always produces the same trace ID across the Ruby, Python,
    # and JS SDKs (SHA-256 of the seed, first 16 bytes, as 32 hex chars).
    #
    # @note Avoid PII or secrets as seeds. See {TraceId.create} for details.
    # @param seed [String, nil] Optional deterministic seed
    # @return [String] 32-character lowercase hex trace ID
    # @raise [ArgumentError] if seed is not nil and not a String
    #
    # @example
    #   trace_id = Langfuse.create_trace_id(seed: "order-12345")
    #   Langfuse.observe("process", trace_id: trace_id) { |span| ... }
    def create_trace_id(seed: nil)
      TraceId.create(seed: seed)
    end

    # Reset global configuration and client (useful for testing)
    #
    # @return [void]
    def reset!
      ExitHook.disable
      client.shutdown if @client
      OtelSetup.shutdown(timeout: 5) if OtelSetup.initialized?
      @configuration = nil
      @client = nil
      @noop_tracer = nil
      @noop_tracer_provider = nil
      @emitted_warnings = nil
    rescue StandardError
      # Ignore shutdown errors during reset (e.g., in tests)
      @configuration = nil
      @client = nil
      @noop_tracer = nil
      @noop_tracer_provider = nil
      @emitted_warnings = nil
    end

    # Creates a new observation (root or child)
    #
    # This is the module-level factory method that creates observations of any type.
    # An explicit trace_id creates a parentless root. Otherwise it inherits the
    # active span, or the supplied parent_span_context for child observations.
    #
    # @param name [String] Descriptive name for the observation
    # @param attrs [Hash, Types::SpanAttributes, Types::GenerationAttributes, nil] Observation attributes
    # @param as_type [Symbol, String] Observation type (:span, :generation, :event, etc.)
    # @param trace_id [String, nil] Optional 32-char lowercase hex trace ID for a new parentless root.
    #   Mutually exclusive with `parent_span_context`. Use {Langfuse.create_trace_id} to generate one.
    #   Also marks the observation as a root for legacy trace summaries.
    # @param parent_span_context [OpenTelemetry::Trace::SpanContext, nil] Parent span context for child observations
    # @param start_time [Time, Integer, nil] Optional start time (Time object or Unix timestamp in nanoseconds)
    # @param skip_validation [Boolean] Skip validation (for internal use). Defaults to false.
    # @return [BaseObservation] The observation wrapper (Span, Generation, or Event)
    # @raise [ArgumentError] if an invalid observation type is provided, an invalid `trace_id` is given,
    #   or both `trace_id` and `parent_span_context` are provided
    #
    # @example Create root span
    #   span = Langfuse.start_observation("root-operation", { input: {...} })
    #
    # @example Create child generation
    #   child = Langfuse.start_observation("llm-call", { model: "gpt-4" },
    #                                       as_type: :generation,
    #                                       parent_span_context: parent.otel_span.context)
    #
    # @example Attach to a deterministic trace ID
    #   trace_id = Langfuse.create_trace_id(seed: "order-123")
    #   root = Langfuse.start_observation("process-order", trace_id: trace_id)
    # rubocop:disable Metrics/ParameterLists
    def start_observation(name, attrs = {}, as_type: :span, trace_id: nil, parent_span_context: nil,
                          start_time: nil, skip_validation: false)
      parent_span_context = resolve_trace_context(trace_id, parent_span_context)
      type_str = as_type.to_s
      validate_observation_type!(as_type, type_str) unless skip_validation

      otel_tracer, id_generator = otel_tracer_and_id_generator
      otel_span = create_otel_span(
        name: name,
        start_time: start_time,
        parent_span_context: parent_span_context,
        otel_tracer: otel_tracer,
        trace_id: trace_id && parent_span_context.trace_id,
        id_generator: id_generator
      )
      # Match Python's explicit trace-context root mark for legacy trace input/output.
      otel_span.set_attribute(OtelAttributes::AS_ROOT, true) if trace_id
      apply_observation_attributes(otel_span, type_str, attrs)

      observation = wrap_otel_span(otel_span, type_str, otel_tracer)
      # Events auto-end immediately when created
      observation.end if type_str == OBSERVATION_TYPES[:event]
      observation
    end
    # rubocop:enable Metrics/ParameterLists

    # Read the active OpenTelemetry trace ID without starting a trace.
    #
    # @return [String, nil] Lowercase hex ID, or nil when inactive or tracing is disabled
    # @raise [ConfigurationError] if configuration cannot be initialized
    def current_trace_id
      TraceId.current_span_context&.hex_trace_id if configuration.trace_export_enabled?
    end

    # Read the active OpenTelemetry span ID.
    #
    # @return [String, nil] Lowercase hex ID, or nil when inactive or tracing is disabled
    # @raise [ConfigurationError] if configuration cannot be initialized
    def current_observation_id
      TraceId.current_span_context&.hex_span_id if configuration.trace_export_enabled?
    end

    # Update the innermost active Langfuse observation using its normal masking and encoding.
    #
    # @param output [Object, nil] Output to record
    # @param metadata [Hash, nil] Metadata to merge
    # @return [nil] Updates only observations activated by a Langfuse block
    # @raise [ConfigurationError] if configuration cannot be initialized
    def update_current_observation(output: nil, metadata: nil)
      return unless configuration.trace_export_enabled?

      observation = OpenTelemetry::Context.value(CURRENT_OBSERVATION_KEY)
      # An unrelated OpenTelemetry child inherits context values from its parent.
      return unless observation && observation.otel_span.equal?(OpenTelemetry::Trace.current_span)

      observation.update(output: output, metadata: metadata)
      nil
    end

    # User-facing convenience method for creating root observations
    #
    # @param name [String] Descriptive name for the observation
    # @param attrs [Hash] Observation attributes (optional positional or keyword)
    # @param as_type [Symbol, String] Observation type (:span, :generation, :event, etc.)
    # @param trace_id [String, nil] Optional 32-char lowercase hex trace ID for a new parentless root.
    #   Use {Langfuse.create_trace_id} to generate one. Forwarded to {.start_observation}.
    # @param kwargs [Hash] Additional keyword arguments merged into observation attributes (e.g., input:, output:, metadata:)
    # @yield [observation] Optional block that receives the observation object
    # @yieldparam observation [BaseObservation] The observation object
    # @return [BaseObservation, Object] The observation (or block return value if block given)
    # @raise [ArgumentError] if an invalid `trace_id` is provided
    #
    # @example Block-based API (auto-ends)
    #   Langfuse.observe("operation") do |obs|
    #     result = perform_operation
    #     obs.update(output: result)
    #   end
    #
    # @example Stateful API (manual end)
    #   obs = Langfuse.observe("operation", input: { data: "test" })
    #   obs.update(output: { result: "success" })
    #   obs.end
    def observe(name, attrs = {}, as_type: :span, trace_id: nil, **kwargs, &block)
      merged_attrs = attrs.to_h.merge(kwargs)
      observation = start_observation(name, merged_attrs, as_type: as_type, trace_id: trace_id)
      return observation unless block

      observation.send(:run_in_context, &block)
    end

    # Registry mapping observation type strings to their wrapper classes
    OBSERVATION_TYPE_REGISTRY = {
      OBSERVATION_TYPES[:generation] => Generation,
      OBSERVATION_TYPES[:embedding] => Embedding,
      OBSERVATION_TYPES[:event] => Event,
      OBSERVATION_TYPES[:agent] => Agent,
      OBSERVATION_TYPES[:tool] => Tool,
      OBSERVATION_TYPES[:chain] => Chain,
      OBSERVATION_TYPES[:retriever] => Retriever,
      OBSERVATION_TYPES[:evaluator] => Evaluator,
      OBSERVATION_TYPES[:guardrail] => Guardrail,
      OBSERVATION_TYPES[:span] => Span
    }.freeze

    private

    # @api private
    def resolve_trace_context(trace_id, parent_span_context)
      return parent_span_context unless trace_id
      raise ArgumentError, "Cannot specify both trace_id and parent_span_context" if parent_span_context

      TraceId.send(:to_span_context, trace_id)
    end

    # @api private
    def validate_observation_type!(as_type, type_str)
      return if valid_observation_type?(as_type)

      valid_types = OBSERVATION_TYPES.values.sort.join(", ")
      raise ArgumentError, "Invalid observation type: #{type_str}. Valid types: #{valid_types}"
    end

    # @api private
    def apply_observation_attributes(otel_span, type_str, attrs)
      # Guard against ended spans — should always be recording here, but safe.
      return unless otel_span.recording?

      otel_attrs = OtelAttributes.create_observation_attributes(type_str, attrs.to_h, mask: configuration.mask)
      otel_attrs.each { |key, value| otel_span.set_attribute(key, value) }
    end

    # Validates that an observation type is valid
    #
    # Checks if the provided type (symbol or string) matches a valid observation type
    # in the OBSERVATION_TYPES constant.
    #
    # @param type [Symbol, String, Object] The observation type to validate
    # @return [Boolean] true if valid, false otherwise
    #
    # @example
    #   valid_observation_type?(:span)      # => true
    #   valid_observation_type?("span")     # => true
    #   valid_observation_type?(:invalid)   # => false
    #   valid_observation_type?(nil)        # => false
    def valid_observation_type?(type)
      return false unless type.respond_to?(:to_sym)

      OBSERVATION_TYPES.key?(type.to_sym)
    rescue TypeError
      false
    end

    # Gets the OpenTelemetry tracer and its root ID generator for Langfuse
    #
    # Capture the ID generator from the same provider as the returned tracer,
    # so concurrent shutdown or reconfiguration cannot switch its root context key.
    # @return [Array] The OTel tracer and optional root ID generator
    # @api private
    def otel_tracer_and_id_generator
      return [noop_tracer, nil] unless ensure_tracing_started

      provider = tracer_provider
      id_generator = provider.id_generator if provider.respond_to?(:id_generator)
      id_generator = nil unless id_generator.is_a?(RootSpanIdGenerator)
      [provider.tracer(LANGFUSE_TRACER_NAME, Langfuse::VERSION), id_generator]
    end

    # Creates an OpenTelemetry span (root or child)
    #
    # @param name [String] Span name
    # @param start_time [Time, Integer, nil] Optional start time
    # @param parent_span_context [OpenTelemetry::Trace::SpanContext, nil] Parent span context
    # @param otel_tracer [OpenTelemetry::SDK::Trace::Tracer] The OTel tracer
    # @param trace_id [String, nil] Validated binary trace ID for an explicit root
    # @param id_generator [RootSpanIdGenerator, nil] ID generator captured with the tracer
    # @return [OpenTelemetry::SDK::Trace::Span] The created span
    # @api private
    def create_otel_span(name:, otel_tracer:, start_time: nil, parent_span_context: nil, trace_id: nil,
                         id_generator: nil)
      if trace_id && id_generator
        # Start an actual root through the internal provider's ID generator, so
        # native root sampling sees an invalid parent rather than a sampled placeholder.
        return id_generator.with_trace_id(trace_id) do |context|
          otel_tracer.start_span(name, with_parent: context, start_timestamp: start_time)
        end
      end

      if parent_span_context
        # Create child span with parent context
        # Create a non-recording span from the parent context to set in context
        parent_span = OpenTelemetry::Trace.non_recording_span(parent_span_context)
        parent_context = OpenTelemetry::Trace.context_with_span(parent_span)
        OpenTelemetry::Context.with_current(parent_context) do
          otel_tracer.start_span(name, start_timestamp: start_time)
        end
      else
        # Create root span
        otel_tracer.start_span(name, start_timestamp: start_time)
      end
    end

    # Wraps an OpenTelemetry span in the appropriate observation class
    #
    # @param otel_span [OpenTelemetry::SDK::Trace::Span] The OTel span
    # @param type_str [String] Observation type string
    # @param otel_tracer [OpenTelemetry::SDK::Trace::Tracer] The OTel tracer
    # @param attributes [Hash, nil] Optional attributes
    # @return [BaseObservation] Appropriate observation wrapper instance
    def wrap_otel_span(otel_span, type_str, otel_tracer, attributes: nil)
      observation_class = OBSERVATION_TYPE_REGISTRY[type_str] || Span
      observation_class.new(otel_span, otel_tracer, attributes: attributes)
    end

    def ensure_tracing_started
      return false unless configuration.trace_export_enabled?
      return true if OtelSetup.initialized?

      OtelSetup.setup(configuration)
      true
    rescue ConfigurationError => e
      warn_once(:tracing, tracing_disabled_message(e.message))
      false
    end

    # A dropped span is otherwise silent, so warn the first time it happens
    # without flooding logs on every subsequent call.
    def warn_once(key, message)
      warning_mutex.synchronize do
        return if emitted_warnings[key]

        warning_logger.warn(message)
        emitted_warnings[key] = true
      end
    end

    def emitted_warnings
      @emitted_warnings ||= {}
    end

    # The warning fires precisely when configuration is known-bad, which
    # includes the case where building it raises. Reading `configuration` here
    # would re-raise and escape the rescue that called us, so use the memoized
    # object only if it already exists.
    def warning_logger
      configured_logger = @configuration&.logger
      return configured_logger if configured_logger.respond_to?(:warn)

      @warning_logger ||= Logger.new($stdout, level: Logger::WARN)
    end

    def tracing_disabled_message(detail)
      "Langfuse tracing is disabled: #{detail}"
    end

    def warning_mutex
      @warning_mutex ||= Mutex.new
    end

    def noop_tracer
      @noop_tracer ||= noop_tracer_provider.tracer(LANGFUSE_TRACER_NAME, Langfuse::VERSION)
    end

    def noop_tracer_provider
      @noop_tracer_provider ||= OpenTelemetry::Trace::TracerProvider.new
    end
  end
  # rubocop:enable Metrics/ClassLength
end
# rubocop:enable Metrics/ModuleLength
