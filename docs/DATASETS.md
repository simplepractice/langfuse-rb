# Datasets

A dataset contains inputs, optional expected outputs, and metadata for evaluations.
Use [Experiments](EXPERIMENTS.md) to run tasks and evaluators over its items.

## Create and Fetch

```ruby
client = Langfuse.client

dataset = client.create_dataset(
  name: "qa-eval", description: "Question-answering examples", metadata: { version: 1 }
)
item = client.create_dataset_item(
  dataset_name: dataset.name,
  input: { question: "What is Ruby?" },
  expected_output: { answer: "A programming language" },
  metadata: { difficulty: "easy" }
)

dataset = client.get_dataset("qa-eval")
item = client.get_dataset_item(item.id)
```

Names can contain folder paths, such as `evaluation/qa-eval`. Pass an item's `id:`
to `create_dataset_item` to upsert it. Optional `source_trace_id` and
`source_observation_id` record where an item originated; `status:` accepts
`:active` or `:archived`.

API-returned nested input, expected-output, and metadata hashes have string keys:
`item.input.fetch("question")`.

| Object | Readers |
| --- | --- |
| `DatasetClient` | `id`, `name`, `description`, `metadata`, `created_at`, `updated_at`, `url`, `items`, `input_schema`, `expected_output_schema`, `version` |
| `DatasetItemClient` | `id`, `dataset_id`, `version`, `dataset_version`, `input`, `expected_output`, `metadata`, `source_trace_id`, `source_observation_id`, `status`, `created_at`, `updated_at` |

Timestamps are `Time` or `nil`. Items expose `active?` and `archived?`; `status`
is `"ACTIVE"` or `"ARCHIVED"`. `dataset.items` memoizes wrapped items from the
response, or fetches them through `list_dataset_items` if none were embedded.
Refetch the dataset to obtain a new view of its items.

## Schemas and Historical Items

Pass JSON Schema objects at creation. Langfuse validates item writes against them.
The SDK raises `Langfuse::ApiError` when the server rejects a schema or item.

```ruby
dataset = client.create_dataset(
  name: "uppercase",
  input_schema: { type: "string" },
  expected_output_schema: { type: "string" }
)
item = client.create_dataset_item(dataset_name: dataset.name, input: "ruby", expected_output: "RUBY")
snapshot = item.version || raise("The server did not return an item version")
pinned = client.get_dataset(dataset.name, version: snapshot)
items = client.list_dataset_items(dataset_name: dataset.name, version: snapshot, limit: 25)
result = pinned.run_experiment(name: "check", task: ->(row) { row.input.upcase })
```

Choose a `Time` or RFC 3339 string with a timezone. The SDK rejects leap-second
strings because Ruby would change the selected instant. Every page uses the same
UTC timestamp. `pinned.version` and `item.dataset_version` on items read from that
snapshot identify the selection. Use `item.version` to select the dataset as
of that item's revision. A later edit can change `updated_at` on a historical
item. Reuse `pinned.version` to reproduce the entire selected snapshot.
The metadata endpoint returns current schemas and descriptions. Only the item
list can read historical data, so pinned datasets ignore any embedded latest items.
Omit `version:` for the latest items.

The SDK sends the version with microsecond precision. The server truncates it to
milliseconds; it does not round. Two timestamps in the same millisecond select
the same snapshot, and a stored version reads back in milliseconds.
`pinned.version` keeps the precision of the value you passed. A future timestamp
can select different inputs after the next edit. The SDK raises `ArgumentError`
before a request or task if the version is ahead of the client's clock.
Keep the client clock synchronized with the server. If the server returns a
revision ahead of the local clock, wait until the client reaches that instant.
Once a read starts, each page uses the accepted version even if the clock changes.

The `item.version` recipe needs the versioned dataset write path. Langfuse Cloud
and current servers use it. A self-hosted server that updates items in place
keeps `item.version` at the first write, so it cannot select a later revision.

Each experiment item root records the snapshot in `langfuse.experiment.item.version`.
For a named experiment pass `dataset_name:` and `dataset_version:` together.
Items from a pinned dataset or versioned list carry their snapshot, so pass them
as `data:` without `dataset_version:`. The SDK records a version only on an item
that was read at that snapshot. With `data:`, `dataset_version:` is a check and
does not assign a version. The SDK raises `ArgumentError` before it runs a task
when a dataset item has no snapshot, such as an item from an unpinned list or
`get_dataset_item`, or when its snapshot is in a different millisecond. Read
such items again with `list_dataset_items(version:)` or `get_dataset(version:)`.
Local rows stay unversioned. This is stricter than the JavaScript SDK, which
records `datasetVersion` on any dataset item without a check. See
[Architecture](ARCHITECTURE.md#invariants) for the rationale.

Concurrent calls to `items` on a fetched dataset share one load across all pages.
If the request fails, the next call retries the load.

A `DatasetClient` or `DatasetItemClient` built without a client can be stored
with `Marshal`, and objects stored by 0.12.4 still load. Objects that hold a
client, such as the results of `get_dataset`, cannot be marshalled.

## List and Delete

```ruby
# One page of dataset metadata (Array<Hash>).
datasets = client.list_datasets(page: 1, limit: 20)

# All item pages (Array<DatasetItemClient>).
items = client.list_dataset_items(dataset_name: "qa-eval")

# One page; source_trace_id and source_observation_id can also filter this call.
items = client.list_dataset_items(dataset_name: "qa-eval", page: 1, limit: 20)

client.delete_dataset_item(item.id)
```

Deleting a missing item succeeds. `list_dataset_items` and `list_dataset_runs`
automatically paginate unless `page:` is supplied. Their `limit:` controls page
size, not the total result count. `list_datasets` always returns just one page.

## Link Items to Runs

To associate an existing trace with a dataset item:

```ruby
item.link(trace_id: trace_id, observation_id: observation_id, run_name: "qa-v2")
```

`observation_id`, `metadata`, and `run_description` are optional. A lower-level
helper creates a trace, flushes it, and links the item after the block:

```ruby
output = item.run(run_name: "qa-v2", run_metadata: { variant: "candidate" }) do |span|
  answer = answer_question(item.input.fetch("question")) # Your application method.
  span.update(output: answer)
  answer
end
```

`item.run` returns the block value. A task exception is re-raised after flushing
and attempting the link; a link failure can also raise. These helpers create run
links but do not add v4 experiment attribution. Use `run_experiment` when the run
must appear as a complete experiment in Langfuse. On deployments that still
accept legacy run links, `link` and `run` pass the selected snapshot as
`datasetVersion`. Unpinned links omit the field.

On Langfuse Cloud these legacy writes still succeed, but they cannot be read back.
The run read endpoints are removed there (HTTP 410), and the linked runs do not
appear in `list_experiments` or `list_experiment_items`. The `datasetVersion` of
a link cannot be read back there either.

## Manage Runs

```ruby
run = client.get_dataset_run(dataset_name: "qa-eval", run_name: "qa-v2")
runs = client.list_dataset_runs(dataset_name: "qa-eval")
client.delete_dataset_run(dataset_name: "qa-eval", run_name: "qa-v2")
```

Run reads return hashes with string keys; `get_dataset_run` includes linked run
items. Deleting a missing run raises `Langfuse::NotFoundError`, unlike item deletion.

Langfuse Cloud removed the legacy run read endpoints. `get_dataset_run` and
`list_dataset_runs` raise `Langfuse::ApiError` with HTTP 410 there. They remain
available on self-hosted servers that still serve the Langfuse v3 API, where they
show only runs created with `item.link` or `item.run`. `run_experiment` does not
create legacy runs. Read its results with `list_experiments` and
`list_experiment_items`; see [Experiments](EXPERIMENTS.md#resume-and-read-results).
See [API Reference](API_REFERENCE.md#datasets) for all parameters.
