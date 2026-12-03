defmodule Hotcode.Test.VM do
  @moduledoc false
  # What `use Hotcode.Test` puts back after every test: the code of every module the test
  # replaced (the original binary, not just a deleted module), the modules it hot-loaded, the
  # versioned tables it created, the loader's history and the application environment.
  #
  # The snapshot lives in a process of its own (not the test's), because cleanup runs in
  # `on_exit`, after the test process is gone, and must work even when the test raised.

  use Agent

  @name __MODULE__

  defstruct md5s: %{}, old_code: MapSet.new(), tables: MapSet.new(), env: %{}

  @doc false
  def snapshot(opts) do
    apps = Enum.uniq([:hotcode | Keyword.get(opts, :env_apps, [])])

    snap = %__MODULE__{
      md5s: loaded_md5s(),
      old_code:
        for({m, _} <- :code.all_loaded(), :erlang.check_old_code(m), into: MapSet.new(), do: m),
      tables: MapSet.new(Map.keys(table_versions())),
      env: Map.new(apps, &{&1, Application.get_all_env(&1)})
    }

    # a leftover of a test that could not clean up must not leak into this one
    stop_session()
    {:ok, _} = Agent.start(fn -> %{originals: %{}} end, name: @name)
    reset_loader()
    snap
  end

  @doc false
  # Remembers the binary `mod` runs right now, the first time a test replaces it.
  def remember(mods) do
    if Process.whereis(@name) do
      Agent.update(@name, fn st ->
        originals =
          Enum.reduce(mods, st.originals, fn mod, acc ->
            if Map.has_key?(acc, mod), do: acc, else: Map.put(acc, mod, loaded_binary(mod))
          end)

        %{st | originals: originals}
      end)
    end

    :ok
  end

  @doc false
  def restore(%__MODULE__{} = snap) do
    originals =
      if Process.whereis(@name), do: Agent.get(@name, & &1.originals), else: %{}

    stop_session()
    # waits for a deploy still in flight (the test may have died during one) before touching code
    reset_loader()
    drop_tables(snap.tables)
    problems = restore_code(snap, originals)
    reset_loader()
    restore_env(snap.env)
    if Process.whereis(Hotcode.Guard), do: Hotcode.Guard.reset()

    if problems != [] do
      IO.warn(
        "Hotcode.Test could not put back the original code of " <>
          Enum.map_join(problems, ", ", &inspect/1) <>
          " (no binary of it was found): the module was unloaded instead"
      )
    end

    :ok
  end

  defp stop_session do
    case Process.whereis(@name) do
      nil -> :ok
      pid -> Agent.stop(pid)
    end
  catch
    :exit, _ -> :ok
  end

  defp reset_loader do
    if Process.whereis(Hotcode.Loader), do: Hotcode.Loader.reset()
    :ok
  end

  defp table_versions do
    if Process.whereis(Hotcode.Table.Keeper), do: Hotcode.Table.versions(), else: %{}
  end

  defp drop_tables(before) do
    for name <- Map.keys(table_versions()),
        not MapSet.member?(before, name),
        do: Hotcode.Table.drop(name)

    :ok
  end

  defp loaded_md5s do
    for {m, _} <- :code.all_loaded(), md5 = md5(m), into: %{}, do: {m, md5}
  end

  defp md5(mod) do
    :erlang.get_module_info(mod, :md5)
  rescue
    _ -> nil
  end

  # -- code ---------------------------------------------------------------------------------

  defp restore_code(snap, originals) do
    now = loaded_md5s()

    changed =
      for {m, md5} <- snap.md5s, Map.get(now, m) != md5, do: {m, md5}

    # loaded by the test, and not simply the beam on disk loaded on first use
    fresh =
      for {m, md5} <- now,
          not Map.has_key?(snap.md5s, m),
          disk_md5(m) != md5,
          do: m

    problems =
      Enum.flat_map(changed, fn {m, md5} ->
        case original(m, md5, originals) do
          {bin, file} ->
            load_original(m, bin, file)
            []

          nil ->
            unload(m)
            [m]
        end
      end)

    Enum.each(fresh, &unload/1)

    # what the test displaced and left in the old-code slot (a rollback, a second deploy)
    for {m, _} <- :code.all_loaded(),
        :erlang.check_old_code(m),
        not MapSet.member?(snap.old_code, m),
        do: :code.purge(m)

    problems
  end

  # the binary the module ran when the test started: remembered before its first deploy, or
  # the beam on disk if it is that exact code
  defp original(mod, md5, originals) do
    with {:ok, {bin, file}} when is_binary(bin) <- Map.fetch(originals, mod),
         {:ok, {_, ^md5}} <- :beam_lib.md5(bin) do
      {bin, file}
    else
      _ ->
        case :code.where_is_file(~c"#{mod}.beam") do
          :non_existing ->
            nil

          path ->
            with {:ok, bin} <- File.read(path),
                 {:ok, {_, ^md5}} <- :beam_lib.md5(bin) do
              {bin, path}
            else
              _ -> nil
            end
        end
    end
  end

  defp loaded_binary(mod) do
    case :code.is_loaded(mod) do
      false ->
        nil

      _ ->
        file =
          case :code.which(mod) do
            path when is_list(path) and path != [] -> path
            _ -> ~c"#{mod}.beam"
          end

        case :code.get_object_code(mod) do
          {^mod, bin, path} -> {bin, path}
          :error -> {nil, file}
        end
    end
  end

  # the processes still on the test's code are the test's leftovers: they go with it
  defp load_original(mod, bin, file) do
    :code.purge(mod)
    {:module, ^mod} = :code.load_binary(mod, file, bin)
    :code.purge(mod)
  end

  defp unload(mod) do
    :code.purge(mod)
    :code.delete(mod)
    :code.purge(mod)
  end

  defp disk_md5(mod) do
    with path when is_list(path) <- :code.where_is_file(~c"#{mod}.beam"),
         {:ok, bin} <- File.read(path),
         {:ok, {_, md5}} <- :beam_lib.md5(bin) do
      md5
    else
      _ -> nil
    end
  end

  # -- application environment ----------------------------------------------------------------

  defp restore_env(env) do
    for {app, kv} <- env do
      for {k, _} <- Application.get_all_env(app),
          not Keyword.has_key?(kv, k),
          do: Application.delete_env(app, k)

      for {k, v} <- kv, do: Application.put_env(app, k, v)
    end

    :ok
  end
end
