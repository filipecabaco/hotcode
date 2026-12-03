defmodule Hotcode.HostedBehaviourTest do
  @moduledoc """
  A behaviour hosted by a library (GenStage, gen_event, a wrapper): the VM reports the
  library's module as the process's initial call, so the user's module is only found
  through `config :hotcode, :hosts`.

  `Lib.Host` (test/support) stands in for GenStage: same `%{mod:, state:}` state and the same
  `code_change/3`, outside the patch and outside `allowed_prefixes`.
  """
  use ExUnit.Case, async: false

  import Hotcode.Fixtures

  alias Hotcode.Loader

  setup_all do
    bundles()
    :ok
  end

  setup do
    reset()

    on_exit(fn ->
      Application.delete_env(:hotcode, :hosts)
      reset()
    end)

    :ok
  end

  defp deploy!(key) do
    {:ok, report} = Loader.deploy(unpack!(bundles()[key]))
    report
  end

  defp hosts(entries), do: Application.put_env(:hotcode, :hosts, entries)

  defp consumer! do
    deploy!(:hosted1)
    {:ok, pid} = Lib.Host.start_link(Demo.Hosted.Consumer, "apple")
    assert {:dictionary, dict} = Process.info(pid, :dictionary)
    # what the VM shows: the host, not Demo.Hosted.Consumer
    assert dict[:"$initial_call"] == {Lib.Host, :init, 1}
    pid
  end

  defp held(pid), do: GenServer.call(pid, :state)

  describe "without config :hotcode, :hosts (today's behaviour)" do
    test "the hosted user module is not found: code_change does not run, structs keep their shape" do
      pid = consumer!()

      {:ok, plan} = Loader.plan(unpack!(bundles().hosted2))
      assert plan.processes == 0

      deploy!(:hosted2)

      # new code runs on the old state shape
      assert GenServer.call(pid, :version) == "v2"
      state = held(pid)
      refute Map.has_key?(state, :history)
      refute Map.has_key?(state.item, :qty)
    end
  end

  for {label, entry} <- [
        {"{Host, mod_key, state_key}", {Lib.Host, :mod, :state}},
        {"{Host, {M, F}}", {Lib.Host, {Lib.Host, :user}}}
      ] do
    describe "with hosts: [#{label}]" do
      setup do
        hosts([unquote(Macro.escape(entry))])
      end

      test "a deploy changing the user module runs its code_change and migrates its structs" do
        pid = consumer!()

        {:ok, plan} = Loader.plan(unpack!(bundles().hosted2))
        assert plan.processes == 1

        deploy!(:hosted2)

        assert GenServer.call(pid, :version) == "v2"

        assert %{history: [:migrated], item: %{__struct__: Demo.Hosted.Item, qty: 1}} =
                 held(pid)

        # the host's own fields are untouched
        assert %{mod: Demo.Hosted.Consumer, buffer: []} = :sys.get_state(pid)
      end

      test "rollback downgrades the user state with the newer module, and the structs" do
        pid = consumer!()
        deploy!(:hosted2)
        assert %{history: [:migrated]} = held(pid)

        {:ok, _} = Loader.rollback()

        assert GenServer.call(pid, :version) == "v1"
        state = held(pid)
        refute Map.has_key?(state, :history)
        refute Map.has_key?(state.item, :qty)
        assert state.item.name == "apple"
      end

      test "a failing migration reverts the deploy and leaves the process on v1, untouched" do
        pid = consumer!()
        before = held(pid)

        assert {:error, {:migration_failed, info}} =
                 Loader.deploy(unpack!(bundles().hosted2_bad))

        assert {_, Demo.Hosted.Consumer} = info.failed
        assert info.killed == [] and info.code_restored
        assert Process.alive?(pid)
        assert GenServer.call(pid, :version) == "v1"
        assert held(pid) == before
      end
    end
  end

  test "the rollback pre-flight sees the hosted user state: a release without downgrade is refused" do
    hosts([{Lib.Host, :mod, :state}])
    pid = consumer!()
    before = held(pid)

    assert {:error, {:migration_failed, info}} =
             Loader.deploy(unpack!(bundles().hosted2_nodown))

    assert info.reason == {:cannot_roll_back, {:no_step, :downgrade, 2}}
    assert info.code_restored
    assert GenServer.call(pid, :version) == "v1"
    assert held(pid) == before
  end

  test "with only a mod_key the user state is unknown: migrated, but not pre-flight checked" do
    hosts([{Lib.Host, :mod}])
    pid = consumer!()

    # no downgrade/2, but the pre-flight cannot see the user state: accepted
    {:ok, _} = Loader.deploy(unpack!(bundles().hosted2_nodown))
    assert %{history: [:migrated], item: %{qty: 1}} = held(pid)
  end

  test "a GenStage-shaped host is covered by the GenStage built-in only for {GenStage, :init, 1}" do
    # Lib.Host is not GenStage: the built-in entry does not match it
    hosts([GenStage])
    pid = consumer!()
    deploy!(:hosted2)
    refute Map.has_key?(held(pid), :history)
  end

  describe "gen_event (hosts: [:gen_event])" do
    defp manager! do
      deploy!(:hosted1)
      {:ok, mgr} = :gen_event.start_link()
      :ok = :gen_event.add_handler(mgr, Demo.Hosted.Handler, [])
      :ok = :gen_event.sync_notify(mgr, :ping)
      assert {:dictionary, dict} = Process.info(mgr, :dictionary)
      assert dict[:"$initial_call"] == {:gen_event, :init_it, 6}
      mgr
    end

    defp handler_state(mgr), do: :gen_event.call(mgr, Demo.Hosted.Handler, :state)

    test "the changed handler's code_change runs, and its rollback" do
      hosts([:gen_event])
      mgr = manager!()

      deploy!(:hosted2)
      assert %{events: 1, seen_by: :code_change} = handler_state(mgr)

      {:ok, _} = Loader.rollback()
      assert handler_state(mgr) == %{events: 1}
    end

    test "without the entry the handler is not reached" do
      mgr = manager!()
      deploy!(:hosted2)
      assert handler_state(mgr) == %{events: 1}
    end
  end

  test "an invalid entry is ignored, not a crashed deploy" do
    hosts([{"not a module", :mod}, {Lib.Host, :mod, :state}])
    pid = consumer!()
    deploy!(:hosted2)
    assert %{history: [:migrated]} = held(pid)
  end
end
