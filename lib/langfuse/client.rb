# frozen_string_literal: true

require "concurrent/atomic/atomic_reference"
require "forwardable"
require_relative "fork_safety"
require_relative "project_urls"

module Langfuse
  # Main client for Langfuse SDK
  #
  # Provides a unified interface for interacting with the Langfuse API.
  # Handles prompt fetching and returns the appropriate prompt client
  # (TextPromptClient or ChatPromptClient) based on the prompt type.
  #
  # @example
  #   config = Langfuse::Config.new(
  #     public_key: "pk_...",
  #     secret_key: "sk_...",
  #     cache_ttl: 120
  #   )
  #   client = Langfuse::Client.new(config)
  #   prompt = client.get_prompt("greeting")
  #   compiled = prompt.compile(name: "Alice")
  #
  # rubocop:disable Metrics/ClassLength
  class Client
    extend Forwardable
    include ProjectUrls

    # Distinct completed lookups let waiters share even a nil result.
    ProjectLookup = Data.define(:id)
    private_constant :ProjectLookup

    # @return [Integer] Default page size when fetching all dataset items
    DATASET_ITEMS_PAGE_SIZE = 50

    # @return [Config] The client configuration
    attr_reader :config

    # Return the underlying API client, building it on first non-telemetry use.
    #
    # @return [ApiClient] The underlying API client
    # @raise [ConfigurationError] if the full client configuration is invalid
    def api_client
      @api_client || @api_client_mutex.synchronize { @api_client ||= build_validated_api_client }
    end

    # Pure pass-throughs to {ApiClient}. See {ApiClient} for parameter and
    # return-value documentation; the public surface here is identical.
    #
    # @!method list_prompts(page: nil, limit: nil)
    # @!method invalidate_prompt_cache(name, version: nil, label: nil)
    # @!method invalidate_prompt_cache_by_name(name)
    # @!method clear_prompt_cache
    # @!method prompt_cache_stats
    # @!method prompt_cache_key(name, version: nil, label: nil)
    # @!method validate_prompt_cache_backend!
    # @!method list_traces(**options)
    # @!method get_trace(id)
    # @!method list_observations(**options)
    # @!method each_observation_page(**options)
    # @!method query_metrics(query:)
    # @!method list_scores(**options)
    # @!method list_experiments(**options)
    # @!method list_experiment_items(**options)
    # @!method list_datasets(page: nil, limit: nil)
    # @!method get_dataset_run(dataset_name:, run_name:)
    # @!method create_dataset_run_item(**)
    def_delegators :api_client,
                   :list_prompts,
                   :invalidate_prompt_cache,
                   :invalidate_prompt_cache_by_name,
                   :clear_prompt_cache,
                   :prompt_cache_stats,
                   :prompt_cache_key,
                   :validate_prompt_cache_backend!,
                   :list_traces,
                   :get_trace,
                   :list_observations,
                   :each_observation_page,
                   :query_metrics,
                   :list_scores,
                   :list_experiments,
                   :list_experiment_items,
                   :list_datasets,
                   :get_dataset_run,
                   :create_dataset_run_item

    # Initialize a new Langfuse client
    #
    # @param config [Config] Configuration object
    # @return [Client]
    def initialize(config)
      @config = config
      initialize_mutexes
      # URL helpers can read the last completed lookup during an experiment retry.
      @project_lookup = Concurrent::AtomicReference.new
      if telemetry_enabled?
        config.validate!
        @api_client = build_api_client
        @score_client = build_score_client
      else
        config.validate_telemetry_disabled!
      end
      ForkSafety.register(self)
    end

    # Fetch a prompt and return the appropriate client
    #
    # Fetches the prompt from the Langfuse API and returns either a
    # TextPromptClient or ChatPromptClient based on the prompt type.
    #
    # @param name [String] The name of the prompt
    # @param version [Integer, nil] Optional specific version number
    # @param label [String, nil] Optional label (e.g., "production", "latest")
    # @param fallback [String, Array, nil] Optional fallback prompt to use on error
    # @param type [Symbol, nil] Required when fallback is provided (:text or :chat)
    # @param cache_ttl [Integer, nil] Optional TTL override for this fetch
    # @return [TextPromptClient, ChatPromptClient] The prompt client
    # @raise [ArgumentError] if both version and label are provided
    # @raise [ArgumentError] if fallback is provided without type
    # @raise [NotFoundError] if the prompt is not found and no fallback provided
    # @raise [UnauthorizedError] if authentication fails and no fallback provided
    # @raise [ApiError] for other API errors and no fallback provided
    #
    # @example With fallback for graceful degradation
    #   prompt = client.get_prompt("greeting", fallback: "Hello {{name}}!", type: :text)
    def get_prompt(name, version: nil, label: nil, fallback: nil, type: nil, cache_ttl: nil)
      get_prompt_result(
        name,
        version: version,
        label: label,
        fallback: fallback,
        type: type,
        cache_ttl: cache_ttl
      ).prompt
    end

    # Fetch a prompt and return cache metadata.
    #
    # @param name [String] The name of the prompt
    # @param version [Integer, nil] Optional specific version number
    # @param label [String, nil] Optional label (e.g., "production", "latest")
    # @param fallback [String, Array, nil] Optional fallback prompt to use on error
    # @param type [Symbol, nil] Required when fallback is provided (:text or :chat)
    # @param cache_ttl [Integer, nil] Optional TTL override for this fetch
    # @return [PromptFetchResult] Prompt client plus cache metadata
    # @raise [ArgumentError] if fallback is provided without type
    # @raise [NotFoundError] if the prompt is not found and no fallback provided
    # @raise [UnauthorizedError] if authentication fails and no fallback provided
    # @raise [ApiError] for other API errors and no fallback provided
    def get_prompt_result(name, version: nil, label: nil, fallback: nil, type: nil, cache_ttl: nil)
      validate_fallback_usage!(fallback, type)

      api_result = api_client.get_prompt_result(name, version: version, label: label, cache_ttl: cache_ttl)
      build_client_fetch_result(api_result, build_prompt_client(api_result.prompt))
    rescue ApiError, NotFoundError, UnauthorizedError => e
      # If no fallback, re-raise the error
      raise e unless fallback

      # Log warning and return fallback
      config.logger.warn("Langfuse API error for prompt '#{name}': #{e.message}. Using fallback.")
      key = api_client.prompt_cache_key(name, version: version, label: label)
      build_fallback_prompt_result(key, fallback: fallback, type: type, cache_ttl: cache_ttl, error: e)
    end

    # Refresh a prompt from the API, optionally writing through to cache.
    #
    # @param name [String] The name of the prompt
    # @param version [Integer, nil] Optional specific version number
    # @param label [String, nil] Optional label (e.g., "production", "latest")
    # @param cache_ttl [Integer, nil] Optional TTL override for this refresh
    # @return [PromptFetchResult] Prompt client plus cache metadata
    # @raise [ArgumentError] if both version and label are provided
    # @raise [NotFoundError] if the prompt is not found
    # @raise [UnauthorizedError] if authentication fails
    # @raise [ApiError] for other API errors
    def refresh_prompt(name, version: nil, label: nil, cache_ttl: nil)
      api_result = api_client.refresh_prompt(name, version: version, label: label, cache_ttl: cache_ttl)
      build_client_fetch_result(api_result, build_prompt_client(api_result.prompt))
    end

    # Convenience method: fetch and compile a prompt in one call
    #
    # This is a shorthand for calling get_prompt followed by compile.
    # Returns the compiled prompt ready to use with your LLM.
    #
    # @param name [String] The name of the prompt
    # @param variables [Hash] Variables to substitute in the prompt
    # @param version [Integer, nil] Optional specific version number
    # @param label [String, nil] Optional label (e.g., "production", "latest")
    # @param fallback [String, Array, nil] Optional fallback prompt to use on error
    # @param type [Symbol, nil] Required when fallback is provided (:text or :chat)
    # @param cache_ttl [Integer, nil] Optional TTL override for this fetch
    # @return [String, Array<Hash>] Compiled prompt (String for text, Array for chat)
    # @raise [ArgumentError] if both version and label are provided
    # @raise [ArgumentError] if fallback is provided without type
    # @raise [NotFoundError] if the prompt is not found and no fallback provided
    # @raise [UnauthorizedError] if authentication fails and no fallback provided
    # @raise [ApiError] for other API errors and no fallback provided
    #
    # @example Compile a text prompt
    #   text = client.compile_prompt("greeting", variables: { name: "Alice" })
    #   # => "Hello Alice!"
    #
    # @example Compile a chat prompt
    #   messages = client.compile_prompt("support-bot", variables: { company: "Acme" })
    #   # => [{ role: :system, content: "You are a support agent for Acme" }]
    #
    # @example With fallback
    #   text = client.compile_prompt(
    #     "greeting",
    #     variables: { name: "Alice" },
    #     fallback: "Hello {{name}}!",
    #     type: :text
    #   )
    # rubocop:disable Metrics/ParameterLists
    def compile_prompt(name, variables: {}, version: nil, label: nil, fallback: nil, type: nil, cache_ttl: nil)
      prompt = get_prompt(
        name,
        version: version,
        label: label,
        fallback: fallback,
        type: type,
        cache_ttl: cache_ttl
      )
      prompt.compile(**variables)
    end
    # rubocop:enable Metrics/ParameterLists

    # Create a new prompt (or new version if name already exists)
    #
    # Creates a new prompt in Langfuse. If a prompt with the same name already
    # exists, this creates a new version of that prompt.
    #
    # @param name [String] The prompt name (required)
    # @param prompt [String, Array<Hash>] The prompt content (required)
    #   - For text prompts: a string with {{variable}} placeholders
    #   - For chat prompts: array of message hashes with role and content
    # @param type [Symbol] Prompt type (:text or :chat) (required)
    # @param config [Hash] Optional configuration (model parameters, tools, etc.)
    # @param labels [Array<String>] Optional labels (e.g., ["production"])
    # @param tags [Array<String>] Optional tags for categorization
    # @param commit_message [String, nil] Optional commit message
    # @return [TextPromptClient, ChatPromptClient] The created prompt client
    # @raise [ArgumentError] if required parameters are missing or invalid
    # @raise [UnauthorizedError] if authentication fails
    # @raise [ApiError] for other API errors
    #
    # @example Create a text prompt
    #   prompt = client.create_prompt(
    #     name: "greeting",
    #     prompt: "Hello {{name}}!",
    #     type: :text,
    #     labels: ["production"],
    #     config: { model: "gpt-4o", temperature: 0.7 }
    #   )
    #
    # @example Create a chat prompt
    #   prompt = client.create_prompt(
    #     name: "support-bot",
    #     prompt: [
    #       { role: "system", content: "You are a {{role}} assistant" },
    #       { role: "user", content: "{{question}}" }
    #     ],
    #     type: :chat,
    #     labels: ["staging"]
    #   )
    # rubocop:disable Metrics/ParameterLists
    def create_prompt(name:, prompt:, type:, config: {}, labels: [], tags: [], commit_message: nil)
      validate_prompt_type!(type)
      validate_prompt_content!(prompt, type)

      prompt_data = api_client.create_prompt(
        name: name,
        prompt: normalize_prompt_content(prompt, type),
        type: type.to_s,
        config: config,
        labels: labels,
        tags: tags,
        commit_message: commit_message
      )

      build_prompt_client(prompt_data)
    end
    # rubocop:enable Metrics/ParameterLists

    # Update an existing prompt version's metadata
    #
    # Updates the labels of an existing prompt version.
    # Note: The prompt content itself cannot be changed after creation.
    #
    # @param name [String] The prompt name (required)
    # @param version [Integer] The version number to update (required)
    # @param labels [Array<String>] New labels (replaces existing). Required.
    # @return [TextPromptClient, ChatPromptClient] The updated prompt client
    # @raise [ArgumentError] if labels is not an array
    # @raise [NotFoundError] if the prompt is not found
    # @raise [UnauthorizedError] if authentication fails
    # @raise [ApiError] for other API errors
    #
    # @example Update labels to promote to production
    #   prompt = client.update_prompt(
    #     name: "greeting",
    #     version: 2,
    #     labels: ["production"]
    #   )
    def update_prompt(name:, version:, labels:)
      prompt_data = api_client.update_prompt(
        name: name,
        version: version,
        labels: labels
      )

      build_prompt_client(prompt_data)
    end

    # Lazily-fetched project ID for URL generation
    #
    # Fetches the project ID from the API on first access and caches it.
    # Returns nil if the API call fails (URL generation is non-critical).
    #
    # @param retry_if_missing [Boolean] Retry a failed or empty lookup once for this call
    # @return [String, nil] The Langfuse project ID
    def project_id(retry_if_missing: false)
      previous = @project_lookup.get
      return previous.id if previous && (previous.id || !retry_if_missing)

      @project_id_mutex.synchronize do
        current = @project_lookup.get
        return current.id unless current.equal?(previous)

        id = fetch_project_id
        @project_lookup.set(ProjectLookup.new(id))
        id
      end
    end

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
    #   client.create_score(name: "quality", value: 0.85, trace_id: "abc123")
    #
    # @example Boolean score
    #   client.create_score(name: "passed", value: true, trace_id: "abc123", data_type: :boolean)
    #
    # @example Categorical score
    #   client.create_score(name: "category", value: "high", trace_id: "abc123", data_type: :categorical)
    #
    # @example Text score (1 to 500 characters)
    #   client.create_score(name: "reviewer_notes", value: "Helpful but verbose",
    #                       trace_id: "abc123", data_type: :text)
    #
    # @example Corrected output (conventionally named "output")
    #   client.create_score(name: "output", value: "The corrected output", trace_id: "abc123",
    #                       observation_id: "def456", data_type: :correction)
    # rubocop:disable Metrics/ParameterLists
    def create_score(name:, value:, id: nil, timestamp: nil, trace_id: nil, session_id: nil, observation_id: nil,
                     comment: nil, metadata: nil, environment: nil, data_type: :numeric,
                     dataset_run_id: nil, config_id: nil)
      active_score_client&.create(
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
    #   client.create_score!(**feedback) # Reuse feedback when retrying.
    # rubocop:disable Metrics/ParameterLists
    def create_score!(name:, value:, id: nil, timestamp: nil, trace_id: nil, session_id: nil, observation_id: nil,
                      comment: nil, metadata: nil, environment: nil, data_type: :numeric,
                      dataset_run_id: nil, config_id: nil)
      active_score_client&.create!(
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
    #     client.score_active_observation(name: "accuracy", value: 0.92)
    #   end
    def score_active_observation(name:, value:, comment: nil, metadata: nil, data_type: :numeric)
      active_score_client&.score_active_observation(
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
    #     client.score_active_trace(name: "overall_quality", value: 5)
    #   end
    def score_active_trace(name:, value:, comment: nil, metadata: nil, data_type: :numeric)
      active_score_client&.score_active_trace(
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
    #   client.flush_scores
    def flush_scores
      active_score_client&.flush
    end

    # Shutdown the client and flush any pending scores
    #
    # Also shuts down the cache if it supports shutdown (e.g., SWR thread pool).
    #
    # @return [void]
    def shutdown
      @score_client&.shutdown
      @api_client_mutex.synchronize { @api_client }&.shutdown
    end

    # Create a new dataset
    #
    # @param name [String] Dataset name (required)
    # @param description [String, nil] Optional description
    # @param metadata [Hash, nil] Optional metadata hash
    # @param input_schema [Hash, nil] JSON Schema for item inputs
    # @param expected_output_schema [Hash, nil] JSON Schema for expected outputs
    # @return [DatasetClient] The created dataset client
    # @raise [UnauthorizedError] if authentication fails
    # @raise [ApiError] for other API errors
    #
    # @example
    #   dataset = client.create_dataset(name: "my-dataset", description: "QA evaluation set")
    def create_dataset(name:, description: nil, metadata: nil, input_schema: nil, expected_output_schema: nil)
      data = api_client.create_dataset(
        name: name, description: description, metadata: metadata,
        input_schema: input_schema, expected_output_schema: expected_output_schema
      )
      DatasetClient.new(data, client: self)
    end

    # Fetch a dataset by name
    #
    # @param name [String] Dataset name (supports folder paths like "evaluation/qa-dataset")
    # @param version [Time, String, nil] Item snapshot as a Time or RFC 3339 timestamp with timezone
    # @raise [ArgumentError] for an invalid or future version
    # @return [DatasetClient] The dataset client
    # @raise [NotFoundError] if the dataset is not found
    # @raise [UnauthorizedError] if authentication fails
    # @raise [ApiError] for other API errors
    #
    # @example
    #   dataset = client.get_dataset("my-dataset")
    def get_dataset(name, version: nil)
      snapshot = DatasetVersion.select(version)
      DatasetClient.new(api_client.get_dataset(name), client: self, version: snapshot)
    end

    # Create a new dataset item
    #
    # @param dataset_name [String] Name of the dataset to add item to (required)
    # @param input [Object, nil] Input data for the item
    # @param expected_output [Object, nil] Expected output for evaluation
    # @param metadata [Hash, nil] Optional metadata
    # @param id [String, nil] Optional ID for upsert behavior
    # @param source_trace_id [String, nil] Link to source trace
    # @param source_observation_id [String, nil] Link to source observation
    # @param status [Symbol, nil] Item status (:active or :archived)
    # @return [DatasetItemClient] The created dataset item client
    # @raise [UnauthorizedError] if authentication fails
    # @raise [ApiError] for other API errors
    #
    # @example
    #   item = client.create_dataset_item(
    #     dataset_name: "my-dataset",
    #     input: { query: "What is Ruby?" },
    #     expected_output: { answer: "A programming language" }
    #   )
    # rubocop:disable Metrics/ParameterLists
    def create_dataset_item(dataset_name:, input: nil, expected_output: nil,
                            metadata: nil, id: nil, source_trace_id: nil,
                            source_observation_id: nil, status: nil)
      data = api_client.create_dataset_item(
        dataset_name: dataset_name, input: input, expected_output: expected_output,
        metadata: metadata, id: id, source_trace_id: source_trace_id,
        source_observation_id: source_observation_id, status: status
      )
      DatasetItemClient.new(data, client: self)
    end
    # rubocop:enable Metrics/ParameterLists

    # Fetch a dataset item by ID
    #
    # @param id [String] Dataset item ID
    # @return [DatasetItemClient] The dataset item client
    # @raise [NotFoundError] if the item is not found
    # @raise [UnauthorizedError] if authentication fails
    # @raise [ApiError] for other API errors
    #
    # @example
    #   item = client.get_dataset_item("item-uuid-123")
    def get_dataset_item(id)
      data = api_client.get_dataset_item(id)
      DatasetItemClient.new(data, client: self)
    end

    # List items in a dataset
    #
    # When page is nil (default), auto-paginates to fetch all items.
    # When page is provided, returns only that single page.
    #
    # @param dataset_name [String] Name of the dataset (required)
    # @param page [Integer, nil] Optional page number for pagination
    # @param limit [Integer, nil] Optional limit per page
    # @param source_trace_id [String, nil] Filter by source trace ID
    # @param source_observation_id [String, nil] Filter by source observation ID
    # @param version [Time, String, nil] Item snapshot as a Time or RFC 3339 timestamp with timezone
    # @raise [ArgumentError] for an invalid or future version
    # @return [Array<DatasetItemClient>] Array of dataset item clients
    # @raise [UnauthorizedError] if authentication fails
    # @raise [ApiError] for other API errors
    #
    # @example
    #   items = client.list_dataset_items(dataset_name: "my-dataset", limit: 50)
    def list_dataset_items(dataset_name:, page: nil, limit: nil,
                           source_trace_id: nil, source_observation_id: nil, version: nil)
      snapshot = DatasetVersion.select(version)
      filters = { dataset_name: dataset_name, version: snapshot, source_trace_id: source_trace_id,
                  source_observation_id: source_observation_id }

      items = if page
                fetch_dataset_items_page(page: page, limit: limit, **filters)
              else
                fetch_all_dataset_items(limit: limit, **filters)
              end

      items.map { |data| DatasetItemClient.new(data, client: self, dataset_version: snapshot) }
    end

    # Delete a dataset item by ID
    #
    # @param id [String] Dataset item ID
    # @return [nil]
    # @raise [UnauthorizedError] if authentication fails
    # @raise [ApiError] for other API errors
    # @note 404 responses are treated as success to keep DELETE idempotent across retries
    #
    # @example
    #   client.delete_dataset_item("item-uuid-123")
    def delete_dataset_item(id)
      api_client.delete_dataset_item(id)
      nil
    end

    # List dataset runs for a dataset
    #
    # When page is nil (default), auto-paginates to fetch all runs.
    # When page is provided, returns only that single page.
    #
    # @param dataset_name [String] Dataset name (required)
    # @param page [Integer, nil] Optional page number for pagination
    # @param limit [Integer, nil] Optional limit per page
    # @return [Array<Hash>] Array of dataset run hashes
    # @raise [UnauthorizedError] if authentication fails
    # @raise [ApiError] for other API errors
    def list_dataset_runs(dataset_name:, page: nil, limit: nil)
      if page
        fetch_dataset_runs_page(dataset_name: dataset_name, page: page, limit: limit)
      else
        fetch_all_dataset_runs(dataset_name: dataset_name, limit: limit)
      end
    end

    # Delete a dataset run by name
    #
    # @param dataset_name [String] Dataset name (required)
    # @param run_name [String] Run name (required)
    # @return [nil]
    # @raise [NotFoundError] if the dataset run is not found
    # @raise [UnauthorizedError] if authentication fails
    # @raise [ApiError] for other API errors
    # @note 404 responses raise NotFoundError to preserve strict delete semantics
    def delete_dataset_run(dataset_name:, run_name:)
      api_client.delete_dataset_run(dataset_name: dataset_name, run_name: run_name)
      nil
    end

    # Evaluate stored observations and write scores to their original IDs.
    #
    # @param evaluators [Array<#call>] Keyword callables returning the same results as experiment evaluators
    # @param limit [Integer] Page size, from 1 to 1000
    # @param max_items [Integer, nil] Maximum observations to process in this call
    # @param resume_from [String, nil] Token from a previous call with the same query and evaluators
    # @param filters [Hash] Observation filters including trace_id or both time bounds. Excludes filter and cursor.
    # @yieldparam observation [Hash] Stored observation with string keys and raw input and output
    # @yieldreturn [Hash] Keyword arguments for each evaluator
    # @return [BatchedEvaluation::Result] Counts for this call, failures and an optional resume token
    # @raise [ArgumentError] for invalid arguments, an unbounded query or an incompatible token
    def run_batched_evaluation(evaluators:, limit: 50, max_items: nil, resume_from: nil, **filters, &mapper)
      BatchedEvaluation.new(self, evaluators, &mapper).run(
        limit: limit, max_items: max_items, resume_from: resume_from, **filters
      )
    end

    # Run an experiment against local data or a named dataset
    #
    # @param name [String] Experiment/run name (required)
    # @param data [Array<Hash, DatasetItemClient>, nil] Local data items (each Hash with
    #   :input/:expected_output or "input"/"expected_output"; also accepts DatasetItemClient
    #   objects, e.g. when called from {DatasetClient#run_experiment})
    # @param dataset_name [String, nil] Dataset name to fetch items from
    # @param dataset_version [Time, String, nil] Item snapshot to fetch when using dataset_name.
    #   With data:, an assertion that every dataset item was read at that snapshot. It never
    #   assigns a version to an item; local rows are not versioned
    # @param task [Proc] Callable receiving a single argument (the item).
    #   The item is a {DatasetItemClient} (when using dataset_name:) or
    #   {ExperimentItem} (when using data:). Tracing is handled automatically;
    #   use {DatasetItemClient#run} for direct span access.
    # @param description [String, nil] Optional run description
    # @param evaluators [Array<Proc>] Item-level evaluators
    # @param run_evaluators [Array<Proc>] Evaluators for this call's primary experiment results
    # @param metadata [Hash, nil] Optional metadata
    # @param max_concurrency [Integer] Positive worker limit. Above one, tasks and item evaluators must be thread-safe.
    # @param experiment_id [String, nil] Nonblank ID to share across workers or resumed runs
    # @param run_name [String, nil] Explicit run name (nil or "" defaults to "name - timestamp")
    # @return [ExperimentResult]
    # @raise [ArgumentError] for invalid concurrency, experiment IDs or data arguments
    # @raise [ArgumentError] for an invalid or future dataset_version, or when a dataset item in data:
    #   was read without a snapshot or at a different snapshot
    # rubocop:disable Metrics/ParameterLists
    def run_experiment(name:, task:, data: nil, dataset_name: nil, dataset_version: nil, description: nil,
                       evaluators: [], run_evaluators: [], metadata: nil, run_name: nil, experiment_id: nil,
                       max_concurrency: 1)
      raise ArgumentError, "Provide either data: or dataset_name:, not both" if data && dataset_name
      raise ArgumentError, "Provide data: or dataset_name:" unless data || dataset_name

      ExperimentRunner.validate_concurrency!(max_concurrency)
      ExperimentAttributes.validate_experiment_id!(experiment_id)
      snapshot = DatasetVersion.select(dataset_version)
      items = resolve_experiment_items(data, dataset_name, snapshot)

      ExperimentRunner.new(
        client: self,
        name: name,
        items: items,
        task: task,
        evaluators: evaluators,
        run_evaluators: run_evaluators,
        metadata: metadata,
        description: description,
        run_name: run_name,
        experiment_id: experiment_id
      ).execute(max_concurrency: max_concurrency)
    end
    # rubocop:enable Metrics/ParameterLists

    private

    # A child keeps completed project lookups but must never wait on a parent thread.
    # @api private
    def initialize_mutexes
      @api_client_mutex = Mutex.new
      @score_client_mutex = Mutex.new
      @project_id_mutex = Mutex.new
    end
    alias reset_after_fork initialize_mutexes

    def build_validated_api_client
      config.validate!
      build_api_client
    end

    def build_api_client
      cache = create_cache if cache_enabled?
      ApiClient.new(
        public_key: config.public_key,
        secret_key: config.secret_key,
        base_url: config.base_url,
        timeout: config.timeout,
        logger: config.logger,
        cache: cache,
        cache_observer: config.prompt_cache_observer
      )
    end

    def telemetry_enabled?
      config.telemetry_enabled?
    end

    def active_score_client
      return unless telemetry_enabled?

      @score_client_mutex.synchronize { @score_client ||= build_score_client }
    end

    def build_score_client
      ScoreClient.new(api_client: api_client, config: config)
    end

    attr_reader :score_client

    # Fetch the project ID for a new lookup.
    #
    # @return [String, nil] the project ID, or nil on failure
    def fetch_project_id
      data = api_client.get_projects
      id = data.dig("data", 0, "id")
      id if id.is_a?(String) && !id.strip.empty?
    rescue StandardError
      nil
    end

    def fetch_dataset_items_page(page:, limit:, **filters)
      api_client.list_dataset_items(page: page, limit: limit, **filters)
    end

    def fetch_all_dataset_items(limit:, **filters)
      fetch_all_paginated_data(limit: limit) do |page:, per_page:|
        api_client.list_dataset_items_paginated(page: page, limit: per_page, **filters)
      end
    end

    def fetch_dataset_runs_page(dataset_name:, page:, limit:)
      api_client.list_dataset_runs(dataset_name: dataset_name, page: page, limit: limit)
    end

    def fetch_all_dataset_runs(dataset_name:, limit:)
      fetch_all_paginated_data(limit: limit) do |page:, per_page:|
        api_client.list_dataset_runs_paginated(dataset_name: dataset_name, page: page, limit: per_page)
      end
    end

    # Keep dataset collection pagination semantics in one place so edge cases
    # like missing or zero totalPages stay consistent across APIs.
    def fetch_all_paginated_data(limit:)
      page_size = limit || DATASET_ITEMS_PAGE_SIZE
      first_result = yield(page: 1, per_page: page_size)
      records = first_result["data"] || []
      total_pages = first_result.dig("meta", "totalPages") || 1

      (2..total_pages).each do |page|
        result = yield(page: page, per_page: page_size)
        records.concat(result["data"] || [])
      end

      records
    end

    def resolve_experiment_items(data, dataset_name, snapshot)
      return list_dataset_items(dataset_name: dataset_name, version: snapshot) unless data

      data.each { |item| validate_item_snapshot!(item, snapshot) } if snapshot
      data
    end

    # A recorded version must be provable: only an item that was read at a
    # snapshot carries it. The JavaScript SDK labels any dataset item instead.
    # @api private
    def validate_item_snapshot!(item, snapshot)
      return unless item.is_a?(DatasetItemClient)
      return if DatasetVersion.same_snapshot?(item.dataset_version, snapshot)

      requested = DatasetVersion.format(snapshot)
      if item.dataset_version.nil?
        raise ArgumentError,
              "dataset_version #{requested} cannot be recorded for dataset item #{item.id} because the item " \
              "was not read at a snapshot. Read the items with list_dataset_items(dataset_name:, version:) " \
              "or get_dataset(name, version:).items, or omit dataset_version:."
      end
      raise ArgumentError,
            "dataset_version #{requested} differs from the snapshot " \
            "#{DatasetVersion.format(item.dataset_version)} that dataset item #{item.id} was read from. " \
            "Omit dataset_version: to keep each item's own snapshot, or list the items again with that version."
    end

    def validate_fallback_usage!(fallback, type)
      return unless fallback && !type

      raise ArgumentError, "type parameter is required when fallback is provided (use :text or :chat)"
    end

    def build_client_fetch_result(api_result, prompt_client)
      PromptFetchResult.new(
        prompt: prompt_client,
        logical_key: api_result.logical_key,
        storage_key: api_result.storage_key,
        cache_status: api_result.cache_status,
        source: api_result.source,
        name: prompt_client.name,
        version: prompt_client.version,
        label: api_result.label
      )
    end

    def build_fallback_prompt_result(key, fallback:, type:, cache_ttl:, error:)
      prompt_client = build_fallback_prompt_client(key.name, fallback, type)
      cache_status = fallback_cache_status(cache_ttl)
      api_client.emit_prompt_fallback_event(key, cache_status: cache_status, error: error)
      PromptFetchResult.new(
        prompt: prompt_client,
        logical_key: key.logical_key,
        storage_key: key.storage_key,
        cache_status: cache_status,
        source: CacheSource::FALLBACK,
        name: key.name,
        version: key.version || prompt_client.version,
        label: key.resolved_label
      )
    end

    def fallback_cache_status(cache_ttl)
      return CacheStatus::BYPASS if cache_ttl&.zero?
      return CacheStatus::DISABLED unless api_client.prompt_cache_stats[:enabled]

      CacheStatus::MISS
    end

    # Check if caching is enabled in configuration
    #
    # @return [Boolean]
    def cache_enabled?
      config.cache_ttl&.positive?
    end

    # Create a cache instance based on configuration
    #
    # @return [PromptCache, RailsCacheAdapter]
    def create_cache
      case config.cache_backend
      when :memory
        create_memory_cache
      when :rails
        create_rails_cache_adapter
      when :auto
        rails_cache_available? ? create_rails_cache_adapter : create_memory_cache
      else
        raise ConfigurationError, "Unknown cache backend: #{config.cache_backend}"
      end
    end

    def rails_cache_available?
      RailsCacheAdapter.available?
    end

    # Create in-memory cache with SWR support if enabled
    #
    # @return [PromptCache]
    def create_memory_cache
      PromptCache.new(
        ttl: config.cache_ttl,
        max_size: config.cache_max_size,
        stale_ttl: config.normalized_stale_ttl,
        refresh_threads: config.cache_refresh_threads,
        logger: config.logger
      )
    end

    def create_rails_cache_adapter
      RailsCacheAdapter.new(
        ttl: config.cache_ttl,
        lock_timeout: config.cache_lock_timeout,
        stale_ttl: config.normalized_stale_ttl,
        refresh_threads: config.cache_refresh_threads,
        logger: config.logger
      )
    end

    VALID_PROMPT_TYPES = %i[text chat].freeze
    private_constant :VALID_PROMPT_TYPES

    # Build the appropriate prompt client based on prompt type
    #
    # @param prompt_data [Hash] The prompt data from API
    # @return [TextPromptClient, ChatPromptClient]
    # @raise [ApiError] if prompt type is unknown
    def build_prompt_client(prompt_data, is_fallback: false)
      case prompt_data["type"]
      when "text"
        TextPromptClient.new(prompt_data, is_fallback: is_fallback)
      when "chat"
        ChatPromptClient.new(prompt_data, is_fallback: is_fallback)
      else
        raise ApiError, "Unknown prompt type: #{prompt_data['type']}"
      end
    end

    # Build a fallback prompt client from fallback data
    #
    # @param name [String] The prompt name
    # @param fallback [String, Array] The fallback prompt content
    # @param type [Symbol] The prompt type (:text or :chat)
    # @return [TextPromptClient, ChatPromptClient]
    # @raise [ArgumentError] if type is invalid
    def build_fallback_prompt_client(name, fallback, type)
      validate_prompt_type!(type)
      build_prompt_client(
        {
          "name" => name,
          "version" => 0,
          "type" => type.to_s,
          "prompt" => fallback,
          "labels" => [],
          "tags" => ["fallback"],
          "config" => {}
        },
        is_fallback: true
      )
    end

    # Validate prompt type parameter
    #
    # @param type [Symbol] The type to validate
    # @raise [ArgumentError] if type is invalid
    def validate_prompt_type!(type)
      return if VALID_PROMPT_TYPES.include?(type)

      raise ArgumentError, "Invalid type: #{type}. Must be :text or :chat"
    end

    # Validate prompt content matches the declared type
    #
    # @param prompt [String, Array] The prompt content
    # @param type [Symbol] The declared type
    # @raise [ArgumentError] if content doesn't match type
    def validate_prompt_content!(prompt, type)
      case type
      when :text
        raise ArgumentError, "Text prompt must be a String" unless prompt.is_a?(String)
      when :chat
        raise ArgumentError, "Chat prompt must be an Array" unless prompt.is_a?(Array)
      end
    end

    # Normalize prompt content for API request
    #
    # Converts Ruby symbol keys to string keys for chat messages and preserves
    # Langfuse message placeholder entries.
    #
    # @param prompt [String, Array] The prompt content
    # @param type [Symbol] The prompt type
    # @return [String, Array] Normalized content
    def normalize_prompt_content(prompt, type)
      return prompt if type == :text

      prompt.map do |message|
        normalized = message.transform_keys(&:to_s)
        if normalized["type"] == ChatPromptClient::PLACEHOLDER_TYPE
          { "type" => ChatPromptClient::PLACEHOLDER_TYPE, "name" => normalized["name"].to_s }
        else
          normalized.merge("role" => normalized["role"]&.to_s, "content" => normalized["content"])
        end
      end
    end
  end
  # rubocop:enable Metrics/ClassLength
end
