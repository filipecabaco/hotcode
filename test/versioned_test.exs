defmodule Hotcode.VersionedTest do
  use ExUnit.Case, async: true

  alias Hotcode.Versioned

  defmodule Chain do
    @moduledoc false
    use Hotcode.Versioned, vsn: 3

    def upgrade(1, s), do: Map.put(s, :a, true)
    # matches step 2, then calls itself with a step it has no clause for: that is a broken
    # step 2, not a missing one
    def upgrade(2, %{next: step} = s), do: upgrade(step, s)
    def upgrade(2, s), do: Map.put(s, :b, true)

    def downgrade(3, s), do: Map.delete(s, :b)
  end

  test "a missing clause is reported as such, with its step" do
    assert {:error, {:no_step, :downgrade, 2}} =
             Versioned.code_change(Chain, 3, {:down, 1}, %{}, [])
  end

  test "a FunctionClauseError from a nested call to the same function is a failed step" do
    assert {:error, {:step_failed, :upgrade, 2, message}} =
             Versioned.code_change(Chain, 3, 1, %{next: 99}, [])

    assert message =~ "no function clause matching in Hotcode.VersionedTest.Chain.upgrade/2"
  end

  # Found by examples/pulse: v9 changes the Ticker's code but not its state (vsn 1 in both), and
  # rolling v9 back asked for {:down, 1} on a vsn 1 module: "unsupported transition", so the
  # Ticker was killed and its tick numbers started again from 1.
  test "a rollback between two releases with the same vsn leaves the state alone" do
    assert {:ok, %{seq: 7}} = Versioned.code_change(Chain, 3, {:down, 3}, %{seq: 7}, [])
  end

  test "check_downgrade/4 names the first downgrade step that is missing" do
    assert {:error, {:no_step, :downgrade, 2}} = Versioned.check_downgrade(Chain, 3, 1, %{})
    assert Versioned.describe(Chain, {:no_step, :downgrade, 2}) =~ "has no downgrade(2, _) clause"
    # nothing to prove when the version does not change
    assert :ok = Versioned.check_downgrade(Chain, 3, 3, %{})
  end
end
