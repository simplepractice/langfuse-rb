# frozen_string_literal: true

require "time"

module Langfuse
  # Normalize a dataset snapshot once so pagination and experiment attribution agree.
  # @api private
  module DatasetVersion
    def self.parse(value)
      return nil if value.nil?

      value = DateTime.rfc3339(value).to_time if value.is_a?(String)
      raise ArgumentError, "version must be a Time or RFC 3339 timestamp with timezone" unless value.is_a?(Time)

      value.utc? && value.frozen? ? value : value.getutc.freeze
    rescue Date::Error
      raise ArgumentError, "version must be a Time or RFC 3339 timestamp with timezone"
    end

    def self.format(value)
      parse(value)&.iso8601(6)
    end
  end
end
