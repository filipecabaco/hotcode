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

  defmodule Opts do
    @moduledoc false
    use Hotcode.Versioned, vsn: 1, restart: :temporary, shutdown: 1_000, id: :opts

    @impl GenServer
    def init(arg), do: {:ok, arg}
  end

  defmodule HostBehaviour do
    @moduledoc false
    @callback code_change(term(), term(), term()) :: {:ok, term()} | {:error, term()}
  end

  defmodule Hosted do
    @moduledoc false
    @behaviour HostBehaviour
    use Hotcode.Versioned, vsn: 2, gen_server: false

    @impl Hotcode.Versioned
    def upgrade(1, s), do: Map.put(s, :b, true)
  end

  defmodule OwnCodeChange do
    @moduledoc false
    use Hotcode.Versioned, vsn: 2, gen_server: false

    def code_change(_old, s, _extra), do: {:ok, Map.put(s, :own, true)}
  end

  test "GenServer options are passed through to `use GenServer`" do
    assert %{restart: :temporary, shutdown: 1_000, id: :opts} = Opts.child_spec(:arg)
  end

  test "gen_server: false generates only code_change/3, with @vsn and the behaviour" do
    refute function_exported?(Hosted, :child_spec, 1)
    assert Hosted.module_info(:attributes)[:vsn] == [2]

    behaviours =
      Hosted.module_info(:attributes) |> Keyword.get_values(:behaviour) |> List.flatten()

    assert Hotcode.Versioned in behaviours
    assert {:ok, %{b: true}} = Hosted.code_change(1, %{}, [])
    # a code_change/3 written by hand is kept
    assert {:ok, %{own: true}} = OwnCodeChange.code_change(1, %{}, [])
  end

  test "gen_server: false refuses GenServer options" do
    assert_raise ArgumentError, ~r/takes no GenServer options/, fn ->
      Code.compile_quoted(
        quote do
          defmodule Hotcode.VersionedTest.Bad do
            use Hotcode.Versioned, vsn: 1, gen_server: false, restart: :temporary
          end
        end
      )
    end
  end

  test "an unversioned running release (MD5 vsn) is version 1: identity both ways" do
    md5 = 337_363_991_724_946_528_415_327_862_243_434_570_672
    assert {:ok, %{a: 1}} = Versioned.code_change(Opts, 1, md5, %{a: 1}, [])
    assert {:ok, %{a: 1}} = Versioned.code_change(Opts, 1, {:down, md5}, %{a: 1}, [])

    # straight to vsn 2 is refused, with a sentence saying what to do
    assert {:error, {:unsupported_transition, ^md5, 2} = reason} =
             Versioned.code_change(Chain, 2, md5, %{}, [])

    assert Versioned.describe(Chain, reason) =~ "Deploy it as vsn: 1 first"
    # an unknown old version (a beam without attributes) is not taken as unversioned
    assert {:error, {:unsupported_transition, nil, 1}} =
             Versioned.code_change(Opts, 1, nil, %{}, [])
  end

  test "check_downgrade/4 names the first downgrade step that is missing" do
    assert {:error, {:no_step, :downgrade, 2}} = Versioned.check_downgrade(Chain, 3, 1, %{})
    assert Versioned.describe(Chain, {:no_step, :downgrade, 2}) =~ "has no downgrade(2, _) clause"
    # nothing to prove when the version does not change
    assert :ok = Versioned.check_downgrade(Chain, 3, 3, %{})
  end
end
