# frozen_string_literal: true

module Langfuse
  # Cursor iteration over the bounded observation reads provided by ReadApi.
  module ObservationPages
    # Iterate over observation pages, including short and empty pages with a continuation cursor.
    #
    # @param limit [Integer] Maximum rows per page (1 to 1000)
    # @param cursor [String, nil] Starting cursor from a previous page
    # @param max_items [Integer, nil] Total row budget, or nil for all matching rows
    # @param timeout [Numeric] Request timeout in seconds for each page
    # @param filters [Hash] Other filters accepted by {#list_observations}
    # @yieldparam page [Hash] Complete response including the next cursor
    # @return [Enumerator, nil] Lazy page enumerator without a block, otherwise nil
    # @raise [ArgumentError] for invalid limits, timeout or missing query bounds
    # @raise [ApiError] if a page cannot be fetched or repeats the requested cursor
    def each_observation_page(limit: 50, cursor: nil, max_items: nil, timeout: 60, **filters)
      validate_scan_options!(limit, max_items, timeout)
      unless block_given?
        return enum_for(__method__, limit: limit, cursor: cursor, max_items: max_items, timeout: timeout, **filters)
      end

      validate_bounded_observation_read!(filters[:trace_id], filters[:from_start_time], filters[:to_start_time])
      remaining = max_items
      while remaining.nil? || remaining.positive?
        # Shrink the request instead of trimming a page, so its cursor resumes at the next unread row.
        page_size = remaining ? [limit, remaining].min : limit
        page = list_observations(**filters, cursor: cursor, limit: page_size, timeout: timeout)
        remaining -= page.fetch("data").size if remaining
        cursor = next_observation_cursor(page, cursor)
        yield page
        break unless cursor
      end
    end

    private

    def next_observation_cursor(page, previous)
      cursor = page.dig("meta", "cursor")
      return if cursor.to_s.empty?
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

      validate_observation_timeout!(timeout)
    end
  end
end
