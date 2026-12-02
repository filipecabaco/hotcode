defmodule Hotcode.Manifest do
  @moduledoc """
  What a node is running right now: every loaded module's MD5 and owning app, the
  running apps, and the OTP/Elixir versions. `mix hotcode.deploy` diffs your local
  build against this, so there is no baseline to store or keep in sync: the live
  node is the baseline.

  The shape is JSON-friendly (string keys) so the same value works over HTTP and
  over distribution.
  """

  def local do
    app_of =
      for {app, _, _} <- Application.loaded_applications(),
          mod <- Application.spec(app, :modules) || [],
          into: %{},
          do: {mod, Atom.to_string(app)}

    tracked = Hotcode.Loader.tracked()
    owners = Hotcode.Loader.owners()

    loaded =
      for {mod, file} <- :code.all_loaded(), file != :preloaded, into: %{} do
        md5 = mod.module_info(:md5)
        {mod, entry(md5, app_of[mod] || owners[mod], hash_of(mod, md5, tracked))}
      end

    # A node that loads lazily (dev, `mix run`) has not touched every module of
    # its apps yet. Report what the code server WOULD load, otherwise those
    # modules would look absent and get shipped for nothing. Releases load
    # everything at boot, so this is empty for them.
    not_yet_loaded =
      for {mod, app} <- app_of,
          not is_map_key(loaded, mod),
          {^mod, bin, _} <- [:code.get_object_code(mod)],
          into: %{} do
        {:ok, {_, md5}} = :beam_lib.md5(bin)
        {mod, entry(md5, app, Hotcode.Hash.code(bin))}
      end

    modules =
      loaded |> Map.merge(not_yet_loaded) |> Map.new(fn {mod, v} -> {Atom.to_string(mod), v} end)

    %{
      "node" => Atom.to_string(node()),
      "audience" => Application.get_env(:hotcode, :audience),
      "allowed_prefixes" => Application.get_env(:hotcode, :allowed_prefixes, []),
      "otp" => System.otp_release(),
      "elixir" => System.version(),
      "apps" => app_versions(Hotcode.Loader.versions()),
      "modules" => modules
    }
  end

  @doc """
  `%{app_name => version}` of every loaded application. The `.app` file of a running
  application cannot change, so a version a deploy shipped (`shipped`) takes precedence:
  the next patch is classified against what the node runs now, not what it booted with.
  """
  def app_versions(shipped \\ %{}) do
    Application.loaded_applications()
    |> Map.new(fn {app, _, vsn} -> {Atom.to_string(app), to_string(vsn)} end)
    |> Map.merge(shipped)
  end

  defp entry(md5, app, hash),
    do: %{"md5" => Base.encode16(md5), "app" => app, "hash" => hash}

  # The code digest of what is loaded, but only when we can PROVE which beam it
  # is: the binary we loaded ourselves, or the one on disk if its MD5 equals the
  # loaded module's. Otherwise nil and callers fall back to the MD5.
  defp hash_of(mod, md5, tracked) do
    bin =
      case tracked do
        %{^mod => bin} ->
          bin

        _ ->
          case :code.get_object_code(mod) do
            {^mod, bin, _} -> bin
            :error -> nil
          end
      end

    with true <- is_binary(bin),
         {:ok, {_, ^md5}} <- :beam_lib.md5(bin) do
      Hotcode.Hash.code(bin)
    else
      _ -> nil
    end
  end
end
