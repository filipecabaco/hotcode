defmodule Hotcode.Test.Release do
  @moduledoc """
  A release built for a test by `Hotcode.Test.build/2`: the next version of some of your
  modules, compiled but **not loaded** into the test VM, ready to be hot-deployed into it.

    * `version` - the bundle version (`"test-<hash>"` unless `build/2` was given `:version`)
    * `dir` - the directory holding the compiled `.beam` files
    * `modules` - the modules it contains
    * `binary` - the packed bundle (`Hotcode.Bundle`), what `Hotcode.Envelope.build/2` signs
    * `bundle` - the same bundle unpacked, what `Hotcode.Loader.deploy/2` takes
    * `sources` - `[{path, source}]` it was compiled from (`Hotcode.Test.assert_survives_redeploy/3`
      rebuilds variants of it)

  The beams are compiled by an external `elixirc` (a separate OS process), with the test VM's
  code paths, so the release can `use Hotcode.Versioned`, call your other modules, and so on,
  without the compilation itself loading anything into the VM under test: the first time the
  new code runs in the test VM is the deploy, as in production.

  Builds are cached for the life of the VM by a hash of their sources: building the same
  sources twice compiles once.
  """

  alias Hotcode.Bundle

  defstruct [:version, :dir, :binary, :bundle, :hash, modules: [], sources: []]

  @type t :: %__MODULE__{
          version: String.t(),
          dir: Path.t(),
          binary: binary(),
          bundle: Bundle.t(),
          hash: String.t(),
          modules: [module()],
          sources: [{Path.t(), String.t()}]
        }

  @doc false
  # The implementation of `Hotcode.Test.build/2`.
  @spec build(Path.t() | %{optional(Path.t()) => String.t()}, keyword()) :: t()
  def build(sources, opts \\ []) do
    files = read_sources(sources)

    if files == [],
      do: raise(ArgumentError, "Hotcode.Test.build/2: no .ex source in #{inspect(sources)}")

    hash =
      :crypto.hash(:sha256, :erlang.term_to_binary({files, System.version(), otp()}))
      |> Base.encode16(case: :lower)
      |> binary_part(0, 16)

    version = Keyword.get_lazy(opts, :version, fn -> "test-" <> binary_part(hash, 0, 8) end)
    dir = compiled(hash, files)

    key = {__MODULE__, :bundle, hash, version}

    case :persistent_term.get(key, nil) do
      nil ->
        {:ok, binary} = Bundle.build_from_beams(dir, version)
        {:ok, bundle} = Bundle.unpack(binary)

        release = %__MODULE__{
          version: version,
          dir: dir,
          binary: binary,
          bundle: bundle,
          hash: hash,
          modules: bundle.modules |> Map.keys() |> Enum.sort(),
          sources: files
        }

        :persistent_term.put(key, release)
        release

      release ->
        release
    end
  end

  @doc false
  # The same code with one more function per module (`__hotcode_redeploy__/0`): a release whose
  # beams differ from `release`'s, so deploying it after `release` really replaces the code.
  @spec variant(t(), pos_integer()) :: t()
  def variant(%__MODULE__{sources: sources, version: version}, n) do
    marked =
      Map.new(sources, fn {path, src} ->
        {path,
         Regex.replace(
           ~r/^(\s*defmodule\s+[\w\.]+\s+do)[ \t]*$/m,
           src,
           "\\1\n  @doc false\n  def __hotcode_redeploy__, do: #{n}"
         )}
      end)

    build(marked, version: "#{version}+redeploy#{n}")
  end

  # The sources a test names (`Hotcode.Test.build/2`), in the test's own project.
  # sobelow_skip ["Traversal.FileModule"]
  defp read_sources(dir) when is_binary(dir) do
    cond do
      File.dir?(dir) ->
        dir
        |> Path.join("**/*.ex")
        |> Path.wildcard()
        |> Enum.sort()
        |> Enum.map(&{Path.relative_to(&1, dir), File.read!(&1)})

      File.regular?(dir) ->
        [{Path.basename(dir), File.read!(dir)}]

      true ->
        raise ArgumentError, "Hotcode.Test.build/2: #{inspect(dir)} is not a directory or a file"
    end
  end

  defp read_sources(map) when is_map(map) do
    map
    |> Enum.map(fn {path, src} when is_binary(src) -> {to_string(path), src} end)
    |> Enum.sort()
  end

  defp otp, do: :erlang.system_info(:otp_release)

  # beams of these sources, compiled once per VM
  defp compiled(hash, files) do
    case :persistent_term.get({__MODULE__, :dir, hash}, nil) do
      nil ->
        dir = compile!(hash, files)
        :persistent_term.put({__MODULE__, :dir, hash}, dir)
        dir

      dir ->
        dir
    end
  end

  # Writes a test's own sources under a fresh directory of the system temp directory and runs
  # the `elixirc` found on the PATH (the one running the tests) over them, with arguments
  # passed as a list (no shell).
  # sobelow_skip ["Traversal.FileModule", "CI.System"]
  defp compile!(hash, files) do
    base =
      Path.join(System.tmp_dir!(), "hotcode_test_#{hash}_#{System.unique_integer([:positive])}")

    src = Path.join(base, "src")
    out = Path.join(base, "ebin")
    File.mkdir_p!(out)

    paths =
      for {rel, content} <- files do
        path = Path.join(src, rel)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, content)
        path
      end

    elixirc =
      System.find_executable("elixirc") ||
        raise "Hotcode.Test.build/2 needs `elixirc` on the PATH (the same Elixir as the tests)"

    case System.cmd(elixirc, code_paths() ++ ["-o", out | paths], stderr_to_stdout: true) do
      {_, 0} ->
        out

      {output, status} ->
        raise CompileError,
          description:
            "Hotcode.Test.build/2: elixirc exited with #{status} compiling " <>
              "#{Enum.map_join(files, ", ", &elem(&1, 0))}:\n\n" <> output
    end
  end

  # the test VM's own code (your application, its deps, Hotcode), not OTP's
  defp code_paths do
    otp_root = to_string(:code.root_dir())

    :code.get_path()
    |> Enum.map(&to_string/1)
    |> Enum.reject(&String.starts_with?(&1, otp_root))
    |> Enum.filter(&File.dir?/1)
    |> Enum.flat_map(&["-pa", &1])
  end
end
