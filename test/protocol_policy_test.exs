defmodule Hotcode.ProtocolPolicyTest do
  @moduledoc """
  Protocol implementations of protocols outside `allowed_prefixes` (the standard library's,
  above all) do not travel in a hot patch, signed or not, and the build says so loudly.

  Why there is no exception, and what one would take: docs/guides/security.md,
  "Protocol implementations".
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO
  import Hotcode.Fixtures

  alias Hotcode.{Bundle, Envelope, Loader, Patch}

  @fixtures %{
    money: "test/fixtures/proto/money",
    fake_impl: "test/fixtures/proto/fake_impl",
    core_types: "test/fixtures/proto/core_types",
    lookalike: "test/fixtures/proto/lookalike"
  }

  @loaded [Demo.Money, String.Chars.Demo.Money]

  setup_all do
    beams = Map.new(@fixtures, fn {key, src} -> {key, compile(key, src)} end)
    {:ok, beams: beams}
  end

  setup do
    reset()
    unload(@loaded)
    trust!()
    chars_md5 = String.Chars.module_info(:md5)

    on_exit(fn ->
      untrust!()
      reset()
      unload(@loaded)
    end)

    {:ok, chars_md5: chars_md5}
  end

  defp unload(mods) do
    for m <- mods do
      :code.purge(m)
      :code.delete(m)
      :code.purge(m)
    end
  end

  # beams of a fixture, compiled once in a separate VM (like the other fixtures)
  defp compile(key, src) do
    out =
      Path.join(System.tmp_dir!(), "hotcode_proto_#{key}_#{System.unique_integer([:positive])}")

    File.mkdir_p!(out)
    files = Path.wildcard(Path.join(src, "*.ex"))
    {_, 0} = System.cmd("elixirc", ["-o", out | files], stderr_to_stdout: true)

    Map.new(Path.wildcard(Path.join(out, "*.beam")), fn path ->
      bin = File.read!(path)
      {:ok, {mod, _}} = :beam_lib.md5(bin)
      {mod, bin}
    end)
  end

  # a really signed envelope (alice) carrying exactly `entries`, its base the node's md5s
  defp envelope(entries) do
    {:ok, bin} = Bundle.build(entries, "proto-#{System.unique_integer([:positive])}")

    base =
      for {mod, _} <- entries, into: %{} do
        md5 = if :code.is_loaded(mod), do: Base.encode16(mod.module_info(:md5))
        {Atom.to_string(mod), md5}
      end

    bin
    |> Envelope.build(audience: "test", base: base)
    |> Envelope.sign(priv(:alice))
  end

  defp pick(beams, key, mods), do: for(m <- mods, do: {m, Map.fetch!(beams[key], m)})

  # what the node still runs: String.Chars untouched, no implementation loaded
  defp assert_untouched(chars_md5) do
    assert String.Chars.module_info(:md5) == chars_md5
    assert :code.is_loaded(String.Chars.Demo.Money) == false
    assert String.Chars.impl_for(42) == String.Chars.Integer
  end

  describe "why an implementation alone would not do" do
    test "in a consolidated node, loading only the implementation does not dispatch", %{
      beams: beams
    } do
      # the test node, like a release, runs consolidated protocols
      assert Protocol.consolidated?(String.Chars)

      for {mod, bin} <- pick(beams, :money, @loaded) do
        {:module, ^mod} = :code.load_binary(mod, ~c"proto_fixture", bin)
      end

      money = struct(Demo.Money, cents: 150)
      assert apply(String.Chars.Demo.Money, :to_string, [money]) == "$1.50"
      assert String.Chars.impl_for(money) == nil
      assert_raise Protocol.UndefinedError, fn -> to_string(money) end
    end
  end

  describe "the node refuses, even when signed" do
    test "the struct alone deploys; with its String.Chars implementation the patch is refused", %{
      beams: beams,
      chars_md5: chars_md5
    } do
      assert {:error, {:policy_denied, [String.Chars.Demo.Money]}} =
               Loader.deploy_binary(envelope(pick(beams, :money, @loaded)))

      assert_untouched(chars_md5)
      assert :code.is_loaded(Demo.Money) == false

      # control: the same signer, the same struct, without the implementation
      assert {:ok, _} = Loader.deploy_binary(envelope(pick(beams, :money, [Demo.Money])))
    end

    test "a module only NAMED like an implementation is refused", %{
      beams: beams,
      chars_md5: chars_md5
    } do
      [{mod, bin}] = pick(beams, :fake_impl, [String.Chars.Demo.Money])
      assert {:ok, {_, [attributes: attrs]}} = :beam_lib.chunks(bin, [:attributes])
      refute attrs[:__impl__]

      assert {:error, {:policy_denied, [^mod]}} = Loader.deploy_binary(envelope([{mod, bin}]))
      assert_untouched(chars_md5)
    end

    test "implementations for core types are refused (Enumerable.List, String.Chars.Integer)", %{
      beams: beams,
      chars_md5: chars_md5
    } do
      for mod <- [Enumerable.List, String.Chars.Integer] do
        entries = pick(beams, :core_types, [mod])
        assert {:error, {:policy_denied, [^mod]}} = Loader.deploy_binary(envelope(entries))
      end

      assert_untouched(chars_md5)
      assert Enum.to_list([1, 2]) == [1, 2]
      assert to_string(7) == "7"
    end

    test "prefix lookalikes are refused (DemoEvil, Demo_x)", %{beams: beams, chars_md5: chars_md5} do
      for mod <- [String.Chars.DemoEvil.Money, String.Chars.Demo_x] do
        entries = pick(beams, :lookalike, [mod])
        assert {:error, {:policy_denied, [^mod]}} = Loader.deploy_binary(envelope(entries))
      end

      # and their types themselves are outside "Demo" too
      for mod <- [DemoEvil.Money, Demo_x] do
        refute Hotcode.Trust.module_allowed?(mod, ["Demo"])
      end

      assert_untouched(chars_md5)
    end

    test "a faithfully re-consolidated String.Chars is refused, and with it the patch", %{
      beams: beams,
      chars_md5: chars_md5
    } do
      # the protocol exactly as `mix compile` would re-consolidate it for the new type
      {:module, Demo.Money} =
        :code.load_binary(Demo.Money, ~c"proto_fixture", beams.money[Demo.Money])

      {:consolidated, impls} = String.Chars.__protocol__(:impls)
      {:ok, consolidated} = Protocol.consolidate(String.Chars, [Demo.Money | impls])
      unload([Demo.Money])

      entries = pick(beams, :money, @loaded) ++ [{String.Chars, consolidated}]

      assert {:error, {:policy_denied, [String.Chars, String.Chars.Demo.Money]}} =
               Loader.deploy_binary(envelope(entries))

      assert_untouched(chars_md5)
    end
  end

  describe "the build says so, loudly" do
    defp dirs(beams, keep) do
      dir =
        Path.join(System.tmp_dir!(), "hotcode_proto_build_#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)

      for {mod, bin} <- beams.money,
          mod in keep,
          do: File.write!(Path.join(dir, "#{mod}.beam"), bin)

      [{:demo, dir}]
    end

    defp remote(modules) do
      %{
        "apps" => %{"demo" => "1"},
        "allowed_prefixes" => ["Demo"],
        "modules" =>
          Map.new(modules, fn {mod, bin} ->
            {:ok, {_, md5}} = :beam_lib.md5(bin)

            {Atom.to_string(mod),
             %{"md5" => Base.encode16(md5), "app" => "demo", "hash" => Hotcode.Hash.code(bin)}}
          end)
      }
    end

    test "a patch that leaves an implementation out carries a :warn finding for it", %{
      beams: beams
    } do
      err =
        capture_io(:stderr, fn ->
          assert {:ok, _bin, summary} =
                   Patch.build(remote([]), dirs(beams, @loaded), version: "t")

          send(self(), {:summary, summary})
        end)

      assert_received {:summary, summary}
      assert summary.new == ["Elixir.Demo.Money"]
      assert summary.skipped == ["Elixir.String.Chars.Demo.Money"]

      assert [
               %{
                 severity: :warn,
                 code: :protocol_impl_not_shipped,
                 module: "Elixir.String.Chars.Demo.Money",
                 protocol: "String.Chars",
                 for: "Demo.Money",
                 message: msg
               }
             ] = summary.findings

      assert msg =~ "String.Chars.Demo.Money"
      assert msg =~ "NOT shipped"
      assert msg =~ "Protocol.UndefinedError"
      assert msg =~ "with a release"
      assert err =~ "warning: " <> msg
    end

    test "when the implementation is all that changed, nothing ships and it still warns", %{
      beams: beams
    } do
      err =
        capture_io(:stderr, fn ->
          assert {:no_changes, ["Elixir.String.Chars.Demo.Money"]} =
                   Patch.build(
                     remote(pick(beams, :money, [Demo.Money])),
                     dirs(beams, @loaded),
                     version: "t"
                   )
        end)

      assert err =~
               "String.Chars.Demo.Money (defimpl String.Chars, for: Demo.Money) is NOT shipped"
    end

    test "a module left out that is not an implementation gets no finding", %{beams: beams} do
      dir =
        Path.join(System.tmp_dir!(), "hotcode_proto_plain_#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      [{mod, bin}] = pick(beams, :fake_impl, [String.Chars.Demo.Money])
      File.write!(Path.join(dir, "#{mod}.beam"), bin)

      err =
        capture_io(:stderr, fn ->
          assert {:no_changes, ["Elixir.String.Chars.Demo.Money"]} =
                   Patch.build(remote([]), [{:demo, dir}], version: "t")
        end)

      assert err == ""
    end
  end
end
