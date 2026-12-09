defmodule SootSegments.Registry do
  @moduledoc """
  Walks segment-DSL modules and upserts `SegmentRow` + `SegmentVersion`
  rows.

  When a module's fingerprint matches an existing version, that version
  stays current. When it differs, a new `SegmentVersion` row is created
  with `status: :current` and `date_floor: now()`, the previous current
  version is moved to `:deprecated`, and `SegmentRow.current_version_id`
  is updated.

  Re-registering a definition whose version is `:deprecated` (a
  rollback) promotes that version back to `:current` instead of creating
  a new one; a `:retired` version is refused with
  `{:error, :cannot_reuse_retired_version}`.

  A segment's `status` is left as it is: a `:paused` segment can be
  registered (and versioned) and stays paused. A `:retired` segment is
  refused with `{:error, :segment_retired}` and nothing is written; see
  `SootSegments.SegmentRow` for what the statuses mean.

  When the application has `soot_telemetry` and one of its configured
  streams carries the segment's `source_stream` name, the segment is
  first checked against that stream's fields
  (`SootSegments.Segment.SourceCheck`); a mismatch is
  `{:error, {:source_mismatch, stream_module, messages}}` and nothing is
  written.

  The registry only writes these rows. It creates and drops nothing in
  ClickHouse: the tables and views of old versions stay until an operator
  removes them, so they can keep serving history.

  A create that fails because another caller registered the same
  segment a moment earlier is retried from its lookup and returns the
  other caller's row. That relies on the data layer enforcing the
  resources' unique identities, which Postgres does and the default ETS
  resources do not: concurrent first registrations of one segment on ETS
  can leave duplicate rows.

  Resource modules are resolved through `SootSegments.segment_row/0`
  and `SootSegments.segment_version/0` so consumer overrides registered
  via app config (`config :soot_segments, segment_row: MyApp.SegmentRow`,
  etc.) are honoured at runtime.
  """

  alias SootSegments.Fingerprint
  alias SootSegments.Segment.Info

  # A create that loses a race against another caller registering the
  # same segment fails on a unique identity. The step is then retried
  # from its lookup, which finds the winner's row.
  @attempts 3

  @doc "Register or update a single segment module."
  @spec register(module()) ::
          {:ok, %{segment: struct(), version: struct()}}
          | {:error, term()}
  def register(module) when is_atom(module) do
    name = Info.name(module)
    fingerprint = Fingerprint.compute(module)
    descriptor = Fingerprint.descriptor(module)

    with :ok <- refuse_retired(name),
         :ok <- SootSegments.Segment.SourceCheck.check_registered(module),
         {:ok, version} <-
           ensure_version(name, fingerprint, descriptor, Info.target(module), @attempts),
         {:ok, segment} <- upsert_segment(module, name, version, @attempts) do
      {:ok, %{segment: segment, version: version}}
    end
  end

  @doc "Register every module in `modules`. Halts on the first error."
  @spec register_all([module()]) ::
          {:ok, [%{segment: struct(), version: struct()}]}
          | {:error, term()}
  def register_all(modules) when is_list(modules) do
    Enum.reduce_while(modules, {:ok, []}, fn module, {:ok, acc} ->
      case register(module) do
        {:ok, result} -> {:cont, {:ok, [result | acc]}}
        err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, acc} -> {:ok, Enum.reverse(acc)}
      err -> err
    end
  end

  @typedoc """
  What `register/1` would leave behind for a module, read without
  writing anything.

    * `:status` — the segment's stored status (`:active` when it has
      never been registered);
    * `:version` / `:target` — the version number and table the
      definition as it is now maps to;
    * `:registered?` — whether that version is stored as the current
      one already;
    * `:targets` — the tables of every stored version, oldest first.
  """
  @type preview :: %{
          status: :active | :paused | :retired,
          version: pos_integer(),
          target: String.t(),
          registered?: boolean(),
          targets: [String.t()]
        }

  @doc """
  What registering `module` would result in, without writing: see
  `t:preview/0`. A retired segment is `{:ok, %{status: :retired, ...}}`
  here (with `register/1` it is an error).
  """
  @spec preview(module()) :: {:ok, preview()} | {:error, term()}
  def preview(module) when is_atom(module) do
    name = Info.name(module)
    fingerprint = Fingerprint.compute(module)

    with {:ok, row} <- segment_module().get_by_name(name, read_opts()),
         :ok <- SootSegments.Segment.SourceCheck.check_registered(module),
         {:ok, versions} <- version_module().for_segment(name, opts()) do
      versions = Enum.sort_by(versions, & &1.version)
      targets = Enum.map(versions, & &1.materialized_target)
      status = if row, do: row.status, else: :active
      preview = %{status: status, targets: targets, registered?: false}

      case Enum.find(versions, &(&1.fingerprint == fingerprint)) do
        nil ->
          number = next_version_number(versions)

          {:ok,
           Map.merge(preview, %{version: number, target: "#{Info.target(module)}_v#{number}"})}

        %{status: :retired} when status != :retired ->
          {:error, :cannot_reuse_retired_version}

        version ->
          {:ok,
           Map.merge(preview, %{
             version: version.version,
             target: version.materialized_target,
             registered?: version.status == :current
           })}
      end
    end
  end

  defp refuse_retired(name) do
    case segment_module().get_by_name(name, read_opts()) do
      {:ok, %{status: :retired}} -> {:error, :segment_retired}
      {:ok, _} -> :ok
      {:error, _} = error -> error
    end
  end

  defp ensure_version(name, fingerprint, descriptor, target, attempts) do
    case version_module().get_by_fingerprint(name, fingerprint, read_opts()) do
      {:ok, nil} ->
        retry(create_version(name, fingerprint, descriptor, target), attempts, fn ->
          ensure_version(name, fingerprint, descriptor, target, attempts - 1)
        end)

      {:ok, %{status: :current} = version} ->
        {:ok, version}

      {:ok, %{status: :deprecated} = version} ->
        with :ok <- deprecate_current(name) do
          version_module().promote(version, opts())
        end

      {:ok, %{status: :retired}} ->
        {:error, :cannot_reuse_retired_version}

      {:error, _} = error ->
        error
    end
  end

  defp create_version(name, fingerprint, descriptor, target) do
    with {:ok, versions} <- version_module().for_segment(name, opts()),
         :ok <- deprecate_current(versions) do
      number = next_version_number(versions)

      version_module().create(
        name,
        number,
        fingerprint,
        descriptor,
        DateTime.utc_now(),
        %{materialized_target: "#{target}_v#{number}"},
        opts()
      )
    end
  end

  defp deprecate_current(name) when is_atom(name) do
    with {:ok, versions} <- version_module().for_segment(name, opts()) do
      deprecate_current(versions)
    end
  end

  defp deprecate_current(versions) when is_list(versions) do
    versions
    |> Enum.filter(&(&1.status == :current))
    |> Enum.reduce_while(:ok, fn version, :ok ->
      case version_module().deprecate(version, opts()) do
        {:ok, _} -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp next_version_number([]), do: 1
  defp next_version_number(versions), do: Enum.max(Enum.map(versions, & &1.version)) + 1

  defp upsert_segment(module, name, version, attempts) do
    attrs = %{
      current_version_id: version.id,
      target: version.materialized_target,
      source_stream: Info.source_stream(module),
      granularity: Info.granularity(module)
    }

    case segment_module().get_by_name(name, read_opts()) do
      {:ok, nil} ->
        retry(
          segment_module().create(
            name,
            attrs.source_stream,
            attrs.granularity,
            attrs.current_version_id,
            %{target: attrs.target},
            opts()
          ),
          attempts,
          fn -> upsert_segment(module, name, version, attempts - 1) end
        )

      {:ok, segment} ->
        if Map.take(segment, Map.keys(attrs)) == attrs do
          {:ok, segment}
        else
          Ash.update(segment, attrs, [action: :update] ++ opts())
        end

      {:error, _} = error ->
        error
    end
  end

  defp retry({:ok, _} = ok, _attempts, _again), do: ok
  defp retry({:error, _}, attempts, again) when attempts > 1, do: again.()
  defp retry({:error, _} = error, _attempts, _again), do: error

  defp opts, do: [actor: SootSegments.Actors.system(:registry_sync)]
  defp read_opts, do: [not_found_error?: false] ++ opts()

  defp segment_module, do: SootSegments.segment_row()
  defp version_module, do: SootSegments.segment_version()
end
