defmodule Hotcode.DrainTest do
  @moduledoc """
  A process that still runs the displaced version of a module makes the next deploy of that
  module refuse (`:lingering_old_code`). `--wait-for-old-code` waits for it to end first.
  """
  use ExUnit.Case, async: false

  import Hotcode.Fixtures

  alias Hotcode.{Client, Drain, Loader}

  @linger "Elixir.Demo.Linger"

  setup_all do
    bundles()
    :ok
  end

  setup do
    reset()

    on_exit(fn ->
      untrust!()
      reset()
    end)

    # v1, a loop process started on it, then v2: the loop still runs v1, which is now "old"
    {:ok, _} = Loader.deploy(unpack!(bundles().linger1))
    loop = apply(Demo.Linger, :spin, [])
    {:ok, %{lingering: %{Demo.Linger => [^loop]}}} = Loader.deploy(unpack!(bundles().linger2))
    on_exit(fn -> send(loop, :stop) end)
    {:ok, loop: loop}
  end

  # a gated job: ends when the test says so, after `ms`
  defp stop_after(pid, ms), do: spawn(fn -> Process.sleep(ms) && send(pid, :stop) end)

  describe "Hotcode.Drain" do
    test "names the process and the module while it runs; :ok once it ended", %{loop: loop} do
      assert {:error, {:lingering_old_code, %{Demo.Linger => [^loop]}}} =
               Drain.wait_for_old_code([Demo.Linger], 0)

      stop_after(loop, 200)
      t0 = System.monotonic_time(:millisecond)
      assert :ok = Drain.wait_for_old_code([Demo.Linger], 5_000, interval: 20)
      assert System.monotonic_time(:millisecond) - t0 >= 150
      assert Drain.lingering([Demo.Linger]) == %{}
    end

    test "gives up after the timeout and says who is still there", %{loop: loop} do
      t0 = System.monotonic_time(:millisecond)

      assert {:error, {:lingering_old_code, %{Demo.Linger => [^loop]}}} =
               Drain.wait_for_old_code([Demo.Linger], 300, interval: 50)

      assert (System.monotonic_time(:millisecond) - t0) in 300..2_000
      assert Process.alive?(loop)
    end

    test "await_children/2 waits for a Task.Supervisor to finish its tasks" do
      {:ok, sup} = Task.Supervisor.start_link()

      {:ok, _} =
        Task.Supervisor.start_child(sup, fn ->
          receive do
            :go -> :ok
          end
        end)

      assert {:error, {:still_running, 1}} = Drain.await_children(sup, 100, interval: 20)
      [pid] = Task.Supervisor.children(sup)
      spawn(fn -> Process.sleep(100) && send(pid, :go) end)
      assert :ok = Drain.await_children(sup, 5_000, interval: 20)
    end
  end

  describe "a signed deploy over HTTP" do
    setup do
      trust!()
      port = Hotcode.E2E.free_port()
      {:ok, pid} = Hotcode.serve(port: port)

      on_exit(fn ->
        for {id, ^pid, _, _} <- Supervisor.which_children(Hotcode.Supervisor) do
          Supervisor.terminate_child(Hotcode.Supervisor, id)
          Supervisor.delete_child(Hotcode.Supervisor, id)
        end
      end)

      # the third version of the module: v1's code again, signed against v2
      {:ok,
       client: Client.new("http://127.0.0.1:#{port}", key: priv(:alice)),
       v3: fn -> signed(:linger1, %{@linger => md5(:linger2, Demo.Linger)}) end}
    end

    test "without a wait it is refused at once, naming the module and the process",
         %{client: c, v3: v3, loop: loop} do
      assert {:error, {409, %{"failure" => %{"stage" => "plan", "reason" => reason}}}} =
               Client.deploy(c, v3.(), scope: :local)

      assert inspect(reason) =~ "lingering_old_code"
      assert inspect(reason) =~ "Demo.Linger"
      assert inspect(reason) =~ inspect(loop)
      assert Loader.status().version == "l2"
    end

    test "with wait_for_old_code the node waits for the job to end, then deploys",
         %{client: c, v3: v3, loop: loop} do
      stop_after(loop, 300)

      assert {:ok, %{"ok" => true}} =
               Client.deploy(c, v3.(), scope: :local, wait_for_old_code: 10_000)

      assert Loader.status().version == "l1"
    end

    test "a wait that runs out is the same refusal", %{client: c, v3: v3} do
      assert {:error, {409, %{"failure" => %{"reason" => reason}}}} =
               Client.deploy(c, v3.(), scope: :local, wait_for_old_code: 300)

      assert inspect(reason) =~ "lingering_old_code"
    end

    test "the node's default (config :hotcode, wait_for_old_code:) applies when the caller asks nothing",
         %{client: c, v3: v3, loop: loop} do
      Application.put_env(:hotcode, :wait_for_old_code, 10_000)
      on_exit(fn -> Application.delete_env(:hotcode, :wait_for_old_code) end)
      stop_after(loop, 300)
      assert {:ok, %{"ok" => true}} = Client.deploy(c, v3.(), scope: :local)
    end

    test "the loader answers while a node waits", %{client: c, v3: v3, loop: loop} do
      task =
        Task.async(fn -> Client.deploy(c, v3.(), scope: :local, wait_for_old_code: 10_000) end)

      Process.sleep(200)
      # the loader is not the one waiting: it answers (a deploy holds it for its whole run)
      assert %{version: "l2"} = GenServer.call(Loader, :status, 1_000)
      send(loop, :stop)
      assert {:ok, %{"ok" => true}} = Task.await(task, 15_000)
    end
  end

  describe "the command" do
    test "--wait-for-old-code is parsed, bounded and sent" do
      assert Mix.Tasks.Hotcode.Push.scope_opts(wait_for_old_code: "90s") == [
               wait_for_old_code: 90_000
             ]

      assert Mix.Tasks.Hotcode.Push.scope_opts(local: true, wait_for_old_code: "2m") ==
               [scope: :local, wait_for_old_code: 120_000]
    end
  end
end
