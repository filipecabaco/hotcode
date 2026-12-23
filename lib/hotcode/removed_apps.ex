defmodule Hotcode.RemovedApps do
  @moduledoc """
  Takes a dependency the project no longer has off a running node: stopped, unloaded, purged.

  The signed statement names each application and its version (`remove_apps`), and the node's
  operator allows it once with `config :hotcode, sync_deps: :signed`. The loader removes them
  after the new code is live and before the health check of a roll.

  A removal never fails a deploy. An application that may still be needed is KEPT, whole and
  running, and the deploy's report says why (`:kept_apps`):

    * the node does not allow it, or runs another version than the signers saw
    * Hotcode needs it, or it belongs to OTP or Elixir
    * a module that stays refers to it, or the configuration of another application does
    * a process outside it runs its code
    * an application that is kept requires it
    * it has a NIF, an `@on_load` or included applications, or the code it runs cannot be found
      (a rollback could not bring it back)

  A rollback loads and starts it again, with the configuration it had. Its processes start
  fresh: what they held in memory is gone.

  ## The placeholder

  The `.app` file of the project's own application cannot change while it runs, so it still lists
  the dependency, and so does the boot script of the release. An empty application of the same
  name therefore takes its place: without it, restarting the project's application, or the node,
  would try to start code that is not there.

  ## What it cannot see

  A function of the dependency held in the state of another process, or in a table: calling it
  afterwards fails. Telemetry and logger handlers it attached are such functions; both detach a
  handler that fails. A health check and a rollback cover the rest.
  """

  require Logger

  alias Hotcode.Audit

  @type removed :: %{
          app: atom(),
          type: atom() | nil,
          props: keyword(),
          path: charlist() | nil,
          modules: [{module(), charlist(), binary()}]
        }

  @placeholder ~c"removed by hotcode"
  @platform ~w(kernel stdlib elixir compiler crypto erts sasl public_key ssl inets asn1 logger mix iex eex ex_unit)a
  @stop_timeout 30_000

  @doc "Whether this node lets a signed patch add and remove dependencies."
  @spec allowed?() :: boolean()
  def allowed?, do: Application.get_env(:hotcode, :sync_deps) == :signed

  @doc "Whether `app` is only the placeholder of an application that was removed."
  @spec removed?(atom()) :: boolean()
  def removed?(app), do: Application.spec(app, :description) == @placeholder

  @doc """
  Removes the applications of `wanted` (`%{name => version}`) that nothing needs. Returns what was
  removed, in the order `restore/1` takes it, and why the others were kept. Never raises.

  `ctx`: `:current` (`%{module => binary}` of the code patches loaded), `:owners`
  (`%{module => app_name}`), `:versions` (what the node runs, by name) and `:boot`.
  """
  @spec remove(%{String.t() => String.t()}, map()) :: {[removed()], %{String.t() => String.t()}}
  def remove(wanted, ctx) do
    found =
      for {app, _, _} <- Application.loaded_applications(),
          version = wanted[Atom.to_string(app)],
          not removed?(app),
          do: {app, version}

    protected = protected()

    {candidates, kept} =
      Enum.reduce(found, {[], %{}}, fn {app, version}, {ok, kept} ->
        case candidate(app, version, protected, ctx) do
          {:ok, candidate} -> {[candidate | ok], kept}
          {:kept, why} -> {ok, Map.put(kept, app, why)}
        end
      end)

    {candidates, kept} = settle(candidates, kept, needs(candidates, ctx))
    {removed, kept} = take_off(order(candidates), kept, ctx)
    {removed, Map.new(kept, fn {app, why} -> {Atom.to_string(app), why} end)}
  rescue
    e ->
      Logger.error("hotcode: removal failed: " <> Exception.format(:error, e, __STACKTRACE__))
      {[], Map.new(wanted, fn {name, _} -> {name, "looking for its users failed"} end)}
  end

  @doc """
  Puts removed applications back, the last removed first: code, configuration, processes. Returns
  those that did not start.
  """
  @spec restore([removed()]) :: [atom()]
  def restore(removed) do
    for %{app: app} = r <- Enum.reverse(removed), put_back(r) != :ok, do: app
  end

  @doc "Takes the placeholder of `app` away, so that the real application can be loaded."
  @spec clear(atom()) :: :ok
  def clear(app) do
    if removed?(app), do: unload(app)
    :ok
  end

  @doc """
  Puts a placeholder for `app` if a loaded application still lists it. While the node boots,
  always: the release is about to start it by name.
  """
  @spec placeholder(atom(), atom() | nil, boolean()) :: :ok
  def placeholder(app, type, boot? \\ false) do
    if boot? or listed?(app) do
      spec = [description: @placeholder, vsn: ~c"0", modules: [], applications: [:kernel]]
      _ = :application.load({:application, app, spec})
      if type != nil and not boot?, do: Application.start(app, type)
    end

    :ok
  end

  # -- what may go ----------------------------------------------------------

  # -> {:ok, candidate} | {:kept, why}
  defp candidate(app, version, protected, ctx) do
    {:ok, props} = :application.get_all_key(app)
    name = Atom.to_string(app)
    running = ctx.versions[name]
    modules = modules(app, name, props, ctx)

    cond do
      not allowed?() ->
        {:kept, "the node does not have config :hotcode, sync_deps: :signed"}

      MapSet.member?(protected, app) ->
        {:kept, "Hotcode or the runtime needs it"}

      running != version ->
        {:kept, "the node runs #{running}, not #{version}"}

      (props[:included_applications] || []) != [] or included?(app) ->
        {:kept, "it includes applications, or is included in one"}

      true ->
        code(app, props, modules, ctx)
    end
  end

  defp code(app, props, modules, ctx) do
    loaded = for mod <- modules, {:file, file} <- [:code.is_loaded(mod)], do: {mod, file}

    result =
      Enum.reduce_while(loaded, {:ok, []}, fn {mod, file}, {:ok, acc} ->
        bin = binary(mod, ctx)

        cond do
          bin == nil or not same_code?(mod, bin) ->
            {:halt, {:kept, "the code of #{inspect(mod)} cannot be found, to undo this"}}

          native?(bin) ->
            {:halt, {:kept, "#{inspect(mod)} has a NIF or an @on_load"}}

          true ->
            {:cont, {:ok, [{mod, file, bin} | acc]}}
        end
      end)

    with {:ok, code} <- result do
      props = Keyword.put(props, :env, Application.get_all_env(app))
      type = type(app) || if(ctx.boot, do: :permanent)
      {:ok, %{app: app, props: props, type: type, names: modules, modules: code}}
    end
  end

  defp modules(app, name, props, ctx) do
    hot = for {mod, owner} <- ctx.owners, to_string(owner) in [name, app], do: mod
    Enum.uniq((props[:modules] || []) ++ hot)
  end

  defp binary(mod, ctx) do
    case ctx.current[mod] || :code.get_object_code(mod) do
      bin when is_binary(bin) -> bin
      {^mod, bin, _file} -> bin
      :error -> nil
    end
  end

  defp same_code?(mod, bin), do: :beam_lib.md5(bin) == {:ok, {mod, mod.module_info(:md5)}}

  defp native?(bin) do
    {:ok, {_, chunks}} = :beam_lib.chunks(bin, [:attributes, :imports])

    Keyword.has_key?(chunks[:attributes], :on_load) or
      Enum.any?(chunks[:imports], &(&1 in [{:erlang, :load_nif, 2}]))
  end

  # what Hotcode itself runs on, optional applications included
  defp protected, do: closure([:hotcode | @platform], MapSet.new())

  defp closure([], seen), do: seen

  defp closure([app | rest], seen) do
    if app in seen do
      closure(rest, seen)
    else
      next =
        (Application.spec(app, :applications) || []) ++
          (Application.spec(app, :included_applications) || [])

      closure(next ++ rest, MapSet.put(seen, app))
    end
  end

  defp included?(app) do
    Enum.any?(Application.loaded_applications(), fn {other, _, _} ->
      app in (Application.spec(other, :included_applications) || [])
    end)
  end

  defp listed?(app) do
    Enum.any?(Application.loaded_applications(), fn {other, _, _} ->
      other != app and app in (Application.spec(other, :applications) || [])
    end)
  end

  # Keeping one application can be a reason to keep another, so this repeats until nothing changes.
  defp settle(candidates, kept, needs) do
    going = MapSet.new(candidates, & &1.app)

    standing = for {user, needed, why} <- needs, user not in going, do: {needed, why}

    blocked =
      for %{app: app} <- candidates,
          {_, why} <- [List.keyfind(standing, app, 0)],
          into: %{},
          do: {app, why}

    if blocked == %{} do
      {candidates, kept}
    else
      candidates
      |> Enum.reject(&is_map_key(blocked, &1.app))
      |> settle(Map.merge(kept, blocked), needs)
    end
  end

  # -- who needs it ---------------------------------------------------------

  # [{the application that needs, the candidate it needs, why}]
  defp needs([], _ctx), do: []

  defp needs(candidates, ctx) do
    owner = for %{app: app, names: names} <- candidates, mod <- names, into: %{}, do: {mod, app}

    required(candidates) ++ in_code(owner, ctx) ++ in_config(owner) ++ in_processes(owner)
  end

  # Only among the candidates: another application still lists what it needed when the release was
  # built, and the project's build says that is over.
  defp required(candidates) do
    for %{app: app, props: props} <- candidates,
        needed <- props[:applications] || [],
        do: {app, needed, "#{app}, which stays, needs it"}
  end

  defp in_code(owner, ctx) do
    platform = for app <- @platform, mod <- Application.spec(app, :modules) || [], do: mod
    platform = MapSet.new(platform)

    for {mod, file} <- :code.all_loaded(),
        file != :preloaded,
        protocol?(mod) or mod not in platform,
        not idle_impl?(mod, owner),
        bin = binary(mod, ctx),
        needed <- references(mod, bin, owner),
        do: {owner[mod], needed, "#{inspect(mod)} still refers to it"}
  end

  # An Elixir module name in the atom table: a call, a child specification, a struct. A name like
  # `:uuid` is also an ordinary atom, so an Erlang module only counts when it is called.
  defp references(mod, bin, owner) do
    case :beam_lib.chunks(bin, [:atoms, :imports]) do
      {:ok, {_, chunks}} ->
        called = for {m, _, _} <- chunks[:imports], do: m
        named = for {_, atom} <- chunks[:atoms], elixir?(atom), do: atom

        for name <- Enum.uniq(called ++ named),
            app = owner[name],
            not (protocol?(mod) and idle_target?(name, owner)),
            uniq: true,
            do: app

      _ ->
        []
    end
  end

  defp elixir?(atom), do: match?("Elixir." <> _, Atom.to_string(atom))

  defp protocol?(mod), do: function_exported?(mod, :__protocol__, 1)

  # What a consolidated protocol names of an application that goes: its structs, and their
  # implementations. Both are reached only through a struct that nothing makes any more.
  defp idle_target?(name, owner) do
    if function_exported?(name, :__impl__, 1),
      do: is_map_key(owner, name.__impl__(:for)),
      else: function_exported?(name, :__struct__, 0)
  end

  # an implementation of a protocol that goes (`Jason.Encoder.MyApp.User`): only the protocol
  # calls it, and no patch may remove it
  defp idle_impl?(mod, owner) do
    not is_map_key(owner, mod) and function_exported?(mod, :__impl__, 1) and
      is_map_key(owner, mod.__impl__(:protocol))
  end

  # `config :phoenix, :json_library, Jason`: used without any module naming it
  defp in_config(owner) do
    for {app, _, _} <- Application.loaded_applications(),
        app != :hotcode,
        {key, value} <- Application.get_all_env(app),
        needed <- value |> mentioned(owner) |> Enum.uniq(),
        do: {app, needed, "config #{inspect(app)}, #{inspect(key)} names it"}
  end

  defp mentioned(term, owner) when is_atom(term),
    do: if(elixir?(term) and is_map_key(owner, term), do: [owner[term]], else: [])

  defp mentioned([head | tail], owner), do: mentioned(head, owner) ++ mentioned(tail, owner)

  defp mentioned(term, owner) when is_tuple(term),
    do: term |> Tuple.to_list() |> mentioned(owner)

  defp mentioned(term, owner) when is_map(term), do: term |> :maps.to_list() |> mentioned(owner)

  defp mentioned(term, owner) when is_function(term) do
    {:module, mod} = Function.info(term, :module)
    List.wrap(owner[mod])
  end

  defp mentioned(_term, _owner), do: []

  defp in_processes(owner) do
    for pid <- Process.list(),
        {:dictionary, dict} <- [Process.info(pid, :dictionary)],
        mod = started_in(dict[:"$initial_call"]),
        needed = owner[mod],
        user = application(pid),
        user != needed,
        do: {user, needed, "a process of #{user} runs #{inspect(mod)}"}
  end

  defp started_in({:supervisor, mod, _}), do: mod
  defp started_in({mod, _, _}), do: mod
  defp started_in(_), do: nil

  defp application(pid) do
    case :application.get_application(pid) do
      {:ok, app} -> app
      :undefined -> :"no application"
    end
  end

  # -- taking it off --------------------------------------------------------

  # an application before the ones it requires
  defp order(candidates) do
    by_app = Map.new(candidates, &{&1.app, &1})
    candidates |> Enum.reduce([], &visit(&1, by_app, &2)) |> Enum.uniq()
  end

  defp visit(candidate, by_app, done) do
    if candidate in done do
      done
    else
      required = for app <- candidate.props[:applications] || [], c = by_app[app], do: c
      [candidate | Enum.reduce(required, done, &visit(&1, by_app, &2))]
    end
  end

  defp take_off([], kept, _ctx), do: {[], kept}

  defp take_off(candidates, kept, ctx) do
    case candidates |> stop_all([]) |> purge_all(candidates) do
      :ok ->
        {Enum.map(candidates, &forget(&1, ctx)), kept}

      {:kept, why} ->
        keep_running(candidates, kept, why)
    end
  rescue
    e ->
      Logger.error("hotcode: removal failed: " <> Exception.format(:error, e, __STACKTRACE__))
      keep_running(candidates, kept, "removing it failed: #{Exception.message(e)}")
  end

  defp keep_running(candidates, kept, why) do
    restore(candidates)
    {[], Enum.reduce(candidates, kept, &Map.put(&2, &1.app, why))}
  end

  # The release still has its files. Off the code path, they cannot be taken for what the node runs.
  defp forget(%{app: app, type: type} = candidate, ctx) do
    path = with dir when is_list(dir) <- :code.lib_dir(app), do: :filename.join(dir, ~c"ebin")
    path = if is_list(path) and off_path?(path), do: path

    _ = Application.unload(app)
    placeholder(app, type, ctx.boot)
    Audit.record(:app_removed, %{app: app})
    Logger.info("hotcode: removed application #{app}")
    candidate |> Map.delete(:names) |> Map.put(:path, path)
  end

  # On OTP 26 the code server also looks where the boot script loaded from, which in a release is
  # every application's directory.
  defp off_path?(path) do
    if :code.del_path(path) == true do
      {:ok, boot} = :erl_prim_loader.get_path()
      :ok = :erl_prim_loader.set_path(List.delete(boot, path))
      true
    end
  end

  defp stop_all([], _done), do: :ok

  defp stop_all([%{app: app} | rest], done) do
    if stop(app),
      do: stop_all(rest, [app | done]),
      else: {:kept, "#{app} did not stop within #{div(@stop_timeout, 1000)} s"}
  end

  # A supervisor may wait for a child for ever, and the loader must not.
  defp stop(app) do
    {pid, ref} = spawn_monitor(fn -> Application.stop(app) end)

    receive do
      {:DOWN, ^ref, :process, ^pid, _} -> true
    after
      @stop_timeout ->
        Process.demonitor(ref, [:flush])
        false
    end
  end

  defp purge_all({:kept, _} = kept, _candidates), do: kept

  defp purge_all(:ok, candidates) do
    modules = for %{modules: code} <- candidates, {mod, _, _} <- code, do: mod
    # what an earlier patch replaced, then the current code
    unused? = Enum.all?(modules, &purge/1)
    if unused?, do: Enum.each(modules, &:code.delete/1)

    if unused? and Enum.all?(modules, &purge/1),
      do: :ok,
      else: {:kept, "a process still runs its code"}
  end

  # a process may only hold garbage of it
  defp purge(mod) do
    :code.soft_purge(mod) or
      (
        mod |> Hotcode.Loader.pids_on_old_code() |> Enum.each(&:erlang.garbage_collect/1)
        :code.soft_purge(mod)
      )
  end

  # -- putting it back ------------------------------------------------------

  defp put_back(%{app: app, props: props, type: type, modules: modules} = removed) do
    clear(app)
    if path = removed[:path], do: :code.add_pathz(path)

    for {mod, file, bin} <- modules, :code.is_loaded(mod) == false do
      file = if is_list(file), do: file, else: ~c"hotcode/#{mod}.beam"
      {:module, ^mod} = :code.load_binary(mod, file, bin)
    end

    _ = :application.load({:application, app, props})
    # `load` prefers what the release configured to what the node had
    for {key, value} <- props[:env], do: Application.put_env(app, key, value)

    with false <- type == nil or type(app) != nil,
         {:error, reason} <- Application.start(app, type) do
      Logger.error("hotcode: #{app} is back but did not start: #{inspect(reason)}")
      :error
    else
      _ -> :ok
    end
  end

  defp unload(app) do
    _ = Application.stop(app)
    _ = Application.unload(app)
  end

  # permanent | transient | temporary, nil when it is not started
  defp type(app) do
    with {_, type} <- List.keyfind(:application.info()[:started] || [], app, 0), do: type
  end
end
