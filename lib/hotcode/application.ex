defmodule Hotcode.Application do
  @moduledoc false
  use Application
  require Logger

  @impl true
  def start(_type, _args) do
    Hotcode.Cluster.init_cache()

    {:ok, sup} =
      Supervisor.start_link(
        [
          Hotcode.Guard,
          Hotcode.Holder,
          Hotcode.Table.Keeper,
          Hotcode.Loader,
          Hotcode.Cluster.Refresher,
          # before Members: what a node says about a spread is read from its table
          Hotcode.Spread,
          Hotcode.Cluster.Members
        ] ++ server_children(),
        strategy: :one_for_one,
        name: Hotcode.Supervisor
      )

    warn_if_open()
    # Runs before the applications that depend on us start, so they boot on the
    # patched code instead of the stale release.
    Hotcode.Store.reapply()
    {:ok, sup}
  end

  defp warn_if_open do
    cond do
      Application.get_env(:hotcode, :unsafe_allow_unsigned, false) ->
        Logger.error(
          "hotcode: unsafe_allow_unsigned is ON. Unsigned code can be loaded. Never use this in production."
        )

      not Hotcode.Trust.configured?() ->
        Logger.info(
          "hotcode: no trusted_keys/allowed_prefixes configured; all deploys are refused"
        )

      true ->
        :ok
    end
  end

  defp server_children do
    case Application.get_env(:hotcode, :server) do
      nil -> []
      opts -> server_spec(opts)
    end
  end

  @doc false
  # The ONLY place that decides whether the HTTP endpoint may start, shared with
  # `Hotcode.serve/1`, so the safety rules cannot be skipped by calling it at runtime.
  def server_spec(opts) do
    ip = opts[:ip] || {127, 0, 0, 1}
    tls = opts[:tls]

    cond do
      not Code.ensure_loaded?(Bandit) ->
        Logger.warning("hotcode: :server is configured but :bandit/:plug are not installed")
        []

      not Hotcode.Trust.configured?() ->
        Logger.warning(
          "hotcode: no trusted_keys/allowed_prefixes configured; not starting the server"
        )

        []

      # a signature makes a stolen request useless after a minute, but nothing
      # else should cross the network in clear text either
      plain_http_exposed?(ip, tls) ->
        Logger.error(
          "hotcode: refusing to serve plain HTTP on a non-loopback address. Add server: [tls: [certfile:, keyfile:]]"
        )

        []

      true ->
        [{Bandit, [plug: Hotcode.Server, port: opts[:port] || 4747, ip: ip] ++ tls_opts(tls)}]
    end
  end

  defp plain_http_exposed?(ip, tls),
    do:
      not loopback?(ip) and tls in [nil, false] and
        not Application.get_env(:hotcode, :insecure_http, false)

  defp tls_opts(tls) when tls in [nil, false], do: []
  defp tls_opts(tls), do: [scheme: :https, certfile: tls[:certfile], keyfile: tls[:keyfile]]

  defp loopback?({127, _, _, _}), do: true
  defp loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp loopback?(_), do: false
end
