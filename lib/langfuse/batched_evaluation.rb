# frozen_string_literal: true

require_relative "evaluation_checkpoint"

module Langfuse
  # Evaluate historical observations without creating experiment tasks or new traces.
  class BatchedEvaluation
    Result = Data.define(:items_processed, :scores_created, :failures, :resume_token)
    Failure = Data.define(:trace_id, :observation_id, :error)

    # @api private
    def initialize(client, evaluators, &mapper)
      unless evaluators.is_a?(Array) && !evaluators.empty? && evaluators.all? { |e| e.respond_to?(:call) }
        raise ArgumentError, "evaluators must be a non-empty array of callables"
      end

      @client = client
      @evaluators = evaluators
      @mapper = mapper
      @items_processed = 0
      @scores_created = 0
    end

    # @api private
    def run(limit:, max_items:, resume_from:, **filters)
      validate_options!(max_items, filters)
      filters = observation_query(filters)
      @checkpoint = EvaluationCheckpoint.new(@client.config, filters, @evaluators.size, resume_from)
      pages = @client.each_observation_page(**filters, limit: limit, cursor: @checkpoint.cursor)
      return result(@checkpoint.token) if max_items&.zero?
      raise ConfigurationError, "Scoring requires tracing_enabled" unless @client.config.telemetry_enabled?

      scan(pages, max_items)
    rescue Langfuse::Error => e
      result(@checkpoint.token, [Failure.new(nil, nil, e)])
    end

    private

    def scan(pages, max_items)
      pages.each do |page|
        page.fetch("data").each do |row|
          return result(@checkpoint.token) if @items_processed == max_items

          failure = evaluate(row)
          return result(@checkpoint.token, [failure]) if failure
        end
        @checkpoint.advance(page.dig("meta", "cursor"))
        break if @items_processed == max_items
      end
      result(@checkpoint.cursor && @checkpoint.token)
    end

    # Bind the checkpoint to the same wire timestamps as the page requests.
    # @api private
    def observation_query(filters)
      filters.except(:cursor, :filter).merge(
        fields: filters[:fields] || "core,basic,io,metadata",
        from_start_time: ObservationPages.time_bound(filters[:from_start_time]),
        to_start_time: ObservationPages.time_bound(filters[:to_start_time])
      )
    end

    def validate_options!(max_items, filters)
      unless max_items.nil? || (max_items.is_a?(Integer) && max_items >= 0)
        raise ArgumentError, "max_items must be a non-negative integer"
      end
      raise ArgumentError, "use resume_from instead of cursor" unless filters[:cursor].nil?
      # The structured filter overrides individual bounds on the server.
      raise ArgumentError, "use individual observation filters" unless filters[:filter].nil?
    end

    def result(token, failures = [])
      Result.new(@items_processed, @scores_created, failures, token)
    end

    def evaluate(row)
      trace_id = identifier(row, "traceId")
      observation_id = identifier(row, "id")
      subject = [trace_id, observation_id]
      @checkpoint.process_once(subject) do
        score_row(row, subject)
        @items_processed += 1
      end
      nil
    rescue StandardError => e
      Failure.new(trace_id, observation_id, e)
    end

    def score_row(row, subject)
      inputs = @mapper ? @mapper.call(row) : default_inputs(row)
      raise ArgumentError, "mapper must return a hash of evaluator arguments" unless inputs.is_a?(Hash)

      @evaluators.each_with_index do |evaluator, index|
        Evaluation.normalize(evaluator.call(**inputs)).each_with_index do |score, position|
          write_score(score, subject, index, position)
        end
      end
    end

    def identifier(row, key)
      id = row.fetch(key)
      raise ApiError, "Invalid observation #{key}" unless id.is_a?(String) && !id.strip.empty?

      id.dup.freeze
    end

    def default_inputs(row)
      { input: row["input"], output: row["output"], expected_output: nil, metadata: row["metadata"] }
    end

    def write_score(score, subject, index, position)
      id = @checkpoint.score_id(subject, index, position, score.name)
      accepted = @client.create_score!(
        **score.to_h, trace_id: subject.first, observation_id: subject.last, id: id, timestamp: @checkpoint.timestamp
      )
      raise ApiError, "Score acceptance was not confirmed" unless accepted == id

      @scores_created += 1
    end
  end
end
