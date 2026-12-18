# frozen_string_literal: true

module Langfuse
  # Orchestrates an experiment run: executes a task against each item,
  # runs evaluators, persists scores, and records experiment items through OpenTelemetry.
  #
  # This class is not intended to be instantiated directly. Use
  # {Client#run_experiment} or {DatasetClient#run_experiment} instead.
  #
  # @api private
  # rubocop:disable Metrics/ClassLength
  class ExperimentRunner
    # @param client [Client] Langfuse client for API calls
    # @param name [String] experiment/run name
    # @param items [Array<DatasetItemClient, Hash>] items to process
    # @param task [Proc] callable receiving an item, returning output
    # @param evaluators [Array<Proc>] item-level evaluators returning {Evaluation} or Array<{Evaluation}>
    # @param run_evaluators [Array<Proc>] Evaluators for this call's primary experiment results.
    #   Return {Evaluation} or Array<{Evaluation}>.
    # @param metadata [Hash, nil] metadata attached to each trace
    # @param description [String, nil] run description for dataset run items
    # @param experiment_id [String, nil] Shared experiment ID for resumed runs
    # @param run_name [String, nil] explicit run name (nil or "" defaults to "name - timestamp")
    # rubocop:disable Metrics/ParameterLists
    def initialize(client:, name:, items:, task:, evaluators: [], run_evaluators: [],
                   metadata: nil, description: nil, run_name: nil, experiment_id: nil)
      @client = client
      @name = name
      @items = items.map { |item| normalize_item(item) }
      @task = task
      @evaluators = evaluators
      @run_evaluators = run_evaluators
      @metadata = metadata || {}
      @description = description
      @run_name = run_name.nil? || run_name == "" ? "#{name} - #{Time.now.utc.iso8601(6)}" : run_name
      @logger = Langfuse.configuration.logger
      assign_experiment_ids(experiment_id)
    end
    # rubocop:enable Metrics/ParameterLists

    # @param limit [Integer] Maximum number of concurrent items
    # @return [void]
    # @raise [ArgumentError] if the limit is not a positive integer
    def self.validate_concurrency!(limit)
      return if limit.is_a?(Integer) && limit.positive?

      raise ArgumentError, "max_concurrency must be a positive integer"
    end

    # @param max_concurrency [Integer] Positive worker limit
    # @return [ExperimentResult]
    # @raise [ArgumentError] for an invalid limit
    # @raise [Langfuse::Error] if a worker exits without completing its item
    # @raise [Exception] for non-StandardError callback failures or unexpected processing errors
    def execute(max_concurrency: 1)
      self.class.validate_concurrency!(max_concurrency)
      item_results = process_items(max_concurrency)

      flush_all

      run_evals = execute_run_evaluators(item_results)
      flush_all if run_evals.any?

      url = @client.experiment_url(@experiment_id) if @client.config.telemetry_enabled?
      ExperimentResult.new(
        name: @name,
        item_results: item_results,
        run_evaluations: run_evals,
        run_name: @run_name,
        description: @description,
        experiment_id: @experiment_id,
        experiment_url: url,
        dataset_run_id: @primary_dataset_id ? @experiment_id : nil,
        dataset_run_url: @primary_dataset_id ? url : nil
      )
    end

    private

    def process_items(limit)
      return @items.each_with_index.map { |item, index| process_item(item, index) } if limit == 1

      results = Array.new(@items.size)
      indices = Queue.new(@items.each_index.to_a).close
      run_workers([limit, @items.size].min, indices, results)
      # Thread.exit and Thread#kill unwind without raising a rescuable exception.
      raise Error, "Experiment worker exited before completing its item" if results.include?(nil)

      results
    end

    # Defer caller interrupts only while registering workers and cleaning up.
    # A cancelled caller must be able to stop even a worker blocked on I/O.
    # @api private
    def run_workers(count, indices, results)
      workers = []
      Thread.handle_interrupt(Object => :never) do
        count.times { workers << start_worker(indices, results) }
      end
      # Wait under the caller's own interrupt policy.
      failures = workers.filter_map(&:value)
      raise failures.first unless failures.empty?
    ensure
      Thread.handle_interrupt(Object => :never) do
        indices.clear
        workers.each(&:kill)
        workers.each(&:join)
      end
    end

    def start_worker(indices, results)
      context = OpenTelemetry::Context.current
      Thread.new do
        # New threads inherit the registration mask. Tasks need normal timeout delivery.
        Thread.handle_interrupt(Object => :immediate) do
          while (index = indices.pop)
            results[index] = OpenTelemetry::Context.with_current(context) do
              process_item(@items[index], index, indices)
            end
          end
        end
      rescue Exception => e # rubocop:disable Lint/RescueException
        # Return the error for the caller to re-raise after in-flight items finish.
        e
      ensure
        # The queue is already empty on normal exit. Stop dispatch even on Thread.exit.
        indices.clear
      end
    end

    def process_item(item, index, pending = nil)
      experiment_id = @experiment_ids.fetch(item_dataset_id(item))
      output, trace_id, observation_id, task_error = run_task_in_trace(item, experiment_id, pending)
      log_task_failure(task_error, index) if task_error
      evaluations = task_error ? [] : execute_evaluators(item, output, trace_id, observation_id, pending)

      ItemResult.new(item: item, output: output, trace_id: trace_id, experiment_id: experiment_id,
                     observation_id: observation_id, evaluations: evaluations, error: task_error)
    end

    def run_task_in_trace(item, experiment_id, pending)
      TracedExecution.call(
        trace_name: "experiment-#{@name}",
        input: item.input,
        metadata: observation_metadata(item),
        task: ->(_span) { invoke_callback(pending, @task, item) },
        prepare_context: ->(span, _trace_id) { prepare_experiment_context(item, span, experiment_id) }
      )
    end

    def execute_evaluators(item, output, trace_id, observation_id, pending)
      evaluations = @evaluators.flat_map do |evaluator|
        raw_result = call_evaluator(evaluator, item, output, pending)
        normalize_evaluator_result(raw_result, source: "Evaluator")
      end

      evaluations.each { |evaluation| persist_score(evaluation, trace_id, observation_id) }
      evaluations
    end

    def call_evaluator(evaluator, item, output, pending)
      kwargs = { input: item.input, output: output, expected_output: item.expected_output, item: item }
      kwargs[:metadata] = item_metadata(item) if accepts_keyword?(evaluator, :metadata)
      invoke_callback(pending, evaluator, **kwargs)
    rescue StandardError => e
      @logger.warn("Evaluator failed: #{e.message}")
      nil
    end

    # Stop dispatch before a fatal exit unwinds through potentially slow trace cleanup.
    # StandardError is handled per item. Thread.exit skips rescue but still runs ensure.
    # @api private
    def invoke_callback(pending, callback, ...)
      result = callback.call(...)
      completed = true
      result
    rescue StandardError
      completed = true
      raise
    ensure
      pending&.clear unless completed
    end

    def persist_score(evaluation, trace_id, observation_id)
      @client.create_score(
        name: evaluation.name, value: evaluation.value,
        trace_id: trace_id, observation_id: observation_id,
        comment: evaluation.comment, data_type: evaluation.data_type,
        config_id: evaluation.config_id, metadata: evaluation.metadata
      )
    rescue StandardError => e
      @logger.warn("Score persistence failed for '#{evaluation.name}': #{e.message}")
    end

    def execute_run_evaluators(item_results)
      return [] if @run_evaluators.empty?

      item_results = item_results.select { |result| result.experiment_id == @experiment_id }
      evals = @run_evaluators.flat_map do |evaluator|
        raw_result = evaluator.call(item_results: item_results)
        normalize_evaluator_result(raw_result, source: "Run evaluator")
      rescue StandardError => e
        @logger.warn("Run evaluator failed: #{e.message}")
        []
      end

      evals.each { |evaluation| persist_run_score(evaluation) }
      evals
    end

    def persist_run_score(evaluation)
      @client.create_score(
        name: evaluation.name, value: evaluation.value,
        comment: evaluation.comment, data_type: evaluation.data_type,
        dataset_run_id: @experiment_id,
        config_id: evaluation.config_id, metadata: evaluation.metadata
      )
    rescue StandardError => e
      @logger.warn("Run score persistence failed for '#{evaluation.name}': #{e.message}")
    end

    # The nil key groups local items separately from hosted datasets. Even an
    # empty run needs an identity for run evaluators. Scores can be enabled when
    # OpenTelemetry is disabled, so use the scoring client's telemetry setting.
    # @api private
    def assign_experiment_ids(provided_id)
      ExperimentAttributes.validate_experiment_id!(provided_id)
      project_id = @client.project_id(retry_if_missing: true) if @client.config.telemetry_enabled?
      shared_id = provided_id.dup.freeze if provided_id
      dataset_ids = @items.map { |item| item_dataset_id(item) }.uniq
      dataset_ids = [nil] if dataset_ids.empty?
      @primary_dataset_id = dataset_ids.compact.first
      @experiment_ids = dataset_ids.to_h do |dataset_id|
        [dataset_id, shared_id || default_experiment_id(project_id, dataset_id).freeze]
      end
      @experiment_id = @experiment_ids.fetch(@primary_dataset_id)
      warn_about_fallback_identity(provided_id, project_id)
    end

    # One warning per run, never per item: a silent random ID or a silent split
    # would break the grouping that a repeated run name is expected to give.
    # @api private
    def warn_about_fallback_identity(provided_id, project_id)
      return if provided_id

      if @primary_dataset_id && project_id.nil? && @client.config.telemetry_enabled?
        @logger.warn("Could not resolve the Langfuse project ID; using a random experiment ID for run " \
                     "'#{@run_name}'. Runs with the same run name will not join the same experiment.")
      end
      return if @experiment_ids.size < 2

      @logger.warn("Experiment data contains #{@experiment_ids.size} groups (hosted datasets and local rows). " \
                   "Each group forms a separate experiment; the result and run evaluator scores use the " \
                   "experiment of dataset #{@primary_dataset_id}.")
    end

    def default_experiment_id(project_id, dataset_id)
      return ExperimentAttributes.generate_experiment_id unless project_id && dataset_id

      ExperimentAttributes.dataset_experiment_id(project_id, dataset_id, @run_name)
    end

    def prepare_experiment_context(item, span, experiment_id)
      root_experiment_attributes(item).each do |key, value|
        span.otel_span.set_attribute(key, value)
      end
      propagated_experiment_attributes(item, span.id, experiment_id)
    end

    def root_experiment_attributes(item)
      ExperimentAttributes.root(
        description: @description,
        expected_output: item.expected_output,
        dataset_version: item.is_a?(DatasetItemClient) ? item.dataset_version : nil,
        mask: Langfuse.configuration.mask
      )
    end

    def propagated_experiment_attributes(item, observation_id, experiment_id)
      ExperimentAttributes.propagated(
        experiment_id: experiment_id,
        run_name: @run_name,
        dataset_id: item_dataset_id(item),
        item_id: item_id(item),
        root_observation_id: observation_id,
        experiment_metadata: @metadata,
        item_metadata: item_metadata(item),
        mask: Langfuse.configuration.mask
      )
    end

    def observation_metadata(item)
      ExperimentAttributes.observation_metadata(
        name: @name,
        run_name: @run_name,
        experiment_metadata: @metadata,
        item_metadata: item_metadata(item),
        dataset_id: item_dataset_id(item),
        dataset_item_id: item.is_a?(DatasetItemClient) ? item.id : nil
      )
    end

    def item_id(item)
      item.is_a?(DatasetItemClient) ? item.id : ExperimentAttributes.generate_item_id(item.input)
    end

    def item_dataset_id(item)
      item.dataset_id if item.is_a?(DatasetItemClient)
    end

    def flush_all
      @client.flush_scores
      Langfuse.force_flush(timeout: FLUSH_TIMEOUT)
    end

    # Wraps raw hashes into ExperimentItem; passes DatasetItemClient through unchanged.
    def normalize_item(item)
      return item if item.respond_to?(:input)
      unless item.is_a?(Hash)
        raise ArgumentError, "each data item must be a Hash or respond to #input, got #{item.class}"
      end

      ExperimentItem.new(
        input: local_item_value(item, :input),
        expected_output: local_item_value(item, :expected_output),
        metadata: local_item_value(item, :metadata)
      )
    end

    # @api private
    def local_item_value(item, key)
      return item[key] if item.key?(key)

      string_key = key.to_s
      item[string_key] if item.key?(string_key)
    end

    # @api private
    def normalize_evaluator_result(result, source:)
      return [] if result.nil?
      return [result] if result.is_a?(Evaluation)
      return [hash_to_evaluation(result)] if result.is_a?(Hash)
      return normalize_evaluation_array(result, source) if result.is_a?(Array)

      @logger.warn("#{source} returned unsupported result type: #{result.class}")
      []
    end

    # @api private
    def normalize_evaluation_array(result, source)
      result.each_with_object([]) do |entry, evaluations|
        if entry.is_a?(Evaluation)
          evaluations << entry
        elsif entry.is_a?(Hash)
          evaluations << hash_to_evaluation(entry)
        else
          @logger.warn("#{source} returned non-Evaluation entry: #{entry.class}")
        end
      end
    end

    # @api private
    def hash_to_evaluation(hash)
      h = hash.transform_keys(&:to_sym)
      Evaluation.new(
        name: h[:name], value: h[:value],
        comment: h[:comment], data_type: h.fetch(:data_type, :numeric),
        config_id: h[:config_id], metadata: h[:metadata]
      )
    end

    # @api private
    def accepts_keyword?(callable, keyword)
      return false unless callable.respond_to?(:parameters)

      callable.parameters.any? do |type, name|
        name == keyword && %i[key keyreq keyrest].include?(type)
      end
    end

    # @api private
    def item_metadata(item)
      item.respond_to?(:metadata) ? item.metadata : nil
    end

    # @api private
    def log_task_failure(task_error, index)
      message = task_error.respond_to?(:message) ? task_error.message : task_error.to_s
      @logger.warn("Task failed for item #{index + 1}: #{message}")
    end
  end
  # rubocop:enable Metrics/ClassLength
end
