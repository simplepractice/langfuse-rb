# Experiments

`run_experiment` executes a task sequentially over dataset or local items, records
traces, runs evaluators, and attempts to deliver their scores.

## Run an Experiment

```ruby
accuracy = lambda do |input:, output:, expected_output:, item:|
  Langfuse::Evaluation.new(name: "correct", value: output == expected_output, data_type: :boolean)
end

result = Langfuse.client.run_experiment(
  name: "uppercase", data: [{ input: "ruby", expected_output: "RUBY" }],
  task: ->(item) { item.input.upcase }, evaluators: [accuracy]
)

puts result.format
```

Provide exactly one of `data:` or `dataset_name:`. Local hashes accept symbol or
string keys and become `ExperimentItem` objects with `input`, `expected_output`,
and `metadata`. Nested local data keeps its original keys. Server-fetched JSON
uses string keys. `data:` can also contain `DatasetItemClient` objects.

For a managed dataset:

```ruby
result = Langfuse.client.run_experiment(
  name: "qa-v1", dataset_name: "qa-eval",
  task: ->(item) { answer_question(item.input.fetch("question")) }
)
```

`answer_question` is an application method. If a dataset is already loaded, use
`dataset.run_experiment(name:, task:, ...)` to run its current `items`.
The runner does not filter archived items; pass `data: dataset.items.select(&:active?)`
when only active items should run.

Optional arguments are `description:`, `metadata:`, `run_name:`, `experiment_id:`, `evaluators:`, and
`run_evaluators:`. The default run name is `"name - timestamp"`; `nil` and `""`
both select it.

## Evaluators

Item evaluators receive `input:`, `output:`, `expected_output:`, and `item:`. An
explicit `metadata:` keyword parameter receives item metadata as well. They may
return an `Evaluation`, a hash of evaluation arguments, an array of either, or
`nil` to omit a result.

```ruby
Langfuse::Evaluation.new(
  name: "quality", value: 0.85, comment: "Mostly correct",
  data_type: :numeric, config_id: nil, metadata: { evaluator: "rules-v1" }
)
```

Evaluation types are `:numeric`, `:boolean`, and `:categorical`. Text notes and
corrections belong to the general [Scoring](SCORING.md) API.

Run evaluators receive this call's results for the primary experiment through `item_results:`.

```ruby
completion_rate = lambda do |item_results:|
  completed = item_results.count(&:success?)
  rate = item_results.empty? ? 0.0 : completed.fdiv(item_results.size)
  Langfuse::Evaluation.new(name: "completion_rate", value: rate)
end
```

Pass this callable in `run_evaluators: [completion_rate]`. The runner sends scores for both
local and hosted data using the resolved experiment ID. [Sampling](SCORING.md#sampling)
applies to trace-linked item scores. Run scores have no trace ID and bypass trace
sampling. Use `sample_rate = 1.0` to record every item.

## Results and Failures

| Object | Fields and methods |
| --- | --- |
| `ExperimentResult` | `name`, `run_name`, `description`, `item_results`, `run_evaluations`, `experiment_id`, `experiment_url`, `dataset_run_id`, `dataset_run_url` |
| `ItemResult` | `item`, `output`, `experiment_id`, `trace_id`, `observation_id`, `evaluations`, `error`, `success?`, `failed?` |

`result.successes` and `result.failures` group items by task error, not by evaluation
score or confirmed persistence. `result.format(include_item_results: true)` adds
per-item detail to the summary.

A task exception is recorded on its `ItemResult`; later items continue. Exceptions
raised by evaluator calls and score delivery failures are
logged. They do not by themselves mark a task result as failed. Invalid evaluation
hashes returned by item evaluators can raise during normalization. Validate evaluator
return values and inspect API readback when persistence is required.

## Langfuse v4 Attribution

The item root and its children share the experiment ID, run name, item ID, item
root observation ID, experiment and item metadata, and `sdk-experiment` environment.
Expected output and run description stay on the root. Item scores target both the
trace and item root observation.

Experiment and item metadata use the configured [metadata encoding](METADATA.md).
The default preserves legacy attributes; `:json` uses the same object format as
observation and trace metadata, with the same creation and export masking hooks.

The runner uses OpenTelemetry for both local and hosted items. It leaves the
legacy dataset run endpoints to explicit calls such as `item.link` and `item.run`.
For hosted data, `dataset_run_id` and `dataset_run_url` mirror `experiment_id`
and `experiment_url`. These compatibility fields do not imply a legacy run exists.

On Langfuse Cloud the legacy run read endpoints are removed: `get_dataset_run` and
`list_dataset_runs` raise `Langfuse::ApiError` with HTTP 410. `item.link` and
`item.run` writes still succeed there but cannot be read back, and they do not
appear as experiments. Use `list_experiments` and `list_experiment_items` to read
the results of `run_experiment`.

## Resume and Read Results

Use the same `run_name:` on the same hosted dataset and project to reproduce
the ID across workers. If the project lookup fails, the runner logs one warning,
generates an ID, and the results URL is unavailable. The next run retries the lookup. Pass the
original group's ID explicitly to continue it. Local runs get a fresh ID and input-derived
item IDs. Empty inputs have no item to supply a dataset ID and also get a fresh ID.
Pass a nonblank `experiment_id:` to group either kind of run explicitly.
Repeating a run records new observations and scores. It does not skip completed items.

Sharing an ID does not combine evaluator inputs across calls. Each worker that
sets `run_evaluators:` writes scores for its own items. For one overall score,
omit run evaluators on workers and score the combined results once.

Each hosted dataset gets its own ID by default. Local items and rows without a
dataset ID share a separate generated ID. The result includes every item.
When mixing inputs, the runner logs one warning, the result ID refers to the first
hosted dataset, and run evaluators receive only the items recorded under that ID. Use separate calls
to score groups independently, or pass an explicit ID to score all items together.

Every item result carries its own `experiment_id`, including failed items and
groups with generated IDs. To retry a mixed run, group the failures with
`result.failures.group_by(&:experiment_id)`. For each group, pass its ID,
the original `run_name:` and only that group's items to `run_experiment`.

Disabling only OpenTelemetry leaves run scoring enabled. The SDK still derives
the hosted ID, but the experiment view needs exported items to display results.

```ruby
client = Langfuse.client
started = Time.now.utc
result = client.run_experiment(
  name: "uppercase", experiment_id: "uppercase-v2", run_name: "uppercase-v2",
  data: [{ input: "ruby" }], task: ->(item) { item.input.upcase }
)
puts result.experiment_url
# Allow for ingestion before reading results.
runs = client.list_experiments(from_start_time: started, id: result.experiment_id, fields: "core,scores")
items = client.list_experiment_items(
  from_start_time: started, experiment_id: result.experiment_id, fields: "core,io,scores"
)
scores = client.list_scores(experiment_id: result.experiment_id, fields: "subject")
```

Both experiment endpoints require an inclusive `from_start_time:` and accept an
exclusive `to_start_time:`. Supply `Time` or `DateTime` values, or ISO 8601 strings
with a date, a time, and a UTC offset such as `"2026-01-31T00:00:00Z"`. Other objects
that respond to `iso8601` must return that form. Seconds and fractional seconds are
optional. The API accepts only an uppercase `T`, and `Z` or a `+HH:MM` offset, so the
SDK sends `t`, `z`, `+HHMM`, and `+HH` in that form without changing the instant.
A plain `Date`, a string without a time and offset, a space separator, week or
ordinal dates, hour 24, and leap seconds raise `ArgumentError` before any request. Pass `page.dig("meta", "cursor")` as `cursor:` with
unchanged filters to continue. Item scores and run scores appear on their
respective endpoints. Use `list_scores` for independent, paginated score readback.
