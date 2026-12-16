# frozen_string_literal: true

module Langfuse
  # Cursor-based experiment queries for the public API.
  module ExperimentReads
    # The API accepts only extended ISO 8601 with an uppercase T, optional seconds and
    # fraction, and Z or a +HH:MM offset. Compact offsets and lowercase designators
    # carry the same meaning, so they are parsed here and sent in the accepted form.
    EXPERIMENT_TIME_FORMAT = /
      \A(?<year>\d{4})-(?<month>\d{2})-(?<day>\d{2})[Tt]
      (?<hour>\d{2}):(?<minute>\d{2})(?::(?<second>\d{2})(?<fraction>\.\d+)?)?
      (?:[Zz]|(?<sign>[+-])(?<offset_hour>\d{2})(?::?(?<offset_minute>\d{2}))?)\z
    /x
    private_constant :EXPERIMENT_TIME_FORMAT

    # Fetch one page of experiments, ordered by latest activity.
    #
    # @param from_start_time [Time, DateTime, #iso8601, String] Inclusive lower bound. Its ISO 8601
    #   form must include a time and a UTC offset; a plain Date is rejected. Strings are sent
    #   in the form the API accepts (uppercase T, Z or +HH:MM offset) without changing the instant.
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
    # @raise [ArgumentError] for missing, blank or impossible time bounds, or bounds without a time and offset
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
    #   form must include a time and a UTC offset; a plain Date is rejected. Strings are sent
    #   in the form the API accepts (uppercase T, Z or +HH:MM offset) without changing the instant.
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
    # @raise [ArgumentError] for missing, blank or impossible time bounds, or bounds without a time and offset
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
      # TimeWithZone implements is_a?(Time). Converting before formatting preserves
      # microseconds that its zero-argument iso8601 would omit.
      return value.to_time.getutc.iso8601(6) if value.is_a?(Time) || value.is_a?(DateTime)

      canonical = canonical_experiment_time(format_query_time(value))
      return canonical if canonical

      raise ArgumentError, "Experiment bounds must be Time or DateTime values, or ISO 8601 strings with a " \
                           "time and UTC offset (for example 2026-01-31T00:00:00Z); a plain Date is not accepted"
    end

    # Rebuilds the text instead of converting through Time so the written offset
    # and any sub-second precision reach the API unchanged.
    def canonical_experiment_time(text)
      parts = EXPERIMENT_TIME_FORMAT.match(text) if text.is_a?(String)
      return unless parts && valid_experiment_time?(parts)

      offset = parts[:sign] ? "#{parts[:sign]}#{parts[:offset_hour]}:#{parts[:offset_minute] || '00'}" : "Z"
      "#{parts[:year]}-#{parts[:month]}-#{parts[:day]}T#{parts[:hour]}:#{parts[:minute]}:" \
        "#{parts[:second] || '00'}#{parts[:fraction]}#{offset}"
    end

    # The API rejects hour 24, leap seconds, impossible dates and offsets past 23:59.
    def valid_experiment_time?(parts)
      Date.valid_date?(parts[:year].to_i, parts[:month].to_i, parts[:day].to_i) &&
        parts[:hour].to_i < 24 && parts[:minute].to_i < 60 && parts[:second].to_i < 60 &&
        parts[:offset_hour].to_i < 24 && parts[:offset_minute].to_i < 60
    end
  end
end
