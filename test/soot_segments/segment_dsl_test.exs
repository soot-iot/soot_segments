defmodule SootSegments.SegmentDslTest do
  use ExUnit.Case, async: true

  alias SootSegments.Segment.Info
  alias SootSegments.Test.Fixtures.{PowerDaily, VibrationP95}

  describe "section options" do
    test "name, source_stream, granularity, retention" do
      assert Info.name(VibrationP95) == :vibration_p95
      assert Info.source_stream(VibrationP95) == :vibration
      assert Info.granularity(VibrationP95) == :hour
      assert Info.retention(VibrationP95) == [months: 24]
    end

    test "filter is a keyword list" do
      assert Info.filter(VibrationP95) == [tenant_id: "acme"]
      assert Info.filter(PowerDaily) == []
    end

    test "target defaults to segment_<name>" do
      assert Info.target(VibrationP95) == "segment_vibration_p95"
    end

    test "target override replaces the segment_<name> prefix" do
      assert Info.target(SootSegments.Test.Fixtures.HeartbeatByFirmware) == "hb_by_fw"
    end

    test "raw_where is nil when unset" do
      assert is_nil(Info.raw_where(VibrationP95))
    end
  end

  describe "dimensions and metrics" do
    test "preserves declaration order" do
      dims = VibrationP95 |> Info.dimensions() |> Enum.map(& &1.name)
      assert dims == [:tenant_id, :device_id]

      metrics = VibrationP95 |> Info.metrics() |> Enum.map(& &1.name)
      assert metrics == [:axis_x_p95, :axis_x_avg, :samples]
    end

    test "metric carries q for quantile" do
      [p95 | _] = Info.metrics(VibrationP95)
      assert p95.aggregation == :quantile
      assert p95.column == :axis_x
      assert p95.q == 0.95
    end

    test "count metric has nil column" do
      samples = Info.metrics(VibrationP95) |> Enum.find(&(&1.name == :samples))
      assert samples.column == nil
    end
  end

  describe "DSL parse-time validation" do
    test "rejects missing name" do
      assert_raise Spark.Error.DslError, fn ->
        defmodule NoName do
          use SootSegments.Segment.Definition

          segment do
            source_stream :vibration

            dimensions do
              dimension :tenant_id
            end

            metrics do
              metric :s, :count
            end
          end
        end
      end
    end

    test "rejects unknown aggregation" do
      assert_raise Spark.Error.DslError, fn ->
        defmodule BadAgg do
          use SootSegments.Segment.Definition

          segment do
            name :bad_agg
            source_stream :v

            dimensions do
              dimension :tenant_id
            end

            metrics do
              metric :x, :stddev_pop, column: :y
            end
          end
        end
      end
    end

    test "rejects unknown granularity" do
      assert_raise Spark.Error.DslError, fn ->
        defmodule BadGran do
          use SootSegments.Segment.Definition

          segment do
            name :bad_gran
            source_stream :v
            granularity :nanosecond

            dimensions do
              dimension :tenant_id
            end

            metrics do
              metric :s, :count
            end
          end
        end
      end
    end
  end

  describe "ValidateDefinition" do
    # Compiles a segment with `body` spliced over a valid baseline and
    # returns the DslError message.
    defp rejected(body) do
      name = Module.concat(__MODULE__, "Rejected#{System.unique_integer([:positive])}")

      source = """
      defmodule #{inspect(name)} do
        use SootSegments.Segment.Definition

        segment do
          name :rejected
          source_stream :vibration
          #{body}
        end
      end
      """

      assert_raise(Spark.Error.DslError, fn -> Code.compile_string(source) end).message
    end

    @count "metrics do\n metric :samples, :count\n end"

    test "a valid baseline compiles" do
      assert [{_, _}] =
               Code.compile_string("""
               defmodule #{inspect(__MODULE__)}.Accepted do
                 use SootSegments.Segment.Definition

                 segment do
                   name :accepted
                   source_stream :vibration
                   #{@count}
                 end
               end
               """)
    end

    test "needs at least one metric" do
      assert rejected("dimensions do\n dimension :device_id\n end") =~
               "a segment needs at least one metric"
    end

    test "every aggregation but :count needs a column" do
      for agg <- [:sum, :avg, :min, :max] do
        assert rejected("metrics do\n metric :m, #{inspect(agg)}\n end") =~ "needs a `column`"
      end

      assert rejected("metrics do\n metric :m, :quantile, q: 0.5\n end") =~ "needs a `column`"
    end

    test ":count takes no column" do
      assert rejected("metrics do\n metric :m, :count, column: :x\n end") =~
               "takes no `column`"
    end

    test ":quantile needs a q strictly between 0 and 1" do
      for q <- ["", ", q: 0.0", ", q: 1.0", ", q: 1.5"] do
        assert rejected("metrics do\n metric :m, :quantile, column: :x#{q}\n end") =~
                 "strictly between 0 and 1"
      end
    end

    test "q is rejected on other aggregations" do
      assert rejected("metrics do\n metric :m, :avg, column: :x, q: 0.5\n end") =~
               "`q` only applies to `:quantile`"
    end

    test "retention must be one days/months/years pair with a positive integer" do
      for retention <- ["weeks: 2", "months: 0", "months: 1, days: 3", "days: 1.5"] do
        assert rejected("retention #{retention}\n#{@count}") =~ "retention must be a single"
      end
    end

    test "filter values must be scalars and non-nil" do
      assert rejected("filter tenant_id: nil\n#{@count}") =~ "must be a string, number"
      assert rejected("filter tenant_id: [1, 2]\n#{@count}") =~ "must be a string, number"
    end

    test "names must be plain identifiers" do
      assert rejected(~s|filter "tenant id": "x"\n#{@count}|) =~ "not a plain identifier"
      assert rejected(~s|target "db.table"\n#{@count}|) =~ "not a plain identifier"

      assert rejected(~s|dimensions do\n dimension :"a-b"\n end\n#{@count}|) =~
               "not a plain identifier"

      assert rejected(~s|metrics do\n metric :m, :sum, column: :"x); DROP"\n end|) =~
               "not a plain identifier"
    end

    test "duplicate and colliding names" do
      dims = fn names ->
        "dimensions do\n" <> Enum.map_join(names, "\n", &"dimension #{inspect(&1)}") <> "\nend\n"
      end

      assert rejected(dims.([:a, :a]) <> @count) =~ "dimension :a is declared more than once"
      assert rejected(dims.([:bucket]) <> @count) =~ "`bucket` is the time-bucket column"
      assert rejected(dims.([:samples]) <> @count) =~ "collides with a metric name"
      assert rejected(dims.([:samples_state]) <> @count) =~ "collides with a metric name"

      assert rejected("metrics do\n metric :m, :count\n metric :m, :count\n end") =~
               "metric :m is declared more than once"
    end
  end
end
