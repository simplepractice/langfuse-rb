# Experiments

`run_experiment` executes a task over dataset or local items, records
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

For a hosted dataset, pass `dataset_name:` or call `dataset.run_experiment`
on a loaded dataset. To exclude archived items, pass `data: dataset.items.select(&:active?)`.

Set `description:` and `metadata:` to describe the run. The default `run_name:`
combines the experiment name and a timestamp.

## Concurrent items

The default `max_concurrency: 1` runs each item on the caller's thread. To overlap
network requests, set a positive integer on either experiment entry point.

```ruby
result = dataset.run_experiment(
  name: "lookup", task: ->(item) { lookup(item.input) }, max_concurrency: 4
)
```

With a higher limit, up to that many Ruby threads run tasks and item evaluators.
Use thread-safe callbacks, clients and masking functions. Each item inherits the caller's active
span and propagated attributes. Completion order can vary, but results follow
input order. Run evaluators execute on the calling thread after all workers
finish.

A task's `StandardError` is recorded on its item. An evaluator's `StandardError`
is logged and that evaluation is skipped. When another exception escapes a
callback, the SDK discards queued items before closing the failing trace.
Workers finish items they have already claimed. The caller waits for them
and re-raises the failure. A worker that exits without finishing its item
causes a `Langfuse::Error`. Interrupting the caller cancels the workers, subject
to the caller's own interrupt policy.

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

Use `run_evaluators: [completion_rate]` to score the run.

```ruby
completion_rate = lambda do |item_results:|
  completed = item_results.count(&:success?)
  rate = item_results.empty? ? 0.0 : completed.fdiv(item_results.size)
  Langfuse::Evaluation.new(name: "completion_rate", value: rate)
end
```

Run scores belong to the experiment. [Trace sampling](SCORING.md#sampling)
applies only to item scores.

## Results and Failures

| Object | Fields and methods |
| --- | --- |
| `ExperimentResult` | `name`, `run_name`, `description`, `item_results`, `run_evaluations`, `experiment_id`, `experiment_url`, `dataset_run_id`, `dataset_run_url` |
| `ItemResult` | `item`, `output`, `experiment_id`, `trace_id`, `observation_id`, `evaluations`, `error`, `success?`, `failed?` |

A task exception sets `ItemResult#error` and the next item runs.
`result.failures` and `result.successes` reflect task errors only. The SDK logs
evaluator and score delivery failures. Check stored scores to confirm delivery.

## Resume and Read Results

Reuse `run_name:` in the same project and hosted dataset to append results.
Local runs get a new ID each time. Pass a nonblank `experiment_id:` to share
a run across workers or retry failed items. Each call runs every item you pass.

Each hosted dataset and the local rows form separate experiments by default.
For mixed inputs, `result.experiment_id` and run evaluators use the first
hosted dataset. Pass one explicit ID to score all items in the call together.

```ruby
client = Langfuse.client
since = Time.now.utc - 3600
id = result.experiment_id
runs = client.list_experiments(from_start_time: since, id: id, fields: "core,scores")
items = client.list_experiment_items(
  from_start_time: since, experiment_id: id, fields: "core,io,scores"
)
```

Both methods return one page. Pass `from_start_time:` (inclusive) and optionally
`to_start_time:` (exclusive) as `Time`, `DateTime` or an ISO 8601 timestamp with
a time zone. For the next page, pass `page.dig("meta", "cursor")` as `cursor:`
with the same filters. Results may take time to appear.

If project lookup fails, the SDK returns no URL and generates a fresh ID unless
you supplied one. Use the returned ID to continue that experiment.

## Langfuse v4 Attribution

Enable tracing to see experiment items in Langfuse. For hosted runs,
`dataset_run_id` and `dataset_run_url` mirror the experiment ID and URL.
[Legacy dataset run methods](DATASETS.md#manage-runs) only show explicit links.
