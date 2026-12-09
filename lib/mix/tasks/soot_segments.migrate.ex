defmodule Mix.Tasks.SootSegments.Migrate do
  @shortdoc "Create the ClickHouse tables and views of the segments, and backfill new ones"

  @moduledoc """
  Bring ClickHouse in line with the application's segments.

      mix soot_segments.migrate
      mix soot_segments.migrate --dry-run
      mix soot_segments.migrate --segment MyApp.Segments.VibrationP95 --no-backfill

  Without `--segment` it works on the modules listed under
  `config :soot_segments, segments: [...]`. It connects to ClickHouse
  with `config :soot_segments, clickhouse: [...]` when that is set and
  otherwise with the settings `mix soot_telemetry.migrate` uses.

  For each segment it registers the definition (a changed definition
  becomes a new version with a table of its own), then, following the
  segment's stored status:

    * `:active` — creates the version's table and materialized view if
      they are missing. For a view it creates together with its table
      (a new segment, or a new version) it also rolls up the rows that
      were in the source table before the view existed, exactly once,
      and says whether it could prove that; see "Backfill" below.
    * `:paused` — makes sure the table exists and drops the view.
    * `:retired` — drops the view of every version. No table is ever
      dropped.

  It is safe to run any number of times: what exists is left alone and
  reported as `up to date`. The source table has to exist; for a
  `soot_telemetry` stream run `mix soot_telemetry.migrate` first.

  ## Backfill

  A view only sees rows inserted after it exists. The backfill covers
  the rest, bounded by the source table's parts rather than by time, so
  late uploads of old samples are counted once like everything else.
  `SootSegments.ClickHouse.Migrator` describes how, and the cases in
  which the result is reported as not exact (rows were being inserted
  at the very moment the view was created and stayed that way for
  every attempt; the source is not a non-replicated `MergeTree` table).

  A resumed segment is not backfilled automatically; the rows that
  arrived while it was paused are added with
  `mix soot_segments.backfill --from ... --until ...`.

  ## Options

    * `--segment MODULE` — a segment module; repeat for several.
    * `--dry-run` — print the statements without running or registering
      anything.
    * `--no-backfill` — create views without rolling up existing rows.
    * `--drop-old-views` — also drop the views of versions that are no
      longer current. Their tables stay.
    * `--database NAME` — qualify table and view names with this
      database. Default: the connection's database.
    * `--source-table NAME` — the source table, when it is not
      `telemetry_<source_stream>`. Only with a single `--segment`.
  """

  use Mix.Task

  alias Mix.Tasks.SootSegments.GenMigrations
  alias SootSegments.ClickHouse.Migrator
  alias SootSegments.Segment.Info

  @switches [
    segment: [:string, :keep],
    database: :string,
    source_table: :string,
    dry_run: :boolean,
    backfill: :boolean,
    drop_old_views: :boolean
  ]

  @impl Mix.Task
  def run(args) do
    GenMigrations.start_app!()
    {opts, _} = OptionParser.parse!(args, strict: @switches)

    segments = GenMigrations.segments!(opts)
    dry_run? = Keyword.get(opts, :dry_run, false)

    migrator_opts =
      opts
      |> Keyword.take([:database, :dry_run, :backfill, :drop_old_views])
      |> Keyword.merge(source_tables: GenMigrations.source_tables(segments, opts))

    case Migrator.migrate(segments, migrator_opts) do
      {:error, {:unreachable, message}} ->
        Mix.raise(
          message <>
            "\nThe connection comes from `config :soot_segments, clickhouse:` or, without " <>
            "it, from soot_telemetry's settings (SOOT_CH_URL, SOOT_CH_USER, " <>
            "SOOT_CH_PASSWORD and SOOT_CH_DATABASE in a generated application)."
        )

      {status, results} ->
        Enum.each(results, &report(&1, dry_run?))

        if status == :error do
          Mix.raise("some segments could not be migrated; see above")
        end
    end
  end

  defp report(%{action: :error} = result, _dry_run?) do
    Mix.shell().error("#{label(result)}: #{Migrator.describe_error(result.error)}")
  end

  defp report(result, dry_run?) do
    Mix.shell().info("#{label(result)}: #{summary(result, dry_run?)}")

    if dry_run? do
      Enum.each(result.statements, &Mix.shell().info(indent(&1)))
    end

    Enum.each(notes(result), &Mix.shell().info("  " <> &1))
  end

  defp label(%{target: nil} = result), do: inspect(result.module)
  defp label(result), do: "#{result.target} (#{inspect(result.module)})"

  defp summary(%{action: :none} = result, _dry_run?) do
    case result.status do
      :active -> "up to date"
      :paused -> "up to date (paused: table kept, no view)"
      :retired -> "up to date (retired: no views)"
    end
  end

  defp summary(result, dry_run?) do
    {done, would, rest} =
      case {result.action, result.status} do
        {:create, :paused} ->
          {"created", "would create", "the table; no view, the segment is paused"}

        {:create, _} ->
          {"created", "would create", "table and view over #{result.source}"}

        {:create_view, _} ->
          {"created", "would create", "the view over #{result.source} again"}

        {:drop_view, :paused} ->
          {"dropped", "would drop", "the view; the segment is paused"}

        {:drop_view, :retired} ->
          {"dropped", "would drop", "the views; the segment is retired"}

        {:drop_view, _} ->
          {"dropped", "would drop", "the views of older versions"}

        {:alter, _} ->
          {"gave", "would give", "the table a deduplication log"}
      end

    if(dry_run?, do: would, else: done) <> " " <> rest
  end

  defp notes(result) do
    Enum.filter(
      result.notes ++
        [
          Migrator.describe_backfill(result),
          result.action == :create_view &&
            "Rows inserted into #{result.source} while there was no view are not in it. " <>
              "`mix soot_segments.backfill --segment #{inspect(result.module)} --from <time> " <>
              "--until <time>` adds them by `ts`.",
          result.old_views != [] &&
            "Older versions still collect through #{Enum.join(result.old_views, ", ")}; " <>
              "`mix soot_segments.migrate --drop-old-views` drops those views " <>
              "(#{Info.name(result.module)}'s tables stay)."
        ],
      & &1
    )
  end

  defp indent(statement),
    do: "  " <> (statement |> String.trim_trailing() |> String.replace("\n", "\n  "))
end
