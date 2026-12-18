# frozen_string_literal: true

module Langfuse
  # Cursor iteration over the bounded observation reads provided by ReadApi.
  module ObservationPages
    OBSERVATION_QUERY_PARAMS = {
      trace_id: :traceId, fields: :fields, cursor: :cursor, limit: :limit,
      filter: :filter, name: :name, user_id: :userId, type: :type,
      level: :level, parent_observation_id: :parentObservationId,
      is_root_observation: :isRootObservation, environment: :environment,
      session_id: :sessionId, version: :version,
      expand_metadata: :expandMetadata
    }.freeze
    private_constant :OBSERVATION_QUERY_PARAMS

    OBSERVATION_SCAN_FILTERS = (OBSERVATION_QUERY_PARAMS.keys - %i[cursor limit] +
                                %i[from_start_time to_start_time]).freeze
    private_constant :OBSERVATION_SCAN_FILTERS

    # Iterate over observation pages, including short and empty pages with a continuation cursor.
    #
    # @param limit [Integer] Maximum rows per page (1 to 1000)
    # @param cursor [String, nil] Starting cursor from a previous page. Nil or "" starts at the first page
    # @param max_items [Integer, nil] Total row budget, or nil for all matching rows
    # @param timeout [Numeric, nil] Read timeout in seconds for each page, or nil for the client timeout.
    #   The connect timeout is always the client timeout. A page request that times out while
    #   reading is not sent again. A connection failure or a 429, 503 or 504 response is retried
    #   up to twice, after the Retry-After delay (at most 60 seconds each)
    # @param filters [Hash] Other filters accepted by {#list_observations}
    # @yieldparam page [Hash] Complete response including the next cursor
    # @return [Enumerator, nil] Enumerator without a block (use `.lazy` for lazy chaining), otherwise nil
    # @raise [ArgumentError] for invalid limits, timeout, unknown filters or missing query bounds
    # @raise [ApiError] if a page cannot be fetched, is malformed or repeats the requested cursor
    def each_observation_page(limit: 50, cursor: nil, max_items: nil, timeout: 60, **filters)
      validate_scan_options!(limit, max_items, timeout)
      validate_scan_filters!(filters)
      cursor = nil if cursor == ""
      unless block_given?
        return enum_for(__method__, limit: limit, cursor: cursor, max_items: max_items, timeout: timeout, **filters)
      end

      remaining = max_items
      while remaining.nil? || remaining.positive?
        page_size = scan_page_size(limit, remaining)
        page = fetch_observation_page(**filters, cursor: cursor, limit: page_size,
                                                 timeout: timeout, retry_timeouts: false)
        validate_observation_page!(page, page_size)
        cursor = next_observation_cursor(page, cursor)
        remaining -= page["data"].size if remaining
        yield page
        break unless cursor
      end
    end

    # Time wrappers can omit fractions from iso8601. Keep date-only bounds as dates.
    # @api private
    def self.time_bound(value)
      if value.respond_to?(:to_time) && value.respond_to?(:hour)
        time = value.to_time
        time.iso8601(time.subsec.zero? ? 0 : 6)
      elsif value.respond_to?(:iso8601)
        value.iso8601
      else
        value
      end
    end

    private

    def build_observations_params(**options)
      map_query_params(OBSERVATION_QUERY_PARAMS, options).merge(
        fromStartTime: ObservationPages.time_bound(options[:from_start_time]),
        toStartTime: ObservationPages.time_bound(options[:to_start_time])
      ).compact
    end

    # Checked before an Enumerator is returned, so a bad call fails where it is written.
    def validate_scan_filters!(filters)
      unknown = filters.keys - OBSERVATION_SCAN_FILTERS
      unless unknown.empty?
        raise ArgumentError, "unknown keyword#{'s' if unknown.size > 1}: #{unknown.map(&:inspect).join(', ')}"
      end

      validate_bounded_observation_read!(filters[:trace_id], filters[:from_start_time], filters[:to_start_time])
    end

    # Shrink the request instead of trimming a page, so its cursor resumes at the next unread row.
    def scan_page_size(limit, remaining)
      remaining ? [limit, remaining].min : limit
    end

    def validate_observation_page!(page, limit)
      unless page.is_a?(Hash) && page["data"].is_a?(Array) && page["data"].size <= limit
        raise ApiError, "Invalid observation page data"
      end

      meta = page["meta"]
      raise ApiError, "Invalid observation page metadata" unless meta.nil? || meta.is_a?(Hash)
    end

    def next_observation_cursor(page, previous)
      cursor = page.dig("meta", "cursor")
      raise ApiError, "Invalid observation page cursor" unless cursor.nil? || cursor.is_a?(String)
      return if cursor.nil? || cursor.empty?
      raise ApiError, "Observation cursor did not advance" if cursor == previous

      cursor.dup
    end

    def validate_observation_timeout!(timeout)
      return if timeout.is_a?(Numeric) && timeout.real? && timeout.finite? && timeout.positive?

      raise ArgumentError, "timeout must be a positive number"
    end

    def validate_scan_options!(limit, max_items, timeout)
      unless limit.is_a?(Integer) && limit.between?(1, 1000)
        raise ArgumentError, "limit must be an integer from 1 to 1000"
      end
      unless max_items.nil? || (max_items.is_a?(Integer) && max_items >= 0)
        raise ArgumentError, "max_items must be a non-negative integer"
      end

      validate_observation_timeout!(timeout) unless timeout.nil?
    end
  end
end
