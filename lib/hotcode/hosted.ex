defmodule Hotcode.Hosted do
  @moduledoc """
  Finds the processes whose behaviour is HOSTED by a library, so that a deploy changing the
  user's module reaches them.

  A `GenStage` consumer runs GenStage's loop: the VM reports its initial call as
  `{GenStage, :init, 1}` and `:sys.get_status/1` reports `:gen_server`. Your module is only
  visible inside the process STATE (`%GenStage{mod: YourStage, state: ...}`). A `gen_event`
  manager reports `{:gen_event, :init_it, 6}` and keeps its handlers in its state.

  Nothing is guessed: only the hosts listed in `config :hotcode, hosts: [...]` are looked at.
  Entries:

    * `GenStage`: built in, reads `state.mod` and `state.state` (GenStage's own
      `code_change/3` runs your module's `code_change/3` on `state.state`)
    * `:gen_event`: built in, one user module per installed handler (`:gen_event` runs the
      `code_change/3` of the handler whose module changed)
    * `{Host, mod_key}` / `{Host, mod_key, state_key}`: a `gen_server`-based host keeping
      the user module (and its state) under those keys of a map state
    * `{Host, {M, F}}`: `M.F(host_state)` returns the user module, `{user_module,
      user_state}`, or `nil`

  A `gen_statem` host (a `Postgrex.ReplicationConnection`, say) is matched the same way, on
  `{Host, :init, 1}`. Its state as `:sys.get_state/1` returns it is `{state_name, data}`: the
  `{Host, mod_key}` and `{Host, mod_key, state_key}` entries read the keys from `data` when it
  is a map, and a `{Host, {M, F}}` reader receives the whole tuple. `:sys.change_code/4` runs the
  host's `code_change/4`; the user module's code change runs only if the host's calls it (a host
  without `code_change/4` keeps its state as is: struct migration still runs).

  For a `gen_server`-based host the user's `code_change/3` only runs if the HOST's
  `code_change/3` calls it (GenStage does). Without a user state (`{Host, mod_key}`, or a
  function returning only the module), the rollback pre-flight of a `Hotcode.Versioned` user
  module is skipped; `code_change/3` and struct migration still run.

  ## Phoenix channels and LiveViews

  These need no entry. A channel process runs `Phoenix.Channel.Server` and a LiveView process
  runs `Phoenix.LiveView.Channel`, but Phoenix sets their initial call to the user module:
  `{MyAppWeb.RoomChannel, :join, 3}` and `{MyAppWeb.PageLive, :mount, 3}`. A process with
  such an initial call, whose module is in the patch and declares `@behaviour Phoenix.Channel`
  (for `:join`) or `@behaviour Phoenix.LiveView` (for `:mount`), is handled as hosted: suspended,
  struct-migrated, then `:sys.change_code` runs, which both Phoenix servers forward to the user
  module's `code_change/3` with the socket as the state. The rollback pre-flight of a
  `Hotcode.Versioned` channel or LiveView reads that socket. A LiveComponent runs inside its
  LiveView's process and has no `code_change/3` of its own.
  """

  require Logger

  @gen_event_call {:gen_event, :init_it, 6}

  @doc false
  # Adds the hosted processes whose user module is in `changed` to `chosen` as
  # `{pid, user_module, :hosted}`. A hosted process already chosen as a carrier (its host is
  # also listed in `carriers`) is chosen as hosted instead; other chosen processes are kept.
  def merge(chosen, changed, own?) do
    hosts = hosts()
    if changed == [], do: chosen, else: merge_hosted(chosen, changed, own?, hosts)
  end

  defp merge_hosted(chosen, changed, own?, hosts) do
    taken = for {pid, _, kind} <- chosen, kind != :carrier, into: MapSet.new(), do: pid
    hosted = find(hosts, MapSet.new(changed), taken, own?)
    taken = MapSet.union(taken, MapSet.new(hosted, &elem(&1, 0)))
    hosted = hosted ++ phoenix(changed, taken, own?)
    hosted_pids = MapSet.new(hosted, &elem(&1, 0))

    Enum.reject(chosen, fn {pid, _, kind} ->
      kind == :carrier and MapSet.member?(hosted_pids, pid)
    end) ++ hosted
  end

  @doc false
  # The state of `mod` inside the hosted process `pid`, for the rollback pre-flight.
  def user_state(pid, mod, timeout \\ 5_000) do
    case reader_for(pid, hosts()) do
      {:ok, reader} -> host_user_state(pid, mod, reader, timeout)
      :error -> phoenix_socket(pid, mod, timeout)
    end
  end

  defp host_user_state(pid, mod, reader, timeout) do
    case get_state(pid, timeout) do
      {:ok, state} ->
        first_user_state(for({^mod, user_state} <- read(reader, state), do: user_state))

      _ ->
        :unknown
    end
  end

  defp first_user_state([:unknown | _]), do: :unknown
  defp first_user_state([user_state | _]), do: {:ok, user_state}
  defp first_user_state([]), do: :unknown

  # The socket is what Phoenix hands to the user's code_change/3: the channel server's whole
  # state (a `Phoenix.Socket`), or the `:socket` of the LiveView channel's state.
  defp phoenix_socket(pid, mod, timeout) do
    case get_state(pid, timeout) do
      {:ok, %{channel: ^mod} = socket} -> {:ok, socket}
      {:ok, %{socket: %{view: ^mod} = socket}} -> {:ok, socket}
      _ -> :unknown
    end
  end

  # Processes running a changed Phoenix channel or LiveView module (see the moduledoc). Found
  # by their initial call and the module's behaviours, without reading their state, so a busy
  # one is not missed. Only the modules of the patch are looked at, so this costs nothing when
  # the patch has no channel and no LiveView.
  defp phoenix(changed, taken, own?) do
    funs = for mod <- changed, fun = phoenix_fun(mod), into: %{}, do: {mod, fun}

    if funs == %{} do
      []
    else
      for pid <- Process.list(),
          pid != self(),
          pid not in taken,
          {:dictionary, dict} <- [Process.info(pid, :dictionary)],
          not own?.(dict),
          {mod, fun, 3} <- [dict[:"$initial_call"]],
          is_atom(mod),
          Map.get(funs, mod) == fun,
          do: {pid, mod, :hosted}
    end
  end

  # the initial-call function Phoenix gives the processes of `mod`, from the loaded code
  defp phoenix_fun(mod) do
    behaviours =
      mod.module_info(:attributes) |> Keyword.get_values(:behaviour) |> List.flatten()

    cond do
      Phoenix.Channel in behaviours -> :join
      Phoenix.LiveView in behaviours -> :mount
      true -> nil
    end
  rescue
    # not loaded: no process can be running it
    _ -> nil
  end

  @doc false
  # %{initial_call => reader}
  def hosts do
    for entry <- Application.get_env(:hotcode, :hosts, []),
        {_, _} = pair <- [normalize(entry)],
        into: %{},
        do: pair
  end

  defp normalize(:gen_event), do: {@gen_event_call, :gen_event}
  defp normalize(GenStage), do: {{GenStage, :init, 1}, {:keys, :mod, :state}}

  defp normalize({host, key}) when is_atom(host) and is_atom(key),
    do: {{host, :init, 1}, {:keys, key, nil}}

  defp normalize({host, mod_key, state_key})
       when is_atom(host) and is_atom(mod_key) and is_atom(state_key),
       do: {{host, :init, 1}, {:keys, mod_key, state_key}}

  defp normalize({host, {m, f}}) when is_atom(host) and is_atom(m) and is_atom(f),
    do: {{host, :init, 1}, {:fun, m, f}}

  # an invalid entry must not crash a deploy: it is reported and ignored
  defp normalize(other) do
    Logger.error(
      "hotcode: ignoring invalid entry in config :hotcode, :hosts: #{inspect(other)}. Expected " <>
        "GenStage, :gen_event, {Host, mod_key}, {Host, mod_key, state_key} or {Host, {Mod, fun}}"
    )

    nil
  end

  defp find(hosts, _changed, _taken, _own?) when hosts == %{}, do: []

  defp find(hosts, changed, taken, own?) do
    candidates =
      for pid <- Process.list(),
          pid != self(),
          pid not in taken,
          {:dictionary, dict} <- [Process.info(pid, :dictionary)],
          not own?.(dict),
          {:ok, reader} <- [Map.fetch(hosts, dict[:"$initial_call"])],
          do: {pid, reader, dict[:"$initial_call"]}

    candidates
    |> Task.async_stream(&read_candidate/1,
      max_concurrency: 16,
      timeout: 6_000,
      on_timeout: :kill_task,
      zip_input_on_exit: true
    )
    |> Enum.flat_map(fn
      {:ok, {:ok, pid, _call, users}} ->
        for {mod, _} <- users, MapSet.member?(changed, mod), uniq: true, do: {pid, mod, :hosted}

      {:ok, {:timeout, pid, call}} ->
        busy(pid, call)

      {:exit, {{pid, _reader, call}, :timeout}} ->
        busy(pid, call)

      _ ->
        []
    end)
  end

  defp read_candidate({pid, reader, call}) do
    case get_state(pid, 5_000) do
      {:ok, state} -> {:ok, pid, call, read(reader, state)}
      :gone -> :gone
      :timeout -> {:timeout, pid, call}
    end
  end

  # Its user module could not be read: it is suspended and struct-migrated like a carrier
  # (suspending it waits for it, and fails the deploy if it never answers), but its
  # code_change cannot be run since which module it hosts is unknown.
  defp busy(pid, {host, _, _}) do
    Logger.warning(
      "hotcode: #{inspect(host)} process #{inspect(pid)} did not answer, its hosted module is unknown: it is only struct-migrated"
    )

    [{pid, host, :carrier}]
  end

  defp reader_for(pid, hosts) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dict} -> Map.fetch(hosts, dict[:"$initial_call"])
      nil -> :error
    end
  end

  defp get_state(pid, timeout) do
    {:ok, :sys.get_state(pid, timeout)}
  catch
    :exit, {:timeout, _} -> :timeout
    :exit, _ -> :gone
  end

  # -> [{user_module, user_state | :unknown}]
  defp read(:gen_event, handlers) when is_list(handlers),
    do: for({mod, _id, state} <- handlers, is_atom(mod), do: {mod, state})

  defp read({:keys, mod_key, state_key}, %{} = state) do
    case Map.get(state, mod_key) do
      mod when is_atom(mod) and mod != nil ->
        [{mod, keyed_user_state(state, state_key)}]

      _ ->
        []
    end
  end

  # a gen_statem host: `:sys.get_state/1` answers `{state_name, data}`, the keys are in data
  defp read({:keys, _, _} = reader, {_state_name, %{} = data}), do: read(reader, data)

  defp read({:fun, m, f}, state) do
    case apply(m, f, [state]) do
      {mod, user_state} when is_atom(mod) and mod != nil -> [{mod, user_state}]
      mod when is_atom(mod) and mod != nil -> [{mod, :unknown}]
      _ -> []
    end
  rescue
    e ->
      Logger.warning("hotcode: #{inspect(m)}.#{f}/1 raised reading a host state: #{inspect(e)}")
      []
  end

  defp read(_reader, _state), do: []

  defp keyed_user_state(_state, state_key) when state_key in [nil, false], do: :unknown
  defp keyed_user_state(state, state_key), do: Map.get(state, state_key, :unknown)
end
