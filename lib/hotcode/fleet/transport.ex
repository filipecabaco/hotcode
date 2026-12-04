defmodule Hotcode.Fleet.Transport do
  @moduledoc """
  How `Hotcode.Fleet` talks to one node. `Hotcode.Fleet.HTTP` is the real one; a test can pass
  its own (`transport:` option) to simulate a fleet of any size.

  `ctx` is the `:ctx` option of `Hotcode.Fleet.run/3` with `:wait_for_old_code` added. A status
  is `%{version: String.t() | nil, history: [String.t()], accepting: boolean()}`. Errors are the
  `Hotcode.Client` error terms (`{:request_failed, _}`, `{status, body}`), which
  the fleet sorts into refused, unreachable or failed as the exit codes do.
  """

  alias Hotcode.Fleet.Target

  @callback status(Target.t(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback plan(Target.t(), binary(), keyword()) :: {:ok, map()} | {:error, term()}
  @callback deploy(Target.t(), binary(), keyword()) :: {:ok, term()} | {:error, term()}
  @callback rollback(Target.t(), binary(), keyword()) :: {:ok, term()} | {:error, term()}
  @callback health(Target.t(), String.t(), keyword()) :: :ok | {:error, term()}
end

defmodule Hotcode.Fleet.HTTP do
  @moduledoc """
  `Hotcode.Fleet.Transport` over each node's signed HTTP endpoint (`Hotcode.Client`), always
  with `scope: :local`: one node, never its peers. `ctx`: `key:` (the private key that signs the
  requests), `cacertfile:`, `wait_for_old_code:`.
  """
  @behaviour Hotcode.Fleet.Transport

  alias Hotcode.Client

  @impl true
  def status(t, ctx) do
    case Client.status(client(t, ctx), scope: :local) do
      {:ok, %{"nodes" => nodes}} when is_map(nodes) and map_size(nodes) > 0 ->
        nodes |> Map.values() |> hd() |> node_status()

      {:ok, other} ->
        {:error, {:bad_status, other}}

      error ->
        error
    end
  end

  defp node_status(%{} = st) do
    {:ok,
     %{
       version: st["version"],
       history: st["history"] || [],
       accepting: st["accepting"] != false
     }}
  end

  defp node_status(other), do: {:error, {:bad_status, other}}

  @impl true
  def plan(t, envelope, ctx), do: Client.plan(client(t, ctx), envelope)

  @impl true
  def deploy(t, envelope, ctx) do
    opts = [scope: :local, wait_for_old_code: ctx[:wait_for_old_code]]
    Client.deploy(client(t, ctx), envelope, Enum.reject(opts, &is_nil(elem(&1, 1))))
  end

  @impl true
  def rollback(t, envelope, ctx) do
    # the node answers per node; a refusal is inside the 200, not in the status
    case Client.rollback(client(t, ctx), envelope, scope: :local) do
      {:ok, %{"nodes" => nodes} = body} when is_map(nodes) ->
        nodes |> Map.values() |> Enum.find(&refused?/1) |> rolled_back(body)

      other ->
        other
    end
  end

  defp rolled_back(nil, body), do: {:ok, body}
  defp rolled_back(refused, _body), do: {:error, {:rollback_refused, refused}}

  defp refused?(%{"ok" => false}), do: true
  defp refused?(%{"error" => _}), do: true
  defp refused?(_), do: false

  @impl true
  def health(_t, url, ctx) do
    profile = Client.profile()
    request = {String.to_charlist(url), Client.host_header(url)}

    # the body is not used: at most 1 MB of it is read
    case :httpc.request(
           :get,
           request,
           http_opts(url, ctx),
           Client.request_opts(1_048_576),
           profile
         ) do
      {:ok, {{_, status, _}, _, _}} when status in 200..299 -> :ok
      {:ok, {{_, status, _}, _, _}} -> {:error, {:http_status, status}}
      {:error, reason} -> {:error, {:request_failed, reason}}
    end
  end

  # a redirect is an answer, not a place to go: a 3xx fails the check
  defp http_opts("https" <> _, ctx),
    do: [
      timeout: 5_000,
      autoredirect: false,
      ssl: [verify: :verify_peer, depth: 3] ++ trust(ctx[:cacertfile])
    ]

  defp http_opts(_url, _ctx), do: [timeout: 5_000, autoredirect: false]

  defp trust(none) when none in [nil, false], do: [cacerts: :public_key.cacerts_get()]
  defp trust(cacertfile), do: [cacertfile: String.to_charlist(cacertfile)]

  defp client(t, ctx),
    do: Client.new(t.url, key: Keyword.fetch!(ctx, :key), cacertfile: ctx[:cacertfile])
end
