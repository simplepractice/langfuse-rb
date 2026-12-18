# Data Access and Verification

Use current read APIs for stored observations, aggregates, and typed scores. They
return string-keyed response hashes with `data` and pagination metadata.

| Need | Method | Endpoint |
| --- | --- | --- |
| Spans, generations, events, or a trace's observation tree | `list_observations` | `/api/public/v2/observations` |
| Aggregate volume, latency, usage, cost, or scores | `query_metrics` | `/api/public/v2/metrics` |
| Typed scores | `list_scores` | `/api/public/v3/scores` |

The v2 endpoints require Langfuse Cloud or self-hosted v4. Prefer observations for
current trace traversal; `list_traces` and `get_trace` remain legacy APIs.

## Read Observations

Provide a trace ID or both time bounds. Start bounds are inclusive; end bounds
are exclusive.

```ruby
page = Langfuse.client.list_observations(
  trace_id: trace_id, fields: "core,basic,io,model,usage,prompt", limit: 100
)
page.fetch("data").each { |row| puts "#{row['type']} #{row['name']}" }
```

Without `fields`, the backend returns `core` and `basic`. Request additional fields
only when needed. Observation `input` and `output` are JSON-encoded strings;
use `JSON.parse` to recover the SDK-written value. The SDK does not decode these
fields automatically. `is_root_observation: true` selects logical application roots;
`parent_observation_id` filters physical parent relationships. A logical root can
have a physical parent when upstream spans were filtered.

### Cursor Pagination

`each_observation_page` yields full pages or returns an Enumerator. It accepts
the same filters as `list_observations` and follows the cursor through short
or empty pages. Set `limit:` for rows per page (1–1000) and `max_items:` for
rows per call.

```ruby
client = Langfuse.client
options = { trace_id: trace_id, limit: 100, max_items: 250 }
cursor = nil

client.each_observation_page(**options) do |page|
  page.fetch("data").each { |row| puts row.fetch("id") }
  cursor = page.dig("meta", "cursor")
end
```

Save the cursor after processing each page. If it is present, resume with
`client.each_observation_page(**options, cursor: cursor)`. Keep the same filters
and time bounds. A repeated cursor raises `Langfuse::ApiError`.

Each page has a 60-second read timeout. Set `timeout:` in seconds or pass `nil`
to use the client timeout. See [retry behavior](ERROR_HANDLING.md#delivery-and-retries).

## Evaluate stored observations

Score existing outputs without rerunning a task or creating observations.
Pass a trace ID or both time bounds. The mapper receives a string-keyed row
and returns keyword arguments for the evaluators.

```ruby
client = Langfuse.client
length = ->(text:) { { name: "answer_length", value: text.length } }
options = { trace_id: trace_id, type: "GENERATION", evaluators: [length], limit: 50 }
mapper = ->(row) { { text: JSON.parse(row.fetch("output")) } } # Stored JSON string
result = client.run_batched_evaluation(**options, max_items: 100, &mapper)
```

Without a mapper, evaluators receive `input:`, `output:`, `metadata:`, and
`expected_output: nil`. Input and output are raw API values. Return an
[experiment evaluation](EXPERIMENTS.md#evaluators), an array, or `nil` to skip
scoring. The default fields are `core,basic,io,metadata`. Use individual
observation filters. The structured `filter:` can override query bounds and
is unavailable here.

`limit:` sets the page size. `max_items:` bounds the items processed in one
call. Each score is written synchronously to the original trace and observation.
Scoring requires tracing to be enabled. If it is disabled, the call returns
a configuration failure before fetching rows or running your callbacks.
You can still request a starting checkpoint with `max_items: 0`.

The first read, mapping, evaluation, or write failure stops the call.
Check `result.failures` for the error and the affected IDs, when available.
`items_processed` counts completed rows and `scores_created` counts acknowledged
writes in this call, including retries.

### Resume a batch

Save the opaque `resume_token` when a call stops early. To save a starting
checkpoint before any writes, call with `max_items: 0`. Once the cause of a
failure is fixed, resume with the same query, credentials and evaluators.

```ruby
if result.resume_token
  result = client.run_batched_evaluation(**options, resume_from: result.resume_token, &mapper)
end
```

The token contains a cursor, completed IDs from a partial page, and the run's
score identity and timestamp. If a page comes back shorter or you reduce
`limit:`, the runner skips those completed IDs across pages. A partial row
can run again. Keep evaluator order,
score names and result order stable so retries reuse score IDs. Use callbacks
that are safe to repeat. Starting without a token creates a new evaluation run.

## Query Metrics

Use server-side metrics when you need an aggregate rather than individual records:

```ruby
result = Langfuse.client.query_metrics(
  query: {
    view: "observations",
    metrics: [{ measure: "count", aggregation: "count" }],
    filters: [{ column: "traceId", operator: "=", value: trace_id, type: "string" }],
    fromTimestamp: (Time.now.utc - 3600).iso8601,
    toTimestamp: (Time.now.utc + 60).iso8601
  }
)
count = result.dig("data", 0, "count_count")
```

Views are `observations`, `scores-numeric`, `scores-boolean`, and `scores-categorical`.
The SDK accepts a Hash or JSON String; the backend validates the query. See the
[Metrics API](https://langfuse.com/docs/metrics/features/metrics-api) for available
measures and dimensions.

## Read Scores

```ruby
page = Langfuse.client.list_scores(
  trace_id: trace_id, fields: "details,subject", limit: 100
)
page.fetch("data").each { |score| puts "#{score['dataType']}: #{score['value'].inspect}" }
```

The v3 `value` is a number for `NUMERIC`, a Boolean for `BOOLEAN`, and a String for
`CATEGORICAL`, `TEXT`, or `CORRECTION`. Score pages also use `meta.cursor`; keep the
original filters when requesting subsequent pages. See
[API Reference](API_REFERENCE.md#data-access) for filters and subject constraints.

## Verify an SDK Write End to End

SDK acceptance, HTTP delivery, and backend persistence are separate outcomes. Use
a unique identifier, flush, then poll a bounded read for the expected content:

```ruby
require "securerandom"
require "json"

run_id = SecureRandom.hex(6)
trace_id = nil
Langfuse.observe("sdk-e2e-#{run_id}", input: { run_id: run_id }) do |root|
  trace_id = root.trace_id
  root.update(output: { status: "passed" })
end
Langfuse.force_flush

deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 30
loop do
  rows = Langfuse.client.list_observations(
    trace_id: trace_id, fields: "core,basic,io"
  ).fetch("data")
  found = rows.any? do |row|
    row["name"] == "sdk-e2e-#{run_id}" && JSON.parse(row.fetch("output"))["status"] == "passed"
  end
  break if found
  raise "Langfuse ingestion timed out" if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

  sleep 1
end
```

For asynchronous scores, call `Langfuse.flush_scores` before readback. A synchronous
`create_score!` confirms HTTP acceptance but can still precede read visibility.

## Verify Through the Langfuse CLI

The CLI uses an independent client path. Supply credentials through the environment,
not command arguments:

```bash
langfuse api observations list --trace-id "$TRACE_ID" --fields core,basic,io --json
langfuse api scores list --trace-id "$TRACE_ID" --fields details,subject --json
```

If the CLI is not installed, replace `langfuse` with `npx --yes langfuse-cli@latest`.
It reads `LANGFUSE_PUBLIC_KEY`, `LANGFUSE_SECRET_KEY`, and `LANGFUSE_BASE_URL`.
JSON output wraps the API response in `status`, `headers`, and `body`; rows are in
`body.data`. Use `langfuse api __schema` and each action's `--help` for the installed
CLI contract. See the [CLI guide](https://langfuse.com/docs/api-and-data-platform/features/cli)
and [Public API](https://langfuse.com/docs/api-and-data-platform/features/public-api).
