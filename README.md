# `soot_segments`

Segments are rollups over telemetry streams: a Spark DSL declares one, a
compiler turns it into a ClickHouse `AggregatingMergeTree` table plus a
materialized view, a registry versions the definition, and helpers
render the backfill and query SQL.

Segments roll up [`soot_telemetry`](https://github.com/soot-iot/soot_telemetry)
streams. The library does not depend on `soot_telemetry`, `soot_core`,
`ash_pki` or a ClickHouse client: it needs the stream's name and stops
at producing SQL. When the application does have `soot_telemetry`,
segments are checked against the stream's declared fields (see
"Checking against the source stream"). (`soot_telemetry` is a dev/test
dependency here, for that check and the ClickHouse tests; `ash_pki` a
dev/test one, for the credo check the soot-iot repos share.)
Targets Elixir 1.20 / OTP 29 (`~> 1.18` in `mix.exs`).

## DSL

```elixir
defmodule MyApp.Segments.VibrationP95 do
  use SootSegments.Segment.Definition

  segment do
    name :vibration_p95
    source_stream :vibration
    granularity :hour
    retention months: 24

    filter [tenant_id: "5f0c8a3e-2f4b-4c57-9d0e-6a1b2c3d4e5f"]

    dimensions do
      dimension :tenant_id
      dimension :device_id
    end

    metrics do
      metric :axis_x_p95, :quantile, column: :axis_x, q: 0.95
      metric :axis_x_avg, :avg, column: :axis_x
      metric :samples, :count
    end
  end
end
```

`granularity` is `:minute`, `:five_minute`, `:hour` (default) or
`:day`, mapped to `toStartOfMinute` / `toStartOfFiveMinute` /
`toStartOfHour` / `toStartOfDay` over the source table's `ts` column,
always cut in UTC.

`filter` is a keyword list of equality predicates. For anything else use
`raw_where "..."`; its contents are inserted verbatim, so whoever writes
the segment is responsible for it. Both are evaluated against the source
table's columns.

`retention` is a single `days:` / `months:` / `years:` pair and becomes a
TTL on the target table. `target "name"` replaces the default
`segment_<name>` prefix of the target table.

A declaration that cannot be rendered to valid SQL is rejected at
compile time: no metric at all, `:count` with a `column` or any other
aggregation without one, `:quantile` without a `q` strictly between 0
and 1 (or `q` on another aggregation), a `retention` of any other shape,
a `nil` or non-scalar `filter` value, a name that is not a plain
identifier (`[A-Za-z_][A-Za-z0-9_]*`; names go into the SQL unquoted), a
duplicated dimension or metric name, or a dimension or metric named
`bucket`.

### Checking against the source stream

`source_stream` is the stream's name, or the `soot_telemetry` stream
module when the application has that library:

```elixir
source_stream MyApp.Telemetry.Vibration
```

With the module, the segment is checked against the stream's declared
fields when it compiles (a compile error lists every mismatch), and
`SootSegments.Segment.Info.source_stream/1` still returns the stream's
name. With only a name, the same check runs in
`SootSegments.Registry.register/1` (and so in the mix tasks) against the
stream of that name in `config :soot_telemetry, streams: [...]`, and a
mismatch is `{:error, {:source_mismatch, stream, messages}}`. A name no
configured stream declares is not checked.

Checked: the stream has a timestamp `ts`; every dimension is a declared
field; every metric column is a declared integer or float field; every
`filter` key is a declared field and its value fits the field's type.
`raw_where` is not checked. `soot_telemetry` is not a dependency of this
library; without it nothing is checked.

In `soot_telemetry` streams, `tenant_id` and `device_id` hold the
`soot_core` tenant and device UUIDs, so that is what a filter on them
compares with and what those dimensions return.

`.formatter.exs` exports the DSL's `locals_without_parens`; add
`import_deps: [:soot_segments]` (the installer does) to format segment
modules without parentheses.

## What gets generated

For each segment version there is a target table and a materialized
view that feeds it:

```sql
CREATE TABLE IF NOT EXISTS segment_vibration_p95_v1 (
    bucket DateTime('UTC'),
    tenant_id LowCardinality(String),
    device_id LowCardinality(String),
    axis_x_p95_state AggregateFunction(quantileTDigest(0.95), Nullable(Float64)),
    axis_x_avg_state AggregateFunction(avg, Nullable(Float64)),
    samples_state AggregateFunction(count)
)
ENGINE = AggregatingMergeTree
ORDER BY (bucket, tenant_id, device_id)
TTL bucket + INTERVAL 24 MONTH;

CREATE MATERIALIZED VIEW IF NOT EXISTS segment_vibration_p95_v1_mv
TO segment_vibration_p95_v1
AS SELECT
    toStartOfHour(ts, 'UTC') AS bucket,
    ifNull(toString(tenant_id), '') AS tenant_id,
    ifNull(toString(device_id), '') AS device_id,
    quantileTDigestState(0.95)(toNullable(toFloat64(axis_x))) AS axis_x_p95_state,
    avgState(toNullable(toFloat64(axis_x))) AS axis_x_avg_state,
    countState() AS samples_state
FROM (SELECT * FROM telemetry_vibration WHERE tenant_id = '5f0c8a3e-2f4b-4c57-9d0e-6a1b2c3d4e5f')
GROUP BY bucket, tenant_id, device_id;
```

* The source table defaults to `telemetry_<source_stream>`, the name
  `soot_telemetry` gives a stream's table, and must have a `ts` column.
  Override it with `source_table:` / `--source-table`.
* Dimensions are stored as strings; a `NULL` dimension becomes `''`.
  (A `NULL` reaching the non-nullable sorting key would make ClickHouse
  reject the insert into the *source* table.)
* Metric columns are cast to `Nullable(Float64)` before aggregation, so
  the same layout works for `Float32`, integer and optional columns.
  `NULL` readings are skipped; a bucket with no non-`NULL` reading reads
  back as `NULL`.

| aggregation | on insert                    | on read                              | result  |
|-------------|------------------------------|--------------------------------------|---------|
| `:count`    | `countState()`               | `countMerge(<m>_state)`              | integer |
| `:sum`      | `sumState(…)`                | `sumMerge(<m>_state)`                | float   |
| `:avg`      | `avgState(…)`                | `avgMerge(<m>_state)`                | float   |
| `:min`      | `minState(…)`                | `minMerge(<m>_state)`                | float   |
| `:max`      | `maxState(…)`                | `maxMerge(<m>_state)`                | float   |
| `:quantile` | `quantileTDigestState(q)(…)` | `quantileTDigestMerge(q)(<m>_state)` | float (approximate) |

`SootSegments.ClickHouse.DDL.create_view/2` renders both statements
(`create_table/3` and `create_mv/4` render one each). It is pure: the
target defaults to `<prefix>_v1`; pass `target:` to render another
version, as the mix tasks do.

## Versioning

`SootSegments.Registry.register/1` records a segment module in two Ash
resources:

- `SootSegments.SegmentRow` — one per segment name. Holds the source
  stream, granularity, `current_version_id` and `target` (the current
  version's table).
- `SootSegments.SegmentVersion` — one per definition fingerprint, with a
  running `version` number, `materialized_target`
  (`<prefix>_v<version>`), and `date_floor` (when it was first
  registered).

Registering an unchanged module is a no-op. A changed definition gets a
new `:current` version and the previous one becomes `:deprecated`;
registering a definition whose version is `:deprecated` promotes it back
instead (rollback); a `:retired` version is refused. The registry only
writes these rows. It never touches ClickHouse: tables and views of old
versions stay, and keep collecting, until an operator drops them.

Nothing calls `register/1` for you except the two mix tasks below; call
`SootSegments.Registry.register_all/1` at start-up if you use
`SootSegments.Query` without a `target:`.

### Pausing and retiring

`SegmentRow.status` is `:active`, `:paused` or `:retired`, changed with
the `pause`, `resume` and `retire` actions (admin or registry actor).
The actions write the row; `mix soot_segments.gen_migrations` renders
the ClickHouse statements that match the stored status, and you apply
them like any other migration.

| Status | ClickHouse after the migration | `SootSegments.Query` | `Registry.register/1` |
| --- | --- | --- | --- |
| `:active` | table and view of the current version exist | returns SQL | registers |
| `:paused` | current version's view dropped (`DROP VIEW IF EXISTS`), table kept | returns SQL; `Query.status/1` and `cinder/2` report `:paused` | registers, stays paused |
| `:retired` | views of every version dropped, tables kept | raises unless `target:` is given | `{:error, :segment_retired}` |

`resume` only applies to a paused segment and re-creates the view.
Rows inserted into the source while the view was gone are not rolled
up; `mix soot_segments.gen_backfill --from … --until …` around the pause
fills the gap. `:retired` is final: to reuse the name, destroy the row
and its versions.

### Resources and policies

The two resources ship as ETS-backed defaults, which are empty after
every restart. A deployment declares its own modules with the
`SootSegments.Resource.SegmentRow` / `SootSegments.Resource.SegmentVersion`
extensions and points the library at them:

```elixir
config :soot_segments,
  segment_row: MyApp.SegmentRow,
  segment_version: MyApp.SegmentVersion
```

`mix igniter.install soot_segments` does that (for the unreleased
package: `mix igniter.install soot_segments@github:soot-iot/soot_segments`).
`mix soot_segments.install`, run directly in a project that has the
dependency, does the same. It fetches `:ash_postgres` and composes
`ash_postgres.install`; generates the two
AshPostgres-backed modules and registers them under
`config :soot_segments`; generates `<App>.SootSegmentsResources`, a
domain that only lists them (`mix ash.codegen` writes migrations for
resources a configured domain lists, and `SootSegments.Domain`, which
they belong to, cannot list your application's modules); adds that
domain, and only it, to `:ash_domains` (`SootSegments.Domain` is not
registered, and a re-run removes the entry an earlier version of the
installer wrote); adds the formatter import; and adds
`:simple_sat` (and fetches it) unless the project already has a SAT
solver, which Ash needs to evaluate policies. When it generated the
resources it finishes with `mix ash.codegen install_soot_segments`,
which writes the migration for the two tables (never one named
`initialize`; `install_soot_segments_2` and so on if that name is
taken); a re-run writes none. Follow it with `mix ash.setup`.

Segment and stream names are atoms in Elixir and text in Postgres. They
are read back with `String.to_atom/1`, so a row still loads when the
segment module that named it is not loaded or has been deleted.

Policies come from the `SootSegments.DefaultPolicies` fragment, used by
the defaults and the generated modules alike: every action is open to
`SootSegments.Actors.system(:registry_sync)` (what the registry, the
query helper and the mix tasks act as) and to any actor with
`role: :admin`; everything else, including a call without an actor, is
forbidden.

## Querying

`SootSegments.Query.sql/2` composes the SELECT against the segment's
current target table, merging each metric:

```elixir
SootSegments.Query.sql(MyApp.Segments.VibrationP95,
  from: ~U[2026-04-25 00:00:00Z],
  until: ~U[2026-04-26 00:00:00Z],
  dims: [:device_id],
  metrics: [:axis_x_p95, :samples]
)
```

`:from` is inclusive, `:until` exclusive (default: the last 24 hours).
`:dims` and `:metrics` pick subsets; dimensions left out are merged
over. `:target` names the table to read and skips the registry lookup.
Without it the segment must be registered, otherwise `ArgumentError`.
The function returns SQL; running it is up to you.

`SootSegments.Query.cinder/2` returns `%{sql: ..., columns: [%{name:,
type:}, ...]}` with the columns in result order: `bucket` is
`:datetime`, dimensions `:string`, `:count` metrics `:integer`,
everything else `:float`.

## Mix tasks

```sh
mix soot_segments.gen_migrations \
      --out priv/migrations/V0010__segments.sql \
      --segment MyApp.Segments.VibrationP95 \
      [--segment ...] [--database iot] [--source-table telemetry_vibration]

mix soot_segments.gen_backfill \
      --out priv/migrations/V0011__backfill_vibration_p95.sql \
      --segment MyApp.Segments.VibrationP95 \
      --from 2026-01-01T00:00:00Z \
      [--until 2026-04-26T12:00:00Z] [--database iot] [--source-table ...]
```

Both register their segments first, through the configured resources,
and render SQL for the current version's table. What `gen_migrations`
renders follows the segment's status (see "Pausing and retiring"): a
paused segment gets its table and a `DROP VIEW`, a retired one only
`DROP VIEW`s and is not registered; `gen_backfill` refuses a retired
segment. With the ETS defaults
the registry starts empty on every `mix` run, so everything renders as
`_v1`; version numbers advance across runs once the resources are in
Postgres.

`gen_backfill` renders an `INSERT INTO <target> SELECT …` that
re-aggregates rows already in the source table. A new version's view
only sees rows inserted after the view was created, and nothing is ever
backfilled implicitly. The statement always has an upper bound on `ts`,
because rows the view has already aggregated would otherwise be counted
twice: `--until` defaults to the version's `date_floor`. That is never
later than the view's creation, so rows between the two are in neither;
pass the view's creation time as `--until` to include them.

## Out of scope

* A ClickHouse client and a migration runner. The mix tasks write SQL
  files; applying them, and dropping the tables of old versions, is up
  to the operator.
* Checking a segment against a source that is not a `soot_telemetry`
  stream known to the application (and anything inside `raw_where`):
  whether the table and its columns exist is then only found out when
  the SQL runs.
* Cross-segment joins, segments over anything but a telemetry table,
  ad-hoc segment creation at runtime.
* Filters beyond equality pairs and the verbatim `raw_where`.

## Tests

```sh
mix test          # everything that needs no infrastructure

docker run -d --rm --name soot-segments-ch -p 127.0.0.1:18123:8123 \
  -e CLICKHOUSE_DEFAULT_ACCESS_MANAGEMENT=1 \
  clickhouse/clickhouse-server:25.4-alpine
SOOT_SEGMENTS_TEST_CLICKHOUSE_URL=http://127.0.0.1:18123 mix test
```

The tests tagged `:clickhouse`
(`test/soot_segments/clickhouse/integration_test.exs`) create and drop
databases, so they run only when `SOOT_SEGMENTS_TEST_CLICKHOUSE_URL`
names the server to use; there is no default URL, and without the
variable `mix test` says that it skips them. CI sets it. They create the source tables with `soot_telemetry`'s DDL
generator in a throwaway database, apply the generated table, view,
backfill and query SQL, insert rows and check the values that come back.

`test/integration/generated_app.sh` (its own CI job) proves the
installer in a real project: it creates a new Mix application, runs
`mix igniter.install soot_segments`, generates and runs the Postgres
migrations, registers a segment and a changed definition through the mix
tasks (v1, v2), and checks from a separate BEAM that the rows, a
concurrent first registration and pause / resume / retire behave as
documented. It needs a Postgres it may create a database in:

```sh
docker run -d --rm --name soot-segments-pg -e POSTGRES_PASSWORD=postgres \
  -p 127.0.0.1:5432:5432 postgres:16
DATABASE_URL=ecto://postgres:postgres@127.0.0.1:5432/soot_segments_generated_app \
  test/integration/generated_app.sh
```
