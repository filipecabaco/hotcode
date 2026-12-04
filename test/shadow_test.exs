defmodule Hotcode.ShadowTest do
  @moduledoc """
  `Hotcode.Shadow`: a module of a patch loaded under another name, so its functions run on
  copies of live data before the patch is loaded. The real module must stay what it was.
  """
  use ExUnit.Case, async: true

  alias Hotcode.Shadow

  defp compile(source) do
    [{mod, bin}] = Code.compile_string(source)
    # only the binary is kept: the real module goes back to "not loaded"
    :code.purge(mod)
    :code.delete(mod)
    :code.purge(mod)
    {mod, bin}
  end

  test "the shadow runs the new code, matches the live struct, and the real module is untouched" do
    {mod, bin} =
      compile("""
      defmodule Hotcode.ShadowTest.Counter do
        defstruct n: 0, seen: []
        def migrate(1, %__MODULE__{n: n} = s), do: %{s | seen: [n]}
        def migrate(2, %__MODULE__{}), do: raise("no " <> inspect(__MODULE__))
        def tag, do: {__MODULE__, %{literal: __MODULE__}}
      end
      """)

    real = %{__struct__: mod, n: 3, seen: []}

    Shadow.with_shadows(%{modules: %{mod => %{binary: bin}}}, [mod], fn %{^mod => shadow} ->
      assert shadow.raises_trusted
      refute :code.is_loaded(mod)

      out = shadow.mod.migrate(1, Shadow.to_shadow(real, shadow))
      assert Shadow.from_shadow(out, shadow) == %{real | seen: [3]}

      # literal and immediate uses of __MODULE__ agree inside the shadow
      {a, %{literal: b}} = shadow.mod.tag()
      assert a == b and a == shadow.mod

      message =
        try do
          shadow.mod.migrate(2, Shadow.to_shadow(real, shadow))
        rescue
          e -> Exception.message(e)
        end

      assert Shadow.from_shadow(message, shadow) == "no " <> inspect(mod)
    end)

    refute :code.is_loaded(Shadow.name(mod))
    refute :code.is_loaded(mod)
  end

  test "a module with @on_load is not shadowed (loading it would run the hook)" do
    {mod, bin} =
      compile("""
      defmodule Hotcode.ShadowTest.Hooked do
        @on_load :hook
        def hook do
          if pid = Process.whereis(:shadow_test_hook), do: send(pid, :ran)
          :ok
        end
      end
      """)

    Process.register(self(), :shadow_test_hook)
    assert Shadow.load(%{modules: %{mod => %{binary: bin}}}, [mod]) == %{}
    refute_received :ran
  end

  test "a shadow whose code calls another module of the patch does not trust its exceptions" do
    {a, bin_a} =
      compile("""
      defmodule Hotcode.ShadowTest.A do
        def go(x), do: Hotcode.ShadowTest.B.help(x)
      end
      """)

    bundle = %{modules: %{a => %{binary: bin_a}, Hotcode.ShadowTest.B => %{binary: <<>>}}}

    Shadow.with_shadows(bundle, [a], fn %{^a => shadow} ->
      refute shadow.raises_trusted
    end)
  end

  test "a module that cannot be shadowed is left out, with a warning and a telemetry event" do
    mod = Hotcode.ShadowTest.Unreadable
    ref = make_ref()
    me = self()
    :persistent_term.erase({Shadow, :warned, :rewrite_failed})

    :telemetry.attach(
      {__MODULE__, ref},
      [:hotcode, :shadow, :unavailable],
      &__MODULE__.forward/4,
      {me, ref}
    )

    try do
      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert Shadow.load(%{modules: %{mod => %{binary: "not a beam"}}}, [mod]) == %{}
        end)

      assert log =~ "cannot load a shadow of #{inspect(mod)}"
      assert log =~ "after loading instead"
      assert_received {^ref, %{module: ^mod, reason: {:rewrite_failed, _}}}
    after
      :telemetry.detach({__MODULE__, ref})
    end
  end

  def forward(_event, _measurements, meta, {pid, ref}), do: send(pid, {ref, meta})
end
