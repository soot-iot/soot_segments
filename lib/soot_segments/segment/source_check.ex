defmodule SootSegments.Segment.SourceCheck do
  @moduledoc """
  Checks a segment against the `soot_telemetry` stream it rolls up.

  `soot_telemetry` is not a dependency of this library. Everything here
  is a no-op unless the host application has it, in which case a stream
  module's fields are read through `SootTelemetry.Stream.Info`.

  ## When it runs

    * **At compile time**, when `source_stream` names the stream
      *module* (`source_stream MyApp.Telemetry.Vibration`). A mismatch
      is a compile error on the segment, and the segment is recompiled
      when the stream changes.
    * **At registration** (`SootSegments.Registry.register/1`, so also
      in the mix tasks), when `source_stream` is only the stream's
      *name*. The module is looked up by that name among
      `config :soot_telemetry, streams: [...]`; a mismatch is
      `{:error, {:source_mismatch, stream_module, messages}}`. A name no
      configured stream declares is not checked: it may be a table
      `soot_telemetry` does not manage (see `--source-table`).

  ## What is checked

    * the stream declares `ts` as a timestamp (`:timestamp_s`,
      `:timestamp_ms` or `:timestamp_us`): every bucket is cut from it;
    * every `dimension` is a declared field (any type; it is stored as
      its string form);
    * every metric `column` is a declared integer or float field
      (it is cast with `toFloat64`);
    * every `filter` key is a declared field and its value fits the
      field's type: a string or atom for `:string` / `:binary`, an
      integer for the integer types (not negative for the unsigned
      ones), a number for the float types, `true` / `false` for `:bool`,
      and a string for the timestamp types and `:date32` (ClickHouse
      parses the literal).

  `raw_where` is passed through as written and is not checked.
  """

  alias SootSegments.Segment.Info

  @compile {:no_warn_undefined, [SootTelemetry, SootTelemetry.Stream.Info]}

  @signed [:int8, :int16, :int32, :int64]
  @unsigned [:uint8, :uint16, :uint32, :uint64]
  @floats [:float32, :float64]
  @timestamps [:timestamp_s, :timestamp_ms, :timestamp_us]

  @typedoc "What a segment asks of its source, as plain data."
  @type definition :: %{
          dimensions: [atom()],
          metric_columns: [{metric :: atom(), column :: atom()}],
          filter: keyword()
        }

  @doc """
  Whether `module` is a compiled `soot_telemetry` stream. Always `false`
  when `soot_telemetry` is not available.
  """
  @spec stream?(module()) :: boolean()
  def stream?(module) when is_atom(module) do
    Code.ensure_loaded?(SootTelemetry.Stream.Info) and
      match?({:module, _}, Code.ensure_compiled(module)) and
      function_exported?(module, :spark_dsl_config, 0) and
      SootTelemetry.Stream in Spark.extensions(module)
  end

  @doc "The stream's name (`telemetry_stream do name … end`)."
  @spec stream_name(module()) :: atom()
  def stream_name(stream), do: SootTelemetry.Stream.Info.name(stream)

  @doc """
  The configured stream module (`config :soot_telemetry, streams:`)
  whose name is `name`, or `nil`.
  """
  @spec find_stream(atom()) :: module() | nil
  def find_stream(name) when is_atom(name) do
    if Code.ensure_loaded?(SootTelemetry) and Code.ensure_loaded?(SootTelemetry.Stream.Info) do
      Enum.find(SootTelemetry.streams(), &(stream?(&1) and stream_name(&1) == name))
    end
  end

  @doc "The `t:definition/0` of a compiled segment module."
  @spec definition(module()) :: definition()
  def definition(segment) do
    %{
      dimensions: Enum.map(Info.dimensions(segment), & &1.name),
      metric_columns:
        for(%{name: name, column: column} <- Info.metrics(segment), column, do: {name, column}),
      filter: Info.filter(segment)
    }
  end

  @doc """
  Check a compiled segment module against the stream registered under
  its `source_stream` name. `:ok` when there is no such stream.
  """
  @spec check_registered(module()) :: :ok | {:error, {:source_mismatch, module(), [String.t()]}}
  def check_registered(segment) do
    with stream when not is_nil(stream) <- find_stream(Info.source_stream(segment)),
         [_ | _] = messages <- check(stream, definition(segment)) do
      {:error, {:source_mismatch, stream, messages}}
    else
      _ -> :ok
    end
  end

  @doc """
  Every way `definition` does not fit `stream`, as messages; `[]` when
  it fits.
  """
  @spec check(module(), definition()) :: [String.t()]
  def check(stream, definition) do
    fields = Map.new(SootTelemetry.Stream.Info.fields(stream), &{&1.name, &1.type})

    List.flatten([
      ts(fields),
      Enum.map(definition.dimensions, &dimension(&1, fields)),
      Enum.map(definition.metric_columns, &metric(&1, fields)),
      Enum.map(definition.filter, &filter(&1, fields))
    ])
  end

  defp ts(%{ts: type}) when type in @timestamps, do: []

  defp ts(%{ts: type}),
    do: ["field :ts is #{inspect(type)}; buckets are cut from a timestamp `ts`"]

  defp ts(_), do: ["the stream declares no :ts field; buckets are cut from `ts`"]

  defp dimension(name, fields) do
    if Map.has_key?(fields, name),
      do: [],
      else: ["dimension #{inspect(name)} is not a field of the stream#{declared(fields)}"]
  end

  defp metric({metric, column}, fields) do
    case fields do
      %{^column => type} when type in @signed or type in @unsigned or type in @floats ->
        []

      %{^column => type} ->
        [
          "metric #{inspect(metric)} aggregates #{inspect(column)}, which is #{inspect(type)}; " <>
            "a metric column must be an integer or float field"
        ]

      _ ->
        [
          "metric #{inspect(metric)} aggregates #{inspect(column)}, which is not a field of " <>
            "the stream#{declared(fields)}"
        ]
    end
  end

  defp filter({key, value}, fields) do
    case fields do
      %{^key => type} ->
        if fits?(type, value),
          do: [],
          else: [
            "filter #{inspect(key)}: #{inspect(value)} cannot be compared with a " <>
              "#{inspect(type)} field (expected #{expected(type)})"
          ]

      _ ->
        ["filter #{inspect(key)} is not a field of the stream#{declared(fields)}"]
    end
  end

  defp fits?(type, value) when type in [:string, :binary],
    do: is_binary(value) or (is_atom(value) and not is_boolean(value))

  defp fits?(type, value) when type in @signed, do: is_integer(value)
  defp fits?(type, value) when type in @unsigned, do: is_integer(value) and value >= 0
  defp fits?(type, value) when type in @floats, do: is_number(value)
  defp fits?(:bool, value), do: is_boolean(value)
  defp fits?(_temporal, value), do: is_binary(value)

  defp expected(type) when type in [:string, :binary], do: "a string or atom"
  defp expected(type) when type in @signed, do: "an integer"
  defp expected(type) when type in @unsigned, do: "a non-negative integer"
  defp expected(type) when type in @floats, do: "a number"
  defp expected(:bool), do: "true or false"
  defp expected(_temporal), do: "a string ClickHouse can parse as the value"

  defp declared(fields) do
    " (declared: " <>
      (fields |> Map.keys() |> Enum.sort() |> Enum.map_join(", ", &inspect/1)) <> ")"
  end
end
