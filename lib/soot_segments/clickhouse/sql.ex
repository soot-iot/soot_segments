defmodule SootSegments.ClickHouse.SQL do
  @moduledoc """
  Pure helpers shared between the MV compiler, the backfill SQL
  generator, and the query helpers.

  - Granularity → ClickHouse time-bucket expression.
  - Aggregation → `<Fn>State` (for MV insertion) and `<Fn>Merge` (for
    SELECT) variants.
  - Filter keyword list + raw_where → `WHERE …` predicate.
  - Literals: quoted values and UTC timestamps.

  ## Metric types

  Every aggregated column is cast with `toNullable(toFloat64(col))`
  before it reaches the aggregate function, and every state column is
  declared over `Nullable(Float64)`. ClickHouse refuses to insert an
  aggregate state into a column whose argument type differs in any way
  (`Float32` vs `Float64`, `Nullable` vs not), so the cast is what lets
  one target-table layout work for every numeric telemetry column,
  required or optional. `NULL` inputs are skipped by the aggregate; a
  bucket with no non-`NULL` input reads back as `NULL`.

  All functions are pure; no I/O.
  """

  alias SootSegments.Segment.Metric

  @bucket_fns %{
    minute: "toStartOfMinute",
    five_minute: "toStartOfFiveMinute",
    hour: "toStartOfHour",
    day: "toStartOfDay"
  }

  @doc "ClickHouse time-bucket function for the given granularity."
  @spec bucket_fn(atom()) :: String.t()
  def bucket_fn(granularity), do: Map.fetch!(@bucket_fns, granularity)

  @doc """
  The bucket expression over the source `ts` column. Buckets are cut in
  UTC whatever the server's or the column's time zone is, so `:day`
  buckets start at 00:00 UTC.

      iex> SootSegments.ClickHouse.SQL.bucket_expr(:hour)
      "toStartOfHour(ts, 'UTC')"
  """
  @spec bucket_expr(atom()) :: String.t()
  def bucket_expr(granularity), do: "#{bucket_fn(granularity)}(ts, 'UTC')"

  @doc """
  Render the `<Fn>State` expression used in the MV's SELECT (so that
  partial aggregation state is materialised, then merged at query time).
  """
  @spec state_expr(Metric.t()) :: String.t()
  def state_expr(%{aggregation: :count}), do: "countState()"

  def state_expr(%{aggregation: :quantile, column: c, q: q}) when is_float(q),
    do: "quantileTDigestState(#{q})(#{value_expr(c)})"

  def state_expr(%{aggregation: agg, column: c}) when agg in [:sum, :avg, :min, :max],
    do: "#{agg}State(#{value_expr(c)})"

  @doc """
  Render the `<Fn>Merge` expression used in queries that read the MV.
  Pairs with `state_expr/1`.
  """
  @spec merge_expr(Metric.t()) :: String.t()
  def merge_expr(%{aggregation: :quantile, name: n, q: q}),
    do: "quantileTDigestMerge(#{q})(#{n}_state) AS #{n}"

  def merge_expr(%{aggregation: agg, name: n}) when agg in [:count, :sum, :avg, :min, :max],
    do: "#{agg}Merge(#{n}_state) AS #{n}"

  @doc """
  ClickHouse data type of the metric's state column in the target
  table. Matches what `state_expr/1` produces.
  """
  @spec state_type(Metric.t()) :: String.t()
  def state_type(%{aggregation: :count}), do: "AggregateFunction(count)"

  def state_type(%{aggregation: :quantile, q: q}) when is_float(q),
    do: "AggregateFunction(quantileTDigest(#{q}), Nullable(Float64))"

  def state_type(%{aggregation: agg}) when agg in [:sum, :avg, :min, :max],
    do: "AggregateFunction(#{agg}, Nullable(Float64))"

  @doc """
  The expression a dimension is stored as: its string form, with `NULL`
  mapped to the empty string. The target column is a non-nullable
  `LowCardinality(String)` sorting key, and a `NULL` reaching it would
  make ClickHouse reject the whole insert into the source table.
  """
  @spec dimension_expr(atom()) :: String.t()
  def dimension_expr(name), do: "ifNull(toString(#{name}), '') AS #{name}"

  @doc """
  Render the WHERE predicate from a keyword list of equality pairs and
  an optional raw clause. Returns an empty string when both are blank.
  """
  @spec where_clause(keyword(), String.t() | nil) :: String.t()
  def where_clause(filter, raw_where) do
    eq = Enum.map(filter, fn {col, value} -> "#{col} = #{quote_value(value)}" end)

    parts = eq ++ if(raw_where in [nil, ""], do: [], else: ["(#{raw_where})"])

    case parts do
      [] -> ""
      _ -> "WHERE " <> Enum.join(parts, " AND ")
    end
  end

  @doc """
  Quote a value for inclusion in SQL. Strings are single-quoted, with
  backslashes and single quotes backslash-escaped (ClickHouse reads `\\`
  as an escape character inside string literals).
  """
  @spec quote_value(term()) :: String.t()
  def quote_value(nil) do
    raise ArgumentError,
          "nil is not a valid filter value (SQL `= NULL` is never true; use `IS NULL` if needed)"
  end

  def quote_value(value) when is_binary(value) do
    escaped = value |> String.replace("\\", "\\\\") |> String.replace("'", "\\'")
    "'" <> escaped <> "'"
  end

  def quote_value(value) when is_integer(value) or is_float(value), do: to_string(value)
  def quote_value(true), do: "1"
  def quote_value(false), do: "0"
  def quote_value(value) when is_atom(value), do: quote_value(Atom.to_string(value))

  @doc """
  A UTC timestamp literal with microsecond precision, for comparing
  against the source `ts` column. ClickHouse does not parse ISO 8601
  strings (`…T…Z`) when comparing them with a `DateTime` column, so the
  value is rendered through `toDateTime64`.

      iex> SootSegments.ClickHouse.SQL.datetime64_literal(~U[2026-01-01 00:00:00Z])
      "toDateTime64('2026-01-01 00:00:00.000000', 6, 'UTC')"
  """
  @spec datetime64_literal(DateTime.t()) :: String.t()
  def datetime64_literal(%DateTime{} = dt) do
    utc = DateTime.shift_zone!(dt, "Etc/UTC")
    {microseconds, _precision} = utc.microsecond
    fraction = microseconds |> Integer.to_string() |> String.pad_leading(6, "0")

    "toDateTime64('#{Calendar.strftime(utc, "%Y-%m-%d %H:%M:%S")}.#{fraction}', 6, 'UTC')"
  end

  @doc """
  A UTC timestamp literal with second precision, for comparing against
  the `bucket` column. Sub-second parts are dropped.

      iex> SootSegments.ClickHouse.SQL.datetime_literal(~U[2026-04-25 00:00:00Z])
      "toDateTime('2026-04-25 00:00:00', 'UTC')"
  """
  @spec datetime_literal(DateTime.t()) :: String.t()
  def datetime_literal(%DateTime{} = dt) do
    utc = DateTime.shift_zone!(dt, "Etc/UTC")
    "toDateTime('#{Calendar.strftime(utc, "%Y-%m-%d %H:%M:%S")}', 'UTC')"
  end

  defp value_expr(column), do: "toNullable(toFloat64(#{column}))"
end
