defmodule SootSegments.Segment.Transformers.ValidateDefinition do
  @moduledoc """
  Rejects, at compile time, a segment that cannot be rendered to valid
  ClickHouse SQL:

    * no `metric` at all;
    * a name (segment, source stream, dimension, metric, metric column,
      filter key, `target`) that is not a plain identifier
      (`[A-Za-z_][A-Za-z0-9_]*`) — names are written into the SQL
      unquoted;
    * a duplicated dimension or metric name, a dimension or metric called
      `bucket`, or a dimension whose name is a metric's name or a
      metric's `<name>_state` column;
    * `:count` with a `column`; any other aggregation without one;
    * `:quantile` without a `q` strictly between 0 and 1; `q` on any
      other aggregation;
    * a `retention` that is not a single `days:` / `months:` / `years:`
      pair with a positive integer;
    * a `filter` value that is not a string, number, boolean or non-nil
      atom.
  """

  use Spark.Dsl.Transformer

  alias Spark.Dsl.Transformer
  alias Spark.Error.DslError

  @identifier ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/
  @retention_units [:days, :months, :years]

  @impl true
  def transform(dsl_state) do
    module = Transformer.get_persisted(dsl_state, :module)
    dimensions = Transformer.get_entities(dsl_state, [:segment, :dimensions])
    metrics = Transformer.get_entities(dsl_state, [:segment, :metrics])
    opt = fn key, default -> Transformer.get_option(dsl_state, [:segment], key, default) end

    checks =
      [
        identifier(opt.(:name, nil), [:segment, :name]),
        identifier(opt.(:source_stream, nil), [:segment, :source_stream]),
        target(opt.(:target, nil)),
        retention(opt.(:retention, [])),
        Enum.map(opt.(:filter, []), &filter_pair/1),
        metrics_present(metrics),
        Enum.map(dimensions, &identifier(&1.name, [:segment, :dimensions, &1.name])),
        Enum.map(metrics, &metric/1),
        names(dimensions, metrics)
      ]

    case checks |> List.flatten() |> Enum.find(&(&1 != :ok)) do
      nil ->
        :ok

      {:error, message, path} ->
        {:error, DslError.exception(message: message, path: path, module: module)}
    end
  end

  defp identifier(name, path) do
    if Regex.match?(@identifier, to_string(name)) do
      :ok
    else
      {:error,
       "#{inspect(name)} is not a plain identifier ([A-Za-z_][A-Za-z0-9_]*); " <>
         "names are written into the generated SQL unquoted", path}
    end
  end

  defp target(nil), do: :ok
  defp target(target), do: identifier(target, [:segment, :target])

  defp retention([]), do: :ok
  defp retention([{unit, n}]) when unit in @retention_units and is_integer(n) and n > 0, do: :ok

  defp retention(other) do
    {:error,
     "retention must be a single `days:`, `months:` or `years:` pair with a positive " <>
       "integer, got: #{inspect(other)}", [:segment, :retention]}
  end

  defp filter_pair({key, value}) do
    path = [:segment, :filter, key]

    cond do
      identifier(key, path) != :ok ->
        identifier(key, path)

      is_binary(value) or is_number(value) or (is_atom(value) and not is_nil(value)) ->
        :ok

      true ->
        {:error,
         "filter value for #{inspect(key)} must be a string, number, boolean or atom, " <>
           "got: #{inspect(value)}. Use `raw_where` for anything else (e.g. `IS NULL`)", path}
    end
  end

  defp metrics_present([]),
    do: {:error, "a segment needs at least one metric", [:segment, :metrics]}

  defp metrics_present(_), do: :ok

  defp metric(%{name: name} = metric) do
    path = [:segment, :metrics, name]

    with :ok <- identifier(name, path),
         :ok <- metric_column(metric, path) do
      metric_q(metric, path)
    end
  end

  defp metric_column(%{aggregation: :count, column: nil}, _path), do: :ok

  defp metric_column(%{aggregation: :count, name: name}, path),
    do: {:error, "metric #{inspect(name)}: `:count` counts rows and takes no `column`", path}

  defp metric_column(%{aggregation: aggregation, column: nil, name: name}, path) do
    {:error, "metric #{inspect(name)}: `#{inspect(aggregation)}` needs a `column`", path}
  end

  defp metric_column(%{column: column}, path), do: identifier(column, path)

  defp metric_q(%{aggregation: :quantile, q: q}, _path) when is_float(q) and q > 0 and q < 1,
    do: :ok

  defp metric_q(%{aggregation: :quantile, name: name, q: q}, path) do
    {:error,
     "metric #{inspect(name)}: `:quantile` needs a `q` strictly between 0 and 1, " <>
       "got: #{inspect(q)}", path}
  end

  defp metric_q(%{q: nil}, _path), do: :ok

  defp metric_q(%{name: name, aggregation: aggregation}, path) do
    {:error,
     "metric #{inspect(name)}: `q` only applies to `:quantile`, not `#{inspect(aggregation)}`",
     path}
  end

  defp names(dimensions, metrics) do
    dimension_names = Enum.map(dimensions, & &1.name)
    metric_names = Enum.map(metrics, & &1.name)
    state_columns = Enum.map(metric_names, &:"#{&1}_state")

    [
      duplicates(dimension_names, "dimension", [:segment, :dimensions]),
      duplicates(metric_names, "metric", [:segment, :metrics]),
      reserved(dimension_names, "dimension", [:segment, :dimensions]),
      reserved(metric_names, "metric", [:segment, :metrics]),
      Enum.map(dimension_names, fn name ->
        if name in metric_names or name in state_columns do
          {:error,
           "dimension #{inspect(name)} collides with a metric name or a metric's " <>
             "`<name>_state` column", [:segment, :dimensions, name]}
        else
          :ok
        end
      end)
    ]
  end

  defp duplicates(names, kind, path) do
    case names -- Enum.uniq(names) do
      [] ->
        :ok

      [name | _] ->
        {:error, "#{kind} #{inspect(name)} is declared more than once", path ++ [name]}
    end
  end

  defp reserved(names, kind, path) do
    if :bucket in names do
      {:error, "`bucket` is the time-bucket column and cannot be a #{kind} name",
       path ++ [:bucket]}
    else
      :ok
    end
  end
end
