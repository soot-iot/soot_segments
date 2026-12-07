defmodule SootSegments.ClickHouse.IntegrationTest do
  @moduledoc """
  Runs the generated SQL against a real ClickHouse server; see
  `SootSegments.Test.ClickHouse` for how to start one.

  The source tables are created with `SootTelemetry.ClickHouse.DDL` from
  real stream definitions, so the tests also hold the two libraries to
  the same table-naming and column-type conventions.
  """

  use ExUnit.Case, async: false

  @moduletag :clickhouse

  alias SootSegments.ClickHouse.DDL
  alias SootSegments.{Query, Registry}
  alias SootSegments.Test.ClickHouse
  alias SootSegments.Test.Factories
  alias SootSegments.Test.Fixtures
  alias SootSegments.Test.Fixtures.Streams

  # Test data is dated relative to today (`@date` is yesterday in UTC, `@at_1000` is 10:00:00 on it): the
  # target tables carry a TTL, and ClickHouse drops rows that are already
  # past it when they are inserted.
  @prev_date ClickHouse.date(-1)
  @date ClickHouse.date(0)
  @next_date ClickHouse.date(1)
  @prev_0000 ClickHouse.at(-1, ~T[00:00:00])
  @at_0000 ClickHouse.at(0, ~T[00:00:00])
  @at_1000 ClickHouse.at(0, ~T[10:00:00])
  @at_1005 ClickHouse.at(0, ~T[10:05:00])
  @at_1030 ClickHouse.at(0, ~T[10:30:00])
  @at_1100 ClickHouse.at(0, ~T[11:00:00])
  @at_2000 ClickHouse.at(0, ~T[20:00:00])
  @at_2100 ClickHouse.at(0, ~T[21:00:00])
  @next_0000 ClickHouse.at(1, ~T[00:00:00])
  @next_000001 ClickHouse.at(1, ~T[00:00:01])
  @after_0000 ClickHouse.at(2, ~T[00:00:00])

  @day [from: @at_0000, until: @next_0000]

  setup do
    Factories.reset!()
    {conn, database} = ClickHouse.start!()

    for stream <- [Streams.Vibration, Streams.Power, Streams.Heartbeat] do
      ClickHouse.run!(conn, SootTelemetry.ClickHouse.DDL.create_table(stream))
    end

    %{conn: conn, database: database}
  end

  defp register_and_create!(conn, module) do
    {:ok, %{segment: segment, version: version}} = Registry.register(module)
    ClickHouse.run!(conn, DDL.create_view(module, target: segment.target))
    version
  end

  defp insert_vibration!(conn, rows) do
    values =
      Enum.map_join(rows, ", ", fn {ts, device, tenant, axis_x} ->
        "('#{ts}', '#{device}', '#{tenant}', #{axis_x || "NULL"})"
      end)

    Ch.query!(
      conn,
      "INSERT INTO telemetry_vibration (ts, device_id, tenant_id, axis_x) VALUES " <> values
    )
  end

  describe "every fixture segment" do
    test "its table and view are accepted over the soot_telemetry source table", %{conn: conn} do
      for module <- [
            Fixtures.VibrationP95,
            Fixtures.PowerDaily,
            Fixtures.PowerHourlyFromModule,
            Fixtures.HeartbeatFiveMinute,
            Fixtures.HeartbeatByFirmware
          ] do
        register_and_create!(conn, module)
        assert ClickHouse.select!(conn, Query.sql(module)) == []
      end
    end

    test "database-qualified DDL is accepted", %{conn: conn, database: database} do
      ClickHouse.run!(conn, DDL.create_view(Fixtures.VibrationP95, database: database))

      assert [%{"name" => "segment_vibration_p95_v1"}, %{"name" => "segment_vibration_p95_v1_mv"}] =
               ClickHouse.select!(
                 conn,
                 "SELECT name FROM system.tables WHERE database = '#{database}' " <>
                   "AND name LIKE 'segment_%' ORDER BY name"
               )
    end
  end

  describe "rollup of a Nullable(Float32) column" do
    setup %{conn: conn} do
      register_and_create!(conn, Fixtures.VibrationP95)

      insert_vibration!(conn, [
        {"#{@date} 10:05:00.000000", "d1", "acme", 1.0},
        {"#{@date} 10:15:00.500000", "d1", "acme", 3.0},
        # NULL reading: counted as a sample, skipped by avg / quantile
        {"#{@date} 10:25:00.000000", "d1", "acme", nil},
        {"#{@date} 11:00:00.000000", "d1", "acme", 10.0},
        {"#{@date} 10:30:00.000000", "d2", "acme", 5.0},
        # the segment filters on tenant_id = 'acme'
        {"#{@date} 10:30:00.000000", "d9", "other", 99.0},
        # next day: outside the queried window
        {"#{@next_date} 00:00:00.000000", "d1", "acme", 7.0}
      ])

      :ok
    end

    test "Query.sql/2 returns the merged values per bucket and dimension", %{conn: conn} do
      rows = ClickHouse.select!(conn, Query.sql(Fixtures.VibrationP95, @day))

      assert [
               %{"bucket" => @at_1000, "device_id" => "d1"} = d1_10,
               %{"bucket" => @at_1000, "device_id" => "d2"} = d2_10,
               %{"bucket" => @at_1100, "device_id" => "d1"} = d1_11
             ] = Enum.sort_by(rows, &{DateTime.to_unix(&1["bucket"]), &1["device_id"]})

      assert d1_10["tenant_id"] == "acme"
      assert d1_10["samples"] == 3
      assert d1_10["axis_x_avg"] == 2.0
      assert d1_10["axis_x_p95"] == 3.0
      assert d2_10["samples"] == 1
      assert d2_10["axis_x_avg"] == 5.0
      assert d1_11["axis_x_avg"] == 10.0
    end

    test "leaving a dimension out merges over it", %{conn: conn} do
      rows = ClickHouse.select!(conn, Query.sql(Fixtures.VibrationP95, @day ++ [dims: []]))

      assert [
               %{"bucket" => @at_1000, "samples" => 4, "axis_x_avg" => 3.0},
               %{"bucket" => @at_1100, "samples" => 1}
             ] = rows
    end

    test ":from is inclusive and :until exclusive on the bucket", %{conn: conn} do
      window = [from: @at_1100, until: @next_0000]

      assert [%{"bucket" => @at_1100}] =
               ClickHouse.select!(conn, Query.sql(Fixtures.VibrationP95, window))

      window = [from: @at_1100, until: @next_000001]

      assert [%{"bucket" => @at_1100}, %{"bucket" => @next_0000}] =
               ClickHouse.select!(conn, Query.sql(Fixtures.VibrationP95, window))
    end

    test "a bucket with only NULL readings reads back nil, not 0", %{conn: conn} do
      insert_vibration!(conn, [{"#{@date} 20:00:00.000000", "d3", "acme", nil}])

      window = [from: @at_2000, until: @at_2100]

      assert [%{"samples" => 1, "axis_x_avg" => nil, "axis_x_p95" => nil}] =
               ClickHouse.select!(conn, Query.sql(Fixtures.VibrationP95, window))
    end

    test "cinder/2 lists the columns the query returns, in order", %{conn: conn} do
      opts = @day ++ [dims: [:device_id], metrics: [:samples, :axis_x_p95]]
      %{sql: sql, columns: columns} = Query.cinder(Fixtures.VibrationP95, opts)

      assert ClickHouse.columns!(conn, sql) == Enum.map(columns, &Atom.to_string(&1.name))
    end
  end

  describe "dimensions and aggregations over other column types" do
    setup %{conn: conn} do
      register_and_create!(conn, Fixtures.HeartbeatByFirmware)

      Ch.query!(conn, """
      INSERT INTO telemetry_heartbeat (ts, device_id, firmware, channel, uptime_s) VALUES
        ('#{@date} 10:00:05', 'd1', '1.2.0', 1, 10),
        ('#{@date} 10:00:25', 'd2', '1.2.0', 1, 30),
        ('#{@date} 10:00:45', 'd3', '1.2.0', 1, 20),
        ('#{@date} 10:00:50', 'd4', NULL, 2, 7),
        ('#{@date} 10:00:55', 'd5', 'skip', 1, 1000)
      """)

      :ok
    end

    test "sum / avg / min / max / quantile / count over an integer column", %{conn: conn} do
      rows = ClickHouse.select!(conn, Query.sql(Fixtures.HeartbeatByFirmware, @day))

      assert %{
               "bucket" => @at_1000,
               "channel" => "1",
               "beats" => 3,
               "uptime_sum" => 60.0,
               "uptime_avg" => 20.0,
               "uptime_min" => 10.0,
               "uptime_max" => 30.0,
               "uptime_p50" => 20.0
             } = Enum.find(rows, &(&1["firmware"] == "1.2.0"))
    end

    test "a NULL dimension is stored as '' and does not break the source insert", %{conn: conn} do
      rows = ClickHouse.select!(conn, Query.sql(Fixtures.HeartbeatByFirmware, @day))

      assert %{"channel" => "2", "beats" => 1, "uptime_sum" => 7.0} =
               Enum.find(rows, &(&1["firmware"] == ""))
    end

    test "raw_where sees the source column, not the converted dimension", %{conn: conn} do
      rows = ClickHouse.select!(conn, Query.sql(Fixtures.HeartbeatByFirmware, @day))

      # `firmware IS NULL OR firmware != 'skip'` keeps the NULL row and
      # drops only the 'skip' row.
      assert rows |> Enum.map(& &1["firmware"]) |> Enum.sort() == ["", "1.2.0"]
    end

    test "the target override and the retention TTL reach the table", %{conn: conn} do
      assert [%{"statement" => statement}] =
               ClickHouse.select!(conn, "SHOW CREATE TABLE hb_by_fw_v1")

      assert statement =~ "TTL bucket + toIntervalDay(30)"
    end
  end

  describe "bucket boundaries" do
    test ":day buckets are cut at 00:00 UTC and :five_minute at five-minute marks",
         %{conn: conn} do
      register_and_create!(conn, Fixtures.PowerDaily)
      register_and_create!(conn, Fixtures.HeartbeatFiveMinute)

      Ch.query!(conn, """
      INSERT INTO telemetry_power (ts, device_id, tenant_id, watts, pulses) VALUES
        ('#{@date} 23:59:59.999', 'd1', 'acme', 100, 1),
        ('#{@next_date} 00:00:00.000', 'd1', 'acme', 300, 1)
      """)

      Ch.query!(conn, """
      INSERT INTO telemetry_heartbeat (ts, device_id, channel) VALUES
        ('#{@date} 10:04:59', 'd1', 1),
        ('#{@date} 10:05:00', 'd1', 1)
      """)

      window = [from: @at_0000, until: @after_0000]

      assert [
               %{
                 "bucket" => @at_0000,
                 "watts_avg" => 100.0,
                 "watts_max" => 100.0
               },
               %{"bucket" => @next_0000, "watts_avg" => 300.0, "watts_max" => 300.0}
             ] = ClickHouse.select!(conn, Query.sql(Fixtures.PowerDaily, window))

      assert [
               %{"bucket" => @at_1000, "beats" => 1},
               %{"bucket" => @at_1005, "beats" => 1}
             ] = ClickHouse.select!(conn, Query.sql(Fixtures.HeartbeatFiveMinute, window))
    end
  end

  describe "filter values" do
    defmodule QuotedTenant do
      @moduledoc false
      use SootSegments.Segment.Definition

      segment do
        name :quoted_tenant
        source_stream :vibration
        filter tenant_id: "o'brien\\co"

        metrics do
          metric :samples, :count
        end
      end
    end

    test "quotes and backslashes in a filter value match literally", %{conn: conn} do
      register_and_create!(conn, QuotedTenant)

      Ch.query!(
        conn,
        "INSERT INTO telemetry_vibration (ts, device_id, tenant_id) VALUES " <>
          "({ts:DateTime64(6)}, 'd1', {tenant:String}), ({ts:DateTime64(6)}, 'd1', 'obrien')",
        %{"ts" => @at_1000, "tenant" => "o'brien\\co"}
      )

      assert [%{"samples" => 1}] = ClickHouse.select!(conn, Query.sql(QuotedTenant, @day))
    end
  end

  describe "backfill" do
    test "re-aggregates rows from before the view, bounded by :from and :until", %{conn: conn} do
      insert_vibration!(conn, [
        {"#{@prev_date} 09:00:00.000000", "d1", "acme", 100.0},
        {"#{@date} 10:05:00.000000", "d1", "acme", 1.0},
        {"#{@date} 10:06:00.000000", "d1", "other", 50.0}
      ])

      register_and_create!(conn, Fixtures.VibrationP95)

      # Arrives after the view exists: the view aggregates it.
      insert_vibration!(conn, [{"#{@date} 10:45:00.000000", "d1", "acme", 3.0}])

      target = [target: "segment_vibration_p95_v1"]
      from = @at_0000

      ClickHouse.run!(
        conn,
        DDL.backfill_sql(Fixtures.VibrationP95, from, target ++ [until: @at_1030])
      )

      window = [from: @prev_0000, until: @next_0000]

      # One bucket: the row before `from` and the other tenant's row are
      # not backfilled, and the row the view saw is counted once.
      assert [%{"bucket" => @at_1000, "samples" => 2, "axis_x_avg" => 2.0}] =
               ClickHouse.select!(conn, Query.sql(Fixtures.VibrationP95, window))
    end

    test "without bounds it reads the whole source table", %{conn: conn} do
      insert_vibration!(conn, [
        {"#{@prev_date} 09:00:00.000000", "d1", "acme", 100.0},
        {"#{@date} 10:05:00.000000", "d1", "acme", 1.0}
      ])

      register_and_create!(conn, Fixtures.PowerDaily)
      register_and_create!(conn, Fixtures.VibrationP95)
      ClickHouse.run!(conn, DDL.backfill_sql(Fixtures.VibrationP95))
      ClickHouse.run!(conn, DDL.backfill_sql(Fixtures.PowerDaily))

      window = [from: @prev_0000, until: @next_0000]

      assert [%{"samples" => 1}, %{"samples" => 1}] =
               ClickHouse.select!(conn, Query.sql(Fixtures.VibrationP95, window))
    end
  end

  describe "versions" do
    test "a changed definition gets its own table and view next to the old one", %{conn: conn} do
      register_and_create!(conn, Fixtures.VibrationP95)
      register_and_create!(conn, Fixtures.VibrationP95V2)

      insert_vibration!(conn, [{"#{@date} 10:05:00.000000", "d1", "acme", 4.0}])

      # The default target is now v2, which has the extra metric...
      assert [%{"samples" => 1, "axis_x_p99" => 4.0}] =
               ClickHouse.select!(conn, Query.sql(Fixtures.VibrationP95V2, @day))

      # ...and v1 keeps collecting until an operator drops it.
      assert [%{"samples" => 1} = v1] =
               ClickHouse.select!(
                 conn,
                 Query.sql(Fixtures.VibrationP95, @day ++ [target: "segment_vibration_p95_v1"])
               )

      refute Map.has_key?(v1, "axis_x_p99")
    end
  end

  describe "segment status" do
    @tmp_status Path.join(System.tmp_dir!(), "soot_segments_clickhouse_status_test")

    setup do
      File.rm_rf!(@tmp_status)
      on_exit(fn -> File.rm_rf!(@tmp_status) end)
    end

    defp migrate!(conn, modules) do
      out = Path.join(@tmp_status, "migration.sql")

      Mix.Tasks.SootSegments.GenMigrations.run(
        ["--out", out] ++ Enum.flat_map(modules, &["--segment", inspect(&1)])
      )

      ClickHouse.run!(conn, File.read!(out))
    end

    defp segment_objects(conn, database) do
      conn
      |> ClickHouse.select!(
        "SELECT name FROM system.tables WHERE database = '#{database}' " <>
          "AND name LIKE 'segment_%' ORDER BY name"
      )
      |> Enum.map(& &1["name"])
    end

    defp samples(conn, opts \\ []) do
      conn
      |> ClickHouse.select!(Query.sql(Fixtures.VibrationP95, @day ++ opts))
      |> Enum.map(& &1["samples"])
    end

    defp row!, do: SootSegments.SegmentRow.get_by_name!(:vibration_p95, authorize?: false)

    test "pause stops the rollup, resume starts it again, backfill fills the gap",
         %{conn: conn, database: database} do
      migrate!(conn, [Fixtures.VibrationP95])
      insert_vibration!(conn, [{"#{@date} 10:05:00.000000", "d1", "acme", 1.0}])
      assert samples(conn) == [1]

      {:ok, _} = SootSegments.SegmentRow.pause(row!(), authorize?: false)
      migrate!(conn, [Fixtures.VibrationP95])
      # applying it twice is fine
      migrate!(conn, [Fixtures.VibrationP95])

      assert segment_objects(conn, database) == ["segment_vibration_p95_v1"]

      # inserted while paused: not rolled up, and the table still answers
      insert_vibration!(conn, [{"#{@date} 10:10:00.000000", "d1", "acme", 2.0}])
      assert samples(conn) == [1]
      assert Query.status(Fixtures.VibrationP95) == :paused

      {:ok, _} = SootSegments.SegmentRow.resume(row!(), authorize?: false)
      migrate!(conn, [Fixtures.VibrationP95])

      assert segment_objects(conn, database) ==
               ["segment_vibration_p95_v1", "segment_vibration_p95_v1_mv"]

      insert_vibration!(conn, [{"#{@date} 10:20:00.000000", "d1", "acme", 3.0}])
      assert samples(conn) == [2]

      # the row from the pause is in the source table only; a backfill
      # bounded to the gap brings it in without touching the rest
      ClickHouse.run!(
        conn,
        DDL.backfill_sql(Fixtures.VibrationP95, ClickHouse.at(0, ~T[10:10:00]),
          until: ClickHouse.at(0, ~T[10:20:00])
        )
      )

      assert samples(conn) == [3]
    end

    test "retire drops the views of every version and keeps the tables",
         %{conn: conn, database: database} do
      migrate!(conn, [Fixtures.VibrationP95])
      migrate!(conn, [Fixtures.VibrationP95V2])
      insert_vibration!(conn, [{"#{@date} 10:05:00.000000", "d1", "acme", 1.0}])

      assert segment_objects(conn, database) == [
               "segment_vibration_p95_v1",
               "segment_vibration_p95_v1_mv",
               "segment_vibration_p95_v2",
               "segment_vibration_p95_v2_mv"
             ]

      {:ok, _} = SootSegments.SegmentRow.retire(row!(), authorize?: false)
      migrate!(conn, [Fixtures.VibrationP95V2])
      migrate!(conn, [Fixtures.VibrationP95V2])

      assert segment_objects(conn, database) ==
               ["segment_vibration_p95_v1", "segment_vibration_p95_v2"]

      # nothing is rolled up any more
      insert_vibration!(conn, [{"#{@date} 10:10:00.000000", "d1", "acme", 2.0}])

      assert_raise ArgumentError, ~r/is retired/, fn -> Query.sql(Fixtures.VibrationP95V2) end

      # what was collected is still there for whoever names the table
      for target <- ["segment_vibration_p95_v1", "segment_vibration_p95_v2"] do
        assert samples(conn, target: target) == [1]
      end
    end

    test "a segment paused before its first migration gets a table and no view",
         %{conn: conn, database: database} do
      {:ok, %{segment: segment}} = Registry.register(Fixtures.VibrationP95)
      {:ok, _} = SootSegments.SegmentRow.pause(segment, authorize?: false)
      migrate!(conn, [Fixtures.VibrationP95])

      assert segment_objects(conn, database) == ["segment_vibration_p95_v1"]
      assert samples(conn) == []
    end
  end

  describe "mix tasks" do
    @tmp Path.join(System.tmp_dir!(), "soot_segments_clickhouse_test")

    setup do
      File.rm_rf!(@tmp)
      on_exit(fn -> File.rm_rf!(@tmp) end)
    end

    test "the files gen_migrations and gen_backfill write run as they are", %{conn: conn} do
      insert_vibration!(conn, [{"#{@date} 10:05:00.000000", "d1", "acme", 1.0}])

      migration = Path.join(@tmp, "V1__segments.sql")
      backfill = Path.join(@tmp, "V2__backfill.sql")

      Mix.Tasks.SootSegments.GenMigrations.run([
        "--out",
        migration,
        "--segment",
        inspect(Fixtures.VibrationP95),
        "--segment",
        inspect(Fixtures.HeartbeatByFirmware)
      ])

      ClickHouse.run!(conn, File.read!(migration))

      Mix.Tasks.SootSegments.GenBackfill.run([
        "--out",
        backfill,
        "--segment",
        inspect(Fixtures.VibrationP95),
        "--from",
        "#{@date}T00:00:00Z"
      ])

      ClickHouse.run!(conn, File.read!(backfill))

      assert [%{"samples" => 1, "axis_x_avg" => 1.0}] =
               ClickHouse.select!(conn, Query.sql(Fixtures.VibrationP95, @day))
    end
  end
end
