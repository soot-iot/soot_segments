defmodule SootSegments.SegmentRow do
  @moduledoc """
  Default `SegmentRow` resource shipped with `soot_segments`.

  A registered segment.

  Named `SegmentRow` to avoid colliding with the Spark DSL extension
  `SootSegments.Segment` users put on their own modules.

  `target` is the current version's table (what `SootSegments.Query`
  reads).

  ## Status

  `status` starts as `:active` and is changed with the `pause`, `resume`
  and `retire` actions. The actions only write the row: this library has
  no ClickHouse client, so the matching statements come from
  `mix soot_segments.gen_migrations`, which renders them from the stored
  status, and an operator applies them.

  | Status | Set by | ClickHouse (after `gen_migrations` is applied) | `SootSegments.Query` | `SootSegments.Registry.register/1` |
  | --- | --- | --- | --- | --- |
  | `:active` | `resume` (from `:paused`) | table and view of the current version exist | returns SQL | registers |
  | `:paused` | `pause` (from `:active`) | current version's view dropped, table kept | returns SQL; `status/1` and `cinder/2` report `:paused` | registers; stays paused |
  | `:retired` | `retire` (from `:active` or `:paused`) | the views of every version dropped, tables kept | raises unless `target:` is given | `{:error, :segment_retired}` |

  `:retired` is final: `resume` and `pause` refuse a retired segment. To
  use the name again, destroy the row (and its versions) and register
  the segment afresh.

  Rows inserted into the source stream while a segment is paused are not
  rolled up when it resumes; `mix soot_segments.gen_backfill` with
  `--from` / `--until` around the pause fills the gap.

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
