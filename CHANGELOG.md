# Changelog

All notable changes to `soot_segments` are documented here. The format
follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and
the project adheres to semantic versioning.

## [Unreleased]

### Added
- `mix soot_segments.migrate` (`SootSegments.ClickHouse.Migrator`):
  registers the application's segments and applies them to ClickHouse
  over the configured connection. No arguments needed; it creates what
  is missing, follows `:active` / `:paused` / `:retired`, reports
  `up to date` when run again, prints the SQL with `--dry-run`, and
  says what to do when the source table is missing or ClickHouse does
  not answer.
- A view created by `migrate` is backfilled with the rows that were in
  the source before it, bounded by the source table's parts (the
  highest block number before the view) instead of by `ts`, so the
  segment's totals equal the source's. The task reports whether that
  was exact; `--no-backfill` skips it. Tested against ClickHouse with
  rows from before and after the view, late uploads of old samples and
  concurrent inserts.
- `config :soot_segments, segments: [...]` (`SootSegments.segments/0`)
  lists the application's segment modules; the tasks use it when no
  `--segment` is given and point out segment modules missing from it.
  `mix soot_segments.install` writes the empty list.
- `mix soot_segments.backfill` applies a `ts`-window backfill (for the
  gap a pause leaves).
- `SootSegments.Registry.preview/1`: what registering a module would
  result in, without writing.
- `{:ch, "~> 0.9"}` as an optional dependency, used by the tasks that
  apply SQL. `config :soot_segments, clickhouse: [...]` configures the
  connection; without it `soot_telemetry`'s is used.

### Changed
- Target tables are created with
  `SETTINGS non_replicated_deduplication_window = 10000`, so that a
  batch `soot_telemetry` inserts twice is rolled up once (it inserts
  with `deduplicate_blocks_in_dependent_materialized_views = 1`; on a
  plain `MergeTree` source ClickHouse otherwise pushes the dropped
  duplicate through the view). `mix soot_segments.migrate` adds the
  setting to existing target tables.
- `mix soot_segments.gen_migrations` and `gen_backfill` no longer
  require `--out` (default `priv/clickhouse/segments.sql` /
  `priv/clickhouse/backfill_<segment>.sql`) or `--segment` (default:
  the configured segments / the one configured segment), and their
  documentation points at `mix soot_segments.migrate`.
  `gen_backfill`'s documentation no longer claims that its default
  `--until` cannot double count: with batched uploads it can.

### Changed
- `mix soot_segments.install` registers only the generated
  `<App>.SootSegmentsResources` domain in `:ash_domains`, like the
  other soot installers. It used to add the library's
  `SootSegments.Domain` as well; a re-run removes that entry from an
  existing install.
- The tests tagged `:clickhouse` run only when
  `SOOT_SEGMENTS_TEST_CLICKHOUSE_URL` is set. The default used to be
  `http://localhost:8123`, so a plain `mix test` created databases in
  whatever ClickHouse was listening there.
- `SegmentRow.status` now means something. `pause` (from `:active`),
  `resume` (from `:paused`) and `retire` (from `:active` / `:paused`,
  final) refuse any other transition. `mix soot_segments.gen_migrations`
  renders the statements for the stored status: table and view for
  `:active`, table plus `DROP VIEW IF EXISTS` for `:paused`, `DROP VIEW
  IF EXISTS` for the view of every version for `:retired` (tables are
  kept). `SootSegments.Query.sql/2` and `cinder/2` raise for a retired
  segment unless `target:` is given; `cinder/2` has a `:status` key and
  `Query.status/1` is new. `Registry.register/1` returns
  `{:error, :segment_retired}` for a retired segment and
  `mix soot_segments.gen_backfill` refuses it. Covered against a real
  ClickHouse server.

### Fixed
- `mix soot_segments.install` left the project without a migration for
  `segment_rows` / `segment_versions` unless `mix ash.codegen` was run
  by hand, and composed after another installer it left two migrations
  named `initialize`, which do not run. It now queues one
  `mix ash.codegen install_soot_segments` when (and only when) it
  generated resources, drops the `initialize` that
  `ash_postgres.install` queues, and picks `install_soot_segments_2`,
  `_3`, ... when a migration with the name exists already. Run directly
  in a project without `:ash_postgres` it adds and fetches the
  dependency instead of warning.
- `mix igniter.install soot_segments` in a project without
  `:ash_postgres` generated AshPostgres resources with no Repo and no
  dependency: the installer now declares `installs:` so Igniter fetches
  `ash_postgres` and runs its installer first. The `:simple_sat` dependency the installer adds is
  fetched, so the next mix task does not stop at "run mix deps.get".

### Added
- Segments are checked against their `soot_telemetry` source stream
  (`SootSegments.Segment.SourceCheck`): at compile time when
  `source_stream` is the stream module, at registration when it is a
  name that a stream in `config :soot_telemetry, streams:` declares.
  `SootSegments.Segment.Info.source_stream_module/1`,
  `SootSegments.ClickHouse.DDL.drop_mv/2`.
- `test/integration/generated_app.sh` and a CI job: the installer run in
  a new Mix project against Postgres.

### Fixed
- The generated SQL had never been run against ClickHouse and did not
  work. It is now exercised by tests against a real server (tagged
  `:clickhouse`, run in CI against a service container):
  - `CREATE MATERIALIZED VIEW` was rejected for any metric over a column
    that is not a non-nullable `Float64` (so for every optional and
    every `Float32` / integer telemetry column), because the state
    column type did not match. Metric columns are now cast with
    `toNullable(toFloat64(col))` and state columns are declared over
    `Nullable(Float64)`.
  - `SootSegments.Query.sql/2` compared `bucket` with an ISO 8601 string
    (`'…T…Z'`), which ClickHouse cannot convert. The window is rendered
    as `toDateTime('…', 'UTC')`; the backfill floor as
    `toDateTime64('…', 6, 'UTC')`.
  - A `NULL` in a dimension column made ClickHouse reject the insert
    into the *source* table. Dimensions are now stored as
    `ifNull(toString(col), '')`.
  - `filter` values containing a backslash produced a broken or
    injectable string literal. Backslashes and quotes are
    backslash-escaped.
  - `bucket` is `DateTime('UTC')` and buckets are cut with
    `toStartOf…(ts, 'UTC')` instead of depending on the server time
    zone.
- A backfill had no upper bound, so rows the materialized view had
  already aggregated were counted twice. `DDL.backfill_sql/3` takes
  `until:`, and `mix soot_segments.gen_backfill` always sets one
  (`--until`, default: the version's `date_floor`).
- `SootSegments.Registry.register/1` left `SegmentRow.source_stream` and
  `granularity` at their first values when a definition changed them.
- `SootSegments.Registry.register/1` did not recover when a `SegmentRow` create lost
  a race, and treated every lookup error as "not found". A lost create
  (version or segment) is now retried from its lookup. The default ETS
  resources have no unique indexes, so this only holds on a data layer
  that enforces the identities (Postgres).
- `mix soot_segments.gen_backfill` crashed with a `MatchError` on a
  malformed `--from` and a `KeyError` on a missing `--out` /
  `--segment`; both mix tasks now raise a `Mix.Error` naming the option,
  and refuse a module that is not a segment.

- On Postgres, reading a `SegmentRow` or `SegmentVersion` raised
  (`cannot load "…" as type Ash.Type.Atom`) whenever the atom for its
  `name` / `segment_name` / `source_stream` did not exist yet in the VM,
  e.g. listing segments before their modules were loaded, or after one
  was deleted. Those attributes now load with `String.to_atom/1`;
  `granularity` is constrained to the four known values.
- A project set up with `mix soot_segments.install` alone got no
  migration for the generated resources (`mix ash.codegen` reported no
  changes, because no configured domain listed them) and no SAT solver
  (every call on them raised "No SAT solver available"). The installer
  now generates a `<App>.SootSegmentsResources` domain listing the two
  modules, adds it to `:ash_domains`, and adds `:simple_sat` unless a
  SAT solver is already a dependency. Checked end to end against
  Postgres: install, codegen, migrate, register across runs, concurrent
  registration.

### Added
- Compile-time validation of segment declarations
  (`SootSegments.Segment.Transformers.ValidateDefinition`): at least one
  metric; `column` required for every aggregation but `:count` (which
  takes none); `q` required and strictly between 0 and 1 for
  `:quantile`, rejected elsewhere; `retention` a single `days:` /
  `months:` / `years:` pair; scalar non-nil `filter` values; plain
  identifiers; no duplicate or colliding names. Before, these surfaced
  as a `FunctionClauseError` at render time, as invalid SQL, or (an
  unsupported `retention`) as a silently missing TTL.
- `SootSegments.DefaultPolicies`, a `Spark.Dsl.Fragment` holding the
  default policies. The library resources and the modules
  `mix soot_segments.install` generates use it instead of each carrying
  a copy of the `policies` block.
- `--source-table` on both mix tasks and `--until` on `gen_backfill`.
- `SootSegments.Query.sql/2` and `cinder/2` raise `ArgumentError` for a
  `:dims` / `:metrics` entry the segment does not declare (it used to be
  dropped silently).
- `.formatter.exs` exports `locals_without_parens` for the segment DSL,
  so the `import_deps: [:soot_segments]` the installer adds has an
  effect.
- `mix soot_segments.install` sets `config :ash,
  default_string_length_count: :codepoints` in the host application when
  it is unset (Ash 3.39 needs it to compile resources), and generates
  AshPostgres-backed `SegmentRow` / `SegmentVersion` modules registered
  under `config :soot_segments`.
- `SegmentVersion :promote` action, used by the registry when a
  deprecated definition is registered again.

### Changed
- Targets Elixir 1.20 / OTP 29 (`elixir: "~> 1.18"`). Dependency lines
  raised to ash `~> 3.39`, spark `~> 2.7`, igniter `~> 0.9`.
- `ash_pki`, `soot_core` and `plug` are no longer dependencies; nothing
  in the library used them. `soot_telemetry` is a test-only dependency:
  the integration tests build their source tables with its DDL
  generator. An application that uses both lists both.
- The copied `priv/credo/checks/no_authorize_false.ex` is gone; the repo
  uses `AshPki.Credo.NoAuthorizeFalse`, which ships with `ash_pki` (now
  a dev/test dependency for that purpose only).
- The segment `filter` / `raw_where` is applied in a subquery over the
  source table, so a predicate on a column that is also a dimension sees
  the source value.
- `DDL.create_mv/4` lost its unused fifth argument; the undocumented
  `:default_target` option of `DDL.create_view/2` is gone (`:target`
  does the job).
- `SootSegments.Query.sql/2` reads the current target from the
  registered `SegmentRow` and raises `ArgumentError` for an unregistered
  segment unless `target:` is given.
- The mix tasks register their segments and render SQL for the current
  version's table.
- `SQL.merge_expr/2` is now `merge_expr/1`; `SQL.quote_value(nil)`
  raises.

### Removed
- `mix soot_segments.install --example` / `-e`. The flag did nothing.
  `mix soot.install` may still pass `--example` through; it is ignored.
- `Dimension :as`, `SegmentRow.module` and the empty
  `SootSegments.Application`: declared, never used.

## [0.1.0] - 2026-04-26

### Added
- Initial Phase 5 release: `SootSegments.Segment` Spark DSL,
  `SegmentRow`/`SegmentVersion` Ash resources, fingerprinting,
  registry with idempotent versioning and `date_floor`,
  `AggregatingMergeTree` MV/backfill DDL compiler with `<Fn>State` /
  `<Fn>Merge` semantics, query helpers (incl. cinder shape), and the
  `mix soot_segments.gen_migrations` + `mix soot_segments.gen_backfill`
  tasks. Backfill is explicit-only.
