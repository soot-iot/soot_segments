defmodule SootSegments.Resource.SegmentRow do
  @moduledoc """
  `Ash.Resource` extension that injects the `SootSegments` segment-row
  schema into a consumer-owned resource module.

  It adds the attributes (`name`, `source_stream`, `granularity`,
  `current_version_id`, `status`, `target`, timestamps, and a UUID `id`
  unless the resource declares one), the `unique_name` identity, the
  actions (`create`, `read`, `update`, `destroy`, `pause`, `resume`,
  `retire`, `get_by_name`) and their code interface. Anything the
  resource already declares under the same name is left alone.

      defmodule MyApp.SegmentRow do
        use Ash.Resource,
          domain: SootSegments.Domain,
          data_layer: AshPostgres.DataLayer,
          authorizers: [Ash.Policy.Authorizer],
          extensions: [SootSegments.Resource.SegmentRow],
          fragments: [SootSegments.DefaultPolicies]

        postgres do
          table "segment_rows"
          repo MyApp.Repo
        end
      end

  Register it with `config :soot_segments, segment_row: MyApp.SegmentRow`.
  `mix soot_segments.install` generates exactly this.
  """

  use Spark.Dsl.Extension,
    transformers: [SootSegments.Resource.SegmentRow.Transformers.Inject]
end
