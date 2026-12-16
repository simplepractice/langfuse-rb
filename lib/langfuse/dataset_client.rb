# frozen_string_literal: true

require_relative "fork_safety"

module Langfuse
  # Client wrapper for a Langfuse dataset
  #
  # Provides read access to dataset fields and the ability to run experiments
  # against the dataset's items. Returned by {Client#get_dataset} and
  # {Client#create_dataset}.
  #
  # Marshal: a dataset built without a client is plain data and can be marshalled.
  # The layout is the plain object layout of 0.12.4, so dumps are readable in both
  # directions; 0.12.4 ignores the version of a pinned dataset. A dataset that holds
  # a client, such as one returned by {Client#get_dataset}, cannot be marshalled
  # (TypeError, as in 0.12.4): the client holds the logger, locks and connections.
  # The same applies to {DatasetItemClient}.
  #
  # @example Fetching and iterating items
  #   dataset = client.get_dataset("qa-pairs")
  #   dataset.items.each { |item| puts item.input }
  #
  # @example Running an experiment
  #   dataset.run_experiment(name: "v1", task: ->(item) { llm_call(item.input) })
  #
  class DatasetClient
    include TimestampParser

    DETACHED_ITEMS_LOCK = Mutex.new
    private_constant :DETACHED_ITEMS_LOCK

    # @return [String] Unique identifier for the dataset
    attr_reader :id

    # @return [String] Human-readable name of the dataset
    attr_reader :name

    # @return [String, nil] Optional description of the dataset
    attr_reader :description

    # @return [Hash] Additional metadata as key-value pairs
    attr_reader :metadata

    # @return [Hash, nil] JSON Schema for item inputs
    attr_reader :input_schema

    # @return [Hash, nil] JSON Schema for expected outputs
    attr_reader :expected_output_schema

    # @return [Time, nil] UTC timestamp of the selected item snapshot, or nil for latest
    def version = DatasetVersion.parse(@version)

    # @return [Time, nil] Timestamp when the dataset was created
    attr_reader :created_at

    # @return [Time, nil] Timestamp when the dataset was last updated
    attr_reader :updated_at

    # Initialize a new dataset client from API response data
    #
    # @param dataset_data [Hash] Raw dataset data from the API (string keys)
    # @param version [Time, nil] Selected item snapshot
    # @param client [Client, nil] Langfuse client for API operations
    # @raise [ArgumentError] if dataset_data or the version is invalid
    def initialize(dataset_data, client: nil, version: nil)
      validate_dataset_data!(dataset_data)
      @id = dataset_data["id"]
      @name = dataset_data["name"]
      @description = dataset_data["description"]
      @metadata = dataset_data["metadata"] || {}
      @created_at = parse_timestamp(dataset_data["createdAt"])
      @updated_at = parse_timestamp(dataset_data["updatedAt"])
      @input_schema = dataset_data["inputSchema"]
      @expected_output_schema = dataset_data["expectedOutputSchema"]
      @version = DatasetVersion.for_wrapper(version, client: client)
      @raw_items = dataset_data["items"] || []
      @client = client
      return unless client

      @items_mutex = Mutex.new
      ForkSafety.register(self)
    end

    # Lazily-parsed dataset items
    #
    # Concurrent callers share one load and the same array. A failed load can be retried.
    #
    # @return [Array<DatasetItemClient>] Items belonging to this dataset
    # @raise [ArgumentError] if a version is selected without an API client
    # @raise [ApiError] if item retrieval fails
    def items
      return @items_mutex.synchronize { @items ||= load_items } if @items_mutex

      @items || store_items(load_items)
    end

    # Generate URL for viewing this dataset in Langfuse UI
    #
    # @return [String, nil] URL to view the dataset, or nil if client unavailable
    def url
      return nil unless @client

      @client.dataset_url(@id)
    end

    # Run an experiment against all items in this dataset
    #
    # @param name [String] experiment/run name (required)
    # @param task [Proc] callable receiving a {DatasetItemClient}, returning output
    # @param description [String, nil] optional run description
    # @param evaluators [Array<Proc>] item-level evaluators returning {Evaluation} or Array<{Evaluation}>
    # @param run_evaluators [Array<Proc>] Evaluators for this call's dataset items. Return
    #   {Evaluation} or Array<{Evaluation}>
    # @param metadata [Hash, nil] metadata attached to each trace
    # @param experiment_id [String, nil] Nonblank ID to share across workers or resumed runs
    # @param run_name [String, nil] explicit run name (nil or "" defaults to "name - timestamp")
    # @return [ExperimentResult]
    # @raise [ArgumentError] for invalid experiment IDs or data arguments
    # @raise [ArgumentError] if client was not provided at initialization
    # rubocop:disable Metrics/ParameterLists
    def run_experiment(name:, task:, description: nil, evaluators: [], run_evaluators: [],
                       metadata: nil, run_name: nil, experiment_id: nil)
      raise ArgumentError, "client is required for this operation" unless @client

      ExperimentAttributes.validate_experiment_id!(experiment_id)
      @client.run_experiment(
        name: name,
        data: items,
        task: task,
        evaluators: evaluators,
        run_evaluators: run_evaluators,
        metadata: metadata,
        description: description,
        run_name: run_name,
        experiment_id: experiment_id
      )
    end
    # rubocop:enable Metrics/ParameterLists

    private

    # Keep cached items, but never wait on a fetch started in the parent.
    # @api private
    def reset_after_fork
      @items_mutex = Mutex.new
    end

    # Detached datasets have no per-instance lock so their plain Marshal layout
    # stays compatible with 0.12.4. This shared lock only publishes the array.
    # @api private
    def store_items(loaded)
      DETACHED_ITEMS_LOCK.synchronize do
        @items = loaded if @items.nil?
        @items
      end
    end

    # The metadata endpoint cannot pin embedded items. Only the item list accepts a version.
    # @api private
    def load_items
      if @version
        raise ArgumentError, "client is required for versioned items" unless @client

        return @client.list_dataset_items(dataset_name: @name, version: @version)
      end
      return @client.list_dataset_items(dataset_name: @name) if @raw_items.empty? && @client

      @raw_items.map { |item_data| DatasetItemClient.new(item_data, client: @client) }
    end

    def validate_dataset_data!(data)
      raise ArgumentError, "dataset_data must be a Hash" unless data.is_a?(Hash)
      raise ArgumentError, "dataset_data must include 'id' field" unless data.key?("id")
      raise ArgumentError, "dataset_data must include 'name' field" unless data.key?("name")
    end
  end
end
