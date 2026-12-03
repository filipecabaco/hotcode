defmodule Hotcode.ZeroConfigTest do
  @moduledoc "Code that knows nothing about Hotcode must still upgrade safely."
  use ExUnit.Case, async: false

  import Hotcode.Fixtures

  alias Hotcode.Loader

  setup_all do
    bundles()
    :ok
  end

  setup do
    reset()
    on_exit(&reset/0)
    :ok
  end

  defp deploy!(key, opts \\ []) do
    {:ok, report} = Loader.deploy(unpack!(bundles()[key]), opts)
    report
  end

  # Demo.* only exists after a deploy, so call it dynamically
  defp plain(fun, args), do: apply(Demo.Plain, fun, args)

  describe "a struct that changes inside a process the patch does not touch" do
    setup do
      Application.put_env(:hotcode, :allowed_prefixes, ["Demo"])
      on_exit(fn -> Application.delete_env(:hotcode, :allowed_prefixes) end)
    end

    test "is reshaped there too, found by looking at state; processes that do not hold it are left alone" do
      deploy!(:plain1)

      {:ok, holder} =
        Demo.Bystander.start_link(%{wrapped: [apply(Demo.Plain.State, :__struct__, [])]})

      {:ok, other} = Demo.Bystander.start_link(%{just: :data})

      {:ok, plan} = Loader.plan(unpack!(bundles().plain2))
      # the bystander that holds the struct is reached; the other one is not
      assert plan.processes == 1

      deploy!(:plain2)

      assert %{wrapped: [%{__struct__: Demo.Plain.State, label: "default", count: 0} = shaped]} =
               Demo.Bystander.held(holder)

      refute Map.has_key?(shaped, :unused)
      assert Demo.Bystander.held(other) == %{just: :data}
    end

    # examples/pulse: a Phoenix channel keeps the struct in `socket.assigns`, and its process
    # reports `{PulseWeb.RoomChannel, :join, 3}`, not `{_, :init, 1}`. No `carriers` needed.
    test "inside a Phoenix channel process (initial call {Channel, :join, 3}), and back on rollback" do
      deploy!(:plain1)
      struct = apply(Demo.Plain.State, :__struct__, [])

      {:ok, channel} =
        Demo.Bystander.start_link(%{assigns: %{counter: struct}},
          initial_call: {Demo.RoomChannel, :join, 3}
        )

      deploy!(:plain2)
      assert %{assigns: %{counter: shaped}} = Demo.Bystander.held(channel)
      assert %{label: "default"} = shaped
      refute Map.has_key?(shaped, :unused)

      {:ok, _} = Loader.rollback()
      assert %{assigns: %{counter: back}} = Demo.Bystander.held(channel)
      assert Map.has_key?(back, :unused)
      refute Map.has_key?(back, :label)
    end

    # Found by examples/pulse: a channel process runs PulseWeb.RoomChannel's code inside
    # Phoenix.Channel.Server, so it was not suspended when RoomChannel changed. A request it
    # was handling at the moment of the switch ran half on the old code and half on the new
    # (the checker saw one reply tagged v3 in the v2 format).
    test "a process running a changed module's code (initial call {Mod, :join, 3}) is suspended across the switch" do
      deploy!(:plain1)
      {:ok, before} = Loader.plan(unpack!(bundles().plain2))

      {:ok, channel} =
        Demo.Bystander.start_link(%{nothing: :of_interest}, initial_call: {Demo.Plain, :join, 3})

      {:ok, plan} = Loader.plan(unpack!(bundles().plain2))
      assert plan.processes == before.processes + 1

      report = deploy!(:plain2)
      assert report.migrated == before.processes + 1
      assert Demo.Bystander.held(channel) == %{nothing: :of_interest}
    end
  end

  describe "a plain GenServer with structs in its state" do
    test "struct changes are migrated with no macros and no code_change" do
      deploy!(:plain1)
      {:ok, pid} = plain(:start_link, [nil])
      plain(:bump, [pid])
      plain(:bump, [pid])
      assert plain(:version, [pid]) == "plain-v1"
      assert %{main: %{unused: nil}} = plain(:state, [pid])

      report = deploy!(:plain2)
      assert %{processes: 1, migrated: 1} = report

      state = plain(:state, [pid])
      assert state.main.count == 2
      assert state.main.label == "default"
      refute Map.has_key?(state.main, :unused)
      # structs nested in lists are migrated too
      assert [%{count: 7, label: "default"}] = state.log
      assert plain(:version, [pid]) == "plain-v2"
    end

    test "rollback reshapes the structs back" do
      deploy!(:plain1)
      {:ok, pid} = plain(:start_link, [nil])
      plain(:bump, [pid])
      deploy!(:plain2)

      assert {:ok, %{killed: []}} = Loader.rollback()

      state = plain(:state, [pid])
      assert state.main.count == 1
      assert Map.has_key?(state.main, :unused)
      refute Map.has_key?(state.main, :label)
      assert plain(:version, [pid]) == "plain-v1"
    end
  end

  describe "analyzer" do
    test "plan is a dry run" do
      {:ok, plan} = Loader.plan(unpack!(bundles().plain1))
      assert plan.new == [Demo.Plain, Demo.Plain.State]
      # (the suite compiles in MIX_ENV=test: that warning is the test environment's)
      assert Enum.reject(plan.findings, &(&1.code == :build_env)) == []
      assert :code.is_loaded(Demo.Plain) == false
    end

    test "a NEW @on_load module is only a warning; REPLACING a loaded one is blocked unless forced" do
      # nothing is replaced, so nothing can be killed: this is how a Rustler NIF version ships
      report = deploy!(:onload)
      assert Enum.any?(report.warnings, &(&1.code == :on_load and &1.severity == :warn))
      assert apply(Demo.WithOnLoad, :hi, []) == :hi

      # a changed version of the module that is now loaded would unload its library and
      # kill processes running the old code
      assert {:error, {:blocked, [%{code: :on_load}]}} = Loader.deploy(unpack!(bundles().onload2))
      assert apply(Demo.WithOnLoad, :hi, []) == :hi

      assert {:ok, _} = Loader.deploy(unpack!(bundles().onload2), force: true)
      assert apply(Demo.WithOnLoad, :hi, []) == :hi_again
    end

    test "a facade and the new native module it calls deploy together, and roll back together" do
      deploy!(:facade1)
      assert apply(Demo.Facade, :call, []) == :v1

      report = deploy!(:facade2)
      assert Enum.any?(report.warnings, &(&1.code == :on_load))
      # the new module was loaded BEFORE the facade that calls it went live
      assert apply(Demo.Facade, :call, []) == :hi_from_fresh

      assert {:ok, _} = Loader.rollback()
      assert apply(Demo.Facade, :call, []) == :v1
      assert :code.is_loaded(Demo.Fresh) == false
    end

    test "a new module whose load hook fails leaves the facade (and everything else) untouched" do
      deploy!(:facade1)

      assert {:error, {:load_failed, [{Demo.BadLoad, _}]}} =
               Loader.deploy(unpack!(bundles().facade_bad))

      assert apply(Demo.Facade, :call, []) == :v1
      assert :code.is_loaded(Demo.BadLoad) == false
      assert %{version: "f1"} = Loader.status()
    end

    test "an Application callback is blocked" do
      assert {:error, {:blocked, [%{code: :application_callback}]}} =
               Loader.deploy(unpack!(bundles().appmod))
    end

    test "a patch built by another OTP release is blocked" do
      bundle = %{unpack!(bundles().plain1) | otp: "1"}
      assert {:error, {:blocked, [%{code: :otp_mismatch}]}} = Loader.deploy(bundle)
    end

    test "supervisors are warned about, and their new children are started" do
      deploy!(:sup1)
      {:ok, sup} = apply(Demo.Sup, :start_link, [nil])
      assert [{:a, _, _, _}] = Supervisor.which_children(sup)

      report = deploy!(:sup2)
      assert Enum.any?(report.warnings, &(&1.code == :supervisor))
      assert %{added: [:b], applied: true, errors: []} = report.supervision[sup]

      assert [{:a, pa, _, _}, {:b, pb, _, _}] = Enum.sort(Supervisor.which_children(sup))
      assert is_pid(pa) and is_pid(pb)
      assert apply(Hotcode.Demo.Box, :get, [pb]) == 2
    end
  end

  def forward(_event, measurements, meta, pid), do: send(pid, {:telemetry, measurements, meta})

  describe "rollback safety" do
    test "a rollback that cannot swap the code back refuses BEFORE touching any state" do
      deploy!(:linger1)
      {:ok, gs} = apply(Demo.Linger, :start_link, [nil])
      lingering = apply(Demo.Linger, :spin, [])

      report = deploy!(:linger2)
      # the plain loop still runs v1, so v1 can never be purged
      assert %{Demo.Linger => [^lingering]} = report.lingering
      assert %{extra: :x} = apply(Demo.Linger, :get, [gs])

      assert {:error, {:lingering_old_code, _}} = Loader.rollback()

      # state still matches the code that is loaded: it did not get downgraded
      assert apply(Demo.Linger, :extra, [gs]) == :x
      assert %{version: "l2"} = Loader.status()
      send(lingering, :stop)
    end

    test "refuses to deploy what it could not roll back, unless forced" do
      # the "running" v1 was loaded from a beam that is NOT on disk
      bin = File.read!(Path.join(dir(:v1), "Elixir.Demo.Session.beam"))

      {:module, Demo.Session} =
        :code.load_binary(Demo.Session, ~c"/nonexistent/session.beam", bin)

      assert {:error, {:blocked, [%{code: :no_rollback_binary}]}} =
               Loader.deploy(unpack!(bundles().v2))

      assert [1] = Demo.Session.module_info(:attributes)[:vsn]

      assert {:ok, _} = Loader.deploy(unpack!(bundles().v2), force: true)
      assert {:error, {:rollback_unavailable, [Demo.Session]}} = Loader.rollback()
      assert [2] = Demo.Session.module_info(:attributes)[:vsn]
    end

    test "a beam on disk that differs from the loaded one is not trusted" do
      # disk holds v2, but v1 is what runs
      path = Path.join(System.tmp_dir!(), "disk_#{System.unique_integer([:positive])}")
      File.mkdir_p!(path)

      File.cp!(
        Path.join(dir(:v2), "Elixir.Demo.Session.beam"),
        Path.join(path, "Elixir.Demo.Session.beam")
      )

      v1 = File.read!(Path.join(dir(:v1), "Elixir.Demo.Session.beam"))
      {:module, _} = :code.load_binary(Demo.Session, ~c"/nonexistent/s.beam", v1)

      true = :code.add_pathz(String.to_charlist(path))
      on_exit(fn -> :code.del_path(String.to_charlist(path)) end)

      assert {:error, {:blocked, [%{code: :no_rollback_binary}]}} =
               Loader.deploy(unpack!(bundles().v3))
    end
  end

  describe "extension points" do
    defmodule Hook do
      @behaviour Hotcode.Hook

      @impl true
      def before_deploy(_plan) do
        if Application.get_env(:hotcode_test, :veto), do: {:error, :billing_busy}, else: :ok
      end

      @impl true
      def after_deploy(report),
        do: send(Application.fetch_env!(:hotcode_test, :notify), {:after_deploy, report.version})
    end

    setup do
      Application.put_env(:hotcode, :hooks, [Hook])
      Application.put_env(:hotcode_test, :notify, self())

      on_exit(fn ->
        Application.delete_env(:hotcode, :hooks)
        Application.delete_env(:hotcode_test, :veto)
      end)
    end

    test "before_deploy can veto, after_deploy is notified" do
      Application.put_env(:hotcode_test, :veto, true)

      assert {:error, {:vetoed_by_hook, Hook, :billing_busy}} =
               Loader.deploy(unpack!(bundles().plain1))

      assert :code.is_loaded(Demo.Plain) == false

      Application.put_env(:hotcode_test, :veto, false)
      deploy!(:plain1)
      assert_receive {:after_deploy, "p1"}
    end

    # Found by examples/pulse: under `mix run` (interactive code loading) a hook module that
    # nothing had called yet was not loaded, `function_exported?/3` said no, and every hook,
    # the veto included, was silently skipped.
    test "a hook module that is not loaded yet still runs (and can veto)" do
      dir =
        Path.join(System.tmp_dir!(), "hotcode_lazy_hook_#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)

      [{mod, bin}] =
        Code.compile_string("""
        defmodule Demo.LazyHook do
          @behaviour Hotcode.Hook
          def before_deploy(_plan), do: {:error, :not_now}
        end
        """)

      File.write!(Path.join(dir, "Elixir.Demo.LazyHook.beam"), bin)
      :code.purge(mod)
      :code.delete(mod)
      :code.purge(mod)
      true = :code.add_pathz(String.to_charlist(dir))

      on_exit(fn ->
        :code.purge(mod)
        :code.delete(mod)
        :code.del_path(String.to_charlist(dir))
        File.rm_rf(dir)
      end)

      assert :code.is_loaded(Demo.LazyHook) == false
      Application.put_env(:hotcode, :hooks, [Demo.LazyHook])

      assert {:error, {:vetoed_by_hook, Demo.LazyHook, :not_now}} =
               Loader.deploy(unpack!(bundles().plain1))
    end

    test "telemetry" do
      ref = make_ref()
      me = self()

      :telemetry.attach(
        "t-#{inspect(ref)}",
        [:hotcode, :deploy],
        &__MODULE__.forward/4,
        me
      )

      on_exit(fn -> :telemetry.detach("t-#{inspect(ref)}") end)

      deploy!(:plain1)

      assert_receive {:telemetry, %{duration_ms: ms}, %{version: "p1", result: :ok}}
                     when is_integer(ms)
    end
  end
end
