# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

### Added
- Add opt-in `config.metadata_encoding = :json` to send observation, trace, experiment, and experiment-item metadata as whole JSON objects. See `docs/METADATA.md` before changing filters or export hooks (#133).
- Add `experiment_id:` to `Client#run_experiment` and `DatasetClient#run_experiment` so parallel workers and resumed runs record into one experiment. The value must be a non-blank String; anything else raises `ArgumentError` before any task or request runs (#136).
- Add `ExperimentResult#experiment_url`, `Client#experiment_url(experiment_id)`, and `ItemResult#experiment_id`, which is set on every item result, including failed tasks (#136).
- Add `Client#list_experiments` and `Client#list_experiment_items` for cursor-paginated experiment reads. Both require `from_start_time:` and accept an exclusive `to_start_time:`. Bounds are `Time` or `DateTime` values, or ISO 8601 strings with a time and UTC offset; a plain `Date` or a string the API cannot interpret raises `ArgumentError` before any request (#136).
- Add `Client#project_id(retry_if_missing: true)` to retry a failed or empty project lookup. Concurrent callers share one request (#136).
- Add `version:` to `get_dataset` and `list_dataset_items` to read dataset items as of a timestamp. Pass a `Time` or an RFC 3339 string with a timezone. Future versions raise `ArgumentError`. Concurrent calls to `items` on a fetched dataset share one load with the same timestamp across all pages (#137).
- Add `DatasetClient#version` for the selected snapshot, and `DatasetItemClient#version` (item revision) and `DatasetItemClient#dataset_version` (snapshot the item was read from) (#137).
- Add `dataset_version:` to `run_experiment`. Each dataset item root records the snapshot in `langfuse.experiment.item.version`; with `data:`, it only checks that every dataset item was read at that snapshot and raises `ArgumentError` otherwise. Unlike the JavaScript SDK, a version is never assigned to an item that was read without one (#137).
- Add `input_schema:` and `expected_output_schema:` to `create_dataset`, with `DatasetClient#input_schema` and `DatasetClient#expected_output_schema` readers (#137).
- Add `dataset_version:` to `create_dataset_run_item`; `DatasetItemClient#link` and `#run` send the item's snapshot as `datasetVersion` (#137).

### Changed
- `propagate_attributes` now accepts JSON-serializable metadata values in the default `:legacy` encoding. Numbers, booleans, arrays, and nested hashes were dropped with a warning before; they now propagate as flattened string attributes and baggage entries. A value that cannot be JSON-encoded propagates as `<failed to serialize>` with a warning (#133).
- Metadata values now follow the Python and JavaScript SDK rules in both encodings: `NaN` and infinities are sent as strings, and integers outside ±(2^53 − 1) are sent as decimal strings (#133).
- A legacy metadata array that cannot be JSON-encoded is now sent as `<failed to serialize>` with a warning. It was omitted without a log line before (#133).
- Inbound Langfuse baggage entries that are not valid UTF-8 are dropped instead of failing the export batch (#133).
- `run_experiment` records dataset-backed experiments through OpenTelemetry only and no longer creates legacy dataset run items. `get_dataset_run` and `list_dataset_runs` do not show these runs; read them with `list_experiments` and `list_experiment_items`. Run description and metadata reach Langfuse as experiment attributes, and the "Dataset run item linking failed" warning is gone. Explicit `item.link` and `item.run` calls are unchanged (#136).
- `ExperimentResult#dataset_run_id` and `#dataset_run_url` now mirror `experiment_id` and `experiment_url` for dataset-backed runs. The ID is no longer the server's dataset run ID, and the URL points to `experiments/results?baseline=<id>` instead of `datasets/<id>/runs/<id>` (#136).
- Dataset-backed runs get a deterministic default experiment ID derived from the project, dataset, and run name, matching the Python and JavaScript SDKs. Repeating a `run_name:` on the same dataset now adds items and scores to the same experiment (#136).
- Run-level evaluations for local data are now persisted as scores under the experiment ID. They were only returned before. Run scores have no trace ID and bypass trace sampling (#136).
- When one call mixes hosted datasets or hosted and local rows, each group is recorded as its own experiment. The result ID is the first hosted dataset's, run evaluators receive only that group's item results, and the runner logs one warning (#136).
- `run_experiment` resolves the project ID before running items and retries a lookup that failed earlier. If the lookup fails, a dataset-backed run logs one warning, uses a random experiment ID, and returns no experiment URL (#136).
- The default run name timestamp now has microsecond precision, and `run_name: ""` selects the default run name like `nil` (#136).

## [0.12.4] - 2026-10-12

### Fixed
- Mark explicit-ID observations as roots for legacy trace input/output (#129).
- Create parentless roots for explicit `trace_id:` values and apply root sampling (#128).

## [0.12.3] - 2026-09-15

### Changed
- Allow JSON 3.x and require Faraday 2.14.4 or newer for compatible response parsing (#123).

## [0.12.2] - 2026-09-04

### Fixed
- Forward OTLP exporter metrics to the configured metrics reporter (#117).

## [0.12.1] - 2026-09-03

### Fixed
- Emit Langfuse v4 experiment attributes for local and dataset-backed experiment observations (#118).

## [0.12.0] - 2026-08-20

### Changed
- Require Faraday 2.14.3 or newer, dropping Faraday 1.x compatibility (#115).

### Fixed
- Prevent consumers from resolving vulnerable Faraday, JSON, and concurrent-ruby versions (#115).

## [0.11.0] - 2026-08-19

> [!NOTE]
> **Contributor acknowledgment:** Thank you to [Alan Marx](https://github.com/Alan-Marx) for contributions in #98, #99, #100, and #102.

### Added
- Read current observations, metrics, and typed scores through the client API (#95).
- Create and read text and correction scores (#97, #102).
- Create scores synchronously and receive the created score ID (#102).
- Check global client readiness locally with `Langfuse.configured?` (#98).
- Send OpenTelemetry batch processor metrics to an application reporter (#99).
- Inject an OpenTelemetry span exporter into the Langfuse tracing pipeline (#100).
- Inspect referenced Mustache variables in source order (#111).
- Disable Langfuse tracing and scoring with one configuration switch (#110).

### Changed
- Export traces through direct Langfuse v4 OTLP ingestion (#103).
- Read timeout, batch, flush interval, and debug defaults from environment variables (#106).
- Bound the asynchronous score queue and split large batch payloads (#109).
- Reject invalid batch settings during client construction (#109).
- Require non-empty API keys and an absolute HTTP or HTTPS base URL (#98).
- Use a null logger when `Config#logger` is `nil` (#98).
- Use a no-op tracer for implicit observations when tracing configuration is invalid (#98).

### Fixed
- Mask third-party OpenTelemetry spans without changing spans for other exporters (#96).
- Reset SDK queues and workers after Ruby `fork` (#107).
- Flush pending spans and scores during normal process exit (#108).
- Apply the configured environment to scores without an explicit override (#105).
- Report invalid numeric, cache, and tracing settings as `ConfigurationError` (#98).
- Validate tracing batch and sampling settings before processor creation (#98).
- Reject explicit Rails cache configuration when `Rails.cache` is unavailable (#98).

### Documentation
- Organize the SDK guides by task and add data-access verification guidance (#113).

## [0.10.1] - 2026-05-05

### Changed
- Refactor prompt cache internals (#91)

## [0.10.0] - 2026-05-05

### Added
- Expose prompt cache operations on the client (#89)

### Changed
- Tighten cache event dispatch and generation safety for prompt caching (#90)

### Documentation
- Align README with sibling Langfuse SDKs (#88)

## [0.9.0] - 2026-04-28

### Added
- Expose `type`, `commit_message`, and `resolution_graph` metadata on text and chat prompt clients (#87)

### Fixed
- Preserve and compile chat prompt message placeholders in parity with Langfuse Python and JS SDKs (#86)
- Preserve raw prompt compile variables instead of HTML-escaping JSON, XML, and HTML-like values (#85)
- Suppress prompt name/version attribution on fallback prompt clients so fallback output is not reported as prompt version 0 (#84)

### Documentation
- Link to upstream Langfuse agent skills and refresh README header image (#81, #83)

## [0.8.0] - 2026-04-24

### Added
- Probabilistic trace sampling with score parity (#60)
- Dataset run lifecycle methods: `get_dataset_run`, `list_dataset_runs`, `delete_dataset_run` (#62)

### Fixed
- Tracing is now isolated-by-default with lazy setup and smart export filtering (#77)

### Documentation
- Align docs with implementation (#78)

## [0.7.0] - 2026-04-14

### Added
- Custom/deterministic trace ID support (#74)

### Fixed
- Bump faraday, json, and addressable to patch CVEs (#75)

### Documentation
- Align docs with implementation (#70, #76)

## [0.6.0] - 2026-03-06

### Added
- Tracing payload masking via `Config#mask` (#68)
- Cost details and usage details support on generations (#61)
- Client-level `environment` and `release` configuration (#52)
- Configurable parameters when creating scores (#48)

### Fixed
- Prompt cache key defaults unlabeled/unversioned fetches to production, matching JS/Python semantics (#63)
- Tags sent as native arrays instead of JSON strings on OTel span attributes (#66)
- Enforce 200-character tag length limit on traces (#67)
- Score API parity between `Langfuse.create_score` and `Client#create_score` (#49)
- Corrected misleading YARD docstrings for SWR cache config

## [0.5.0] - 2026-02-09

### Added
- Trace listing and retrieval endpoints (`list_traces`, `get_trace`) (#47)

### Documentation
- Improved documentation readability and formatting (#46)

## [0.4.0] - 2026-02-08

### Added
- Dataset and dataset item management support (#40)
- Experiment runner for evaluating datasets (#41)
- Project-scoped URL generation for traces, observations, datasets, and experiments (#43)

### Changed
- Extracted duplicated Faraday rescue pattern in API client (#44)

### Documentation
- YARD documentation for all public methods (#42)
- Dataset and experiment usage guides (#45)

## [0.3.0] - 2026-01-23

### Added
- Stale-while-revalidate (SWR) cache strategy for improved performance (#35)

### Fixed
- OpenTelemetry Baggage API method signatures for context propagation (#39)

### Changed
- Relaxed Faraday version constraint for better compatibility with older projects (#37)

## [0.2.0] - 2025-12-19

### Added
- Prompt creation and update methods (`create_prompt`, `update_prompt`) (#36)

## [0.1.0] - 2025-12-01

### Added
- Observe API with context propagation and scoring (#31)
- W3C TraceContext propagator for distributed tracing (#1)
- Ruby 3.4 support (#3)
- OpenTelemetry-based tracing with OTLP export
- Distributed caching with Rails.cache backend and stampede protection
- Prompt management (text and chat) with Mustache templating
- In-memory caching with TTL and bounded expiration-ordered eviction
- Fallback prompt support
- Global configuration pattern with `Langfuse.configure`

### Changed
- Migrated from legacy ingestion API to OTLP endpoint
- Removed `tracing_enabled` configuration flag (#2)

[Unreleased]: https://github.com/simplepractice/langfuse-rb/compare/v0.12.4...HEAD
[0.12.4]: https://github.com/simplepractice/langfuse-rb/compare/v0.12.3...v0.12.4
[0.12.3]: https://github.com/simplepractice/langfuse-rb/compare/v0.12.2...v0.12.3
[0.12.2]: https://github.com/simplepractice/langfuse-rb/compare/v0.12.1...v0.12.2
[0.12.1]: https://github.com/simplepractice/langfuse-rb/compare/v0.12.0...v0.12.1
[0.12.0]: https://github.com/simplepractice/langfuse-rb/compare/v0.11.0...v0.12.0
[0.11.0]: https://github.com/simplepractice/langfuse-rb/compare/v0.10.1...v0.11.0
[0.10.1]: https://github.com/simplepractice/langfuse-rb/compare/v0.10.0...v0.10.1
[0.10.0]: https://github.com/simplepractice/langfuse-rb/compare/v0.9.0...v0.10.0
[0.9.0]: https://github.com/simplepractice/langfuse-rb/compare/v0.8.0...v0.9.0
[0.8.0]: https://github.com/simplepractice/langfuse-rb/compare/v0.7.0...v0.8.0
[0.7.0]: https://github.com/simplepractice/langfuse-rb/compare/v0.6.0...v0.7.0
[0.6.0]: https://github.com/simplepractice/langfuse-rb/compare/v0.5.0...v0.6.0
[0.5.0]: https://github.com/simplepractice/langfuse-rb/compare/v0.4.0...v0.5.0
[0.4.0]: https://github.com/simplepractice/langfuse-rb/compare/v0.3.0...v0.4.0
[0.3.0]: https://github.com/simplepractice/langfuse-rb/compare/v0.2.0...v0.3.0
[0.2.0]: https://github.com/simplepractice/langfuse-rb/compare/v0.1.0...v0.2.0
[0.1.0]: https://github.com/simplepractice/langfuse-rb/releases/tag/v0.1.0
