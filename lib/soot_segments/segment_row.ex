defmodule SootSegments.SegmentRow do
  @moduledoc """
  Default `SegmentRow` resource shipped with `soot_segments`.

  A registered segment.

  Named `SegmentRow` to avoid colliding with the Spark DSL extension
  `SootSegments.Segment` users put on their own modules.

  `target` is the current version's table (what `SootSegments.Query`
  reads). `status` (`:active`, `:paused`, `:retired`, set with the
  `pause` / `resume` / `retire` actions) is a note for operators: the
  library records it and never acts on it, and the ClickHouse view keeps
  running whatever it says.

  The schema is provided by the `SootSegments.Resource.SegmentRow`
  extension and the policies by `SootSegments.DefaultPolicies`. This
  default uses `Ash.DataLayer.Ets`, which is empty again after every
  restart; a deployment declares its own module (what
  `mix soot_segments.install` generates) and registers it via
  `config :soot_segments, segment_row: MyApp.SegmentRow`.
  """

  use Ash.Resource,
    otp_app: :soot_segments,
    domain: SootSegments.Domain,
    data_layer: Ash.DataLayer.Ets,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [SootSegments.Resource.SegmentRow],
    fragments: [SootSegments.DefaultPolicies]

  ets do
    private? false
  end
end
