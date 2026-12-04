defmodule Hotcode.Bundle do
  @moduledoc """
  A patch: a `.tar.gz` holding `manifest.json` and `ebin/*.beam`.

  Only changed beams travel (plus the names of modules to remove). The manifest
  records the OTP and Elixir versions of the builder (a beam compiled by a newer
  OTP can refuse to load on an older one) and the code digest of every module.

  A bundle proves nothing about who made it. Authenticity comes from wrapping it
  in a signed `Hotcode.Envelope`; `trust` is `:verified` only after
  `Hotcode.Trust.verify/2` accepted that envelope.
  """

  @max_bytes 64 * 1024 * 1024

  defstruct [
    :version,
    :otp,
    :elixir,
    :mix_env,
    modules: %{},
    removed: [],
    removed_names: [],
    apps: %{},
    versions: %{},
    trust: nil
  ]

  @type t :: %__MODULE__{
          version: String.t(),
          otp: String.t() | nil,
          elixir: String.t() | nil,
          mix_env: String.t() | nil,
          modules: %{module() => %{md5: String.t(), hash: String.t(), binary: binary()}},
          removed: [module()],
          trust: nil | :verified
        }

  @doc """
  Packs `[{module, beam_binary}]`. Options: `:removed` (modules to delete on the target) and
  `:apps` (`%{module => app_name}`: which OTP application owns each module, so the node can
  attribute modules that are not in its `.app` files, and a later patch can remove them) and
  `:versions` (`%{app_name => version}`: the version of every application the patch changes
  modules of, so the node can classify a dependency bump by semver).
  """
  @spec build([{module(), binary()}], String.t(), keyword()) :: {:ok, binary()} | {:error, term()}
  def build(entries, version, opts \\ []) do
    manifest = %{
      "version" => version,
      "otp" => System.otp_release(),
      "elixir" => System.version(),
      "mix_env" => mix_env(),
      "removed" => opts |> Keyword.get(:removed, []) |> Enum.map(&Atom.to_string/1),
      "apps" =>
        opts
        |> Keyword.get(:apps, %{})
        |> Map.new(fn {mod, app} -> {Atom.to_string(mod), to_string(app)} end),
      "versions" =>
        opts
        |> Keyword.get(:versions, %{})
        |> Map.new(fn {a, v} -> {to_string(a), to_string(v)} end),
      "modules" =>
        Map.new(entries, fn {m, bin} -> {Atom.to_string(m), Hotcode.Hash.code(bin)} end)
    }

    files =
      [{~c"manifest.json", Hotcode.JSON.encode!(manifest)}] ++
        for {m, bin} <- entries, do: {~c"ebin/#{m}.beam", bin}

    tmp = Path.join(System.tmp_dir!(), "hotcode_#{System.unique_integer([:positive])}.tgz")

    try do
      create_tar(tmp, files)
    after
      remove_tmp(tmp)
    end
  end

  # The path is a fresh name `build/3` makes under the system temp directory.
  # sobelow_skip ["Traversal.FileModule"]
  defp create_tar(tmp, files) do
    with :ok <- :erl_tar.create(String.to_charlist(tmp), files, [:compressed]) do
      {:ok, File.read!(tmp)}
    end
  end

  # The path is a fresh name `build/3` makes under the system temp directory.
  # sobelow_skip ["Traversal.FileModule"]
  defp remove_tmp(tmp), do: File.rm(tmp)

  @doc "Packs every `*.beam` in `dir`."
  # The directory is the caller's own build output (`mix hotcode.build`, tests).
  # sobelow_skip ["Traversal.FileModule"]
  def build_from_beams(dir, version, opts \\ []) do
    entries =
      for path <- Path.wildcard(Path.join(dir, "*.beam")) do
        bin = File.read!(path)
        {:ok, {mod, _}} = :beam_lib.md5(bin)
        {mod, bin}
      end

    build(entries, version, opts)
  end

  # the environment the code was compiled in (nil outside a Mix project)
  defp mix_env do
    if Code.ensure_loaded?(Mix) and function_exported?(Mix, :env, 0),
      do: Atom.to_string(Mix.env()),
      else: nil
  end

  @doc "Unpacks and checks a bundle entirely in memory (nothing touches the disk)."
  @spec unpack(binary()) :: {:ok, t()} | {:error, term()}
  def unpack(binary) when byte_size(binary) > @max_bytes, do: {:error, :too_large}

  def unpack(binary) do
    with {:ok, files} <- extract(binary),
         {:ok, manifest} <- manifest(files),
         {:ok, modules} <- beams(files),
         :ok <- check(manifest, modules) do
      {:ok,
       %__MODULE__{
         version: manifest["version"],
         otp: manifest["otp"],
         elixir: manifest["elixir"],
         mix_env: manifest["mix_env"],
         modules: modules,
         removed: existing_atoms(manifest["removed"] || []),
         apps: apps_of(manifest, modules),
         versions: versions_of(manifest),
         # as written in the manifest: what the signer must be shown, even for modules
         # that are not atoms on the signer's machine
         removed_names: Enum.filter(manifest["removed"] || [], &is_binary/1)
       }}
    end
  end

  defp versions_of(manifest) do
    case manifest["versions"] do
      v when is_map(v) -> for {a, vsn} <- v, is_binary(a), is_binary(vsn), into: %{}, do: {a, vsn}
      _ -> %{}
    end
  end

  # module => app name, only for modules actually in the patch (their atoms exist by now)
  defp apps_of(manifest, modules) do
    declared = manifest["apps"] || %{}

    for mod <- Map.keys(modules),
        app = declared[Atom.to_string(mod)],
        is_binary(app),
        into: %{},
        do: {mod, app}
  end

  # A module that was never an atom on this node cannot be loaded, so cannot be removed.
  defp existing_atoms(names) do
    Enum.flat_map(names, fn name ->
      try do
        [String.to_existing_atom(name)]
      rescue
        ArgumentError -> []
      end
    end)
  end

  defp extract(binary), do: Hotcode.Archive.extract(binary)

  defp manifest(%{"manifest.json" => json}) do
    case Hotcode.JSON.decode(json) do
      {:ok, %{"version" => _, "modules" => %{}} = m} -> {:ok, m}
      _ -> {:error, :bad_manifest}
    end
  end

  defp manifest(_), do: {:error, :missing_manifest}

  defp beams(files) do
    Enum.reduce_while(files, {:ok, %{}}, fn
      {"ebin/" <> name, bin}, {:ok, acc} ->
        with {:ok, {mod, md5}} <- :beam_lib.md5(bin),
             true <- name == "#{mod}.beam" do
          entry = %{md5: Base.encode16(md5), hash: Hotcode.Hash.code(bin), binary: bin}
          {:cont, {:ok, Map.put(acc, mod, entry)}}
        else
          _ -> {:halt, {:error, {:bad_beam, name}}}
        end

      _, acc ->
        {:cont, acc}
    end)
  end

  defp check(manifest, modules) do
    actual = Map.new(modules, fn {m, %{hash: h}} -> {Atom.to_string(m), h} end)
    if manifest["modules"] == actual, do: :ok, else: {:error, :manifest_mismatch}
  end
end
