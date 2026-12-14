# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [1.1.1] - 2026-12-14

The context fetch asks for, and decodes, a compressed response. No public function, option or error changes.

### Changed

- **The context fetch asks for a compressed response.** The context GET (`SDK.create_context/3`, `SDK.create_context_async/3`, `Context.refresh/1`) sent no `Accept-Encoding`, so the collector always sent the context uncompressed, unlike the Java and JavaScript SDKs. It now sends `Accept-Encoding: gzip` and decodes a gzip (or `x-gzip`) response, every member of it, as `:zlib.gunzip/1` does. With the optional `brotli` package installed it sends `br, gzip` and also decodes `br`. A response without `Content-Encoding`, or with `identity`, is used as before; so is a response with a coding the SDK does not decode (`br` without the `brotli` package, for example). A gzip or br body that cannot be decoded, or that has bytes after its end, fails the fetch with the existing `"Invalid JSON response"` error, and a refresh keeps the current context. A decoded body is limited to 512 MiB, checked as it is decoded. Affects everyone fetching context data through the SDK: the context now comes compressed when the collector supports it. Contexts created from data you fetch yourself (`SDK.create_context_with/4`, `Context.refresh/2`) and publishing are unchanged.

### Added

- **Optional `brotli` dependency** (`{:brotli, "~> 0.3.4"}`, [erl-brotli](https://github.com/yjh0502/erl-brotli), BSD-3-Clause, no dependencies of its own). OTP has no Brotli decoder, so `br` is requested only when your application includes it; it is a NIF compiled from C at `mix deps.compile`. Without it, `br` is not requested and nothing else changes. 0.3.4 is the minimum: earlier versions have an out-of-bounds write in the bundled decoder (EEF-CVE-2026-111497), and 0.3.2 also cuts a body that decodes to more than 4 MiB short. An application that already locks `brotli` below 0.3.4 should update it (`mix deps.update brotli`).

### Tests

- The vendored cross-SDK scenarios now include the Shared Variable Key group (340-368), which the 1.0.0 shared-key rule (#7) passes unchanged.

## [1.1.0] - 2026-12-02

Adds switchback experiments. Every 1.0.0 public API and behavior is kept: experiments that are not switchbacks are assigned, exposed and published exactly as in 1.0.0.

### Added

- **Switchback experiments** (`randomizationType: "switchback"`), served by the collector's R33 cluster rules as in the Java SDK (1.10.0) and the JavaScript SDK (1.14.1). See [Switchback Experiments](README.md#switchback-experiments).
  - The cluster value is read from the context attributes at each linked unit type's path (`switchbackClusters`, in the order the collector sends it). The first linked unit whose attribute holds a value serves the experiment, and its exposure is published under that unit.
  - A cluster value is a non-empty string or an integer, keyed by its decimal text (`42` and `"42"` are the same cluster). Floats (`3.0` included, which Jason decodes as a float), booleans, maps, lists, `nil` and `""` are not cluster values.
  - The variant follows the experiment's balanced schedule for the current period. One exposure is published per experiment and period, stamped with the time that selected the period. A later read in the period publishes again only if the assignment changed (an override, an assignment rule, an audience or a refresh).
  - No cluster value, conflicting values or a value outside `switchbackClusterValues` give variant 0 and no exposure. Before the schedule starts the unit gets variant 0 and nothing is published. Overrides, assignment rules, strict audiences, the full-on variant and custom assignments apply as for other experiments. Holdouts never apply to a switchback.
  - A variable key a switchback sets follows the 1.0.0 shared-key rule, with each switchback candidate served for the current period.
- `ABSmartly.Types.ExperimentData` has new fields, all `nil` by default: `randomization_type` (the `randomizationType` the collector sent, such as `"switchback"` or `"unit"`), `switchback_clusters`, `switchback_cluster_values`, `switchback_start_at`, `switchback_period_ms`, `switchback_carryover_duration_ms`, `switchback_burn_in_duration_ms`, `switchback_burn_out_duration_ms`, `switchback_design_type` and `switchback_estimand`. The `switchback_*` fields are read only for a switchback experiment. A switchback field of an unexpected type never fails the context. A malformed `switchbackClusters`, `switchbackClusterValues`, `switchbackStartAt` or `switchbackPeriodMs` (kept as sent, or read as `nil`) makes only that switchback unservable (variant 0, no exposure). A malformed `switchbackDesignType`, `switchbackEstimand` or burn-in, burn-out or carryover duration is read as `nil` and does not stop it being served. A `randomizationType` that is not a string makes the experiment a unit experiment, which, as in 1.0.0, needs a `unitType`.
- `ABSmartly.Switchback.Json.decode/1` decodes context JSON with each `switchbackClusters` kept in order. `SDK.create_context/3`, `SDK.create_context_async/3` and `Context.refresh/1` already use it; use it for context data you fetch yourself (`SDK.create_context_with/4`, `Context.refresh/2`). A switchback whose `switchbackClusters` is a plain map with more than one entry has no order and is not served.

- `ABSmartly.Switchback.Json.normalize/1` converts ordered decoded context data back to plain maps while preserving each experiment’s ordered `switchbackClusters`. `decode/1` uses it internally; use `decode/1` for JSON text.

- **`application_version` client option.** `SDK.new/1` takes `:application_version` (also `ABSmartly.Types.SDKConfig.application_version`, default `nil`), sent as `X-Application-Version` (see Fixed). New public functions carry it: `ABSmartly.HTTP.Client.application_version_header/1`, `fetch_context/7`, `publish_events/8` and `ABSmartly.DefaultContextPublisher.publish/8`. A custom publisher may implement `publish/8` to receive it; `publish/6` and `publish/7` publishers are called as before.

### Changed

- **Switchback experiments are no longer served as unit experiments.** 1.0.0 gave a switchback experiment a sticky variant for its `unitType`, and a switchback without a `unitType` failed the whole context (`Missing required experiment fields`), so every experiment served control. Units in running switchback experiments now get the scheduled variant of their cluster, change variant each period and get one exposure per period. Experiments that are not switchbacks are unchanged.
- The SDK decodes context responses with `ABSmartly.Switchback.Json.decode/1`, which returns the same maps as `Jason.decode/1` except that each `switchbackClusters` object is a `Jason.OrderedObject`.

### Security

- `mix.lock` moves `idna` 7.1.0 → 8.0.0 (EEF-CVE-2026-117678, CPU exhaustion on long punycode labels) and `ssl_verify_fun` 1.1.7 → 1.1.9 (EEF-CVE-2026-117666, wildcard certificates matching across a label boundary). `idna` 8 needs `hackney` 4.11, so the lock also moves `hackney` 4.9.1 → 4.11.1 and its `quic`, `h2` and `webtransport` dependencies. `mix.exs` requirements are unchanged (`httpoison ~> 3.0` already allows them); applications resolve their own lock and should update these packages too.

### Fixed

- **Supported Erlang/OTP is 27+, not 25+.** The 1.0.0 README and changelog said OTP 25+, but the HTTP client `hackney` 4.x depends on `quic`, which requires OTP 27. The repository's own lock does raise the floor: 1.0.0 locked `quic` 2.1.3 (OTP 26+, which 1.0.0's CI ran on), and this release locks `quic` 2.7.0 (OTP 27+). For applications, which resolve their own dependencies, nothing changes: a fresh install of 1.0.0 already resolves `hackney` 4.12 / `quic` 3.3, which does not compile on OTP 25 or 26. CI and the publish workflow now run on Elixir 1.17 / OTP 27.
- **`X-Application-Version` was always `0`.** There was no way to set it. A new `application_version` option of `SDK.new/1` (also `ABSmartly.Types.SDKConfig.application_version`) is sent as `X-Application-Version` on context fetches, refreshes and publishes when it is a whole number of 1 to 18 digits (an integer, or a string of ASCII digits), as in the Java and JavaScript SDKs; anything else, such as `"1.2.3"`, is sent as `0`. Affects anyone who wants the collector to record their application version: every 1.0.0 request reported version 0. See Added for the option and the custom-publisher arity.
- **An experiment without a unit type was assigned on `session_id`.** When an experiment had no `unitType`, the SDK randomized it (and its split rules) on the `session_id` unit and published its exposure with `unit: "session_id"`. As in the JavaScript SDK, such an experiment now has no unit: it is not randomized (it gets its full-on variant, normally control), and its exposure is published with `unit: null`. Affects only contexts built from data where an experiment has `unitType: null` (the collector always sends one, and `ExperimentData.from_map/1` rejects a unit experiment without it), so it reaches you only through `ExperimentData` structs you build yourself.
- **A failed `Context.refresh/1` was silent.** When the fetch failed, or returned context data that could not be installed, `refresh/1` returned `{:error, reason}` but emitted no event, so an event handler (and logs) never saw refresh failures. As in the JavaScript and Java SDKs, it now logs the error and emits an `:error` event with the reason; the context keeps its current data and is not marked failed. `refresh/2` with data you pass in still only returns the error. Affects anyone relying on the event handler to observe refresh failures.
- **SDK logs no longer copy collector data or event data.** Several diagnostics printed raw values, so configuration from a rejected or malformed context response, attribute values or event data could reach your logs. Affects anyone whose logs should not hold experiment configuration or user data. The values were printed by:
  - a failed refresh (new in this release);
  - an event handler that raised, threw or exited: its stack frames carried the handler's arguments;
  - unparseable variant configs, audiences, JSON custom fields and `assignmentRules`, and filters of the wrong type;
  - audience and rule expressions: an unknown operator, and an invalid, over-long or timed-out `match` pattern (which printed the pattern and the attribute value);
  - a failed publish's reason, and events that could not be encoded;
  - the context's OTP crash report and `:sys.get_status/1`, which printed its whole state, the crashing call's arguments and the crash reason, and the terminate log, which printed the crash reason. `format_status/1` now reduces those three fields to a state summary, the call's name and the exception module (or the kind of exit), and the terminate log does the same. Fields OTP adds itself are not summarized: the crash report's stack trace can still show a frame's arguments, as can `:sys` debug history if you enable it.

  Each diagnostic now names what failed, and where useful the experiment, field, decode position or value type, but never the value. The `:error` event and the returned error still carry the full reason. To see a handler's own failure details, handle them inside the handler: `rescue` for exceptions, `catch` for throws and exits.

### Notes

- **`contains` is identical to `in` (no behaviour change).** In audiences and assignment-rule conditions, both take `[haystack, needle]` in that order and give the same result for list, string, map and null haystacks, as checked against the JavaScript SDK's `in`. 1.0.0 already behaved this way; 1.1.0 only adds tests that run every `in` case through `contains`.
- **Caller constraint:** set a unit's cluster attributes before the first read of a switchback in a period. Changing a cluster attribute within a period is not supported: the cluster value read first is kept for the whole period and the new value applies from the next one. Assignment rules and audiences are still re-checked after `set_attribute/3`.
- **Performance** (measured against 1.0.0 with 50 experiments that are not switchbacks, Elixir 1.18/OTP 27): treatment and variable reads, first assignments and exposures do the same work as in 1.0.0 (equal reductions within 1%, equal time within noise), and a peek never reads the clock. Decoding a context response is within 2% of `Jason.decode/1`. Installing context data walks the experiments once more to find switchbacks: per install, `ExperimentData.from_map/1` does about 2% more work, `set_data/2` about 2% and a refresh about 4–6%, whether or not the collector sends `randomizationType: "unit"`. Measurements are in the release PR (#6).

## [1.0.0] - 2026-11-27

First release of the ABsmartly Elixir SDK. Requires Elixir 1.17+ and Erlang/OTP 25+.

### Added

- **SDK and context.** `ABSmartly` client configuration and an `ABSmartly.Context` GenServer, created synchronously, asynchronously or from pre-fetched context data. The context supports `treatment/2` and `peek/2`, `variable_value/3` and `peek_variable_value/3`, `variable_keys/1`, units and attributes, overrides and custom assignments, goal tracking, publishing, refresh and finalize. It has a custom event handler, and the HTTP client retries failed requests. The README has Phoenix, LiveView and Plug integration examples. (#1)
- **`application` and `environment` audience attributes.** Audience filters are always evaluated with `application` and `environment` set to the names configured in the SDK, so Web Console conditions on either attribute match. An attribute you set with the same name overrides them. They are not published (the collector adds them server-side), and `get_attributes/1` does not return them. `app_version` is never injected. (#2)
- **Assignment rules.** `assign` and `split` rules from an experiment's `assignmentRules` are applied. A matching rule takes precedence over everything except an override. An `assignmentRules` value that is not valid JSON is ignored for that experiment only. Published exposures carry `ruleOverride`: `true` when a rule chose the variant, `false` otherwise. (#3, #4)
- **Semver operators.** `semver_eq`, `semver_gt`, `semver_gte`, `semver_lt` and `semver_lte` work in audience filters and rule conditions. (#3)
- **Versioned `X-Agent`.** Every request sends `X-Agent: absmartly-elixir-sdk/<version>`, and `ABSmartly.HTTP.Client.agent/0` returns that value. (#3)
- **Holdouts.** Holdouts work as in the JavaScript SDK. `ContextData` has a `holdouts` field, `ExperimentData` has `holdout_ids` and `holdout_type`, and there is a new `HoldoutData` struct. Units in a holdout's held-out arm get variant 0 with no exposure of their own for the experiments it covers, unless an override or a matching assignment rule takes precedence. Each covering holdout publishes its own exposure. Two-arm and three-arm holdouts are supported. Payloads without holdouts are unaffected. (#5)
- **Shared variable keys pick one winner.** When several experiments define the same variable key, the SDK follows the Java SDK:
  - The candidates are the experiments with a variant that defines the key, ordered by experiment id. Ids are compared as Java reads them into an `int`.
  - The winner is the first candidate the unit is assigned to, overridden into or given a variant by an assignment rule. If none qualifies, the first held-out candidate supplies its control value; otherwise the caller's default is returned.
  - Only the winner is exposed. A winner whose variant lacks the key returns the default and does not fall through to a later experiment. Holdout exposures are queued before the winner's own.
  - A candidate passed over because its unit was missing, and never exposed, is assigned again once that unit is set (`set_unit/3`, `set_units/2`).
  - `variable_keys/1` lists each key's experiments in id order. (#7)

[1.1.1]: https://github.com/absmartly/elixir-sdk/compare/v1.1.0...v1.1.1
[1.1.0]: https://github.com/absmartly/elixir-sdk/compare/v1.0.0...v1.1.0
[1.0.0]: https://github.com/absmartly/elixir-sdk/releases/tag/v1.0.0
