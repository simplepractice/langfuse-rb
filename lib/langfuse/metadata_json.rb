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
    # @param value [Object] Metadata value
    # @param depth [Integer] Current nesting depth
    # @return [Object] A copy that is safe to encode; other objects are returned unchanged
    # @raise [JSON::NestingError] if the value is circular or nested deeper than the JSON limit
    def self.safe_value(value, depth = 0)
      raise JSON::NestingError, "nesting of #{depth} is too deep" if depth > MAX_NESTING

      case value
      when Hash then value.transform_values { |nested| safe_value(nested, depth + 1) }
      when Array then value.map { |nested| safe_value(nested, depth + 1) }
      else safe_scalar(value)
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

      members = metadata.filter_map { |key, value| member_text(key, value) }
      "{#{members.join(',')}}" unless members.empty?
    end

    # Legacy attribute text for a non-string value. Strings stay raw in legacy mode,
    # so the fallback is raw too.
    # @param value [Object] Array or other non-hash value
    # @param key [String] Attribute key, used only in the warning
    # @return [String] JSON text, or {SERIALIZATION_FALLBACK}
    def self.legacy_text(value, key)
      safe_value(value).to_json
    rescue StandardError
      fallback("Metadata key '#{key}'")
    end

    # JSON text for one value. A value that cannot be encoded becomes
    # {SERIALIZATION_FALLBACK}, so that the failure is visible where the value is read.
    # @param value [Object] Metadata value
    # @param subject [String] Name of the value, used only in the warning
    # @return [String] JSON text
    def self.value_text(value, subject)
      safe_value(value).to_json
    rescue StandardError
      fallback(subject).to_json
    end

    def self.safe_scalar(value)
      unsafe = case value
               when Float then !value.finite?
               when Integer then value.abs > MAX_SAFE_INTEGER
               end
      unsafe ? value.to_s : value
    end
    private_class_method :safe_scalar

    # The warning does not show a key that cannot be encoded: its bytes are not valid text.
    def self.member_text(key, value)
      return "#{key.to_s.to_json}:#{value_text(value, "Metadata key '#{key}'")}" unless value.nil?

      Langfuse.configuration.logger.debug("Langfuse: Metadata key '#{key}' was not written because its value is nil.")
      nil
    rescue StandardError
      Langfuse.configuration.logger.warn("Langfuse: A metadata key is not JSON-serializable. Dropping key.")
      nil
    end
    private_class_method :member_text

    def self.fallback(subject)
      Langfuse.configuration.logger.warn("Langfuse: #{subject} is not JSON-serializable. Replacing value.")
      SERIALIZATION_FALLBACK
    end
    private_class_method :fallback
  end
end
