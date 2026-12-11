defmodule Hotcode.AppSwapTest do
  @moduledoc "Changes that normally need a restart, applied by restarting ONE application in place."
  use ExUnit.Case, async: false

  import Hotcode.Fixtures

  alias Hotcode.{Handoff, Loader}
  alias Hotcode.Demo.{Box, Echo}

  setup_all do
    bundles()
    :ok
  end

  setup do
    reset()
    # the holder is shared and unclaimed dynamic entries live for 30 s: start clean, so
    # assertions about "nothing is held" cannot depend on which test ran before
    clear_holder()
    path = String.to_charlist(dir(:appmod))
    true = :code.add_pathz(path)

    :ok =
      :application.load(
        {:application, :hc_app,
         [
           description: ~c"hotcode test app",
           vsn: ~c"1",
           modules: [Demo.AppMod, Demo.WithOnLoad],
           registered: [],
           applications: [:kernel, :stdlib],
           mod: {Demo.AppMod, []}
         ]}
      )

    Application.put_env(:hotcode, :allow_app_restart, [:hc_app])
    {:ok, _} = Application.ensure_all_started(:hc_app)

    on_exit(fn ->
      Application.stop(:hc_app)
      :application.unload(:hc_app)
      :application.unload(:hc_dep)
      :code.del_path(path)
      Application.delete_env(:hotcode, :allow_app_restart)
      Application.delete_env(:hotcode, :hooks)
      clear_holder()
      reset()
    end)

    :ok
  end

  defp clear_holder, do: for(k <- Hotcode.Holder.keys(), do: Hotcode.Holder.drop(k))

  defp deploy(key, opts \\ []), do: Loader.deploy(unpack!(bundles()[key]), opts)
  defp echo_pid, do: Supervisor.which_children(Demo.AppSup) |> List.keyfind(:echo, 0) |> elem(1)
  defp master, do: :application_controller.get_master(:hc_app)

  # a live client connection owned by the app's echo worker
  defp client_on_echo do
    {:ok, l} = :gen_tcp.listen(0, [:binary, packet: :line, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(l)
    client = connect(port)
    {:ok, server_side} = :gen_tcp.accept(l, 1_000)
    :ok = :gen_tcp.controlling_process(server_side, echo_pid())
    :ok = Echo.adopt(echo_pid(), server_side)
    client
  end

  test "a changed Application.start/2 is blocked unless the signers asked AND the operator allowed it" do
    assert {:error, {:blocked, [%{code: :application_callback}]}} = deploy(:appmod2)

    # asked for, but the operator never allowed this app to restart
    Application.delete_env(:hotcode, :allow_app_restart)

    assert {:error, {:blocked, [%{code: :application_callback}]}} =
             deploy(:appmod2, restart_apps: [:hc_app])
  end

  test "the app restarts in place: new start/2 runs, the worker keeps its state and its connection" do
    client = client_on_echo()
    assert ask(client, "x") == "n=1"
    assert ask(client, "x") == "n=2"
    old_echo = echo_pid()
    old_master = master()

    assert {:ok, report} = deploy(:appmod2, restart_apps: [:hc_app])
    assert [%{app: :hc_app, restored: [[:echo]], dropped: [], lost: []}] = report.app_restart
    assert Enum.any?(report.warnings, &(&1.code == :application_callback))

    # the application really restarted, on the new start/2
    assert master() != old_master
    assert {:box, box, _, _} = List.keyfind(Supervisor.which_children(Demo.AppSup), :box, 0)
    assert Box.get(box) == 7

    # the worker is a new process, but its state and the TCP connection carried over
    assert echo_pid() != old_echo
    assert ask(client, "x") == "n=3"
  end

  test "rollback restarts it again on the old code, state intact" do
    client = client_on_echo()
    assert ask(client, "x") == "n=1"
    {:ok, _} = deploy(:appmod2, restart_apps: [:hc_app])
    assert ask(client, "x") == "n=2"

    assert {:ok, %{app_restart: [%{restored: [[:echo]]}]}} = Loader.rollback()

    refute List.keyfind(Supervisor.which_children(Demo.AppSup), :box, 0)
    assert ask(client, "x") == "n=3"
  end

  test "a new @on_load module needs no restart; replacing it needs the application restarted" do
    client = client_on_echo()
    assert ask(client, "x") == "n=1"

    # new: nothing is replaced, so the application is not touched at all
    assert {:ok, report} = deploy(:onload)
    assert Map.get(report, :app_restart) == nil
    assert ask(client, "x") == "n=2"

    # replacing it is blocked, unless the signers ask AND the operator allowed the restart
    assert {:error, {:blocked, [%{code: :on_load}]}} = deploy(:onload2)

    assert {:ok, report} = deploy(:onload2, restart_apps: [:hc_app])
    assert [%{app: :hc_app, restored: [[:echo]]}] = report.app_restart
    assert apply(Demo.WithOnLoad, :hi, []) == :hi_again
    assert ask(client, "x") == "n=3"
  end

  test "an application that another running application depends on is never restarted" do
    :ok =
      :application.load(
        {:application, :hc_dep,
         [
           description: ~c"d",
           vsn: ~c"1",
           modules: [],
           registered: [],
           applications: [:kernel, :stdlib, :hc_app]
         ]}
      )

    {:ok, _} = Application.ensure_all_started(:hc_dep)

    assert {:error, {:blocked, [%{code: :application_callback}]}} =
             deploy(:appmod2, restart_apps: [:hc_app])

    Application.stop(:hc_dep)
  end

  test "core apps and Hotcode cannot be restarted even if the operator lists them" do
    Application.put_env(:hotcode, :allow_app_restart, [:kernel, :hotcode, :hc_app])
    refute Hotcode.AppSwap.permitted?(:kernel)
    refute Hotcode.AppSwap.permitted?(:hotcode)
    assert Hotcode.AppSwap.permitted?(:hc_app)
  end

  test "if the new code cannot start the app, the deploy is undone and the app comes back on the old code" do
    client = client_on_echo()
    assert ask(client, "x") == "n=1"

    assert {:error, {:app_restart_failed, :hc_app, _}} =
             deploy(:appmod_bad, restart_apps: [:hc_app])

    assert List.keymember?(Application.started_applications(), :hc_app, 0)
    assert %{version: nil, history: []} = Loader.status()
    # old code, old state, same connection
    assert ask(client, "x") == "n=2"

    assert Base.encode16(Demo.AppMod.module_info(:md5)) == md5(:appmod, Demo.AppMod)
    Demo.AppMod.module_info(:attributes) == nil
  end

  describe "dynamic children" do
    defmodule AdoptHook do
      @behaviour Hotcode.Hook

      @impl true
      def after_app_restart(%{keys: keys}),
        do: send(Application.fetch_env!(:hotcode_test, :notify), {:adopt, keys})
    end

    test "their state is stashed and offered to the application to re-adopt" do
      Application.put_env(:hotcode, :hooks, [AdoptHook])
      Application.put_env(:hotcode_test, :notify, self())

      {:ok, dyn} =
        DynamicSupervisor.start_child(Demo.AppDyn, %{
          id: make_ref(),
          start: {Box, :start_link, [0]},
          restart: :temporary
        })

      Box.put(dyn, 42)

      assert {:ok, report} = deploy(:appmod2, restart_apps: [:hc_app])
      assert [%{dynamic_offered: 1}] = report.app_restart
      assert_receive {:adopt, [key]}

      # the app starts a replacement and claims the held state
      {:ok, fresh} =
        DynamicSupervisor.start_child(Demo.AppDyn, %{
          id: make_ref(),
          start: {Box, :start_link, [0]},
          restart: :temporary
        })

      :sys.suspend(fresh)
      assert :ok = Handoff.restore(fresh, key)
      :sys.resume(fresh)
      assert Box.get(fresh) == 42
    end

    test "unclaimed entries are not leaked: they expire and nothing stays held" do
      {:ok, dyn} =
        DynamicSupervisor.start_child(Demo.AppDyn, %{
          id: make_ref(),
          start: {Box, :start_link, [0]},
          restart: :temporary
        })

      Box.put(dyn, 1)
      {:ok, _} = deploy(:appmod2, restart_apps: [:hc_app])
      assert [_] = Hotcode.Holder.keys()
      [key] = Hotcode.Holder.keys()
      Hotcode.Holder.drop(key)
      assert [] = Hotcode.Holder.keys()
    end
  end

  # --- findings from the independent review, each a scenario that used to fail ---

  defp restart_app_with(env) do
    Application.stop(:hc_app)
    for {k, v} <- env, do: Application.put_env(:hotcode_test, k, v)
    on_exit(fn -> for {k, _} <- env, do: Application.delete_env(:hotcode_test, k) end)
    {:ok, _} = Application.ensure_all_started(:hc_app)
  end

  defp free_port do
    {:ok, l} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(l)
    :gen_tcp.close(l)
    port
  end

  describe "listening sockets" do
    test "a worker that owns a fixed-port listener is restarted, not handed off, so the new start/2 can bind" do
      port = free_port()

      restart_app_with(
        extra_children: [%{id: :listen, start: {Hotcode.Demo.Listen, :start_link, [port]}}]
      )

      assert {:ok, report} = deploy(:appmod2, restart_apps: [:hc_app])
      assert [%{lost: [%{path: [:listen], why: why}]}] = report.app_restart
      assert Enum.any?(why, &match?({:listening_sockets, _}, &1))

      # the application is up and the NEW process bound the very same port
      assert List.keymember?(Application.started_applications(), :hc_app, 0)
      assert {:ok, c} = :gen_tcp.connect(~c"127.0.0.1", port, [], 1_000)
      :gen_tcp.close(c)
    end
  end

  describe "workers that trap exits" do
    test "terminate/2 closing the socket cannot close the one that was handed over" do
      restart_app_with(echo_mod: Hotcode.Demo.EchoClosing)

      client = client_on_echo()
      assert ask(client, "x") == "n=1"

      assert {:ok, report} = deploy(:appmod2, restart_apps: [:hc_app])
      assert [%{restored: [[:echo]], dropped: []}] = report.app_restart
      assert ask(client, "x") == "n=2"
    end
  end

  describe "slow start-up" do
    test "a restored worker that is still starting does not crash the loader, and the deploy is recorded" do
      restart_app_with(
        extra_children: [%{id: :slow, start: {Hotcode.Demo.Slow, :start_link, [6_000]}}]
      )

      loader = Process.whereis(Loader)
      assert {:ok, report} = deploy(:appmod2, restart_apps: [:hc_app])

      assert Process.whereis(Loader) == loader
      assert %{version: "app2", history: ["app2"]} = Loader.status()
      assert [%{app: :hc_app}] = report.app_restart
    end

    test "held entries live long enough for the whole restart; only dynamic keys get a short clock after it" do
      {:ok, dyn} =
        DynamicSupervisor.start_child(Demo.AppDyn, %{
          id: make_ref(),
          start: {Box, :start_link, [0]},
          restart: :temporary
        })

      Box.put(dyn, 9)
      client = client_on_echo()
      assert ask(client, "x") == "n=1"

      {:ok, stash} = Hotcode.AppSwap.stash_and_stop(:hc_app)
      [key | _] = Hotcode.Holder.keys()
      # a slow restart must not be racing a 30 s timer
      assert Hotcode.Holder.remaining(key) > 120_000

      {:ok, _} = Hotcode.AppSwap.start_and_restore(stash, %{})
      [dyn_key] = Hotcode.Holder.keys()
      assert Hotcode.Holder.remaining(dyn_key) <= 30_000
    end
  end

  describe "an application that cannot start on the new code" do
    test "processes outside the app are put back completely: code AND state shape" do
      assert {:ok, _} = deploy(:v1)
      {:ok, session} = apply(Demo.Session, :start_link, [:nosock])
      assert %{count: 0} = :sys.get_state(session)

      assert {:error, {:app_restart_failed, :hc_app, _}} =
               deploy(:combo, restart_apps: [:hc_app])

      assert [1] = Demo.Session.module_info(:attributes)[:vsn]
      state = :sys.get_state(session)
      refute Map.has_key?(state, :history)
      assert Base.encode16(Demo.AppMod.module_info(:md5)) == md5(:appmod, Demo.AppMod)
      assert List.keymember?(Application.started_applications(), :hc_app, 0)
    end
  end

  describe "restart type" do
    test "an application keeps the restart type it was started with" do
      Application.stop(:hc_app)
      {:ok, _} = Application.ensure_all_started(:hc_app, :transient)
      assert {:hc_app, :transient} = List.keyfind(:application.info()[:started], :hc_app, 0)

      {:ok, _} = deploy(:appmod2, restart_apps: [:hc_app])
      assert {:hc_app, :transient} = List.keyfind(:application.info()[:started], :hc_app, 0)
    end

    test "an application with included applications is never restarted" do
      :ok =
        :application.load(
          {:application, :hc_inc,
           [description: ~c"i", vsn: ~c"1", modules: [], registered: [], applications: [:kernel]]}
        )

      Application.stop(:hc_app)
      :application.unload(:hc_app)

      :ok =
        :application.load(
          {:application, :hc_app,
           [
             description: ~c"hotcode test app",
             vsn: ~c"1",
             modules: [Demo.AppMod],
             registered: [],
             applications: [:kernel, :stdlib],
             included_applications: [:hc_inc],
             mod: {Demo.AppMod, []}
           ]}
        )

      on_exit(fn -> :application.unload(:hc_inc) end)
      {:ok, _} = Application.ensure_all_started(:hc_app)

      assert {:error, {:has_included_applications, [:hc_inc]}} = Hotcode.AppSwap.check(:hc_app)

      assert {:error, {:blocked, [%{code: :application_callback}]}} =
               deploy(:appmod2, restart_apps: [:hc_app])
    end
  end

  describe "boot replay" do
    test "a stored patch that needed an application restart is replayed, not discarded with everything after it" do
      store = Path.join(System.tmp_dir!(), "hc_boot_#{System.unique_integer([:positive])}")
      Application.put_env(:hotcode, :store_dir, store)
      trust!()

      on_exit(fn ->
        File.rm_rf(store)
        untrust!()
      end)

      envelope =
        signed(:appmod2, %{"Elixir.Demo.AppMod" => md5(:appmod, Demo.AppMod)},
          restart_apps: [:hc_app]
        )

      assert {:ok, %{app_restart: [_]}} = Loader.deploy_binary(envelope)
      assert Base.encode16(Demo.AppMod.module_info(:md5)) == md5(:appmod2, Demo.AppMod)

      # cold boot: the app is not running, the release's own (old) code is on the path
      Application.stop(:hc_app)
      reset()
      assert {:module, _} = :code.ensure_loaded(Demo.AppMod)
      assert Base.encode16(Demo.AppMod.module_info(:md5)) == md5(:appmod, Demo.AppMod)

      Hotcode.Store.reapply()

      assert Base.encode16(Demo.AppMod.module_info(:md5)) == md5(:appmod2, Demo.AppMod)
      assert [_] = File.ls!(store) |> Enum.filter(&(Path.extname(&1) == ".hcp"))
    end
  end

  describe "fault injection (review round two)" do
    test "an unwritable store neither fails the deploy nor leaves the app stopped" do
      Application.put_env(:hotcode, :store_dir, "/dev/null/not-a-dir")
      on_exit(fn -> Application.delete_env(:hotcode, :store_dir) end)

      client = client_on_echo()
      assert ask(client, "x") == "n=1"

      assert {:ok, report} = deploy(:appmod2, restart_apps: [:hc_app])
      refute report.persisted
      assert List.keymember?(Application.started_applications(), :hc_app, 0)
      assert %{history: ["app2"]} = Loader.status()
      assert ask(client, "x") == "n=2"
      assert Hotcode.Holder.keys() == []
    end

    test "junk files in the store directory do not break numbering or crash a deploy" do
      store = Path.join(System.tmp_dir!(), "hc_junk_#{System.unique_integer([:positive])}")
      File.mkdir_p!(store)
      File.write!(Path.join(store, "garbage.hcp"), "x")
      File.write!(Path.join(store, "12abc.patch"), "x")
      Application.put_env(:hotcode, :store_dir, store)

      on_exit(fn ->
        File.rm_rf(store)
        Application.delete_env(:hotcode, :store_dir)
      end)

      assert {:ok, %{persisted: true}} = deploy(:v1)
    end

    test "undoing a deploy that was not stored leaves the patches that were" do
      store = Path.join(System.tmp_dir!(), "hc_keep_#{System.unique_integer([:positive])}")
      Application.put_env(:hotcode, :store_dir, store)

      on_exit(fn ->
        File.rm_rf(store)
        Application.delete_env(:hotcode, :store_dir)
      end)

      assert {:ok, %{persisted: true}} = deploy(:v1)
      stored = File.ls!(store)

      assert {:error, {:app_restart_failed, :hc_app, _}} =
               deploy(:combo, restart_apps: [:hc_app], store: false)

      assert File.ls!(store) == stored
    end

    test "a crash right after the code swap restores the old code instead of leaving a half-deploy" do
      assert {:ok, _} = deploy(:crash1)
      before = Demo.Boom.module_info(:md5)
      loader = Process.whereis(Loader)

      assert {:error, {:crashed, %{code_restored: true}}} = deploy(:crash2)

      assert Process.whereis(Loader) == loader
      assert Demo.Boom.module_info(:md5) == before
      assert %{version: "c1", history: ["c1"]} = Loader.status()
      assert Hotcode.Guard.check() == :ok
    end

    test "a crash after the swap still brings a stopped application back" do
      assert {:ok, _} = deploy(:crash1)
      client = client_on_echo()
      assert ask(client, "x") == "n=1"

      assert {:error, {:crashed, _}} = deploy(:crash2, restart_apps: [])
      assert ask(client, "x") == "n=2"
    end

    test "a release whose beams were stripped of their attributes can still be upgraded" do
      bin = File.read!(Path.join(dir(:v1), "Elixir.Demo.Session.beam"))
      {:ok, {_, stripped}} = :beam_lib.strip(bin, [~c"Attr"])
      tmp = Path.join(System.tmp_dir!(), "stripped_#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp)
      file = Path.join(tmp, "Elixir.Demo.Session.beam")
      File.write!(file, stripped)
      true = :code.add_pathz(String.to_charlist(tmp))

      on_exit(fn ->
        :code.del_path(String.to_charlist(tmp))
        File.rm_rf(tmp)
      end)

      {:module, Demo.Session} =
        :code.load_binary(Demo.Session, String.to_charlist(file), stripped)

      assert {:ok, _} = deploy(:v2)
      assert [2] = Demo.Session.module_info(:attributes)[:vsn]
    end
  end

  describe "two applications restarted together" do
    setup do
      path = String.to_charlist(dir(:apptwo1))
      true = :code.add_pathz(path)

      :ok =
        :application.load(
          {:application, :hc_two,
           [
             description: ~c"second",
             vsn: ~c"1",
             modules: [Demo.AppTwo],
             registered: [],
             applications: [:kernel, :stdlib],
             mod: {Demo.AppTwo, []}
           ]}
        )

      Application.put_env(:hotcode, :allow_app_restart, [:hc_app, :hc_two])
      {:ok, _} = Application.ensure_all_started(:hc_two)

      on_exit(fn ->
        Application.stop(:hc_two)
        :application.unload(:hc_two)
        :code.del_path(path)
      end)
    end

    test "when the second fails, the first is stopped again and BOTH come back on the old code with their state" do
      client = client_on_echo()
      assert ask(client, "x") == "n=1"

      assert {:error, {:app_restart_failed, :hc_two, _}} =
               deploy(:two_bad, restart_apps: [:hc_app, :hc_two])

      started = Application.started_applications()
      assert List.keymember?(started, :hc_app, 0)
      assert List.keymember?(started, :hc_two, 0)
      assert Base.encode16(Demo.AppMod.module_info(:md5)) == md5(:appmod, Demo.AppMod)
      assert Base.encode16(Demo.AppTwo.module_info(:md5)) == md5(:apptwo1, Demo.AppTwo)

      # the first app really was stopped and started again on the OLD start/2: the Box
      # worker that only the new start/2 creates is gone
      refute List.keyfind(Supervisor.which_children(Demo.AppSup), :box, 0)

      # the first app's worker kept its state and its connection through the whole undo
      assert ask(client, "x") == "n=2"
      assert Hotcode.Guard.check() == :ok
    end
  end

  describe "sockets of the :socket backend" do
    test "state holding one is refused for handoff instead of silently losing the connection" do
      state = %{conn: {:"$inet", :gen_tcp_socket, {:"$socket", make_ref()}}}
      assert [{:socket_backend_sockets, 1}] = Handoff.unsafe(self(), state)
      assert [] = Handoff.unsafe(self(), %{ok: 1})
    end
  end
end
