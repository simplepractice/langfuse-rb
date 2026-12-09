# frozen_string_literal: true

module Langfuse
  # Owns metadata encoding and the shared wire representation used by context and baggage.
  # @api private
  module MetadataEncoding
    # Bounded stripes serialize updates to the same span without retaining ended spans.
    SPAN_LOCKS = Array.new(64) { Mutex.new }.freeze
    private_constant :SPAN_LOCKS

    # Whole JSON objects are decoded independently of the Ruby SDK identity.
    # @param metadata [Object, nil] Metadata after creation-time masking
    # @param prefix [String] Metadata attribute name
    # @return [Hash] OpenTelemetry attributes
    # @raise [StandardError] if legacy metadata cannot be traversed
    # @note In JSON mode a value that cannot be encoded becomes {MetadataJson::SERIALIZATION_FALLBACK};
    #   its sibling keys are kept. Top-level nil values are not written, so an
    #   update does not overwrite an earlier value (same as the Python and JavaScript SDKs).
    def self.attributes(metadata, prefix)
      return OtelAttributes.flatten_metadata(metadata, prefix) unless json?

      text = MetadataJson.object_text(metadata)
      text ? { prefix => text } : {}
    end

    # Store immutable wire values in context, so baggage needs no second encoding.
    # Legacy paths are flattened here; JSON values remain atomic per top-level key.
    # @param metadata [Hash] User-provided metadata
    # @return [Hash<String, String>, nil] Frozen encoded values, or nil when none survive validation
    # @raise [NoMethodError] if metadata is not a hash
    def self.propagation_values(metadata)
      # Keys are compared as text first, as they are for observation metadata.
      values = metadata.transform_keys(&:to_s).each_with_object({}) do |(key, value), result|
        wire_value = propagation_wire_value(key, value)
        result[key] = wire_value unless wire_value.nil?
      end
      values = legacy_propagation_values(values) unless json?
      values.select! { |key, value| within_propagation_limit?(key, value) }
      values.empty? ? nil : values.freeze
    end

    # @param values [Hash<String, String>] Encoded metadata values
    # @return [Hash] Prefixed metadata attributes
    # @raise [NoMethodError] if values is not a hash
    def self.propagated_attributes(values)
      values.transform_keys { |key| "#{OtelAttributes::TRACE_METADATA}.#{key}" }
    end

    # Merge context and baggage per key before producing the single JSON object.
    # Legacy baggage strings that are not JSON keep their original value.
    # Baggage is remote input: an entry that cannot be encoded is dropped, and
    # its siblings are kept, so a malformed header never raises into span creation.
    # @param attributes [Hash] Merged baggage and context attributes
    # @return [Hash] Attributes in the configured wire format
    # @raise [NoMethodError] if attributes is not a hash
    def self.consolidate_propagated_attributes(attributes)
      return attributes unless json?

      prefix = "#{OtelAttributes::TRACE_METADATA}."
      result = attributes.dup
      metadata = {}
      attributes.each do |key, value|
        next unless key.start_with?(prefix)

        result.delete(key)
        metadata.merge!(propagated_entry(key.delete_prefix(prefix), value))
      end
      return result if metadata.empty?

      key = OtelAttributes::TRACE_METADATA
      result[key] = merge_metadata_objects(attributes[key], JSON.generate(metadata))
      result
    end

    # OpenTelemetry locks individual writes, not read/merge/write sequences.
    # Share this lock between observation updates and propagation to an active span.
    # @param span [OpenTelemetry::SDK::Trace::Span] Span receiving the attributes
    # @param attributes [Hash] Encoded attributes to set
    # @return [Hash] the supplied attributes
    # @raise [StandardError] if the span rejects an attribute
    def self.apply_to_span(span, attributes)
      return attributes.each { |key, value| span.set_attribute(key, value) } unless json?

      SPAN_LOCKS[span.object_id.hash % SPAN_LOCKS.length].synchronize do
        attributes.each do |key, value|
          if [OtelAttributes::TRACE_METADATA, OtelAttributes::OBSERVATION_METADATA].include?(key)
            value = merge_metadata_objects(span.attributes&.[](key), value)
          end
          span.set_attribute(key, value)
        end
      end
    end

    def self.json?
      Langfuse.configuration.metadata_encoding == :json
    end
    private_class_method :json?

    def self.within_propagation_limit?(key, wire_value)
      return true if wire_value.length <= 200

      warn_dropped_value(key, "value is over 200 characters (#{wire_value.length} chars)")
      false
    end
    private_class_method :within_propagation_limit?

    def self.legacy_propagation_values(metadata)
      prefix = OtelAttributes::TRACE_METADATA
      OtelAttributes.flatten_metadata(metadata, prefix).to_h do |key, value|
        [key.delete_prefix("#{prefix}."), -value]
      end
    end
    private_class_method :legacy_propagation_values

    # Check the decoded entry at the depth it has in the object, so that the object always encodes.
    # Logs at debug, without the value: a remote caller controls how often this fires.
    def self.propagated_entry(name, value)
      entry = { name => decode_baggage_value(value) }
      JSON.generate(entry)
      entry
    rescue JSON::JSONError, EncodingError
      Langfuse.configuration.logger.debug("Langfuse: Baggage metadata entry is not valid JSON text. Dropping entry.")
      {}
    end
    private_class_method :propagated_entry

    # A remote number such as 1e999 parses to Infinity, which JSON cannot carry.
    # Text that is not JSON is a legacy string. JSON that is nested too deep is not: the entry is dropped.
    def self.decode_baggage_value(value)
      MetadataJson.safe_value(JSON.parse(value))
    rescue JSON::ParserError => e
      e.is_a?(JSON::NestingError) ? raise : value
    end
    private_class_method :decode_baggage_value

    # The existing value can be remote baggage, so it gets the value rules too.
    # If the merge still cannot be encoded, the replacement wins.
    def self.merge_metadata_objects(existing, replacement)
      return replacement unless existing

      previous = MetadataJson.safe_value(JSON.parse(existing))
      updated = JSON.parse(replacement)
      previous.is_a?(Hash) && updated.is_a?(Hash) ? JSON.generate(previous.merge(updated)) : replacement
    rescue JSON::JSONError, TypeError
      replacement
    end
    private_class_method :merge_metadata_objects

    # Same wording as the Python and JavaScript SDKs. In legacy mode the key is the flattened path.
    def self.warn_dropped_value(key, reason)
      Langfuse.configuration.logger.warn("Langfuse: Propagated attribute 'metadata.#{key}' #{reason}. Dropping value.")
      nil
    end
    private_class_method :warn_dropped_value

    # JSON mode keeps the encoded text. Legacy mode keeps the value, which is then
    # flattened with the rules of legacy observation metadata.
    def self.propagation_wire_value(key, value)
      return warn_dropped_value(key, "is nil") if value.nil?

      subject = "Propagated attribute 'metadata.#{key}'"
      json? ? MetadataJson.value_text(value, subject).freeze : MetadataJson.encodable_value(value, subject)
    end
    private_class_method :propagation_wire_value
  end
end
