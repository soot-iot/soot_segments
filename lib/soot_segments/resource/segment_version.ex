defmodule SootSegments.Resource.SegmentVersion do
  @moduledoc """
  `Ash.Resource` extension that injects the `SootSegments` segment-version
  schema into a consumer-owned resource module.

  It adds the attributes (`segment_name`, `version`, `fingerprint`,
  `definition`, `date_floor`, `status`, `materialized_target`,
  timestamps, and a UUID `id` unless the resource declares one), the
  `unique_fingerprint_per_segment` and `unique_version_per_segment`
  identities, the actions (`create`, `read`, `destroy`, `deprecate`,
  `promote`, `retire`, `for_segment`, `get_by_fingerprint`) and their
  code interface. Anything the resource already declares under the same
  name is left alone.

  Use it like `SootSegments.Resource.SegmentRow` and register the module
  with `config :soot_segments, segment_version: MyApp.SegmentVersion`.
  """

  use Spark.Dsl.Extension,
    transformers: [SootSegments.Resource.SegmentVersion.Transformers.Inject]
end
