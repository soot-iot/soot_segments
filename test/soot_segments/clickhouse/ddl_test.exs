defmodule SootSegments.ClickHouse.DDLTest do
  use ExUnit.Case, async: true

  alias SootSegments.ClickHouse.DDL

  alias SootSegments.Test.Fixtures.{
    HeartbeatByFirmware,
    HeartbeatFiveMinute,
    PowerDaily,
    VibrationP95
  }

  describe "create_table/3" do
    test "renders bucket + dimensions + state columns + AggregatingMergeTree" do
      sql = DDL.create_table(VibrationP95, "segment_vibration_p95_v1")

      assert sql =~ "CREATE TABLE IF NOT EXISTS segment_vibration_p95_v1"
      assert sql =~ "bucket DateTime('UTC')"
      assert sql =~ "tenant_id LowCardinality(String)"
      assert sql =~ "device_id LowCardinality(String)"
      assert sql =~ "axis_x_p95_state AggregateFunction(quantileTDigest(0.95), Nullable(Float64))"
      assert sql =~ "axis_x_avg_state AggregateFunction(avg, Nullable(Float64))"
      assert sql =~ "samples_state AggregateFunction(count)"
      assert sql =~ "ENGINE = AggregatingMergeTree"
      assert sql =~ "ORDER BY (bucket, tenant_id, device_id)"
    end

    test "emits TTL from retention" do
      sql = DDL.create_table(VibrationP95, "segment_vibration_p95_v1")
      assert sql =~ "TTL bucket + INTERVAL 24 MONTH"
    end

    test "retention in days" do
      assert DDL.create_table(HeartbeatByFirmware, "t") =~ "TTL bucket + INTERVAL 30 DAY"
    end

    test "no TTL when retention is empty" do
      sql = DDL.create_table(PowerDaily, "segment_power_daily_v1")
      refute sql =~ "TTL "
    end

    test "database qualifier prefixes the table name" do
      sql = DDL.create_table(VibrationP95, "segment_vibration_p95_v1", "iot")
      assert sql =~ "CREATE TABLE IF NOT EXISTS iot.segment_vibration_p95_v1"
    end
  end

  describe "create_mv/4" do
    test "wires SELECT … FROM telemetry_<source> with State funcs and GROUP BY" do
      sql = DDL.create_mv(VibrationP95, "segment_vibration_p95_v1", "telemetry_vibration")

      assert sql =~ "CREATE MATERIALIZED VIEW IF NOT EXISTS segment_vibration_p95_v1_mv"
      assert sql =~ "TO segment_vibration_p95_v1"
      assert sql =~ "toStartOfHour(ts, 'UTC') AS bucket"
      assert sql =~ "ifNull(toString(tenant_id), '') AS tenant_id"

      assert sql =~
               "quantileTDigestState(0.95)(toNullable(toFloat64(axis_x))) AS axis_x_p95_state"

      assert sql =~ "avgState(toNullable(toFloat64(axis_x))) AS axis_x_avg_state"
      assert sql =~ "countState() AS samples_state"
      assert sql =~ "FROM (SELECT * FROM telemetry_vibration WHERE tenant_id = 'acme')"
      assert sql =~ "GROUP BY bucket, tenant_id, device_id"
    end

    test "the view is named <target>_mv and database-qualified with the tables" do
      sql = DDL.create_mv(VibrationP95, "t_v2", "src", "iot")

      assert sql =~ "CREATE MATERIALIZED VIEW IF NOT EXISTS iot.t_v2_mv\nTO iot.t_v2\n"
      assert sql =~ "FROM (SELECT * FROM iot.src WHERE"
    end

    test "no WHERE when filter and raw_where are empty" do
      sql = DDL.create_mv(PowerDaily, "segment_power_daily_v1", "telemetry_power")
      refute sql =~ "WHERE "
      assert sql =~ "\nFROM telemetry_power\n"
    end

    test "five_minute granularity emits toStartOfFiveMinute" do
      sql =
        DDL.create_mv(
          HeartbeatFiveMinute,
          "segment_heartbeat_five_minute_v1",
          "telemetry_heartbeat"
        )

      assert sql =~ "toStartOfFiveMinute(ts, 'UTC') AS bucket"
    end
  end

  describe "create_view/2" do
    test "concatenates the table and the MV with a blank line between" do
      sql = DDL.create_view(VibrationP95)
      [table, mv] = String.split(sql, "\n\n", trim: true)
      assert table =~ "CREATE TABLE IF NOT EXISTS"
      assert mv =~ "CREATE MATERIALIZED VIEW IF NOT EXISTS"
    end

    test "defaults to the first version's table and the telemetry_<stream> source" do
      sql = DDL.create_view(HeartbeatByFirmware)
      assert sql =~ "CREATE TABLE IF NOT EXISTS hb_by_fw_v1 ("
      assert sql =~ "FROM (SELECT * FROM telemetry_heartbeat WHERE"
    end

    test "honours :source_table and :database" do
      sql = DDL.create_view(PowerDaily, source_table: "raw_power", database: "iot")
      assert sql =~ "CREATE TABLE IF NOT EXISTS iot.segment_power_daily_v1 ("
      assert sql =~ "\nFROM iot.raw_power\n"
    end

    test "honours :target" do
      sql = DDL.create_view(VibrationP95, target: "custom_target_v3")
      assert sql =~ "CREATE TABLE IF NOT EXISTS custom_target_v3"
      assert sql =~ "CREATE MATERIALIZED VIEW IF NOT EXISTS custom_target_v3_mv"
    end
  end

  describe "backfill_sql/3" do
    @from "toDateTime64('2026-01-01 00:00:00.000000', 6, 'UTC')"
    @until "toDateTime64('2026-02-01 00:00:00.000000', 6, 'UTC')"

    test "INSERT INTO … SELECT with the segment filter and a ts floor" do
      sql =
        DDL.backfill_sql(VibrationP95, ~U[2026-01-01 00:00:00Z],
          target: "segment_vibration_p95_v1"
        )

      assert sql =~ "INSERT INTO segment_vibration_p95_v1\nSELECT"

      assert sql =~
               "FROM (SELECT * FROM telemetry_vibration WHERE tenant_id = 'acme' AND ts >= #{@from})"

      assert sql =~ "GROUP BY bucket, tenant_id, device_id;"
    end

    test ":until adds an exclusive upper bound" do
      sql =
        DDL.backfill_sql(VibrationP95, ~U[2026-01-01 00:00:00Z], until: ~U[2026-02-01 00:00:00Z])

      assert sql =~ "AND ts >= #{@from} AND ts < #{@until})"
    end

    test "bounds without a segment filter" do
      sql = DDL.backfill_sql(PowerDaily, nil, until: ~U[2026-02-01 00:00:00Z])
      assert sql =~ "FROM (SELECT * FROM telemetry_power WHERE ts < #{@until})"
    end

    test "no floor → just the segment's filter" do
      sql = DDL.backfill_sql(VibrationP95, nil, target: "segment_vibration_p95_v1")
      assert sql =~ "WHERE tenant_id = 'acme')"
      refute sql =~ "ts >="
    end

    test "no filter and no bounds → no WHERE clause" do
      sql = DDL.backfill_sql(PowerDaily, nil, target: "segment_power_daily_v1")
      refute sql =~ "WHERE "
      assert sql =~ "\nFROM telemetry_power\n"
    end

    test "honours :source_table and :database" do
      sql = DDL.backfill_sql(PowerDaily, nil, source_table: "raw_power", database: "iot")
      assert sql =~ "INSERT INTO iot.segment_power_daily_v1\n"
      assert sql =~ "\nFROM iot.raw_power\n"
    end
  end
end
