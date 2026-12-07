defmodule SootSegments.SourceCheckTest do
  use ExUnit.Case, async: false

  alias SootSegments.{Registry, SegmentRow}
  alias SootSegments.Segment.{Info, SourceCheck}
  alias SootSegments.Test.Factories
  alias SootSegments.Test.Fixtures
  alias SootSegments.Test.Fixtures.Streams

  defp compile_error(body) do
    name = Module.concat(__MODULE__, "Seg#{System.unique_integer([:positive])}")

    quoted =
      quote do
        defmodule unquote(name) do
          use SootSegments.Segment.Definition

          segment do
            name :checked
            unquote(body)
          end
        end
      end

    error = assert_raise Spark.Error.DslError, fn -> Code.eval_quoted(quoted) end
    Exception.message(error)
  end

  describe "source_stream given as a stream module (compile time)" do
    test "a segment that fits compiles, and reports the stream's name" do
      assert Info.source_stream(Fixtures.PowerHourlyFromModule) == :power
      assert Info.source_stream_module(Fixtures.PowerHourlyFromModule) == Streams.Power
      assert Info.source_stream_module(Fixtures.PowerDaily) == nil
    end

    test "the fingerprint and the DDL are those of the same segment declared by name" do
      assert SootSegments.Fingerprint.descriptor(Fixtures.PowerHourlyFromModule).source_stream ==
               :power

      assert SootSegments.ClickHouse.DDL.create_view(Fixtures.PowerHourlyFromModule) =~
               "FROM (SELECT * FROM telemetry_power WHERE pulses = 3)"
    end

    test "an undeclared dimension is a compile error naming the declared fields" do
      message =
        compile_error(
          quote do
            source_stream Streams.Power

            dimensions do
              dimension :site
            end

            metrics do
              metric :n, :count
            end
          end
        )

      assert message =~ "does not fit its source stream SootSegments.Test.Fixtures.Streams.Power"
      assert message =~ "dimension :site is not a field of the stream"
      assert message =~ "(declared: :device_id, :pulses, :tenant_id, :ts, :watts)"
    end

    test "an undeclared or non-numeric metric column is a compile error" do
      message =
        compile_error(
          quote do
            source_stream Streams.Heartbeat

            metrics do
              metric :amps_avg, :avg, column: :amps
              metric :fw_max, :max, column: :firmware
              metric :ts_min, :min, column: :ts
              metric :uptime, :sum, column: :uptime_s
            end
          end
        )

      assert message =~ "metric :amps_avg aggregates :amps, which is not a field of the stream"
      assert message =~ "metric :fw_max aggregates :firmware, which is :string"
      assert message =~ "metric :ts_min aggregates :ts, which is :timestamp_s"
      refute message =~ ":uptime "
    end

    test "a filter on an undeclared field or with a value of the wrong type is a compile error" do
      message =
        compile_error(
          quote do
            source_stream Streams.Heartbeat
            filter site: "a", channel: "seven", firmware: 3, uptime_s: -1, device_id: "d1"

            metrics do
              metric :n, :count
            end
          end
        )

      assert message =~ "filter :site is not a field of the stream"
      assert message =~ ~s(filter :channel: "seven" cannot be compared with a :uint16 field)
      assert message =~ "filter :firmware: 3 cannot be compared with a :string field"
      assert message =~ "filter :uptime_s: -1 cannot be compared with a :uint64 field"
      refute message =~ "filter :device_id"
    end

    test "a module that is not a stream is a compile error" do
      message =
        compile_error(
          quote do
            source_stream Enum

            metrics do
              metric :n, :count
            end
          end
        )

      assert message =~ "source_stream Enum is a module name but not a compiled soot_telemetry"
    end
  end

  describe "check/2" do
    test "filter values by field type" do
      check = fn filter ->
        SourceCheck.check(Streams.Vibration, %{dimensions: [], metric_columns: [], filter: filter})
      end

      assert check.(tenant_id: "acme", device_id: :d1, axis_x: 1, axis_y: 1.5, sequence: 0) == []
      assert check.(ts: "2026-01-01 00:00:00") == []
      assert [_] = check.(axis_x: "1")
      assert [_] = check.(tenant_id: true)
      assert [_] = check.(ts: 5)
      assert [_] = check.(sequence: 1.5)
    end

    test "a stream without a timestamp ts cannot be bucketed" do
      defmodule NoTs do
        use SootTelemetry.Stream.Definition

        telemetry_stream do
          name :no_ts
          tenant_scope :shared

          fields do
            field :at, :timestamp_s, required: true
            field :v, :float64
          end

          clickhouse do
            order_by [:at]
          end
        end
      end

      assert ["the stream declares no :ts field" <> _] =
               SourceCheck.check(NoTs, %{dimensions: [], metric_columns: [], filter: []})
    end
  end

  describe "source_stream given as a name (registration time)" do
    setup do
      Factories.reset!()
      previous = Application.get_env(:soot_telemetry, :streams, [])
      on_exit(fn -> Application.put_env(:soot_telemetry, :streams, previous) end)
      Application.put_env(:soot_telemetry, :streams, [Streams.Vibration, Streams.Power])
    end

    test "a segment that fits the configured stream registers" do
      assert {:ok, _} = Registry.register(Fixtures.VibrationP95)
      assert {:ok, _} = Registry.register(Fixtures.PowerDaily)
    end

    test "a segment that does not fit is refused and nothing is written" do
      assert {:error, {:source_mismatch, Streams.Power, messages}} =
               Registry.register(Fixtures.PowerMismatch)

      assert [
               "dimension :site is not a field of the stream" <> _,
               "metric :amps_avg aggregates :amps, which is not a field" <> _,
               "metric :devices aggregates :device_id, which is :string" <> _,
               "filter :pulses: \"many\" cannot be compared with a :uint32 field" <> _
             ] = messages

      assert {:ok, nil} =
               SegmentRow.get_by_name(:power_mismatch, authorize?: false, not_found_error?: false)
    end

    test "the mix tasks report the mismatch" do
      assert_raise Mix.Error,
                   ~r/PowerMismatch does not fit its source stream.*\n  \* dimension/,
                   fn ->
                     Mix.Tasks.SootSegments.GenMigrations.run([
                       "--out",
                       Path.join(System.tmp_dir!(), "soot_segments_never_written.sql"),
                       "--segment",
                       inspect(Fixtures.PowerMismatch)
                     ])
                   end
    end

    test "a name no configured stream declares is not checked" do
      Application.put_env(:soot_telemetry, :streams, [Streams.Vibration])
      assert {:ok, _} = Registry.register(Fixtures.PowerMismatch)
    end
  end
end
