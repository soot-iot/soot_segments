defmodule SootSegments.SegmentRowTest do
  use ExUnit.Case, async: false

  alias SootSegments.{Registry, SegmentRow}
  alias SootSegments.Test.Factories
  alias SootSegments.Test.Fixtures.VibrationP95

  setup do
    Factories.reset!()
    {:ok, %{segment: segment}} = Registry.register(VibrationP95)
    {:ok, segment: segment}
  end

  describe "lifecycle actions" do
    test "starts :active", %{segment: segment} do
      assert segment.status == :active
    end

    test "pause/1 transitions to :paused", %{segment: segment} do
      assert {:ok, paused} = SegmentRow.pause(segment, authorize?: false)
      assert paused.status == :paused
    end

    test "resume/1 transitions back to :active", %{segment: segment} do
      {:ok, paused} = SegmentRow.pause(segment, authorize?: false)
      assert {:ok, resumed} = SegmentRow.resume(paused, authorize?: false)
      assert resumed.status == :active
    end

    test "retire/1 transitions to :retired", %{segment: segment} do
      assert {:ok, retired} = SegmentRow.retire(segment, authorize?: false)
      assert retired.status == :retired
    end

    test "a paused segment can be retired", %{segment: segment} do
      {:ok, paused} = SegmentRow.pause(segment, authorize?: false)
      assert {:ok, %{status: :retired}} = SegmentRow.retire(paused, authorize?: false)
    end

    test "resume/1 refuses a segment that is not paused", %{segment: segment} do
      assert {:error, error} = SegmentRow.resume(segment, authorize?: false)
      assert Exception.message(error) =~ "cannot resume a segment that is active"
    end

    test "pause/1 refuses a segment that is already paused", %{segment: segment} do
      {:ok, paused} = SegmentRow.pause(segment, authorize?: false)
      assert {:error, _} = SegmentRow.pause(paused, authorize?: false)
    end

    test ":retired is final", %{segment: segment} do
      {:ok, retired} = SegmentRow.retire(segment, authorize?: false)

      for action <- [:pause, :resume, :retire] do
        assert {:error, error} = apply(SegmentRow, action, [retired, [authorize?: false]])
        assert Exception.message(error) =~ "cannot #{action} a segment that is retired"
      end
    end
  end

  describe "what the status means to the rest of the library" do
    alias SootSegments.Query
    alias SootSegments.Test.Fixtures.VibrationP95V2

    test "a paused segment is still queried, and flagged", %{segment: segment} do
      assert Query.status(VibrationP95) == :active
      assert %{status: :active} = Query.cinder(VibrationP95)

      {:ok, _} = SegmentRow.pause(segment, authorize?: false)

      assert Query.sql(VibrationP95) =~ "FROM segment_vibration_p95_v1"
      assert Query.status(VibrationP95) == :paused
      assert %{status: :paused, sql: "SELECT" <> _} = Query.cinder(VibrationP95)
    end

    test "a paused segment is registered and versioned, and stays paused", %{segment: segment} do
      {:ok, _} = SegmentRow.pause(segment, authorize?: false)

      assert {:ok, %{segment: %{status: :paused}}} = Registry.register(VibrationP95)

      assert {:ok, %{segment: %{status: :paused, target: "segment_vibration_p95_v2"}}} =
               Registry.register(VibrationP95V2)
    end

    test "a retired segment is not queried", %{segment: segment} do
      {:ok, _} = SegmentRow.retire(segment, authorize?: false)

      assert Query.status(VibrationP95) == :retired
      assert_raise ArgumentError, ~r/is retired/, fn -> Query.sql(VibrationP95) end
      assert_raise ArgumentError, ~r/is retired/, fn -> Query.cinder(VibrationP95) end

      # naming the table reads what the segment left behind
      assert Query.sql(VibrationP95, target: "segment_vibration_p95_v1") =~
               "FROM segment_vibration_p95_v1"
    end

    test "a retired segment is not registered again", %{segment: segment} do
      {:ok, _} = SegmentRow.retire(segment, authorize?: false)

      assert {:error, :segment_retired} = Registry.register(VibrationP95)
      assert {:error, :segment_retired} = Registry.register(VibrationP95V2)

      assert {:ok, [_only_v1]} =
               SootSegments.SegmentVersion.for_segment(:vibration_p95, authorize?: false)
    end

    test "status/1 is nil for an unregistered segment" do
      Factories.reset!()
      assert Query.status(VibrationP95) == nil
    end
  end

  describe "get_by_name/1" do
    test "returns the segment", %{segment: segment} do
      assert {:ok, found} = SegmentRow.get_by_name(:vibration_p95, authorize?: false)
      assert found.id == segment.id
    end

    test "errors on an unknown name" do
      assert {:error, _} = SegmentRow.get_by_name(:nope, authorize?: false)
    end
  end

  describe "identity" do
    test "name is unique" do
      assert {:error, _} =
               SegmentRow.create(:vibration_p95, :other, :hour, Ash.UUID.generate(),
                 authorize?: false
               )
    end
  end
end
