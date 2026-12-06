defmodule Hotcode.Target.Kube do
  @moduledoc """
  `k8s://NAMESPACE/KIND/NAME[?context=C&port=P]`: Kubernetes, through `kubectl port-forward`.

      mix hotcode.deploy k8s://shop/statefulset/web --key alice.key
      mix hotcode.status k8s://shop/pod/web-2 --key alice.key

  `KIND` is `pod`, `statefulset` (`sts`) or `deployment` (`deploy`). For a workload, kubectl
  picks one pod and that pod rolls the patch over its peers. After a deploy or a rollback the
  workload's metadata records what runs (`hotcode.dev/version`, `hotcode.dev/at`; `--no-record`
  to skip), so GitOps tools and `kubectl describe` see that the pods run more than the image.
  The pod template is never touched, so nothing restarts.

  Needs `kubectl` on the PATH (or `HOTCODE_KUBECTL`). RBAC for a deployer: `pods` get/list,
  `pods/portforward` create, get/patch on the workload. Never `pods/exec`: it runs anything,
  with no signature checked.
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

    args =
      base_args(t) ++
        [
          "annotate",
          "#{t.kind}/#{t.name}",
          "--overwrite",
          "hotcode.dev/version=#{version || "release"}",
          "hotcode.dev/at=#{at}"
        ]

    case System.cmd(kubectl(), args, stderr_to_stdout: true) do
      {_, 0} -> :recorded
      {out, _} -> {:error, String.trim(out)}
    end
  end

  defp base_args(t),
    do: ["-n", t.namespace] ++ if(t.context, do: ["--context", t.context], else: [])

  defp kubectl, do: System.get_env("HOTCODE_KUBECTL") || "kubectl"
end
