defmodule SootSegments.SegmentVersion do
  @moduledoc """
  Default `SegmentVersion` resource shipped with `soot_segments`.

  A historical version of a segment definition.

  Each definition fingerprint produces one row. The current row for a
  segment is referenced by `SegmentRow.current_version_id`. Old rows
  remain `:deprecated` until explicitly `:retired` so historical data
  served from old materialized views isn't silently invalidated.

  `date_floor` is the moment the version was first registered. The
  version's materialized view cannot hold anything older than its own
  creation, which is later still; `mix soot_segments.migrate` rolls the
  older rows of the source up when it creates the view.
  `mix soot_segments.gen_backfill` uses `date_floor` as its default
  upper bound.

  `materialized_target` is the version's table,
  `<target>_v<version>`.

  The schema is provided by the `SootSegments.Resource.SegmentVersion`
  extension and the policies by `SootSegments.DefaultPolicies`. This
  default uses `Ash.DataLayer.Ets`, which is empty again after every
  restart; a deployment declares its own module (what
  `mix soot_segments.install` generates) and registers it via
  `config :soot_segments, segment_version: MyApp.SegmentVersion`.
  """

  use Ash.Resource,
    otp_app: :soot_segments,
    domain: SootSegments.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [SootSegments.Resource.SegmentVersion],
    fragments: [SootSegments.DefaultPolicies]

  ets do
    private? false
  end
end
