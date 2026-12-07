defmodule SootSegments.ClickHouse.DDL do
  @moduledoc """
  Render the materialized-view + backing-table DDL for a segment.

  Two artifacts per segment version:

    1. The **target table** holds the partial aggregation states and is
       what queries `<Fn>Merge` against. It uses the
       `AggregatingMergeTree` engine.
    2. The **materialized view** reads from the source telemetry table
       and writes `<Fn>State` rows into the target.

  The functions here are pure: they never read the registry. The target
  table name defaults to `<target>_v1` (`SootSegments.Segment.Info.target/1`
  plus the first version suffix); pass `target:` with the registered
  version's `materialized_target` to render any other version, which is
  what the mix tasks do. The MV is named `<target table>_mv`.

  The source table defaults to `telemetry_<source_stream>`, the name
  `SootTelemetry.ClickHouse.DDL` gives a stream's table. Override it with
  `:source_table`. The source must have a `ts` column (`DateTime` or
  `DateTime64`), which every bucket is cut from.

  ## Column handling

    * `bucket` is `DateTime('UTC')`, cut with `toStartOf…(ts, 'UTC')`.
    * A dimension is stored as `LowCardinality(String)`: the source value
      goes through `toString`, and `NULL` becomes `''`.
    * A metric's column is cast to `Nullable(Float64)` before it is
      aggregated; see `SootSegments.ClickHouse.SQL`.
    * The segment's `filter` / `raw_where` is applied in a subquery over
      the source table, so it always sees the source columns and never
      the converted dimension of the same name.
  """

  alias SootSegments.ClickHouse.SQL
  alias SootSegments.Segment.Info

  @doc """
  Combined `CREATE TABLE` + `CREATE MATERIALIZED VIEW` for a single
  segment module.

  Options:

    * `:target` — target table name. Defaults to `<target>_v1`.
    * `:source_table` — source table name. Defaults to
      `telemetry_<source_stream>`.
    * `:database` — database to qualify all three object names with.
  """
  @spec create_view(module(), keyword()) :: String.t()
  def create_view(module, opts \\ []) do
    target = Keyword.get_lazy(opts, :target, fn -> default_target(module) end)
    source_table = Keyword.get_lazy(opts, :source_table, fn -> default_source(module) end)
    db = Keyword.get(opts, :database)

    create_table(module, target, db) <>
      "\n\n" <>
      create_mv(module, target, source_table, db)
  end

  @doc """
  Render the backfill `INSERT INTO … SELECT` statement, which
  re-aggregates rows already in the source table into the target.

  `from` is the inclusive lower bound on the source `ts` (`nil` for no
  lower bound).

  Options are those of `create_view/2`, plus:

    * `:until` — exclusive upper bound on `ts`. The materialized view
      aggregates every row inserted after it was created, so a backfill
      without an upper bound counts those rows a second time. Pass the
      moment the view started collecting.
  """
  @spec backfill_sql(module(), DateTime.t() | nil, keyword()) :: String.t()
  def backfill_sql(module, from \\ nil, opts \\ []) do
    target = Keyword.get_lazy(opts, :target, fn -> default_target(module) end)
    source_table = Keyword.get_lazy(opts, :source_table, fn -> default_source(module) end)
    db = Keyword.get(opts, :database)

    window =
      [
        from && "ts >= " <> SQL.datetime64_literal(from),
        opts[:until] && "ts < " <> SQL.datetime64_literal(opts[:until])
      ]
      |> Enum.filter(& &1)

    """
    INSERT INTO #{qualify(target, db)}
    SELECT
    #{select_state_cols(module)}
    FROM #{source_expr(module, qualify(source_table, db), window)}
    GROUP BY #{group_by_cols(module)};\
    """
  end

  @doc "Render `CREATE TABLE` for the segment's target."
  @spec create_table(module(), String.t(), String.t() | nil) :: String.t()
  def create_table(module, target, db \\ nil) do
    columns =
      ["bucket DateTime('UTC')" | dimension_columns(module) ++ metric_state_columns(module)]
      |> Enum.map_join(",\n", &("    " <> &1))

    base = """
    CREATE TABLE IF NOT EXISTS #{qualify(target, db)} (
    #{columns}
    )
    ENGINE = AggregatingMergeTree
    ORDER BY (#{group_by_cols(module)})\
    """

    base
    |> append_ttl(ttl_from_retention(Info.retention(module)))
    |> Kernel.<>(";")
  end

  @doc "Render `CREATE MATERIALIZED VIEW` for the segment."
  @spec create_mv(module(), String.t(), String.t(), String.t() | nil) :: String.t()
  def create_mv(module, target, source_table, db \\ nil) do
    """
    CREATE MATERIALIZED VIEW IF NOT EXISTS #{qualify(target <> "_mv", db)}
    TO #{qualify(target, db)}
    AS SELECT
    #{select_state_cols(module)}
    FROM #{source_expr(module, qualify(source_table, db), [])}
    GROUP BY #{group_by_cols(module)};\
    """
  end

  @doc """
  Render the statement that removes a target table's materialized view,
  which stops rows from being rolled up into it. The target table and
  what it holds are left alone. Safe to run when the view is already
  gone.

  This is what pausing and retiring a segment come down to in
  ClickHouse; `create_mv/4` (or `create_view/2`) brings a paused
  segment's view back.

      iex> SootSegments.ClickHouse.DDL.drop_mv("segment_vibration_p95_v1")
      "DROP VIEW IF EXISTS segment_vibration_p95_v1_mv;"
  """
  @spec drop_mv(String.t(), String.t() | nil) :: String.t()
  def drop_mv(target, db \\ nil), do: "DROP VIEW IF EXISTS #{qualify(target <> "_mv", db)};"

  # ─── helpers ──────────────────────────────────────────────────────────

  defp default_target(module), do: Info.target(module) <> "_v1"

  defp default_source(module),
    do: "telemetry_" <> Atom.to_string(Info.source_stream(module))

  defp qualify(table, nil), do: table
  defp qualify(table, db), do: "#{db}.#{table}"

  defp dimension_columns(module) do
    Enum.map(Info.dimensions(module), &"#{&1.name} LowCardinality(String)")
  end

  defp metric_state_columns(module) do
    Enum.map(Info.metrics(module), &"#{&1.name}_state #{SQL.state_type(&1)}")
  end

  defp select_state_cols(module) do
    bucket = "#{SQL.bucket_expr(Info.granularity(module))} AS bucket"
    dims = Enum.map(Info.dimensions(module), &SQL.dimension_expr(&1.name))
    metrics = Enum.map(Info.metrics(module), &"#{SQL.state_expr(&1)} AS #{&1.name}_state")

    Enum.map_join([bucket | dims ++ metrics], ",\n", &("    " <> &1))
  end

  defp group_by_cols(module) do
    Enum.map_join(["bucket" | Enum.map(Info.dimensions(module), & &1.name)], ", ", &to_string/1)
  end

  # The filter runs in a subquery so its column references resolve to
  # the source table. In the outer SELECT a dimension alias shadows the
  # source column of the same name (ClickHouse substitutes aliases in
  # WHERE), which would turn `fw IS NULL` into `ifNull(…) IS NULL`.
  defp source_expr(module, source, window) do
    where = SQL.where_clause(Info.filter(module), Info.raw_where(module))

    case {where, window} do
      {"", []} -> source
      {"", window} -> "(SELECT * FROM #{source} WHERE #{Enum.join(window, " AND ")})"
      {where, window} -> "(SELECT * FROM #{source} #{Enum.join([where | window], " AND ")})"
    end
  end

  defp append_ttl(sql, nil), do: sql
  defp append_ttl(sql, expr), do: sql <> "\nTTL " <> expr

  # The segment verifier guarantees a single `days:` / `months:` /
  # `years:` pair when retention is set.
  defp ttl_from_retention([]), do: nil
  defp ttl_from_retention(days: n), do: "bucket + INTERVAL #{n} DAY"
  defp ttl_from_retention(months: n), do: "bucket + INTERVAL #{n} MONTH"
  defp ttl_from_retention(years: n), do: "bucket + INTERVAL #{n} YEAR"
end
