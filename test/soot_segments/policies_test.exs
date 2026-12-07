defmodule SootSegments.PoliciesTest do
  @moduledoc """
  Boundary tests for the default `policies` blocks shipped with
  `SootSegments.SegmentRow` and `SootSegments.SegmentVersion`.
  """

  use ExUnit.Case, async: false

  alias SootSegments.Actors
  alias SootSegments.Test.Factories
  alias SootSegments.Test.Fixtures.VibrationP95

  setup do
    Factories.reset!()
    {:ok, %{segment: seg, version: ver}} = SootSegments.Registry.register(VibrationP95)
    {:ok, segment: seg, version: ver}
  end

  describe "SootSegments.SegmentRow" do
    test ":registry_sync can read", %{segment: seg} do
      assert {:ok, ^seg} =
               Ash.get(SootSegments.SegmentRow, seg.id, actor: Actors.system(:registry_sync))
    end

    test "no actor is forbidden", %{segment: seg} do
      assert {:error, %Ash.Error.Forbidden{}} = Ash.get(SootSegments.SegmentRow, seg.id)
    end

    test "non-System actor is forbidden", %{segment: seg} do
      assert {:error, %Ash.Error.Forbidden{}} =
               Ash.get(SootSegments.SegmentRow, seg.id, actor: %{type: :user})
    end

    test "System actor with an unknown :part is forbidden", %{segment: seg} do
      assert {:error, %Ash.Error.Forbidden{}} =
               Ash.get(SootSegments.SegmentRow, seg.id,
                 actor: %SootSegments.Actors.System{part: :stranger}
               )
    end

    test "admin can read", %{segment: seg} do
      assert {:ok, ^seg} =
               Ash.get(SootSegments.SegmentRow, seg.id, actor: Actors.admin())
    end
  end

  describe "a consumer resource using the SootSegments.DefaultPolicies fragment" do
    alias SootSegments.Test.CustomSegmentRow

    test "has the policy authorizer" do
      assert Ash.Policy.Authorizer in Ash.Resource.Info.authorizers(CustomSegmentRow)
    end

    test "admits :registry_sync and an admin, and nobody else" do
      create = fn opts ->
        CustomSegmentRow.create(:custom, :vibration, :hour, Ash.UUID.generate(), %{}, opts)
      end

      assert {:error, %Ash.Error.Forbidden{}} = create.([])
      assert {:error, %Ash.Error.Forbidden{}} = create.(actor: %{role: :user})
      assert {:ok, row} = create.(actor: Actors.system(:registry_sync))

      assert {:ok, _} = CustomSegmentRow.pause(row, actor: Actors.admin())
      assert {:error, %Ash.Error.Forbidden{}} = CustomSegmentRow.retire(row, actor: nil)
      assert {:error, %Ash.Error.Forbidden{}} = Ash.read(CustomSegmentRow)
      assert {:ok, [_]} = Ash.read(CustomSegmentRow, actor: Actors.admin("acme"))
    end
  end

  describe "writes on the library resources" do
    test "are forbidden without an actor", %{segment: seg, version: ver} do
      assert {:error, %Ash.Error.Forbidden{}} = SootSegments.SegmentRow.retire(seg)
      assert {:error, %Ash.Error.Forbidden{}} = SootSegments.SegmentVersion.deprecate(ver)
      assert {:error, %Ash.Error.Forbidden{}} = Ash.destroy(seg)
    end
  end

  describe "SootSegments.SegmentVersion" do
    test ":registry_sync can read", %{version: ver} do
      assert {:ok, ^ver} =
               Ash.get(SootSegments.SegmentVersion, ver.id, actor: Actors.system(:registry_sync))
    end

    test "no actor is forbidden", %{version: ver} do
      assert {:error, %Ash.Error.Forbidden{}} = Ash.get(SootSegments.SegmentVersion, ver.id)
    end

    test "admin can read", %{version: ver} do
      assert {:ok, ^ver} =
               Ash.get(SootSegments.SegmentVersion, ver.id, actor: Actors.admin())
    end
  end
end
