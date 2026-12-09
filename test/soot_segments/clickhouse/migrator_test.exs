defmodule SootSegments.ClickHouse.MigratorTest do
  @moduledoc """
  `SootSegments.ClickHouse.Migrator` and the tasks around it against a
  real ClickHouse server; see `SootSegments.Test.ClickHouse`.

  The recurring check: what the segment adds up to equals a direct
  aggregate over the source table, for rows that were there before the
  view and rows inserted after.
  """

  use ExUnit.Case, async: false

  @moduletag :clickhouse

  alias SootSegments.ClickHouse.Migrator
  alias SootSegments.{Query, SegmentRow, SegmentVersion}
  alias SootSegments.Test.ClickHouse
  alias SootSegments.Test.Factories
  alias SootSegments.Test.Fixtures
  alias SootSegments.Test.Fixtures.Streams

  @date ClickHouse.date(0)
  @prev_date ClickHouse.date(-1)

  setup do
    Factories.reset!()
    {conn, database} = ClickHouse.start!()
    ClickHouse.run!(conn, SootTelemetry.ClickHouse.DDL.create_table(Streams.Vibration))
    %{conn: conn, database: database}
  end

  # One INSERT (so one part) of `rows`: `{time, device, tenant, axis_x}`.
  defp insert!(conn, rows, settings \\ []) do
    values =
      Enum.map_join(rows, ", ", fn {ts, device, tenant, axis_x} ->
        "('#{ts}', '#{device}', '#{tenant}', #{axis_x})"
      end)

    Ch.query!(
      conn,
      "INSERT INTO telemetry_vibration (ts, device_id, tenant_id, axis_x) VALUES " <> values,
      %{},
      settings: settings
    )
  end

  defp migrate!(conn, modules, opts \\ []) do
    {:ok, results} = Migrator.migrate(modules, [conn: conn] ++ opts)
    results
  end

  # What the source holds for the fixture segment's filter.
  defp source(conn) do
    [row] =
      ClickHouse.select!(
        conn,
        "SELECT count() AS samples, sum(toFloat64(axis_x)) AS total " <>
          "FROM telemetry_vibration WHERE tenant_id = 'acme'"
      )

    row
  end

  # The same two numbers from the segment's table.
  defp segment(conn, target \\ "segment_vibration_p95_v1") do
    [row] =
      ClickHouse.select!(
        conn,
        "SELECT toUInt64(sum(n)) AS samples, sum(n * mean) AS total FROM (" <>
          "SELECT countMerge(samples_state) AS n, avgMerge(axis_x_avg_state) AS mean " <>
          "FROM #{target} GROUP BY bucket, tenant_id, device_id)"
      )

    row
  end

  defp tables(conn, database) do
    conn
    |> ClickHouse.select!(
      "SELECT name FROM system.tables WHERE database = '#{database}' " <>
        "AND name LIKE 'segment_%' ORDER BY name"
    )
    |> Enum.map(& &1["name"])
  end

  defp seed!(conn) do
    insert!(conn, [
      {"#{@prev_date} 09:00:00", "d1", "acme", 100.0},
      {"#{@date} 10:05:00", "d1", "acme", 1.0}
    ])

    insert!(conn, [
      {"#{@date} 10:06:00", "d2", "acme", 4.0},
      {"#{@date} 10:06:00", "d9", "other", 50.0}
    ])
  end

  describe "a new segment" do
    test "is created and covers the rows from before and after its view exactly once",
         %{conn: conn, database: database} do
      seed!(conn)

      assert [%{action: :create, version: 1, backfill: backfill} = result] =
               migrate!(conn, [Fixtures.VibrationP95])

      assert %{status: :exact, rows: 4, attempts: 1} = backfill
      assert result.target == "segment_vibration_p95_v1"
      assert result.source == "telemetry_vibration"
      assert Migrator.describe_backfill(result) =~ "backfilled the 4 rows"

      assert tables(conn, database) ==
               ["segment_vibration_p95_v1", "segment_vibration_p95_v1_mv"]

      assert segment(conn) == source(conn)
      assert %{"samples" => 3, "total" => 105.0} = segment(conn)

      # Where the first rows came from is noted on the table.
      assert [%{"comment" => comment}] =
               ClickHouse.select!(
                 conn,
                 "SELECT comment FROM system.tables WHERE database = '#{database}' " <>
                   "AND name = 'segment_vibration_p95_v1'"
               )

      assert comment =~ "soot_segments vibration_p95: backfill exact"
      assert comment =~ "(4 rows)"

      # After the view: a new sample, and a late upload of samples that
      # are older than everything the backfill read.
      insert!(conn, [{"#{@date} 11:00:00", "d1", "acme", 7.0}])

      insert!(conn, [
        {"#{@prev_date} 08:00:00", "d2", "acme", 2.0},
        {"#{@prev_date} 08:01:00", "d2", "acme", 3.0}
      ])

      assert segment(conn) == source(conn)
      assert %{"samples" => 6, "total" => 117.0} = segment(conn)
    end

    test "running it again changes nothing", %{conn: conn, database: database} do
      seed!(conn)
      migrate!(conn, [Fixtures.VibrationP95])
      before = {tables(conn, database), segment(conn)}

      assert [%{action: :none, statements: [], backfill: nil, status: :active}] =
               migrate!(conn, [Fixtures.VibrationP95])

      assert {tables(conn, database), segment(conn)} == before
      assert [%{version: 1}] = SegmentVersion.for_segment!(:vibration_p95, authorize?: false)
    end

    test "an empty source needs no backfill", %{conn: conn} do
      assert [%{action: :create, backfill: %{status: :exact, rows: 0}} = result] =
               migrate!(conn, [Fixtures.VibrationP95])

      assert Migrator.describe_backfill(result) =~ "nothing to backfill"

      insert!(conn, [{"#{@date} 10:05:00", "d1", "acme", 1.0}])
      assert segment(conn) == source(conn)
    end

    test "the source survives a merge between the backfill and later inserts", %{conn: conn} do
      seed!(conn)
      migrate!(conn, [Fixtures.VibrationP95])
      insert!(conn, [{"#{@date} 11:00:00", "d1", "acme", 7.0}])
      Ch.query!(conn, "OPTIMIZE TABLE telemetry_vibration FINAL")
      Ch.query!(conn, "OPTIMIZE TABLE segment_vibration_p95_v1 FINAL")

      assert segment(conn) == source(conn)
    end

    test "backfill: false creates the view and leaves history out", %{conn: conn} do
      seed!(conn)

      assert [%{action: :create, backfill: %{status: :skipped, reason: :disabled}}] =
               migrate!(conn, [Fixtures.VibrationP95], backfill: false)

      insert!(conn, [{"#{@date} 11:00:00", "d1", "acme", 7.0}])
      assert %{"samples" => 1} = segment(conn)
    end

    test "dry_run registers nothing, creates nothing and lists the statements",
         %{conn: conn, database: database} do
      seed!(conn)

      assert [%{action: :create, version: 1, statements: [table, view, backfill]}] =
               migrate!(conn, [Fixtures.VibrationP95], dry_run: true)

      assert table =~ "CREATE TABLE IF NOT EXISTS segment_vibration_p95_v1"
      assert view =~ "CREATE MATERIALIZED VIEW IF NOT EXISTS segment_vibration_p95_v1_mv"
      assert backfill =~ "INSERT INTO segment_vibration_p95_v1"
      assert tables(conn, database) == []

      assert SegmentRow.get_by_name!(:vibration_p95, authorize?: false, not_found_error?: false) ==
               nil
    end

    test "a missing source table is an error that names the fix", %{conn: conn} do
      assert {:error, [%{action: :error, error: {:source_missing, "telemetry_power"}} = result]} =
               Migrator.migrate([Fixtures.PowerDaily], conn: conn)

      assert Migrator.describe_error(result.error) =~ "mix soot_telemetry.migrate"

      # A dry run shows the statements and says what is missing.
      assert [%{action: :create, statements: [_, _, _], notes: [note]}] =
               migrate!(conn, [Fixtures.PowerDaily], dry_run: true)

      assert note =~ "telemetry_power does not exist"
    end

    test "names are qualified with :database", %{conn: conn, database: database} do
      seed!(conn)

      assert [%{action: :create, target: target, backfill: %{status: :exact, rows: 4}}] =
               migrate!(conn, [Fixtures.VibrationP95], database: database)

      assert target == "#{database}.segment_vibration_p95_v1"
      assert segment(conn) == source(conn)
    end

    test "a source that is not a MergeTree table is not backfilled, and says so", %{conn: conn} do
      Ch.query!(conn, "CREATE TABLE vibration_log AS telemetry_vibration ENGINE = Log")

      assert [
               %{action: :create, backfill: %{status: :skipped, reason: {:engine, "Log"}}} =
                 result
             ] =
               migrate!(conn, [Fixtures.VibrationP95],
                 source_tables: %{vibration_p95: "vibration_log"}
               )

      assert Migrator.describe_backfill(result) =~ "not backfilled: vibration_log is a Log table"
    end
  end

  describe "inserts while the view is being created" do
    # Writers insert single rows as fast as `pause` allows while the
    # segment is migrated. Whatever the outcome says has to hold.
    defp with_writers(conn, pause, fun) do
      uri = URI.parse(ClickHouse.url!())
      [%{"db" => database}] = ClickHouse.select!(conn, "SELECT currentDatabase() AS db")
      stop = :atomics.new(1, [])

      options = [
        scheme: uri.scheme,
        hostname: uri.host,
        port: uri.port,
        database: database,
        pool_size: 1
      ]

      writers = for writer <- 1..4, do: Task.async(fn -> write(options, writer, pause, stop) end)

      Process.sleep(150)
      result = fun.()
      Process.sleep(150)
      :atomics.put(stop, 1, 1)
      Task.await_many(writers, 30_000)
      result
    end

    # Every row is different: identical blocks would be dropped by the
    # source table's deduplication.
    defp write(options, writer, pause, stop) do
      {:ok, conn} = Ch.start_link(options)

      Enum.find(Stream.iterate(0, &(&1 + 1)), fn n ->
        micro = n |> Integer.to_string() |> String.pad_leading(6, "0")
        insert!(conn, [{"#{@date} 10:00:00.#{micro}", "w#{writer}", "acme", 1.0}])
        if pause > 0, do: Process.sleep(pause)
        :atomics.get(stop, 1) == 1
      end)
    end

    defp assert_holds(conn, result) do
      %{"samples" => in_source} = source(conn)
      %{"samples" => in_segment} = segment(conn)

      case result.backfill do
        %{status: :exact} ->
          assert in_segment == in_source

        %{status: :inexact, reason: {:inserts_during_creation, window}} ->
          assert in_segment <= in_source
          assert in_source - in_segment <= window
          assert Migrator.describe_backfill(result) =~ "NOT known to be exact"
      end
    end

    test "with pauses between inserts a quiet moment is found and the result is exact",
         %{conn: conn} do
      seed!(conn)

      [result] =
        with_writers(conn, 40, fn -> migrate!(conn, [Fixtures.VibrationP95], attempts: 50) end)

      assert %{status: :exact} = result.backfill
      assert_holds(conn, result)
    end

    test "under constant inserts the result is exact or reported with a bound that holds",
         %{conn: conn} do
      seed!(conn)

      [result] =
        with_writers(conn, 0, fn -> migrate!(conn, [Fixtures.VibrationP95], attempts: 3) end)

      assert_holds(conn, result)
    end
  end

  describe "the writer's deduplication" do
    @retry [
      insert_deduplication_token: "batch-1",
      deduplicate_blocks_in_dependent_materialized_views: 1
    ]

    test "a batch sent twice after the view exists is rolled up once", %{conn: conn} do
      migrate!(conn, [Fixtures.VibrationP95])

      insert!(conn, [{"#{@date} 10:05:00", "d1", "acme", 1.0}], @retry)
      insert!(conn, [{"#{@date} 10:05:00", "d1", "acme", 1.0}], @retry)

      assert %{"samples" => 1} = source(conn)
      assert segment(conn) == source(conn)
    end

    # The case the documentation names as outside an exact backfill.
    test "a batch sent before the view and again after it is rolled up twice", %{conn: conn} do
      insert!(conn, [{"#{@date} 10:05:00", "d1", "acme", 1.0}], @retry)
      assert [%{backfill: %{status: :exact, rows: 1}}] = migrate!(conn, [Fixtures.VibrationP95])
      insert!(conn, [{"#{@date} 10:05:00", "d1", "acme", 1.0}], @retry)

      assert %{"samples" => 1} = source(conn)
      assert %{"samples" => 2} = segment(conn)
    end

    test "a target table without a deduplication log gets one", %{conn: conn} do
      ddl =
        Fixtures.VibrationP95
        |> SootSegments.ClickHouse.DDL.create_view(target: "segment_vibration_p95_v1")
        |> String.replace(~r/\nSETTINGS non_replicated_deduplication_window = \d+/, "")

      ClickHouse.run!(conn, ddl)

      assert [%{action: :alter, statements: [alter]}] = migrate!(conn, [Fixtures.VibrationP95])
      assert alter =~ "MODIFY SETTING non_replicated_deduplication_window"
      assert [%{action: :none}] = migrate!(conn, [Fixtures.VibrationP95])
    end
  end

  describe "a changed definition" do
    test "gets a new table, backfilled from the source, next to the old one",
         %{conn: conn, database: database} do
      seed!(conn)
      migrate!(conn, [Fixtures.VibrationP95])
      insert!(conn, [{"#{@date} 11:00:00", "d1", "acme", 7.0}])

      assert [%{action: :create, version: 2, backfill: %{status: :exact, rows: 5}} = result] =
               migrate!(conn, [Fixtures.VibrationP95V2])

      assert result.target == "segment_vibration_p95_v2"
      assert result.old_views == ["segment_vibration_p95_v1_mv"]

      insert!(conn, [{"#{@date} 11:30:00", "d1", "acme", 9.0}])

      assert segment(conn, "segment_vibration_p95_v2") == source(conn)
      assert segment(conn, "segment_vibration_p95_v1") == source(conn)

      # The new metric answers for the rows from before the change too.
      assert [%{"axis_x_p99" => p99}] =
               ClickHouse.select!(
                 conn,
                 Query.sql(Fixtures.VibrationP95V2,
                   dims: [],
                   metrics: [:axis_x_p99],
                   from: ClickHouse.at(-1, ~T[09:00:00]),
                   until: ClickHouse.at(-1, ~T[10:00:00])
                 )
               )

      assert p99 == 100.0

      assert [%{action: :drop_view, statements: [drop]}] =
               migrate!(conn, [Fixtures.VibrationP95V2], drop_old_views: true)

      assert drop == "DROP VIEW IF EXISTS segment_vibration_p95_v1_mv;"

      assert tables(conn, database) == [
               "segment_vibration_p95_v1",
               "segment_vibration_p95_v2",
               "segment_vibration_p95_v2_mv"
             ]

      assert [%{action: :none, old_views: []}] = migrate!(conn, [Fixtures.VibrationP95V2])
    end
  end

  describe "segment status" do
    defp row!, do: SegmentRow.get_by_name!(:vibration_p95, authorize?: false)

    test "pause drops the view, resume creates it again, backfill/2 fills the gap",
         %{conn: conn, database: database} do
      migrate!(conn, [Fixtures.VibrationP95])
      insert!(conn, [{"#{@date} 10:05:00", "d1", "acme", 1.0}])

      {:ok, _} = SegmentRow.pause(row!(), authorize?: false)

      assert [%{action: :drop_view, status: :paused}] = migrate!(conn, [Fixtures.VibrationP95])
      assert [%{action: :none, status: :paused}] = migrate!(conn, [Fixtures.VibrationP95])
      assert tables(conn, database) == ["segment_vibration_p95_v1"]

      insert!(conn, [{"#{@date} 10:10:00", "d1", "acme", 2.0}])
      assert %{"samples" => 1} = segment(conn)

      {:ok, _} = SegmentRow.resume(row!(), authorize?: false)

      assert [%{action: :create_view, backfill: nil, status: :active}] =
               migrate!(conn, [Fixtures.VibrationP95])

      insert!(conn, [{"#{@date} 10:20:00", "d1", "acme", 3.0}])
      assert %{"samples" => 2} = segment(conn)

      assert {:ok, statement} =
               Migrator.backfill(Fixtures.VibrationP95,
                 conn: conn,
                 from: ClickHouse.at(0, ~T[10:10:00]),
                 until: ClickHouse.at(0, ~T[10:20:00])
               )

      assert statement =~ "INSERT INTO segment_vibration_p95_v1"
      assert segment(conn) == source(conn)
    end

    test "a segment paused before its first migration gets a table and no view",
         %{conn: conn, database: database} do
      {:ok, %{segment: segment}} = SootSegments.Registry.register(Fixtures.VibrationP95)
      {:ok, _} = SegmentRow.pause(segment, authorize?: false)

      assert [%{action: :create, status: :paused, backfill: nil}] =
               migrate!(conn, [Fixtures.VibrationP95])

      assert tables(conn, database) == ["segment_vibration_p95_v1"]
    end

    test "retire drops the views of every version and keeps the tables",
         %{conn: conn, database: database} do
      migrate!(conn, [Fixtures.VibrationP95])
      migrate!(conn, [Fixtures.VibrationP95V2])
      {:ok, _} = SegmentRow.retire(row!(), authorize?: false)

      assert [%{action: :drop_view, status: :retired, statements: [_, _]}] =
               migrate!(conn, [Fixtures.VibrationP95V2])

      assert [%{action: :none, status: :retired}] = migrate!(conn, [Fixtures.VibrationP95V2])

      assert tables(conn, database) ==
               ["segment_vibration_p95_v1", "segment_vibration_p95_v2"]
    end

    test "backfill/2 refuses a segment without a table", %{conn: conn} do
      assert {:error, {:target_missing, "segment_vibration_p95_v1"}} =
               Migrator.backfill(Fixtures.VibrationP95,
                 conn: conn,
                 until: ClickHouse.at(0, ~T[10:20:00])
               )
    end
  end

  describe "the mix tasks" do
    setup %{database: database} do
      uri = URI.parse(ClickHouse.url!())

      Application.put_env(:soot_segments, :clickhouse,
        scheme: uri.scheme,
        hostname: uri.host,
        port: uri.port,
        database: database
      )

      Application.put_env(:soot_segments, :segments, [Fixtures.VibrationP95])
      Mix.shell(Mix.Shell.Process)

      on_exit(fn ->
        Application.delete_env(:soot_segments, :clickhouse)
        Application.delete_env(:soot_segments, :segments)
        Mix.shell(Mix.Shell.IO)
      end)
    end

    defp output do
      receive do
        {:mix_shell, _kind, [line]} -> line <> "\n" <> output()
      after
        0 -> ""
      end
    end

    test "mix soot_segments.migrate works on the configured segments and says what it did",
         %{conn: conn} do
      seed!(conn)

      Mix.Tasks.SootSegments.Migrate.run(["--dry-run"])
      dry = output()
      assert dry =~ "would have created table and view over telemetry_vibration"
      assert dry =~ "CREATE MATERIALIZED VIEW IF NOT EXISTS segment_vibration_p95_v1_mv"

      Mix.Tasks.SootSegments.Migrate.run([])
      first = output()

      assert first =~
               "segment_vibration_p95_v1 (SootSegments.Test.Fixtures.VibrationP95): " <>
                 "created table and view over telemetry_vibration"

      assert first =~ "backfilled the 4 rows that were in telemetry_vibration before the view"
      # A segment module of the project that is not in the list is pointed out.
      assert first =~
               "note: SootSegments.Test.Fixtures.PowerDaily declares a segment but is not listed"

      assert segment(conn) == source(conn)

      Mix.Tasks.SootSegments.Migrate.run([])
      assert output() =~ "VibrationP95): up to date"
      assert segment(conn) == source(conn)
    end

    test "mix soot_segments.migrate --segment names other modules; a missing source fails" do
      assert_raise Mix.Error, ~r/some segments could not be migrated/, fn ->
        Mix.Tasks.SootSegments.Migrate.run(["--segment", inspect(Fixtures.PowerDaily)])
      end

      assert output() =~ "telemetry_power does not exist"
    end

    test "mix soot_segments.migrate says where it looked when ClickHouse does not answer" do
      Application.put_env(:soot_segments, :clickhouse, hostname: "127.0.0.1", port: 1)

      assert_raise Mix.Error, ~r{ClickHouse at http://127.0.0.1:1 .*did not answer}s, fn ->
        Mix.Tasks.SootSegments.Migrate.run([])
      end
    end

    test "mix soot_segments.backfill applies a window and insists on --until", %{conn: conn} do
      Mix.Tasks.SootSegments.Migrate.run(["--no-backfill"])
      assert output() =~ "not backfilled (--no-backfill)"
      seed_before = "#{@date}T10:05:30Z"

      {:ok, _} = SegmentRow.pause(row!(), authorize?: false)
      Mix.Tasks.SootSegments.Migrate.run([])
      assert output() =~ "dropped the view; the segment is paused"
      seed!(conn)
      {:ok, _} = SegmentRow.resume(row!(), authorize?: false)
      Mix.Tasks.SootSegments.Migrate.run([])

      assert output() =~
               "mix soot_segments.backfill --segment SootSegments.Test.Fixtures.VibrationP95"

      assert_raise Mix.Error, ~r/--until <time> is required/, fn ->
        Mix.Tasks.SootSegments.Backfill.run([])
      end

      Mix.Tasks.SootSegments.Backfill.run(["--until", seed_before])
      assert output() =~ "rolled up the source rows with ts until #{seed_before}"
      assert %{"samples" => 2} = segment(conn)
    end
  end
end
