defmodule SootSegments do
  @moduledoc """
  Segments: rollups over telemetry streams.

  A segment names a slice of the fleet × metrics × time
  (`SootSegments.Segment`). It compiles to a ClickHouse
  `AggregatingMergeTree` table plus a materialized view
  (`SootSegments.ClickHouse.DDL`), and to the SELECT that reads it back
  (`SootSegments.Query`). The library only renders SQL; it has no
  ClickHouse client and applies nothing.

  `SootSegments.Registry` records each definition as a version. A
  changed definition is a new version with its own table and view; the
  old ones are left in place. History is never backfilled implicitly:
  `mix soot_segments.gen_backfill` renders the statement and an
  operator decides to run it.

  ## Resource overrides

  Each resource ships as an `Ash.Resource` extension under
  `SootSegments.Resource.*` plus a thin `Ash.DataLayer.Ets` default
  under `SootSegments.*`. Deployments declare their own
  AshPostgres-backed modules (`mix soot_segments.install` generates
  them) and point the library at them:

      config :soot_segments,
        segment_row: MyApp.SegmentRow,
        segment_version: MyApp.SegmentVersion

  The registry, the query helper and the mix tasks all resolve the
  resources through `segment_row/0` and `segment_version/0`.
  """

  @doc "Configured `SegmentRow` resource module."
  @spec segment_row() :: module()
  def segment_row,
    do: Application.get_env(:soot_segments, :segment_row, SootSegments.SegmentRow)

  @doc "Configured `SegmentVersion` resource module."
  @spec segment_version() :: module()
  def segment_version,
    do: Application.get_env(:soot_segments, :segment_version, SootSegments.SegmentVersion)
end
