# frozen_string_literal: true

require "time"

module Langfuse
  # Normalize a dataset snapshot once so pagination and experiment attribution agree.
  #
  # Precision: {.parse} keeps the full precision of the given instant. {.format}
  # truncates to microseconds for the wire. The server truncates a version to
  # milliseconds before it stores or compares it, so two instants in the same
  # millisecond select the same snapshot. {.same_snapshot?} applies that rule.
  # @api private
  module DatasetVersion
    INVALID_VERSION = "version must be a Time or RFC 3339 timestamp with timezone"
    private_constant :INVALID_VERSION

    # Only internal calls carry the selection. Public readers return a plain Time
    # so passing it to another request always starts a new selection.
    Selection = Data.define(:time)
    private_constant :Selection

    # Only a new snapshot selection depends on the local clock. Rechecking it
    # while reading pages or recording spans can invalidate an accepted version
    # if the clock moves backwards.
    # @api private
    def self.select(value)
      return value if value.nil? || value.is_a?(Selection)

      time = parse(value)
      raise ArgumentError, "dataset version cannot be in the future" if time > Time.now

      Selection.new(time)
    end

    # Attached objects reuse their selection for later requests. Detached ones
    # store a plain Time so older SDK versions can still load their Marshal dumps.
    # @api private
    def self.for_wrapper(value, client:)
      client ? select(value) : parse(value)
    end

    def self.parse(value)
      return nil if value.nil?
      return value.time if value.is_a?(Selection)

      value = parse_timestamp(value) if value.is_a?(String)
      raise ArgumentError, INVALID_VERSION unless value.is_a?(Time)

      # A zoned time can return a cached Time from getutc. Freeze only our own copy.
      Time.at(value.to_r, in: "UTC").freeze
    end

    def self.format(value)
      parse(value)&.iso8601(6)
    end

    # Compare as the server does: it truncates to milliseconds, it does not round.
    # @api private
    def self.same_snapshot?(left, right)
      return false if left.nil? || right.nil?

      server_milliseconds(left) == server_milliseconds(right)
    end

    def self.server_milliseconds(value)
      (parse(value).to_r * 1000).floor
    end
    private_class_method :server_milliseconds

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
