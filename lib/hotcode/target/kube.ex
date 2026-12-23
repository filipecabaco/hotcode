defmodule Hotcode.Target.Kube do
  @moduledoc """
  `k8s://NAMESPACE/KIND/NAME[?context=C&port=P]`: Kubernetes, through `kubectl port-forward`.

      mix hotcode.deploy k8s://shop/statefulset/web --key alice.key
      mix hotcode.status k8s://shop/pod/web-2 --key alice.key

  `KIND` is `pod`, `statefulset` (`sts`) or `deployment` (`deploy`). For a workload, kubectl
  picks one pod and that pod rolls the patch over its peers.

  After a deploy or a rollback the ConfigMap `NAME-hotcode-release` records what runs (`version`,
  `at`, `workload`; `--no-record` to skip):

      kubectl -n shop get configmap web-hotcode-release -o jsonpath='{.data.version}'

  It says what the last command left, not what runs now: a pod that failed to catch up, or a new
  image, does not change it. `mix hotcode.status` asks the pods. The workload itself is never
  written, so a deployer needs no permission that could change its image.

  A deploy is refused while the workload is rolling out another image: its pods run different code,
  and the ones being replaced would take the patch with them. `--during-rollout` deploys anyway.

  Needs `kubectl` on the PATH (or `HOTCODE_KUBECTL`). RBAC for a deployer: `pods` get/list,
  `pods/portforward` create, get on the workload, `configmaps` create, and get/patch on that one
  ConfigMap. Never `pods/exec`: it runs anything, with no signature checked.
  """
  @behaviour Hotcode.Target

  defstruct [:namespace, :kind, :name, :context, port: 4747]

  @kinds %{
    "pod" => "pod",
    "statefulset" => "statefulset",
    "sts" => "statefulset",
    "deployment" => "deployment",
    "deploy" => "deployment"
  }

  @impl true
  def parse("k8s://" <> _ = target) do
    uri = URI.parse(target)
    query = URI.decode_query(uri.query || "")

    case String.split((uri.host || "") <> (uri.path || ""), "/", trim: true) do
      [ns, kind, name] when is_map_key(@kinds, kind) ->
        {:ok,
         %__MODULE__{
           namespace: ns,
           kind: @kinds[kind],
           name: name,
           context: query["context"],
           port: String.to_integer(query["port"] || "4747")
         }}

      _ ->
        :error
    end
  end

  def parse(_), do: :error

  @impl true
  def tunnel(t),
    do:
      {:command,
       [kubectl()] ++ base_args(t) ++ ["port-forward", "#{t.kind}/#{t.name}", "{port}:#{t.port}"]}

  @impl true
  def record(%{kind: "pod"}, _version), do: :ok

  def record(t, version) do
    at = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    data = %{"version" => version || "release", "at" => at, "workload" => "#{t.kind}/#{t.name}"}
    name = "#{t.name}-hotcode-release"
    patch = Hotcode.JSON.encode!(%{"data" => data})

    case kubectl(t, ["patch", "configmap", name, "--type", "merge", "-p", patch]) do
      {_, 0} -> :recorded
      {out, _} -> if out =~ "NotFound", do: create(t, name, data), else: {:error, out}
    end
  end

  defp create(t, name, data) do
    literals = for {k, v} <- data, do: "--from-literal=#{k}=#{v}"

    case kubectl(t, ["create", "configmap", name] ++ literals) do
      {_, 0} -> :recorded
      {out, _} -> {:error, out}
    end
  end

  @impl true
  def ready(%{kind: "pod"}), do: :ok

  def ready(t) do
    with {out, 0} <- kubectl(t, ["get", "#{t.kind}/#{t.name}", "-o", "json"]),
         # kubectl may print warnings before the object
         [json] <- Regex.run(~r/^\{.*/ms, out),
         {:ok, %{} = workload} <- Hotcode.JSON.decode(json) do
      rolled_out(workload)
    else
      {out, code} when is_integer(code) -> {:unknown, out}
      _ -> {:unknown, "kubectl did not print the workload"}
    end
  end

  @doc false
  # is every replica of the workload on its latest pod template?
  def rolled_out(workload) do
    status = workload["status"] || %{}
    wanted = count(get_in(workload, ["spec", "replicas"]), 1)
    # absent when 0
    updated = count(status["updatedReplicas"], 0)
    total = count(status["replicas"], 0)
    generation = count(get_in(workload, ["metadata", "generation"]), 0)

    cond do
      generation - count(status["observedGeneration"], 0) > 0 ->
        {:error, "a new pod template was just applied"}

      wanted - updated > 0 or total - updated > 0 ->
        {:error, "#{updated} pods run the latest pod template, of #{total} (#{wanted} wanted)"}

      true ->
        :ok
    end
  end

  defp count(n, _default) when is_integer(n), do: n
  defp count(_, default), do: default

  defp kubectl(t, args) do
    {out, code} = System.cmd(kubectl(), base_args(t) ++ args, stderr_to_stdout: true)
    {String.trim(out), code}
  rescue
    e in ErlangError -> {"#{kubectl()}: #{inspect(e.original)}", 127}
  end

  defp base_args(t),
    do: ["-n", t.namespace] ++ if(t.context, do: ["--context", t.context], else: [])

  defp kubectl, do: System.get_env("HOTCODE_KUBECTL") || "kubectl"
end
