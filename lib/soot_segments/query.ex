defmodule SootSegments.Query do
  @moduledoc """
  Compose SQL against a segment's current materialized view.

      SootSegments.Query.sql(MyApp.Segments.VibrationP95,
        from: ~U[2026-04-25 00:00:00Z],
        until: ~U[2026-04-26 00:00:00Z],
        dims: [:device_id]
      )

  Returns the SQL string. Running it is the caller's job (the `ch`
  driver, ClickHouse HTTP, …); this library has no ClickHouse client.

  The target table is read from the segment's registered `SegmentRow`,
  so the module must have been registered
  (`SootSegments.Registry.register/1`). Pass `target:` to skip the
  lookup, e.g. to query an older version's table.

  `cinder/2` returns the same SQL together with a column list, as a
  plain map (`:sql`, `:columns`, `:status`) for whatever renders the
  result.

  ## Paused and retired segments

  The lookup also reads the segment's `status`
  (`SootSegments.SegmentRow`):

    * `:paused` — the SQL is returned as usual. The table is still
      there; it just has no rows for the time the segment was paused.
      `status/1` and the `:status` key of `cinder/2` say so, so a caller
      can label the result.
    * `:retired` — `sql/2` and `cinder/2` raise `ArgumentError`. The
      views are gone and the segment is not meant to be read any more.
      Passing `target:` skips the lookup and with it this check, which
      is how the tables a retired segment left behind can still be read
      on purpose.
  """

  alias SootSegments.ClickHouse.SQL
  alias SootSegments.Segment.Info

  @default_window_hours 24

  @doc """
  Render a SELECT against the segment's MV.

  Options:
    * `:from`, `:until` — `DateTime` window. Defaults to the last 24h
      ending now.
    * `:dims` — subset of dimensions to group by. Defaults to all.
      Dimensions left out are merged over.
    * `:metrics` — subset of metric names. Defaults to all.
    * `:target` — the table to read. Defaults to the registered
      segment's current `target`.

  `:from` is inclusive and `:until` exclusive, both compared with the
  bucket start in UTC at second precision. A `:dims` or `:metrics` entry
  the segment does not declare raises `ArgumentError`, as does an
  unregistered or retired segment without `:target`.
  """
  @spec sql(module(), keyword()) :: String.t()
  def sql(module, opts \\ []) do
    {from, until} = window(opts)

    target = Keyword.get_lazy(opts, :target, fn -> default_target(module) end)
    dims = resolve_dimensions(module, opts)
    metrics = resolve_metrics(module, opts)

    select_lines =
      ["    bucket"] ++
        Enum.map(dims, fn d -> "    " <> Atom.to_string(d.name) end) ++
        Enum.map(metrics, fn m -> "    " <> SQL.merge_expr(m) end)

    group_lines =
      ["bucket" | Enum.map(dims, &Atom.to_string(&1.name))]
      |> Enum.join(", ")

    """
    SELECT
    #{Enum.join(select_lines, ",\n")}
    FROM #{target}
    WHERE bucket >= #{SQL.datetime_literal(from)}
      AND bucket <  #{SQL.datetime_literal(until)}
    GROUP BY #{group_lines}
    ORDER BY bucket ASC;\
    """
  end

  @doc """
  The SQL of `sql/2` plus the columns it returns, in order. Takes the
  same options. Column types: `bucket` is `:datetime`, dimensions are
  `:string`, `:count` metrics `:integer`, every other metric `:float`
  (`nil` for a bucket with no non-`NULL` input).

      %{
        sql: "...",
        columns: [
          %{name: :bucket, type: :datetime},
          %{name: :device_id, type: :string},
          %{name: :axis_x_p95, type: :float}
        ],
        status: :active
      }

  `:status` is what `status/1` returns: `:active` or `:paused` for a
  registered segment, `nil` for an unregistered one read through
  `:target`.
  """
  @spec cinder(module(), keyword()) :: map()
  def cinder(module, opts \\ []) do
    %{
      sql: sql(module, opts),
      columns: cinder_columns(module, opts),
      status: status(module)
    }
  end

  @doc """
  The registered segment's status: `:active`, `:paused` or `:retired`,
  or `nil` when the segment is not registered.
  """
  @spec status(module()) :: :active | :paused | :retired | nil
  def status(module) do
    case lookup(module) do
      %{status: status} -> status
      nil -> nil
    end
  end

  defp cinder_columns(module, opts) do
    dims = resolve_dimensions(module, opts)
    metrics = resolve_metrics(module, opts)

    [%{name: :bucket, type: :datetime}] ++
      Enum.map(dims, &%{name: &1.name, type: :string}) ++
      Enum.map(metrics, &%{name: &1.name, type: metric_value_type(&1)})
  end

  defp metric_value_type(%{aggregation: :count}), do: :integer
  defp metric_value_type(_), do: :float

  defp resolve_dimensions(module, opts),
    do: subset(Info.dimensions(module), Keyword.get(opts, :dims), module, "dimension")

  defp resolve_metrics(module, opts),
    do: subset(Info.metrics(module), Keyword.get(opts, :metrics), module, "metric")

  defp subset(declared, nil, _module, _kind), do: declared

  defp subset(declared, wanted, module, kind) do
    case wanted -- Enum.map(declared, & &1.name) do
      [] ->
        Enum.filter(declared, &(&1.name in wanted))

      unknown ->
        raise ArgumentError,
              "#{inspect(module)} declares no #{kind} named " <>
                Enum.map_join(unknown, ", ", &inspect/1)
    end
  end

  defp window(opts) do
    until = Keyword.get(opts, :until, DateTime.utc_now())

    from =
      case Keyword.get(opts, :from) do
        nil -> DateTime.add(until, -@default_window_hours * 3_600, :second)
        value -> value
      end

    {from, until}
  end

  defp default_target(module) do
    name = Info.name(module)

    case lookup(module) do
      %{status: :retired} ->
        raise ArgumentError,
              "segment #{inspect(name)} (#{inspect(module)}) is retired: its views are " <>
                "dropped and it is no longer queried. Pass `target:` explicitly to read " <>
                "a table it left behind"

      %{target: target} when is_binary(target) ->
        target

      _ ->
        raise ArgumentError,
              "segment #{inspect(name)} (#{inspect(module)}) is not registered; " <>
                "call SootSegments.Registry.register/1 first or pass `target:` explicitly"
    end
  end

  defp lookup(module) do
    case SootSegments.segment_row().get_by_name(Info.name(module),
           actor: SootSegments.Actors.system(:registry_sync),
           not_found_error?: false
         ) do
      {:ok, row} -> row
      {:error, _} -> nil
    end
  end
end
