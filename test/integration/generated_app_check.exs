# Run inside the generated application by generated_app.sh, after the
# installer, the migrations, and two `mix soot_segments.gen_migrations`
# runs (v1, then a changed definition: v2). Everything here goes through
# the application's own Postgres-backed resources, in a BEAM that has
# registered nothing itself.

check = fn label, condition ->
  if condition do
    IO.puts("    ok: #{label}")
  else
    IO.puts("    FAILED: #{label}")
    System.halt(1)
  end
end

row = SootSegments.segment_row()
version = SootSegments.segment_version()
admin = SootSegments.Actors.admin()

check.(
  "the configured resources are the generated ones",
  {row, version} == {SegmentsHost.SegmentRow, SegmentsHost.SegmentVersion}
)

check.(
  "they are AshPostgres resources",
  Enum.all?([row, version], &(Ash.Resource.Info.data_layer(&1) == AshPostgres.DataLayer))
)

# -- what the two mix task runs left in Postgres ---------------------------
segment = row.get_by_name!(:vibration_p95, actor: admin)
versions = version.for_segment!(:vibration_p95, actor: admin) |> Enum.sort_by(& &1.version)

check.(
  "the segment row loads in a fresh VM (atom columns)",
  segment.name == :vibration_p95 and segment.source_stream == :vibration and
    segment.granularity == :hour and segment.status == :active
)

check.(
  "two versions: v1 deprecated, v2 current",
  Enum.map(versions, &{&1.version, &1.status}) == [{1, :deprecated}, {2, :current}]
)

check.(
  "the row points at v2",
  segment.current_version_id == List.last(versions).id and
    segment.target == "segment_vibration_p95_v2"
)

check.(
  "Query reads the v2 table",
  SootSegments.Query.sql(SegmentsHost.VibrationP95) =~ "FROM segment_vibration_p95_v2\n"
)

check.(
  "the stored descriptor reproduces the fingerprint",
  SootSegments.Fingerprint.compute_descriptor(List.last(versions).definition) ==
    List.last(versions).fingerprint
)

{:ok, %{version: again}} = SootSegments.Registry.register(SegmentsHost.VibrationP95)

check.(
  "registering the unchanged module again keeps v2",
  again.id == List.last(versions).id and
    length(version.for_segment!(:vibration_p95, actor: admin)) == 2
)

# -- policies ---------------------------------------------------------------
check.("no actor reads nothing", match?({:error, %Ash.Error.Forbidden{}}, Ash.read(row)))

check.(
  "a non-admin actor reads nothing",
  match?({:error, %Ash.Error.Forbidden{}}, Ash.read(row, actor: %{role: :operator}))
)

check.(
  "a non-admin actor cannot pause",
  match?({:error, %Ash.Error.Forbidden{}}, row.pause(segment, actor: %{role: :operator}))
)

# -- concurrent first registration -------------------------------------------
results =
  1..12
  |> Enum.map(fn _ ->
    Task.async(fn -> SootSegments.Registry.register(SegmentsHost.PowerDaily) end)
  end)
  |> Task.await_many(30_000)

check.("12 concurrent first registrations all succeed", Enum.all?(results, &match?({:ok, _}, &1)))

check.(
  "they all got the same segment row",
  results |> Enum.map(fn {:ok, r} -> r.segment.id end) |> Enum.uniq() |> length() == 1
)

check.(
  "and the same version",
  results |> Enum.map(fn {:ok, r} -> r.version.id end) |> Enum.uniq() |> length() == 1
)

check.(
  "one power_daily row in Postgres",
  SegmentsHost.Repo.aggregate("segment_rows", :count) == 2
)

check.(
  "one power_daily version in Postgres",
  match?([%{version: 1, status: :current}], version.for_segment!(:power_daily, actor: admin))
)

# -- status -----------------------------------------------------------------
power = row.get_by_name!(:power_daily, actor: admin)
paused = row.pause!(power, actor: admin)

check.(
  "a paused segment is still queried and flagged",
  SootSegments.Query.cinder(SegmentsHost.PowerDaily).status == :paused
)

check.(
  "a paused segment cannot be paused again",
  match?({:error, _}, row.pause(paused, actor: admin))
)

retired = row.retire!(paused, actor: admin)

check.(
  "a retired segment cannot be resumed",
  match?({:error, _}, row.resume(retired, actor: admin))
)

check.(
  "a retired segment is not registered",
  SootSegments.Registry.register(SegmentsHost.PowerDaily) == {:error, :segment_retired}
)

check.(
  "a retired segment is not queried",
  try do
    SootSegments.Query.sql(SegmentsHost.PowerDaily)
    false
  rescue
    e in ArgumentError -> e.message =~ "is retired"
  end
)
