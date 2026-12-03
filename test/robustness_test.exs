defmodule Hotcode.RobustnessTest do
  @moduledoc """
  What happens when the input is wrong or the environment is unkind: garbage where an envelope
  should be, a rollback with nothing to roll back, a health check that fails in every way a
  health check can, a handoff that nobody claims, UDP sockets in the middle of a swap.
  The node must stay up and keep answering every time.
  """
  use ExUnit.Case, async: false

  import Hotcode.Fixtures

  alias Hotcode.{Handoff, Health, Holder, Loader, Swap}
  alias Hotcode.Demo.UdpEcho

  @session "Elixir.Demo.Session"

  setup_all do
    bundles()
    :ok
  end

  setup do
    reset()
    trust!()
    for k <- Holder.keys(), do: Holder.drop(k)

    on_exit(fn ->
      reset()
      untrust!()
      Application.delete_env(:hotcode, :health_check)
    end)

    :ok
  end

  describe "garbage where an envelope should be" do
    test "every kind of malformed input is refused, the node keeps serving, and nothing is loaded" do
      {:ok, %{bundle: bundle}} = Hotcode.Envelope.unpack(signed(:v2, %{@session => nil}))

      inputs = [
        "",
        "not a tar",
        :crypto.strong_rand_bytes(4096),
        # a valid gzip of nothing useful
        :zlib.gzip("hello"),
        # a tar with the right names and nonsense inside
        tar([
          {~c"bundle.tgz", bundle},
          {~c"statement.json", "{nope"},
          {~c"signatures.json", "[]"}
        ]),
        tar([{~c"statement.json", "{}"}]),
        # truncated real envelope
        binary_part(signed(:v2, %{@session => nil}), 0, 200),
        nil,
        :an_atom,
        123
      ]

      for input <- inputs do
        # malformed input counts as an attack, and five of them lock the node out: without this
        # the later inputs would be turned away by the lockout, never reaching the parser
        Hotcode.Guard.reset()

        for result <- [
              Loader.deploy_binary(input),
              Loader.plan_binary(input),
              Loader.preflight_binary(input)
            ] do
          assert {:error, reason} = result
          refute match?({:locked_out, _}, reason), "#{inspect(input)} was not even parsed"
          # the parser may refuse, but it must not be the lockout turning the input away
        end
      end

      assert %{version: v} = Loader.status()
      assert v != "2"
      assert :code.is_loaded(Demo.Session) == false
    end

    test "a signed rollback is garbage too: refused, not crashed" do
      for input <- ["", "xx", :crypto.strong_rand_bytes(512), nil] do
        assert {:error, _} = Loader.rollback_signed(input)
      end

      assert %{} = Loader.status()
    end
  end

  describe "rolling back" do
    test "with nothing deployed there is nothing to roll back" do
      assert {:error, :nothing_to_roll_back} = Loader.rollback()

      rb =
        Hotcode.Envelope.build_rollback(audience: "test", target_version: "1")
        |> Hotcode.Envelope.sign(priv(:alice))

      assert {:error, _} = Loader.rollback_signed(rb)
      assert %{} = Loader.status()
    end

    test "a rollback is refused after it has used up the stack, and the node is where it started" do
      {:ok, _} = Loader.deploy_binary(signed(:v2, %{@session => nil}))
      assert {:ok, _} = Loader.rollback()
      assert {:error, :nothing_to_roll_back} = Loader.rollback()
      assert :code.is_loaded(Demo.Session) == false
    end
  end

  describe "Hotcode.Health.check/0 in every shape a health check takes" do
    for {name, mfa, expected} <- [
          {"unset", nil, :ok},
          {"returns :ok", {Hotcode.Fixtures, :health, [:ok]}, :ok},
          {"returns true", {Hotcode.Fixtures, :health, [true]}, :ok},
          {"returns false", {Hotcode.Fixtures, :health, [false]}, {:error, {:unhealthy, false}}},
          {"returns nil", {Hotcode.Fixtures, :health, [nil]}, {:error, {:unhealthy, nil}}},
          {"returns an error tuple", {Hotcode.Fixtures, :health, [{:error, :db_down}]},
           {:error, :db_down}}
        ] do
      test "#{name}" do
        case unquote(Macro.escape(mfa)) do
          nil -> Application.delete_env(:hotcode, :health_check)
          mfa -> Application.put_env(:hotcode, :health_check, mfa)
        end

        assert Health.check() == unquote(Macro.escape(expected))
      end
    end

    test "raises, and is reported as an error instead of taking the caller down" do
      Application.put_env(:hotcode, :health_check, {Hotcode.Fixtures, :health_raises, []})
      assert {:error, "the database is on fire"} = Health.check()
    end

    test "points at a function that does not exist: still an error, not a crash" do
      Application.put_env(:hotcode, :health_check, {Hotcode.Fixtures, :no_such_function, []})
      assert {:error, _} = Health.check()
    end
  end

  describe "Holder" do
    test "asking for what is not there is an answer, not a crash" do
      assert :error = Holder.state(:nope)
      assert :error = Holder.touch(:nope, 100)
      assert nil == Holder.remaining(:nope)
      assert :error = Holder.attach(:nope, self())
      assert :ok = Holder.drop(:nope)
    end

    test "touch re-arms an entry's expiry; remaining reports it" do
      :ok = Holder.deposit(:k, %{a: 1}, [], 200)
      assert {:ok, %{a: 1}} = Holder.state(:k)
      assert Holder.remaining(:k) <= 200

      assert :ok = Holder.touch(:k, 5_000)
      assert Holder.remaining(:k) > 1_000
      Holder.drop(:k)
    end

    test "stray messages are ignored" do
      send(Holder, :whatever)
      send(Holder, {:udp, :no_such_port, :x})
      assert is_list(Holder.keys())
    end
  end

  describe "a UDP socket survives a swap" do
    test "datagrams in flight during the replacement are answered once and in order" do
      {:ok, sup} =
        Supervisor.start_link([%{id: :udp, start: {UdpEcho, :start_link, [nil]}}],
          strategy: :one_for_one
        )

      [{:udp, old, _, _}] = Supervisor.which_children(sup)
      port = UdpEcho.port(old)

      # Linux defaults to a 16 KB receive buffer, which a burst of 100 datagrams overflows
      {:ok, client} =
        :gen_udp.open(0, [:binary, active: false, ip: {127, 0, 0, 1}, recbuf: 1_000_000])

      ask = fn -> :gen_udp.send(client, {127, 0, 0, 1}, port, "x") end

      for _ <- 1..50, do: ask.()
      Process.sleep(5)
      assert {:ok, new} = Swap.child(sup, :udp)
      assert new != old
      for _ <- 1..50, do: ask.()

      replies =
        for _ <- 1..100 do
          {:ok, {_, _, data}} = :gen_udp.recv(client, 0, 2_000)
          data
        end

      assert replies == for(n <- 1..100, do: "n=#{n}")
      assert [] = Holder.keys()
      assert UdpEcho.port(new) == port
    end

    test "an unclaimed UDP entry expires and its socket is closed" do
      {:ok, pid} = UdpEcho.start_link(nil)
      port = UdpEcho.port(pid)
      :sys.suspend(pid)
      assert :ok = Handoff.extract(pid, {:udp, 1}, 100)
      Process.sleep(250)
      assert [] = Holder.keys()

      # the socket was closed, so the port can be bound again (a suspended process that merely
      # ignored datagrams would leave it taken)
      assert {:ok, s} = :gen_udp.open(port, [:binary, ip: {127, 0, 0, 1}])
      :gen_udp.close(s)
    end
  end

  defmodule Flaky do
    @moduledoc false
    use GenServer

    def start_link(_) do
      if :persistent_term.get({__MODULE__, :fail}, false),
        do: {:error, :boom},
        else: GenServer.start_link(__MODULE__, nil)
    end

    def init(_), do: {:ok, %{n: 1}}
  end

  describe "Swap says no, and says why, without leaving a mess" do
    setup do
      on_exit(fn -> :persistent_term.erase({Flaky, :fail}) end)

      {:ok, sup} =
        Supervisor.start_link(
          [
            %{id: :flaky, start: {Flaky, :start_link, [nil]}},
            %{
              id: :inner,
              type: :supervisor,
              start: {Supervisor, :start_link, [[], [strategy: :one_for_one]]}
            }
          ],
          strategy: :one_for_one
        )

      {:ok, sup: sup}
    end

    test "a child that is not there, not running, or a supervisor", %{sup: sup} do
      assert {:error, :no_such_child} = Swap.child(sup, :ghost)
      assert {:error, :is_a_supervisor} = Swap.child(sup, :inner)

      :ok = Supervisor.terminate_child(sup, :flaky)
      assert {:error, :not_running} = Swap.child(sup, :flaky)
    end

    test "a replacement that will not start is an error, and nothing stays held", %{sup: sup} do
      :persistent_term.put({Flaky, :fail}, true)
      assert {:error, {:restart_failed, :boom}} = Swap.child(sup, :flaky)
      assert [] = Holder.keys()
    end

    test "a process whose state is unsafe to move is refused unless forced", %{sup: sup} do
      {:ok, echo_sup} =
        Supervisor.start_link([%{id: :echo, start: {Hotcode.Demo.Echo, :start_link, [nil]}}],
          strategy: :one_for_one
        )

      [{:echo, old, _, _}] = Supervisor.which_children(echo_sup)
      Hotcode.Demo.Echo.link_helper(old)

      assert {:error, {:unsafe_state, _}} = Swap.child(echo_sup, :echo)
      assert Process.alive?(old)

      # the operator who knows better can say so
      assert {:ok, new} = Swap.child(echo_sup, :echo, force: true)
      assert new != old
      _ = sup
    end
  end

  defp tar(files) do
    tmp = Path.join(System.tmp_dir!(), "rb_#{System.unique_integer([:positive])}.tgz")
    :ok = :erl_tar.create(String.to_charlist(tmp), files, [:compressed])
    File.read!(tmp) |> tap(fn _ -> File.rm(tmp) end)
  end
end
