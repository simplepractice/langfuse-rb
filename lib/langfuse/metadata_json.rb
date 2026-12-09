# frozen_string_literal: true

module Langfuse
  # Owns the metadata value rules that both encodings share: which values JSON and
  # JavaScript cannot carry, and what replaces a value that cannot be encoded.
  # @api private
  module MetadataJson
    # Replacement for a value that cannot be JSON-encoded; matches the JavaScript SDK.
    SERIALIZATION_FALLBACK = "<failed to serialize>"

    # Largest integer magnitude that JavaScript reads without loss of precision.
    MAX_SAFE_INTEGER = (2**53) - 1
    private_constant :MAX_SAFE_INTEGER

    # Same bound as the JSON generator; it also stops circular structures.
    MAX_NESTING = 100
    private_constant :MAX_NESTING

    # Replace the values that JSON or JavaScript cannot carry, as the Python and
    # JavaScript SDKs do: non-finite floats and integers outside the safe range become strings.
    # An object with as_json is replaced with that form, at any depth. Hash keys become
    # text, so that "a" and :a give one member with the last value.
    # @param value [Object] Metadata value
    # @param depth [Integer] Current nesting depth
    # @return [Object] A copy that is safe to encode
    # @raise [JSON::NestingError] if the value is circular or nested deeper than the JSON limit
    def self.safe_value(value, depth = 0)
      raise JSON::NestingError, "nesting of #{depth} is too deep" if depth > MAX_NESTING

      case value
      when Hash then value.to_h { |key, nested| [key.to_s, safe_value(nested, depth + 1)] }
      when Array then value.map { |nested| safe_value(nested, depth + 1) }
      else safe_leaf(value, depth)
      end
    end

    # Encode each top-level key on its own, so that one key or value that cannot be
    # encoded does not remove its sibling keys. Top-level nil values are not
    # written, so an update does not overwrite an earlier value.
    # @param metadata [Object, nil] Metadata hash; another value is encoded as a whole
    # @return [String, nil] JSON text, or nil when there is nothing to write
    def self.object_text(metadata)
      return if metadata.nil?
      return value_text(metadata, "Metadata value") unless metadata.is_a?(Hash)

      # Keys are compared as text, so that "a" and :a give one member; the last value is used.
      members = metadata.filter_map { |key, value| member(key, value) }.to_h
      "{#{members.map { |name, text| "#{name}:#{text}" }.join(',')}}" unless members.empty?
    end

    # Legacy attribute text for a non-string value. Strings stay raw in legacy mode,
    # so the fallback is raw too.
    # @param value [Object] Array or other non-hash value
    # @param key [String] Attribute key, used only in the warning
    # @return [String] JSON text, or {SERIALIZATION_FALLBACK}
    def self.legacy_text(value, key)
      encode(value)
    rescue StandardError
      fallback("Metadata key '#{key}'")
    end

    # JSON text for one value. A value that cannot be encoded becomes
    # {SERIALIZATION_FALLBACK}, so that the failure is visible where the value is read.
    # @param value [Object] Metadata value
    # @param subject [String] Name of the value, used only in the warning
    # @return [String] JSON text
    def self.value_text(value, subject)
      encode(value)
    rescue StandardError
      encode(fallback(subject))
    end

    # Check a value that is written in another form, such as flattened legacy paths.
    # @param value [Object] Metadata value
    # @param subject [String] Name of the value, used only in the warning
    # @return [Object] The value, or {SERIALIZATION_FALLBACK} if it cannot be encoded
    def self.encodable_value(value, subject)
      encode(value)
      value
    rescue StandardError
      fallback(subject)
    end

    # One encoder for every path. ActiveSupport's to_json escapes <, > and &, which
    # changes the text and its length; JSON.generate gives the same text with and without it.
    def self.encode(value)
      JSON.generate(safe_value(value))
    end
    private_class_method :encode

    # Core scalars are checked first: ActiveSupport defines as_json on them, and
    # its form of a non-finite float is nil.
    def self.safe_leaf(value, depth)
      case value
      when Float then value.finite? ? value : value.to_s
      when Integer then value.abs > MAX_SAFE_INTEGER ? value.to_s : value
      when String, Symbol, true, false, nil then value
      else value.respond_to?(:as_json) ? safe_value(value.as_json, depth + 1) : value
      end
    end
    private_class_method :safe_leaf

    # The warning does not show a key that cannot be encoded: its bytes are not valid text.
    def self.member(key, value)
      return [JSON.generate(key.to_s), value_text(value, "Metadata key '#{key}'")] unless value.nil?

      Langfuse.configuration.logger.debug("Langfuse: Metadata key '#{key}' was not written because its value is nil.")
      nil
    rescue StandardError
      Langfuse.configuration.logger.warn("Langfuse: A metadata key is not JSON-serializable. Dropping key.")
      nil
    end
    private_class_method :member

    def self.fallback(subject)
      Langfuse.configuration.logger.warn("Langfuse: #{subject} is not JSON-serializable. Replacing value.")
      SERIALIZATION_FALLBACK
    end
    private_class_method :fallback
  end
end
