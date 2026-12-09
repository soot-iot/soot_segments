defmodule Mix.Tasks.SootSegments.Backfill do
  @shortdoc "Roll a time window of the source table up into a segment"

  @moduledoc """
  Re-aggregate the rows of the source table whose `ts` lies in a window
  into the segment's current table, in ClickHouse.

      mix soot_segments.backfill --segment MyApp.Segments.VibrationP95 \\
            --from 2026-04-01T00:00:00Z --until 2026-04-02T06:30:00Z

  You rarely need this. `mix soot_segments.migrate` backfills a segment
  when it creates it, bounded by what was in the source table at that
  moment. This task is for the window a view did not cover: the time a
  segment was paused, or the history of a segment that was created
  with `--no-backfill`.

  It counts every source row in the window, whether or not the view has
  rolled it up already. Choose the window so that it holds only rows
  the view did not see: rows are in the window by their `ts`, the view
  saw them by when they were inserted, and a device that uploads late
  has rows with an old `ts` inserted now. While the view exists, an
  open-ended window always overlaps with it, so `--until` is required.

  ## Options

    * `--segment MODULE` — the segment. May be left out when the
      application lists exactly one.
    * `--from TIME` — inclusive lower bound on `ts`, ISO 8601 with an
      offset. Without it, from the beginning.
    * `--until TIME` — exclusive upper bound on `ts`.
    * `--dry-run` — print the statement without running it.
    * `--database NAME`, `--source-table NAME` — as for
      `mix soot_segments.migrate`.
  """

  use Mix.Task

  alias Mix.Tasks.SootSegments.GenMigrations
  alias SootSegments.ClickHouse.Migrator
  alias SootSegments.Segment.Info

  @switches [
    segment: :string,
    from: :string,
    until: :string,
    database: :string,
    source_table: :string,
    dry_run: :boolean
  ]

  @impl Mix.Task
  def run(args) do
    GenMigrations.start_app!()
    {opts, _} = OptionParser.parse!(args, strict: @switches)

    module = GenMigrations.one_segment!(opts)
    from = GenMigrations.datetime!(opts, :from)

    until =
      GenMigrations.datetime!(opts, :until) ||
        Mix.raise(
          "--until <time> is required: without an upper bound the backfill also reads the " <>
            "rows the view has rolled up already and counts them twice"
        )

    migrator_opts =
      opts
      |> Keyword.take([:database, :dry_run])
      |> Keyword.merge(
        from: from,
        until: until,
        source_tables: GenMigrations.source_tables([module], opts)
      )

    case Migrator.backfill(module, migrator_opts) do
      {:ok, statement} ->
        verb = if opts[:dry_run], do: "would roll up", else: "rolled up"

        Mix.shell().info(
          "#{Info.name(module)}: #{verb} the source rows with ts " <>
            "#{if from, do: "from #{DateTime.to_iso8601(from)} ", else: ""}" <>
            "until #{DateTime.to_iso8601(until)}"
        )

        if opts[:dry_run], do: Mix.shell().info(statement)

      {:error, reason} ->
        Mix.raise("#{inspect(module)}: #{Migrator.describe_error(reason)}")
    end
  end
end
