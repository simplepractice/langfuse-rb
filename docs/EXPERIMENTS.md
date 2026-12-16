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

Pass `description:` and `metadata:` to describe the run. If `run_name:` is
omitted, `nil`, or `""`, the runner uses `"name - timestamp"` with microseconds.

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

Pass a callable in `run_evaluators:` to score this call's items for the primary experiment.

```ruby
completion_rate = lambda do |item_results:|
  completed = item_results.count(&:success?)
  rate = item_results.empty? ? 0.0 : completed.fdiv(item_results.size)
  Langfuse::Evaluation.new(name: "completion_rate", value: rate)
end
```

Run scores use the experiment ID for local and hosted data. They have no trace ID
and bypass [trace sampling](SCORING.md#sampling). Set `sample_rate = 1.0` to
include every trace and its item scores.

## Results and Failures

| Object | Fields and methods |
| --- | --- |
| `ExperimentResult` | `name`, `run_name`, `description`, `item_results`, `run_evaluations`, `experiment_id`, `experiment_url`, `dataset_run_id`, `dataset_run_url` |
| `ItemResult` | `item`, `output`, `experiment_id`, `trace_id`, `observation_id`, `evaluations`, `error`, `success?`, `failed?` |

`result.successes` and `result.failures` reflect task errors only. A task exception
sets `ItemResult#error` and the runner continues. Use `result.format(include_item_results: true)`
for per-item details.

The runner logs evaluator exceptions and score delivery failures. Invalid evaluation
hashes can still raise during normalization. Query stored scores to confirm delivery.

## Langfuse v4 Attribution

The item root and its children share the experiment ID, run name, item ID, item
root observation ID, experiment and item metadata, and `sdk-experiment` environment.
Expected output and run description stay on the root. Item scores target both the
trace and item root observation.

Experiment and item metadata use the configured [metadata encoding](METADATA.md).
The default preserves legacy attributes; `:json` uses the same object format as
observation and trace metadata, with the same creation and export masking hooks.

`run_experiment` exports items through OpenTelemetry. Disabling OpenTelemetry leaves
run scoring active, but the experiment view needs exported items. For hosted runs,
`dataset_run_id` and `dataset_run_url` mirror `experiment_id` and `experiment_url`.
Only explicit [legacy links](DATASETS.md#manage-runs) create dataset run items.

## Resume and Read Results

Pass a nonblank string as `experiment_id:` to share one experiment across calls.
Each call records every supplied item again. To retry failures, group them with
`result.failures.group_by(&:experiment_id)` and pass each group's ID, original
`run_name:` and failed items (`failures.map(&:item)`).

| Input without an explicit ID | Default experiment ID |
| --- | --- |
| Hosted dataset | Stable for the same project, dataset and `run_name:`. |
| Local rows or rows without a dataset ID | One fresh ID per call. Local item IDs derive from the input. |
| Empty input | A fresh ID. |

Without an explicit ID, a failed project lookup triggers a warning. Each hosted
dataset gets a fresh ID and no URL. The next call retries the lookup.

By default, mixed inputs produce one experiment per hosted dataset and one for local rows.
The runner warns and returns all items. The first hosted dataset determines
`result.experiment_id` and which items run evaluators score. Pass one explicit
ID to score all items together. Across workers, omit run evaluators and score
the combined results once if you need a single overall score.

```ruby
client = Langfuse.client
started = Time.now.utc
result = client.run_experiment(
  name: "uppercase", experiment_id: "uppercase-v2", run_name: "uppercase-v2",
  data: [{ input: "ruby" }], task: ->(item) { item.input.upcase }
)
puts result.experiment_url
Langfuse.force_flush
Langfuse.flush_scores
# Results may take time to appear after export.
runs = client.list_experiments(from_start_time: started, id: result.experiment_id, fields: "core,scores")
items = client.list_experiment_items(
  from_start_time: started, experiment_id: result.experiment_id, fields: "core,io,scores"
)
scores = client.list_scores(experiment_id: result.experiment_id, fields: "subject")
```

Both list methods require `from_start_time:` (inclusive) and accept `to_start_time:`
(exclusive). The SDK sends `Time`, `DateTime` and `ActiveSupport::TimeWithZone`
in UTC with microseconds. Strings and other `iso8601` results must include a time
and offset, as in `"2026-01-31T00:00:00Z"`.

Use a calendar date, `T`, hours and minutes, optional seconds and fractions,
and `Z` or a signed offset (`±HH:MM`, `±HHMM` or `±HH`). The SDK normalizes
lowercase `t` and `z` and compact offsets. A plain `Date`, a space separator,
hour 24 or a leap second raises `ArgumentError` before any request.

Pass `page.dig("meta", "cursor")` as `cursor:` with the same filters for the next
page. Request `scores` on experiments for run scores or on items for item scores.
Use `list_scores` to paginate scores separately.
