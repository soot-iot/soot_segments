#!/usr/bin/env bash
# End-to-end check of `mix soot_segments.install` and the
# `mix soot_segments.gen_*` tasks in a freshly generated application on
# Postgres.
#
#   DATABASE_URL=ecto://postgres:postgres@127.0.0.1:5432/soot_segments_generated_app \
#     test/integration/generated_app.sh
#
# Creates a throwaway Mix project in a temp directory, installs this
# checkout into it with `mix igniter.install` (which also writes the
# migration), runs the migrations, runs the installer again, registers a
# segment through `mix soot_segments.gen_migrations` (v1), changes its definition and registers it again (v2), and then runs
# test/integration/generated_app_check.exs inside the app, in a separate
# BEAM, so everything it sees comes from Postgres: the versions, a
# concurrent first registration, and pause / resume / retire through the
# mix tasks. The database named in DATABASE_URL is created by the script
# and dropped again at the end.
#
# No ClickHouse is involved: the SQL the tasks write is run against a
# real server by the tests tagged `:clickhouse`.
set -euo pipefail

: "${DATABASE_URL:?set DATABASE_URL to a database this script may create and drop}"

repo="$(cd "$(dirname "$0")/../.." && pwd)"
work="$(mktemp -d)"
app="$work/segments_host"
export MIX_ENV=dev

cleanup() {
  status=$?
  if [ -d "$app/_build" ]; then (cd "$app" && mix ecto.drop --quiet >/dev/null 2>&1 || true); fi
  rm -rf "$work"
  exit $status
}
trap cleanup EXIT

step() { printf '\n==> %s\n' "$*"; }
fail() { echo "FAILED: $*"; exit 1; }

step "Generating host application in $app"
(cd "$work" && mix new segments_host --sup >/dev/null)
cd "$app"

cat > mix.exs <<MIX
defmodule SegmentsHost.MixProject do
  use Mix.Project

  def project do
    [app: :segments_host, version: "0.1.0", elixir: "~> 1.18", deps: deps()]
  end

  def application do
    [extra_applications: [:logger], mod: {SegmentsHost.Application, []}]
  end

  defp deps do
    [
      {:igniter, "~> 0.9"}
    ]
  end
end
MIX

mix deps.get >/dev/null

# The documented way in. Igniter adds the dependency, fetches
# `:ash_postgres` (the installer's `installs:`) and runs both installers.
step "mix igniter.install soot_segments"
mix igniter.install "soot_segments@path:$repo" --yes

test -f lib/segments_host/repo.ex || fail "ash_postgres.install did not generate the Repo"
grep -q ":ash_postgres" mix.exs || fail "ash_postgres was not added to mix.exs"

for resource in segment_row segment_version; do
  grep -q "fragments: \[SootSegments.DefaultPolicies\]" "lib/segments_host/$resource.ex" ||
    fail "generated $resource.ex does not use the policy fragment"
done
grep -q "segment_row: SegmentsHost.SegmentRow" config/config.exs ||
  fail "config does not point :segment_row at the generated resource"
# Only the application's own domain is registered, as the other soot
# installers do; the library's domain is not.
grep -q "ash_domains: \[SegmentsHost.SootSegmentsResources\]" config/config.exs ||
  fail "config does not register exactly the app-owned domain: $(grep ash_domains config/config.exs)"
grep -q "SootSegments.Domain" config/config.exs &&
  fail "config registers the library's SootSegments.Domain"
grep -q "segments: \[\]" config/config.exs ||
  fail "config has no (empty) :segments list for mix soot_segments.migrate"
grep -q "default_string_length_count: :codepoints" config/config.exs ||
  fail "installer did not set default_string_length_count"
grep -q ":simple_sat" mix.exs || fail "installer did not add a SAT solver"

empty="$(find . -path ./deps -prune -o -path ./_build -prune -o -type f -empty -print)"
test -z "$empty" || fail "empty files generated: $empty"

# Point the generated Repo at the database under test.
cat >> config/dev.exs <<'CONFIG'

config :segments_host, SegmentsHost.Repo, url: System.fetch_env!("DATABASE_URL")
config :logger, level: :warning
CONFIG

step "The installer's codegen: one migration, install_soot_segments, with both tables"
# (plus the `_extensions_1` migration AshPostgres writes alongside it)
ls priv/repo/migrations/*_install_soot_segments.exs >/dev/null ||
  fail "no migration named install_soot_segments: $(ls priv/repo/migrations 2>/dev/null)"
if ls priv/repo/migrations | grep -v -E '_install_soot_segments(_extensions_[0-9]+)?\.exs$'; then
  fail "migrations not named after install_soot_segments"
fi
for table in segment_rows segment_versions; do
  grep -rq "create table(:$table" priv/repo/migrations || fail "no migration creates table $table"
done

step "mix ash.setup"
mix ash.setup

step "mix ash.codegen --check (nothing left to generate)"
mix ash.codegen --check

step "running the installer again changes nothing and generates no migration"
before="$(find lib config priv mix.exs .formatter.exs -type f | sort | xargs cat | sha256sum)"
mix soot_segments.install --yes >/dev/null
after="$(find lib config priv mix.exs .formatter.exs -type f | sort | xargs cat | sha256sum)"
test "$before" = "$after" || fail "second installer run changed files"
mix ash.codegen --check

segment() {
  cat > lib/segments_host/vibration_p95.ex <<SEGMENT
defmodule SegmentsHost.VibrationP95 do
  use SootSegments.Segment.Definition

  segment do
    name :vibration_p95
    source_stream :vibration
    granularity :hour

    dimensions do
      dimension :device_id
    end

    metrics do
      metric :axis_x_p95, :quantile, column: :axis_x, q: 0.95$1
    end
  end
end
SEGMENT
}

step "mix soot_segments.gen_migrations registers v1"
segment ""
mix format --check-formatted lib/segments_host/vibration_p95.ex ||
  fail "the segment DSL does not format without parentheses"
mix soot_segments.gen_migrations --out "$work/v1.sql" --segment SegmentsHost.VibrationP95
grep -q "CREATE TABLE IF NOT EXISTS segment_vibration_p95_v1 " "$work/v1.sql" || fail "v1 table not rendered"
grep -q "CREATE MATERIALIZED VIEW IF NOT EXISTS segment_vibration_p95_v1_mv" "$work/v1.sql" ||
  fail "v1 view not rendered"

step "an unchanged definition stays v1 in a new BEAM"
mix soot_segments.gen_migrations --out "$work/v1_again.sql" --segment SegmentsHost.VibrationP95
cmp -s "$work/v1.sql" "$work/v1_again.sql" || fail "re-running gen_migrations changed its output"

step "a changed definition registers v2"
segment "
      metric :samples, :count"
mix soot_segments.gen_migrations --out "$work/v2.sql" --segment SegmentsHost.VibrationP95
grep -q "CREATE TABLE IF NOT EXISTS segment_vibration_p95_v2 " "$work/v2.sql" || fail "v2 table not rendered"
grep -q "_v1" "$work/v2.sql" && fail "v2 migration repeats v1 statements"

step "mix soot_segments.gen_backfill targets v2 and is bounded by its date_floor"
mix soot_segments.gen_backfill --out "$work/backfill.sql" --segment SegmentsHost.VibrationP95
grep -q "INSERT INTO segment_vibration_p95_v2" "$work/backfill.sql" || fail "backfill does not target v2"
grep -q "WHERE ts < toDateTime64(" "$work/backfill.sql" || fail "backfill has no upper bound"

# A second segment for the concurrent-registration check.
cat > lib/segments_host/power_daily.ex <<'SEGMENT'
defmodule SegmentsHost.PowerDaily do
  use SootSegments.Segment.Definition

  segment do
    name :power_daily
    source_stream :power
    granularity :day

    metrics do
      metric :watts_avg, :avg, column: :watts
    end
  end
end
SEGMENT

step "Checks inside the application (separate BEAM: rows come from Postgres)"
mix run "$repo/test/integration/generated_app_check.exs"

step "a paused segment: gen_migrations keeps the table and drops the view"
mix run -e 'SegmentsHost.SegmentRow.get_by_name!(:vibration_p95, actor: SootSegments.Actors.admin()) |> SegmentsHost.SegmentRow.pause!(actor: SootSegments.Actors.admin())'
mix soot_segments.gen_migrations --out "$work/paused.sql" --segment SegmentsHost.VibrationP95
grep -q "CREATE TABLE IF NOT EXISTS segment_vibration_p95_v2 " "$work/paused.sql" || fail "paused: table not rendered"
grep -q "DROP VIEW IF EXISTS segment_vibration_p95_v2_mv;" "$work/paused.sql" || fail "paused: view not dropped"
grep -q "CREATE MATERIALIZED VIEW" "$work/paused.sql" && fail "paused: view is created"

step "resumed: gen_migrations creates the view again"
mix run -e 'SegmentsHost.SegmentRow.get_by_name!(:vibration_p95, actor: SootSegments.Actors.admin()) |> SegmentsHost.SegmentRow.resume!(actor: SootSegments.Actors.admin())'
mix soot_segments.gen_migrations --out "$work/resumed.sql" --segment SegmentsHost.VibrationP95
cmp -s "$work/v2.sql" "$work/resumed.sql" || fail "resumed migration differs from the v2 migration"

step "retired: gen_migrations drops the views of both versions, gen_backfill refuses"
mix run -e 'SegmentsHost.SegmentRow.get_by_name!(:vibration_p95, actor: SootSegments.Actors.admin()) |> SegmentsHost.SegmentRow.retire!(actor: SootSegments.Actors.admin())'
mix soot_segments.gen_migrations --out "$work/retired.sql" --segment SegmentsHost.VibrationP95
grep -q "DROP VIEW IF EXISTS segment_vibration_p95_v1_mv;" "$work/retired.sql" || fail "retired: v1 view not dropped"
grep -q "DROP VIEW IF EXISTS segment_vibration_p95_v2_mv;" "$work/retired.sql" || fail "retired: v2 view not dropped"
grep -q "CREATE" "$work/retired.sql" && fail "retired: something is created"
if mix soot_segments.gen_backfill --out "$work/never.sql" --segment SegmentsHost.VibrationP95 2>"$work/err"; then
  fail "gen_backfill accepted a retired segment"
fi
grep -q "is retired" "$work/err" || fail "gen_backfill did not say the segment is retired"

# Last, because it rewrites the schema: a resource that is gone (file,
# snapshot and table) is generated again by the installer, and the
# migration for it must not reuse the name of the first one, or Ecto
# refuses to migrate at all.
step "re-installing after a generated resource was deleted: a second, differently named migration"
rm lib/segments_host/segment_version.ex
rm -rf priv/resource_snapshots/repo/segment_versions
mix run -e 'SegmentsHost.Repo.query!("DROP TABLE segment_versions")'
mix soot_segments.install --yes >/dev/null
test -f lib/segments_host/segment_version.ex || fail "installer did not generate SegmentVersion again"
ls priv/repo/migrations/*_install_soot_segments_2.exs >/dev/null ||
  fail "no migration named install_soot_segments_2: $(ls priv/repo/migrations)"
test "$(ls priv/repo/migrations/*_install_soot_segments.exs | wc -l)" = 1 ||
  fail "two migrations named install_soot_segments"
mix ash.migrate
mix ash.codegen --check

# What an install by an earlier version left behind: the library's
# domain next to the application's. A re-run takes it out again.
step "re-installing removes a SootSegments.Domain left in :ash_domains by an earlier install"
sed -i 's/ash_domains: \[SegmentsHost.SootSegmentsResources\]/ash_domains: [SootSegments.Domain, SegmentsHost.SootSegmentsResources]/' config/config.exs
grep -q "SootSegments.Domain" config/config.exs || fail "could not plant the old config"
mix soot_segments.install --yes >/dev/null
grep -q "ash_domains: \[SegmentsHost.SootSegmentsResources\]" config/config.exs ||
  fail "re-run did not leave exactly the app-owned domain: $(grep ash_domains config/config.exs)"
grep -q "SootSegments.Domain" config/config.exs && fail "re-run kept SootSegments.Domain"
mix ash.codegen --check
mix run -e 'Ash.read!(SegmentsHost.SegmentRow, actor: SootSegments.Actors.admin())' ||
  fail "resources unusable without SootSegments.Domain in :ash_domains"

step "generated app OK"
