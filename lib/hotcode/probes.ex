if Code.ensure_loaded?(Plug) do
  defmodule Hotcode.Probes do
    @moduledoc """
    Liveness and readiness endpoints for an orchestrator (Kubernetes probes, a load balancer's
    health check). Put it early in your endpoint, before anything that touches application
    processes:

        plug Hotcode.Probes                                   # /healthz and /readyz
        plug Hotcode.Probes, live: "/livez", ready: "/ready"  # other paths

    * `live` (default `/healthz`): 200 while the VM answers HTTP. It touches no process, so a
      deploy (which suspends the processes of the modules it replaces, for milliseconds) never
      makes it fail, and liveness never restarts a pod mid-deploy.
    * `ready` (default `/readyz`): 200 when `Hotcode.ready?/0`, 503 before, with the reason
      (`Hotcode.Readiness.reason/0`). With convergence that catches up, a pod started from its
      image is ready once it runs its cluster's release: point the readiness probe here so it
      takes no traffic on older code.

    Any other request passes through untouched.
    """
    @behaviour Plug
    import Plug.Conn

    @impl true
    def init(opts),
      do: %{
        live: Keyword.get(opts, :live, "/healthz"),
        ready: Keyword.get(opts, :ready, "/readyz")
      }

    @impl true
    def call(%{request_path: path} = conn, %{live: path}),
      do: conn |> send_resp(200, "ok") |> halt()

    def call(%{request_path: path} = conn, %{ready: path}) do
      if Hotcode.ready?(),
        do: conn |> send_resp(200, "ready") |> halt(),
        else: conn |> send_resp(503, "not ready: #{Hotcode.Readiness.reason()}") |> halt()
    end

    def call(conn, _), do: conn
  end
end
