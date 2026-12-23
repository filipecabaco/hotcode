defmodule Hotcode.Target do
  @moduledoc """
  How the commands reach one node of a cluster through a tunnel, on any platform.

  Hotcode's endpoint can listen on each node's loopback only (the default `server` config), so
  nothing is exposed to the network. A target says how to open a tunnel from the machine running
  the command to that loopback port. Once one node is reached, it rolls the patch over its
  Erlang cluster; how the nodes of a cluster find each other (`dns_cluster`, libcluster, ...) is
  your platform's business. For nodes that are not clustered, see `Hotcode.Fleet`.

  Besides `https://host:4747` and node names (`app@10.0.0.5`, `--cookie`), built in:

  | target | tunnel | records what runs |
  |---|---|---|
  | `k8s://NAMESPACE/KIND/NAME[?context=C&port=P]` | `kubectl port-forward` | a ConfigMap |
  | `ssh://[USER@]HOST[:PORT]` | `ssh -L` | no |
  | `cmd:COMMAND` | any command that forwards `{port}` to the node's 4747 | no |

  `cmd:` covers platforms with their own forwarding tool:

      mix hotcode.deploy "cmd:fly proxy {port}:4747 -a web" --key k
      mix hotcode.deploy "cmd:aws ssm start-session --target i-0abc --document-name AWS-StartPortForwardingSession --parameters localPortNumber={port},portNumber=4747" --key k

  `{port}` is replaced with a free local port; the tunnel is ready when that port accepts
  connections. Every tunnel lives for one command and dies with it. A tunnel that cannot open
  fails the command as unreachable (exit 3), in the tool's own words.

  ## Your own target

  Implement this behaviour and register its scheme in your project's config:

      config :hotcode, targets: %{"fly" => MyApp.FlyTarget}

      defmodule MyApp.FlyTarget do
        @behaviour Hotcode.Target

        @impl true
        def parse("fly://" <> app), do: {:ok, app}

        @impl true
        def tunnel(app), do: {:command, ["fly", "proxy", "{port}:4747", "-a", app]}

        # optional: record the deployed release (metadata, tags, a deploy log...)
        @impl true
        def record(app, version), do: MyApp.Fly.set_metadata(app, "hotcode_version", version)
      end
  """

  @typedoc "Whatever `parse/1` returned for the target string."
  @type t :: term()

  @doc "Accept a target string, or `:error` if it is not for this adapter."
  @callback parse(String.t()) :: {:ok, t} | :error

  @doc """
  How to reach the node: `{:url, url}` directly, or `{:command, [executable | args]}` that
  forwards the local port `"{port}"` (substituted in any argument) to the node's endpoint.
  """
  @callback tunnel(t) :: {:url, String.t()} | {:command, [String.t()]}

  @doc """
  Record the release now running (nil: the release as booted). `:recorded` when something was
  written, `:ok` when there was nothing to record for this target. Errors only warn: the deploy
  itself already happened.
  """
  @callback record(t, String.t() | nil) :: :recorded | :ok | {:error, term()}

  @doc """
  Is the platform in a state to take a deploy? `{:error, why}` refuses it before anything is sent
  (the platform is replacing the nodes with another image); `{:unknown, why}` only warns.
  """
  @callback ready(t) :: :ok | {:error, String.t()} | {:unknown, String.t()}

  @optional_callbacks record: 2, ready: 1

  @builtin %{
    "k8s" => Hotcode.Target.Kube,
    "ssh" => Hotcode.Target.SSH,
    "cmd" => Hotcode.Target.Command
  }

  @doc """
  The adapter and parsed target for a target string, or nil when no adapter claims its scheme
  (http(s) URLs, node names). Raises `ArgumentError` for a claimed scheme it cannot parse.
  """
  @spec resolve(String.t() | atom()) :: {module(), t} | nil
  def resolve(target) when is_binary(target) do
    with [scheme, _] <- String.split(target, ":", parts: 2),
         adapter when adapter != nil <- adapters()[scheme] do
      case adapter.parse(target) do
        {:ok, t} -> {adapter, t}
        :error -> raise ArgumentError, "#{inspect(target)} is not a valid #{scheme}: target"
      end
    else
      _ -> nil
    end
  end

  def resolve(_), do: nil

  defp adapters, do: Map.merge(@builtin, Application.get_env(:hotcode, :targets, %{}))

  @doc "Opens the tunnel for a resolved target: `{url, handle}` (`handle` is nil when direct)."
  def open({adapter, t}) do
    case adapter.tunnel(t) do
      {:url, url} -> {url, nil}
      {:command, command} -> Hotcode.Tunnel.open(command)
    end
  end

  @doc "Ask the adapter whether a deploy may start now. `:ok` when it does not say."
  def ready({adapter, t}) do
    if Code.ensure_loaded?(adapter) and function_exported?(adapter, :ready, 1),
      do: adapter.ready(t),
      else: :ok
  end

  @doc "Ask the adapter to record what runs. `:ok` when it cannot record."
  def record({adapter, t}, version) do
    if function_exported?(adapter, :record, 2), do: adapter.record(t, version), else: :ok
  end
end
