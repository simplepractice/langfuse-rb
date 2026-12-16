# frozen_string_literal: true

module Langfuse
  # Cursor-based experiment queries for the public API.
  module ExperimentReads
    # The API rejects dates without a time and offset, so fail before the request.
    EXPERIMENT_TIME_FORMAT = /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(:\d{2}(\.\d+)?)?(Z|[+-]\d{2}(:?\d{2})?)\z/i
    private_constant :EXPERIMENT_TIME_FORMAT

    # Fetch one page of experiments, ordered by latest activity.
    #
    # @param from_start_time [Time, DateTime, #iso8601, String] Inclusive lower bound. Its ISO 8601
    #   form must include a time and a UTC offset; a plain Date is rejected.
    # @param to_start_time [Time, DateTime, #iso8601, String, nil] Exclusive upper bound, same format
    # @param id [String, nil] Comma-separated experiment IDs
    # @param name [String, nil] Comma-separated experiment names
    # @param dataset_id [String, nil] Comma-separated dataset IDs
    # @param fields [String, nil] Comma-separated groups (core, metadata, scores)
    # @param limit [Integer, nil] Page size, up to 100
    # @param score_limit [Integer, nil] Scores per experiment, up to 50
    # @param cursor [String, nil] Cursor returned in the previous page's meta
    # @param filter [String, nil] JSON-encoded filter conditions
    # @return [Hash] Response with data and meta
    # @raise [ArgumentError] for missing or blank time bounds, or bounds without a time and offset
    # @raise [ApiError] for request failures
    # rubocop:disable Metrics/ParameterLists
    def list_experiments(from_start_time:, to_start_time: nil, id: nil, name: nil, dataset_id: nil,
                         fields: nil, limit: nil, score_limit: nil, cursor: nil, filter: nil)
      params = {
        id: id, name: name, datasetId: dataset_id, fields: fields, limit: limit,
        scoreLimit: score_limit, cursor: cursor, filter: filter,
        fromStartTime: experiment_time(from_start_time),
        toStartTime: to_start_time.nil? ? nil : experiment_time(to_start_time)
      }
      request(:get, "/api/public/experiments", params: params.compact)
    end
    # rubocop:enable Metrics/ParameterLists

    # Fetch one page of experiment items, newest first.
    #
    # @param from_start_time [Time, DateTime, #iso8601, String] Inclusive lower bound. Its ISO 8601
    #   form must include a time and a UTC offset; a plain Date is rejected.
    # @param to_start_time [Time, DateTime, #iso8601, String, nil] Exclusive upper bound, same format
    # @param experiment_id [String, nil] Comma-separated experiment IDs
    # @param experiment_name [String, nil] Comma-separated experiment names
    # @param experiment_item_id [String, nil] Comma-separated experiment item IDs
    # @param dataset_id [String, nil] Comma-separated dataset IDs
    # @param fields [String, nil] Field groups, including io, dataset, metadata and scores
    # @param limit [Integer, nil] Page size, up to 100
    # @param score_limit [Integer, nil] Scores per item, up to 50
    # @param cursor [String, nil] Cursor returned in the previous page's meta
    # @param filter [String, nil] JSON-encoded filter conditions
    # @return [Hash] Response with data and meta
    # @raise [ArgumentError] for missing or blank time bounds, or bounds without a time and offset
    # @raise [ApiError] for request failures
    # rubocop:disable Metrics/ParameterLists
    def list_experiment_items(from_start_time:, to_start_time: nil, experiment_id: nil, experiment_name: nil,
                              experiment_item_id: nil, dataset_id: nil, fields: nil, limit: nil,
                              score_limit: nil, cursor: nil, filter: nil)
      params = {
        experimentId: experiment_id, experimentName: experiment_name, experimentItemId: experiment_item_id,
        datasetId: dataset_id, fields: fields, limit: limit, scoreLimit: score_limit, cursor: cursor, filter: filter,
        fromStartTime: experiment_time(from_start_time),
        toStartTime: to_start_time.nil? ? nil : experiment_time(to_start_time)
      }
      request(:get, "/api/public/experiment-items", params: params.compact)
    end
    # rubocop:enable Metrics/ParameterLists

    private

    def experiment_time(value)
      return value.to_time.getutc.iso8601(6) if value.is_a?(Time) || value.is_a?(DateTime)

      formatted = format_query_time(value)
      return formatted if formatted.is_a?(String) && formatted.match?(EXPERIMENT_TIME_FORMAT)

      raise ArgumentError, "Experiment bounds must be Time or DateTime values, or ISO 8601 strings with a " \
                           "time and UTC offset (for example 2026-01-31T00:00:00Z); a plain Date is not accepted"
    end
  end
end
