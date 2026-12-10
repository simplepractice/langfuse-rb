# Metadata encoding and compatibility

The default `:legacy` encoding keeps existing metadata attributes and filters.
Use `:json` to preserve JSON values through SDK propagation and serialization:

```ruby
Langfuse.configure do |config|
  config.public_key = ENV["LANGFUSE_PUBLIC_KEY"]
  config.secret_key = ENV["LANGFUSE_SECRET_KEY"]
  config.metadata_encoding = :json
end

Langfuse.propagate_attributes(metadata: { tenant: { tier: "pro" }, retries: 2, cached: false }) do
  Langfuse.observe("request", metadata: { sources: ["search", "cache"] }) do |span|
    span.update(metadata: { completed: true })
  end
end
```

The setting applies to observation, trace, experiment, and experiment-item
metadata. Score and dataset HTTP payloads are unaffected. Select the encoding
before starting work; do not change it inside an active observation or
propagation scope.

## Backend contract

Langfuse decodes per-key JSON metadata only for Python SDK v5+ and JavaScript
SDK v6+. The Ruby SDK keeps its own identity (`ruby`, its gem version, and the
`langfuse-rb` scope), so JSON mode sends one complete JSON object in each base
attribute instead: `langfuse.observation.metadata`, `langfuse.trace.metadata`,
`langfuse.experiment.metadata`, and `langfuse.experiment.item.metadata`. The
backend parses these objects for any SDK.

This was checked against Langfuse Cloud **4.78.0**, **4.86.0**, and **4.95.0**
(identified by the health endpoint), with CLI readback and metadata filters.
Older self-hosted versions are not verified; keep the default mode until the
same checks pass on your deployment.

Backend source, pinned to the revision inspected:
[SDK identities and version gate](https://github.com/langfuse/langfuse/blob/46194ed28deccb23b569e5c2e3be6e0bab048053/packages/shared/src/server/ingestion/ingestionAttribution.ts),
[object parsing and experiment extraction](https://github.com/langfuse/langfuse/blob/46194ed28deccb23b569e5c2e3be6e0bab048053/packages/shared/src/server/otel/OtelIngestionProcessor.ts).

## Value rules

Both modes follow the value rules of the Python and JavaScript SDKs:

- `NaN`, `Infinity`, and `-Infinity` become strings at any depth.
- An integer outside ±(2^53 − 1) becomes its decimal string.
- A value that cannot be encoded (a circular structure or invalid UTF-8) becomes
  `<failed to serialize>`, with a warning that names the key. The other keys are
  kept. JSON mode replaces the top-level key; legacy mode replaces the array.
- A nil value under a top-level key is not written, so it does not clear an
  earlier value. Nested nil leaves are kept in JSON mode and omitted in legacy mode.

Where the SDK writes JSON text (JSON mode and legacy arrays), these rules also
apply. Legacy scalar leaves use `to_s`.

- An object that responds to `as_json` is encoded in that form at any depth. With
  ActiveSupport, a `Time` becomes an ISO 8601 string and a model becomes its attributes.
- `<`, `>`, and `&` are not escaped, so the text and its length are the same
  with and without Rails.
- Keys are compared as text: `"a"` and `:a` give one member with the last value.
  In JSON mode, a top-level key that cannot be encoded is dropped with a warning.

Top-level metadata should be a hash; the backend does not retain a primitive.

## Stored values and filters

The server stores nested objects as dotted paths with string leaves. The
observations API parses JSON-looking leaves on readback; experiment APIs return
the stored strings.

| JSON input | Observations API | Experiment API | Equality filter value |
| --- | --- | --- | --- |
| `"prod"` | `"prod"` | `"prod"` | `"prod"` |
| `"123"` | `123` | `"123"` | `"123"` |
| `5` | `5` | `"5"` | `"5"` |
| `false` | `false` | `"false"` | `"false"` |
| `[1, "two", false, null]` | Array | `"[1,\"two\",false,null]"` | `"[1,\"two\",false,null]"` |
| `{ nested: { leaf: "value" } }` | `nested.leaf: "value"` | Same path and string | Key `nested.leaf`, value `"value"` |
| `NaN`, `Infinity` | `"NaN"`, `"Infinity"` | Same strings | `"NaN"`, `"Infinity"` |
| Integer outside ±(2^53 − 1) | Decimal string | Same string | The decimal string |
| `null` under a top-level key | Not stored | Not stored | Not applicable |
| `null` under a nested key | `""` | `""` | `""` |

Before you opt in, review saved filters, null checks, and consumers of raw
OpenTelemetry attributes:

- Filters cannot distinguish `"123"` from `123`. Use `stringObject` filters with
  string values on the observations endpoint; numeric and boolean comparisons
  are not available.
- The public experiments endpoint rejects metadata filters. It supports `id`,
  `name`, and `datasetId`.
- A nested nil is stored as `""`, not as a missing key. Existing data is not rewritten.

## Updates

In JSON mode, an update merges top-level keys and replaces the whole value of
each key that it names. Legacy updates merge flattened paths. An omitted
metadata argument changes nothing. Concurrent SDK updates to one span keep
their independent keys.

## Propagation and baggage

Propagated metadata accepts JSON values in both modes. Values are captured when
the scope is entered, so later mutation by the caller has no effect. A nested
scope merges top-level keys (JSON mode) or flattened paths (legacy mode), and
the outer scope is restored afterwards.

| Input | Result |
| --- | --- |
| Value over 200 characters | Dropped with a warning |
| Nil value | Dropped with a warning |
| Value that cannot be encoded | The whole top-level key propagates as `<failed to serialize>`, with a warning |
| Empty or fully rejected metadata | No attributes; an inherited scope is not replaced |

- JSON mode measures the encoded value, including quotes and escapes, so a plain
  string can contain 198 characters. Legacy mode measures each flattened leaf:
  200 characters for a string, the JSON length for an array.
- Warnings name the key as `metadata.<key>` (the flattened path for a legacy
  length warning). Warnings for dropped values use the wording of the Python and
  JavaScript SDKs.
- The placeholder is a normal value: it is set on each span in the scope, it
  matches filters on that key, and it travels in baggage.

With `as_baggage: true`:

- JSON mode sends each `langfuse_metadata_<key>` value as JSON text, strings
  included, and the receiving Ruby SDK rebuilds the metadata object. Use the
  same mode at both ends. A JSON-mode receiver keeps text that is not JSON as a
  string, but unquoted `123`, `false`, or `null` from a legacy sender is ambiguous.
- Legacy mode sends the flattened paths and strings that it sets on local
  spans: `{ tenant: { tier: "pro" } }` becomes `langfuse_metadata_tenant.tier=pro`,
  and arrays stay JSON strings.

Inbound baggage is untrusted input. Span creation never raises, and the export
batch is not lost:

- Both modes drop a Langfuse baggage entry whose key or value is not valid
  UTF-8, for every propagated field, and keep the other entries.
- JSON mode also drops a metadata entry that cannot be encoded in the metadata
  object, such as a value nested deeper than the JSON limit. It applies the
  value rules to the rest: `1e999` is stored as `"Infinity"`.

## Masking and custom exporters

`mask` receives the original metadata object before encoding. Propagated
metadata bypasses this hook; redact it before propagation or use
`mask_otel_spans`. A masking failure replaces the entire metadata value, so the
original is not exported.

Legacy hooks keep their dotted attributes. In JSON mode, `should_export_span`,
`mask_otel_spans`, and custom exporters see the complete JSON string at the
base attribute. Update hooks before you enable the mode:

```ruby
Langfuse.configure do |config|
  config.metadata_encoding = :json
  config.mask_otel_spans = lambda do |params:|
    patches = params.spans.filter_map do |identifier, span|
      key = "langfuse.trace.metadata"
      next unless span.attributes.key?(key)

      metadata = JSON.parse(span.attributes.fetch(key))
      next unless metadata.is_a?(Hash)

      metadata.delete("secret")
      [identifier, Langfuse::OtelSpanPatch.new(set_attributes: { key => JSON.generate(metadata) })]
    end.to_h
    Langfuse::MaskOtelSpansResult.new(span_patches: patches)
  end
end
```

Repeat this for each metadata domain that your hook protects, or delete the
base attribute to remove the domain. Replacements must be JSON strings, not
Ruby hashes. Dotted metadata attributes that your application adds by hand can
override object keys during ingestion, so redact those separately.
