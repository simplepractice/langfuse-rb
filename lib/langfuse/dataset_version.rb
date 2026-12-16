# frozen_string_literal: true

require "time"

module Langfuse
  # Normalize a dataset snapshot once so pagination and experiment attribution agree.
  #
  # Precision: {.parse} keeps the full precision of the given instant. {.format}
  # truncates to microseconds for the wire. The server stores and compares
  # versions at millisecond precision, so two instants in the same millisecond
  # select the same snapshot, and a stored version reads back in milliseconds.
  # @api private
  module DatasetVersion
    INVALID_VERSION = "version must be a Time or RFC 3339 timestamp with timezone"
    private_constant :INVALID_VERSION

    def self.parse(value)
      return nil if value.nil?

      value = parse_timestamp(value) if value.is_a?(String)
      raise ArgumentError, INVALID_VERSION unless value.is_a?(Time)

      value.utc? && value.frozen? ? value : value.getutc.freeze
    end

    def self.format(value)
      parse(value)&.iso8601(6)
    end

    # DateTime silently converts invalid offsets to UTC and rolls hour 24 into
    # the next day. It also maps second 60 to 59. Reject these inputs to avoid
    # silently choosing a different snapshot.
    # @api private
    def self.parse_timestamp(value)
      parts = Date._rfc3339(value)
      raise ArgumentError, INVALID_VERSION unless parts[:offset] && parts[:hour] < 24 && parts[:sec] < 60

      DateTime.rfc3339(value).to_time
    rescue Date::Error
      raise ArgumentError, INVALID_VERSION
    end
    private_class_method :parse_timestamp
  end
end
