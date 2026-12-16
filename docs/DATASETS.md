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
is `"ACTIVE"` or `"ARCHIVED"`. A fetched dataset caches `items`. Concurrent
callers share one load across all pages. After a failure the next call retries.
Fetch a new dataset to refresh its items.

`Marshal` can store dataset and item objects built without a client, including
objects from 0.12.4. Objects with an attached client cannot be marshalled.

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

Use `version:` to pin every item page to one UTC timestamp. Omit it for the
latest items. Schemas, descriptions and `get_dataset_item` always reflect
current data. Pinned datasets ignore embedded items and fetch the snapshot.

| Value | Meaning |
| --- | --- |
| `item.version` | Revision time of one item. Use it to select the dataset at that revision. A later edit can change `updated_at`. |
| `pinned.version` | Selected snapshot, at the precision you supplied. Reuse it to repeat the read. |
| `row.dataset_version` | Snapshot used to fetch this row, or `nil` for an unpinned read. |

Use a `Time` or an RFC 3339 string with a time zone. Leap seconds and timestamps
ahead of the client clock raise `ArgumentError`. If a server revision is ahead,
wait until the local clock catches up. A clock change after selection does not
affect item loads, experiments or links for that snapshot. Passing the timestamp
to a new request checks the clock again. The SDK sends microseconds and the
server truncates to milliseconds.

Selecting an item revision requires versioned writes. Self-hosted servers that
update items in place retain the first write's `item.version`.

### Run an Experiment on a Snapshot

- With `dataset_name:`, pass `dataset_version:` to select the snapshot.
- With `data:`, pass the pinned items directly. An optional `dataset_version:`
  checks every dataset item before the first task. An unpinned item or a snapshot
  in another millisecond raises `ArgumentError`. Fetch those items again with
  `list_dataset_items(version:)`. Local rows stay unversioned.

Each pinned item's root observation records `langfuse.experiment.item.version`.
See [Architecture](ARCHITECTURE.md#invariants) for the validation rule.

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

`item.run` returns the block value. It flushes and attempts the link before
re-raising a task exception. Link failures can also raise.

Both helpers send `datasetVersion` only for pinned items. For manual links,
pass `dataset_version:` to `create_dataset_run_item`. Cloud accepts the field
but does not expose the stored version for legacy links.

## Manage Runs

`item.link` and `item.run` create legacy links. Langfuse Cloud accepts these
writes but returns HTTP 410 (`Langfuse::ApiError`) for `get_dataset_run` and
`list_dataset_runs`. Linked runs do not appear in experiment queries.

Use [`run_experiment` and the experiment read methods](EXPERIMENTS.md#resume-and-read-results)
for new runs. Servers with v3 read endpoints can still query legacy runs.

```ruby
run = client.get_dataset_run(dataset_name: "qa-eval", run_name: "qa-v2")
runs = client.list_dataset_runs(dataset_name: "qa-eval")
client.delete_dataset_run(dataset_name: "qa-eval", run_name: "qa-v2")
```

Read methods return hashes with string keys. `get_dataset_run` includes linked
items. Deleting a missing run raises `Langfuse::NotFoundError`.
See [API Reference](API_REFERENCE.md#datasets) for all parameters.
