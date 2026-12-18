# frozen_string_literal: true

require "digest"
require "securerandom"

module Langfuse
  # A cursor only advances after all writes on its page are confirmed. Keep IDs,
  # never observation payloads, to resume a partially completed page.
  # @api private
  class EvaluationCheckpoint
    attr_reader :cursor, :timestamp

    def initialize(config, filters, evaluator_count, token)
      query = filters.except(:timeout).compact.sort
      scope = [config.base_url, config.public_key, config.environment, query, evaluator_count]
      @scope = Digest::SHA256.hexdigest(JSON.generate(scope))
      @confirmed = Set.new
      @page = Set.new
      if token.nil?
        @run_id = SecureRandom.uuid
        @timestamp = Time.now.utc.iso8601(3)
      else
        restore(token)
      end
    end

    # A retry can split the original page across several shorter responses.
    # Keep each confirmation until the cursor passes that particular subject.
    def process_once(subject)
      @page.add(subject)
      return if @confirmed.include?(subject)

      yield
      @confirmed.add(subject)
    end

    def advance(cursor)
      @cursor = cursor == "" ? nil : cursor
      @confirmed.subtract(@page)
      @page.clear
    end

    def score_id(subject, index, position, name)
      Digest::SHA256.hexdigest(JSON.generate([@run_id, subject, index, position, name]))
    end

    def token
      JSON.generate(scope: @scope, run_id: @run_id, timestamp: @timestamp, cursor: @cursor, confirmed: @confirmed.to_a)
    end

    private

    def restore(token)
      data = JSON.parse(token, symbolize_names: true)
      case data
      in { scope: ^@scope, run_id: String, timestamp: String, cursor: String | nil, confirmed: Array }
        @run_id = data[:run_id]
        @timestamp = data[:timestamp]
        @cursor = data[:cursor]
        @confirmed.merge(data[:confirmed])
      else
        raise ArgumentError, "resume_from does not match this observation query"
      end
    rescue JSON::ParserError, TypeError
      raise ArgumentError, "invalid resume_from token"
    end
  end
end
