defmodule Hotcode.DependencyBumpTest do
  @moduledoc "Application version changes (dependency bumps) are classified by semver."
  use ExUnit.Case, async: false

  import Hotcode.Fixtures

  alias Hotcode.{Bundle, Loader, Semver}

  setup_all do
    bundles()
    :ok
  end

  setup do
    untrust!()
    reset()
    on_exit(fn -> reset() && untrust!() end)
    :ok
  end

  describe "Semver.classify/2" do
    test "patch, minor, major, downgrade, pre-release, 0.x and garbage" do
      assert Semver.classify("1.4.2", "1.4.3") == :patch
      assert Semver.classify("1.4.2", "1.5.0") == :minor
      assert Semver.classify("1.4.2", "2.0.0") == :major
      assert Semver.classify("1.5.0", "1.4.2") == :downgrade
      assert Semver.classify("1.5.0-rc.1", "1.5.0-rc.2") == :prerelease
      assert Semver.classify("1.5.0-rc.2", "1.5.0") == :prerelease
      # before 1.0 a minor bump is the breaking one
      assert Semver.classify("0.4.9", "0.5.0") == :major
      assert Semver.classify("0.4.9", "0.4.10") == :patch
      assert Semver.classify("1.0.0", "1.0.0") == :same
      assert Semver.classify("1.0", "1.1.0") == :unknown
      assert Semver.classify("1.0.0", "latest") == :unknown
      assert Semver.classify(nil, "1.0.0") == :same
    end
  end

  # the session fixtures stand in for "the dependency's modules"; what matters is the version
  defp bundle(key, vsn) do
    {:ok, bin} =
      Bundle.build_from_beams(dir(key), "dep-#{vsn}", versions: %{"demo_dep" => vsn})

    unpack!(bin)
  end

  defp findings(bundle) do
    {:ok, plan} = Loader.plan(bundle)
    plan.findings |> Enum.filter(&(&1.code in [:dependency_bump, :major_bump]))
  end

  test "a version the node has not seen before is not a bump" do
    assert findings(bundle(:v1, "1.2.3")) == []
  end

  test "patch and minor bumps deploy and are reported; the deployed version is what is compared next" do
    {:ok, _} = Loader.deploy(bundle(:v1, "1.2.3"))

    {:ok, _} = Loader.deploy(bundle(:v2, "1.2.4"))
    assert Hotcode.Manifest.local()["apps"]["demo_dep"] == "1.2.4"

    # classified against 1.2.4 (what runs), not against whatever the .app file said at boot
    assert [%{severity: :info, code: :dependency_bump, message: msg}] =
             findings(bundle(:v3, "1.3.0"))

    assert msg =~ "1.2.4 -> 1.3.0 (minor)"
  end

  test "a major bump, a downgrade and a non-semver version are blocked unless the signers accept" do
    {:ok, _} = Loader.deploy(bundle(:v1, "1.2.3"))

    for {vsn, kind} <- [{"2.0.0", "major"}, {"1.0.0", "downgrade"}, {"nightly", "unknown"}] do
      assert {:error, {:blocked, [%{code: :major_bump, message: msg}]}} =
               Loader.deploy(bundle(:v2, vsn))

      assert msg =~ "(#{kind})"
      assert msg =~ "--accept-major demo_dep"
      assert Hotcode.Manifest.local()["apps"]["demo_dep"] == "1.2.3"
    end

    assert {:ok, _} = Loader.deploy(bundle(:v2, "2.0.0"), accept_major: ["demo_dep"])
    assert Hotcode.Manifest.local()["apps"]["demo_dep"] == "2.0.0"
  end

  test "accepting one application does not accept another" do
    {:ok, _} = Loader.deploy(bundle(:v1, "1.2.3"))

    assert {:error, {:blocked, [%{code: :major_bump}]}} =
             Loader.deploy(bundle(:v2, "2.0.0"), accept_major: ["something_else"])
  end

  test "rolling back restores the version the node reports" do
    {:ok, _} = Loader.deploy(bundle(:v1, "1.2.3"))
    {:ok, _} = Loader.deploy(bundle(:v2, "2.0.0"), accept_major: ["demo_dep"])
    {:ok, _} = Loader.rollback()
    assert Hotcode.Manifest.local()["apps"]["demo_dep"] == "1.2.3"
  end

  test "acceptance is part of the SIGNED statement: a caller cannot add it" do
    {:ok, _} = Loader.deploy(bundle(:v1, "1.2.3"))
    trust!()

    assert {:error, {:blocked, [%{code: :major_bump}]}} =
             Loader.deploy_binary(signed_with_versions(:v2, "2.0.0", []),
               accept_major: ["demo_dep"]
             )

    assert {:ok, _} = Loader.deploy_binary(signed_with_versions(:v2, "2.0.0", ["demo_dep"]))
    assert Hotcode.Manifest.local()["apps"]["demo_dep"] == "2.0.0"
  end

  defp signed_with_versions(key, vsn, accept) do
    {:ok, bin} = Bundle.build_from_beams(dir(key), "dep-#{vsn}", versions: %{"demo_dep" => vsn})

    base =
      for {mod, _} <- unpack!(bin).modules, into: %{} do
        md5 = if :code.is_loaded(mod), do: Base.encode16(mod.module_info(:md5))
        {Atom.to_string(mod), md5}
      end

    bin
    |> Hotcode.Envelope.build(audience: "test", base: base, accept_major: accept)
    |> Hotcode.Envelope.sign(priv(:alice))
  end
end
