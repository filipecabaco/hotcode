defmodule Hotcode.HardeningLoaderTest do
  @moduledoc """
  Regression tests for the loader findings of the security review: the replay counter, the
  signature list, the failure lockout, hooks that exit, the struct scan and the table check.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Hotcode.Fixtures

  alias Hotcode.{Archive, Envelope, Guard, Loader, StructMigrator, Table}

  @session "Elixir.Demo.Session"
  @policy [canary: 1, soak_ms: 60_000, success: 0.99, halt_failures: 1, require_promote: true]

  setup_all do
    bundles()
    :ok
  end

  defp load_v1 do
    for path <- Path.wildcard(Path.join(dir(:v1), "*.beam")) do
      {:ok, {mod, _}} = :beam_lib.md5(File.read!(path))
      {:module, ^mod} = :code.load_binary(mod, String.to_charlist(path), File.read!(path))
    end
  end

  defp seq_of(env) do
    {:ok, %{statement: st}} = Envelope.unpack(env)
    Hotcode.JSON.decode!(st)["seq"]
  end

  # an envelope assembled by hand: any statement, any bundle, any list of signatures
  defp craft(bundle, statement, sigs) do
    Archive.pack([
      {"bundle.tgz", bundle},
      {"statement.json", statement},
      {"signatures.json", Hotcode.JSON.encode!(sigs)}
    ])
  end

  defp deploy_statement(bundle, version, base) do
    now = System.os_time(:millisecond)

    Hotcode.JSON.encode!(%{
      "v" => 1,
      "type" => "deploy",
      "audience" => "test",
      "version" => version,
      "bundle_sha256" => Hotcode.Hash.file(bundle),
      "issued_at" => now,
      "seq" => now,
      "expires_at" => now + 60_000,
      "base" => base
    })
  end

  defp signature(key, statement) do
    sig = :crypto.sign(:eddsa, :none, Envelope.signed_message(statement), [priv(key), :ed25519])
    %{"fp" => Hotcode.Trust.fingerprint(elem(key(key), 0)), "sig" => Base.encode64(sig)}
  end

  defp junk_signature(key),
    do: %{
      "fp" => Hotcode.Trust.fingerprint(elem(key(key), 0)),
      "sig" => Base.encode64(:binary.copy(<<1>>, 64))
    }

  # the bundle of `key` with its files changed by `fun` (a map of name => bytes)
  defp tampered(key, fun) do
    {:ok, files} = Archive.extract(bundle(key))
    files |> fun.() |> Enum.sort() |> Archive.pack()
  end

  describe "X1: the replay counter is never lowered" do
    setup do
      reset()
      trust!()
      load_v1()

      on_exit(fn ->
        reset()
        untrust!()
      end)
    end

    test "a retry armed by a resume keeps the counter, so a rolled-back statement stays refused" do
      now = System.os_time(:millisecond)

      env_a =
        signed(:v2, %{@session => md5(:v1, Demo.Session)}, rollout: @policy, now: now - 60_000)

      s = seq_of(env_a)
      assert {:ok, _} = Loader.deploy_binary(env_a, require_rollout: true, expect: {"2", s})
      assert {:ok, _} = Loader.rollback(target_version: "2", target_seq: s, retryable: true)

      env_b =
        signed(:plain1, %{"Elixir.Demo.Plain" => nil, "Elixir.Demo.Plain.State" => nil},
          now: now - 50_000
        )

      assert {:ok, _} = Loader.deploy_binary(env_b)

      rb =
        Envelope.build_rollback(audience: "test", target_version: "p1", now: now - 40_000)
        |> Envelope.sign(priv(:alice))

      assert {:ok, _} = Loader.rollback_signed(rb)
      r = seq_of(rb)

      assert :ok = Loader.allow_retry("2", s)
      assert {:ok, _} = Loader.deploy_binary(env_a, retry: {"2", s}, require_rollout: true)

      assert Loader.status().last_seq == r
      assert :persistent_term.get({Loader, :seq}) == r
      assert {:error, {:replayed_or_stale, ^r}} = Loader.deploy_binary(env_b)
      assert Loader.status().version == "2"
    end
  end

  describe "X2: the list of signatures is bounded" do
    setup do
      reset()
      trust!()

      on_exit(fn ->
        reset()
        untrust!()
      end)
    end

    test "more entries than the cap is a malformed envelope, refused before any verification" do
      bundle = bundle(:v2)
      st = deploy_statement(bundle, "2", %{@session => nil})
      env = craft(bundle, st, [signature(:alice, st) | List.duplicate(junk_signature(:bob), 64)])

      assert {:error, {:bad_envelope, :too_many_signatures}} = Loader.deploy_binary(env)
      assert {:error, {:bad_envelope, :too_many_signatures}} = Loader.plan_binary(env)
    end

    test "a flood of copies of a trusted fingerprint costs no verification time" do
      bundle = bundle(:v2)
      st = deploy_statement(bundle, "2", %{@session => nil})
      env = craft(bundle, st, List.duplicate(junk_signature(:alice), 100_000))

      {us, result} = :timer.tc(fn -> Loader.deploy_binary(env) end)
      assert {:error, _} = result
      assert us < 2_000_000
    end

    test "one entry per trusted key is verified; a genuine envelope still passes" do
      bundle = bundle(:v2)
      st = deploy_statement(bundle, "2", %{@session => nil})

      env =
        craft(bundle, st, [signature(:alice, st), junk_signature(:alice), junk_signature(:bob)])

      assert {:ok, _} = Loader.deploy_binary(env)
    end
  end

  describe "X3: a refusal reachable with one key in plan mode counts toward the lockout" do
    setup do
      reset()
      trust!(threshold: 2)

      on_exit(fn ->
        reset()
        untrust!()
      end)
    end

    defp plan_with_one_key(bundle) do
      st = deploy_statement(bundle, "2", %{@session => nil})
      Loader.plan_binary(craft(bundle, st, [signature(:alice, st)]))
    end

    test "a manifest that does not match its beams" do
      bad =
        tampered(:v2, fn files ->
          m = Hotcode.JSON.decode!(files["manifest.json"])
          m = put_in(m, ["modules", @session], "0000")
          Map.put(files, "manifest.json", Hotcode.JSON.encode!(m))
        end)

      for _ <- 1..5, do: assert({:error, :manifest_mismatch} = plan_with_one_key(bad))
      assert {:error, {:locked_out, _}} = Guard.check()
    end

    test "a beam that does not read" do
      bad = tampered(:v2, &Map.put(&1, "ebin/#{@session}.beam", "not a beam"))

      for _ <- 1..5, do: assert({:error, {:bad_beam, _}} = plan_with_one_key(bad))
      assert {:error, {:locked_out, _}} = Guard.check()
    end
  end

  defmodule ExitHook do
    @moduledoc false
    def before_deploy(_plan), do: Supervisor.count_children(:no_such_task_supervisor)
  end

  defmodule ThrowHook do
    @moduledoc false
    def before_deploy(_plan), do: throw(:nope)
  end

  describe "X5: a before_deploy hook that exits or throws" do
    setup do
      reset()
      trust!()

      on_exit(fn ->
        Application.delete_env(:hotcode, :hooks)
        reset()
        untrust!()
      end)
    end

    for hook <- [ExitHook, ThrowHook] do
      test "#{inspect(hook)} vetoes the preflight and the deploy; the loader keeps its history" do
        hook = unquote(hook)
        assert {:ok, _} = Loader.deploy_binary(signed(:v2, %{@session => nil}))
        pid = Process.whereis(Loader)

        Application.put_env(:hotcode, :hooks, [hook])
        v3 = signed(:v3, %{@session => md5(:v2, Demo.Session)})

        capture_log(fn ->
          assert {:error, {:vetoed_by_hook, ^hook, _}} = Loader.preflight_binary(v3)
          assert {:error, {:vetoed_by_hook, ^hook, _}} = Loader.deploy_binary(v3)
        end)

        assert Process.whereis(Loader) == pid
        assert %{version: "2", history: ["2"]} = Loader.status()
      end
    end
  end

  describe "X9: the struct scan leaves processes that do not speak :sys alone" do
    setup do
      reset()
      Application.put_env(:hotcode, :allowed_prefixes, ["Demo"])

      on_exit(fn ->
        Application.delete_env(:hotcode, :allowed_prefixes)
        reset()
      end)
    end

    test "a Task under allowed_prefixes does not block a struct change, and gets no :sys message" do
      {:ok, _} = Loader.deploy(unpack!(bundles().plain1))
      parent = self()

      task =
        spawn(fn ->
          Process.put(:"$initial_call", {Demo.Poller, :"-start/0-fun-0-", 0})
          Process.put(:"$ancestors", [parent])
          send(parent, :ready)

          receive do
            :stop -> :ok
          end
        end)

      assert_receive :ready
      on_exit(fn -> send(task, :stop) end)

      {:ok, plan} = Loader.plan(unpack!(bundles().plain2))
      assert Enum.any?(plan.findings, &(&1.code == :state_not_read))

      {us, result} = :timer.tc(fn -> Loader.deploy(unpack!(bundles().plain2)) end)
      assert {:ok, _} = result
      assert us < 3_000_000
      assert {:messages, []} = Process.info(task, :messages)
    end
  end

  describe "X10: the table check is bounded" do
    setup do
      reset()
      :ets.delete_all_objects(Hotcode.Tables)
      {:ok, _} = Loader.deploy(unpack!(bundles().tab1))
      parent = self()

      owner =
        spawn(fn ->
          {:ok, _} = Demo.Tab.create()
          Demo.Tab.put(:a, 1)
          Demo.Tab.put(:b, 2)
          send(parent, :ready)
          receive do: (:stop -> :ok)
        end)

      assert_receive :ready

      on_exit(fn ->
        send(owner, :stop)
        Application.delete_env(:hotcode, :table_check)
        Table.drop(:demo_tab)
        reset()
      end)
    end

    test "an upgrade step that never returns is refused after the timeout, nothing loaded" do
      Application.put_env(:hotcode, :table_check, timeout_ms: 300)
      loop = Hotcode.Test.build("test/fixtures/tab/v2_loop", version: "tab2-loop").binary

      {us, result} = :timer.tc(fn -> Loader.deploy(unpack!(loop)) end)
      assert {:error, {:table_migration_failed, info}} = result
      assert info.reason == {:check_timed_out, 300}
      assert info.loaded == false
      assert us < 5_000_000
      assert %{version: "tab1"} = Loader.status()
      assert :demo_tab |> :ets.tab2list() |> Enum.sort() == [a: 1, b: 2]
    end

    test "a table with more rows than the cap is refused with a clear reason" do
      Application.put_env(:hotcode, :table_check, max_rows: 1)

      assert {:error, {:table_migration_failed, info}} = Loader.deploy(unpack!(bundles().tab2))
      assert info.reason == {:too_many_rows, 2, 1}
      assert info.message =~ "max_rows"
      assert %{version: "tab1"} = Loader.status()
    end
  end

  describe "X12: a plan below the threshold cannot fill the atom table" do
    setup do
      reset()
      trust!(threshold: 2)

      on_exit(fn ->
        Application.delete_env(:hotcode, :plan_new_atoms)
        reset()
        untrust!()
      end)
    end

    defp bomb_base do
      case :persistent_term.get({__MODULE__, :bomb_base}, nil) do
        nil ->
          # an atom name: a nested `defmodule Demo...` would get this module's prefix
          {:module, _, bin, _} =
            defmodule :"Elixir.Demo.HardAtomBomb" do
              @moduledoc false
              def hi, do: :ok
            end

          :persistent_term.put({__MODULE__, :bomb_base}, bin)
          bin

        bin ->
          bin
      end
    end

    # the module above, with `n` atoms this VM does not have added to its atom table
    # opts: `decoy: true` puts a small latin-1 `Atom` chunk BEFORE the real `AtU8` table (what
    # `:beam_lib` reads is the `AtU8` one); `same: true` repeats ONE new name n times
    defp atom_bomb(tag, n, opts \\ []) do
      bin = bomb_base()
      {:ok, {_, [atoms: atoms]}} = :beam_lib.chunks(bin, [:atoms])
      base = Enum.map(atoms, &Atom.to_string(elem(&1, 1)))

      fresh =
        if opts[:same],
          do: List.duplicate("#{tag}_same", n),
          else: for(i <- 1..n, do: "#{tag}_#{i}")

      names = base ++ fresh
      table = IO.iodata_to_binary([<<length(names)::32>>, for(m <- names, do: [byte_size(m), m])])
      {:ok, _, chunks} = :beam_lib.all_chunks(bin)
      chunks = List.keyreplace(chunks, ~c"AtU8", 0, {~c"AtU8", table})

      chunks =
        if opts[:decoy] do
          first = hd(base)
          [{~c"Atom", <<1::signed-32, byte_size(first), first::binary>>} | chunks]
        else
          chunks
        end

      {:ok, evil} = :beam_lib.build_module(chunks)

      name = "Elixir.Demo.HardAtomBomb"
      manifest = %{"version" => tag, "modules" => %{name => Hotcode.Hash.code(evil)}}

      bundle =
        Archive.pack([
          {"manifest.json", Hotcode.JSON.encode!(manifest)},
          {"ebin/#{name}.beam", evil}
        ])

      {:ok, {_, md5}} = :beam_lib.md5(bin)
      base = %{name => Base.encode16(md5)}
      st = deploy_statement(bundle, tag, base)
      craft(bundle, st, [signature(:alice, st)])
    end

    defp exists?(name) do
      _ = String.to_existing_atom(name)
      true
    rescue
      ArgumentError -> false
    end

    test "a beam naming 30_000 new atoms is refused, and none of them is created" do
      tag = "hc_x12_#{System.unique_integer([:positive])}"
      env = atom_bomb(tag, 30_000)

      before = :erlang.system_info(:atom_count)
      assert {:error, {:too_many_atoms, 30_000, 20_000}} = Loader.plan_binary(env)
      assert :erlang.system_info(:atom_count) - before < 100
      refute exists?("#{tag}_1")

      # the bomb is real: with the limits lifted, analyzing the plan creates its atoms
      Application.put_env(:hotcode, :plan_new_atoms, per_plan: 1_000_000, per_boot: 1_000_000)
      small = "hc_x12s_#{System.unique_integer([:positive])}"
      before = :erlang.system_info(:atom_count)
      Loader.plan_binary(atom_bomb(small, 2_000))
      assert :erlang.system_info(:atom_count) - before >= 2_000
    end

    test "a small decoy Atom chunk placed before the real table does not hide it" do
      tag = "hc_x12d_#{System.unique_integer([:positive])}"
      before = :erlang.system_info(:atom_count)

      assert {:error, {:too_many_atoms, 30_000, 20_000}} =
               Loader.plan_binary(atom_bomb(tag, 30_000, decoy: true))

      assert :erlang.system_info(:atom_count) - before < 100
    end

    test "a name repeated in a table is one atom" do
      tag = "hc_x12r_#{System.unique_integer([:positive])}"
      assert {:ok, _} = Loader.plan_binary(atom_bomb(tag, 30_000, same: true))
    end

    test "below the per-plan limit, the plans of one boot together are bounded" do
      Application.put_env(:hotcode, :plan_new_atoms, per_plan: 1_000, per_boot: 1_500)

      first = "hc_x12a_#{System.unique_integer([:positive])}"
      assert {:ok, _} = Loader.plan_binary(atom_bomb(first, 800))
      # the same patch again creates nothing new and costs nothing
      assert {:ok, _} = Loader.plan_binary(atom_bomb(first, 800))

      second = "hc_x12b_#{System.unique_integer([:positive])}"
      before = :erlang.system_info(:atom_count)

      assert {:error, {:too_many_atoms, 1_600, 1_500}} =
               Loader.plan_binary(atom_bomb(second, 800))

      assert :erlang.system_info(:atom_count) - before < 100
    end

    test "an ordinary plan with one of two signatures still works" do
      assert {:ok, %{changed: [Demo.Session]}} =
               Loader.plan_binary(signed(:v2, %{@session => nil}))
    end
  end

  describe "X10: StructMigrator.holds?/2 is bounded" do
    test "a term larger than the budget counts as holding (the scan treats the process as a holder)" do
      big = Enum.to_list(1..100_000)
      {us, held} = :timer.tc(fn -> StructMigrator.holds?(big, [Demo.Nothing]) end)
      assert held
      assert us < 500_000

      deep = Enum.reduce(1..100, :leaf, fn _, acc -> {acc} end)
      assert StructMigrator.holds?(deep, [Demo.Nothing])

      refute StructMigrator.holds?(%{a: [1, 2, {3}]}, [Demo.Nothing])
      assert StructMigrator.holds?(%{a: [%{__struct__: Demo.Nothing}]}, [Demo.Nothing])
    end
  end
end
