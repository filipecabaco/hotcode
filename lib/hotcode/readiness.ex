defmodule Hotcode.Readiness do
  @moduledoc """
  Whether this node may take traffic yet: `Hotcode.ready?/0`, served to readiness probes by
  `plug Hotcode.Probes`.

  A node started from its image (a new pod of a scale-up, a rescheduled or restarted pod
  without its `store_dir`) runs the image's release, while its peers may run hot patches on top
  of it. With convergence that catches up (`config :hotcode, convergence: [mode: :converge]`, or
  `:auto`, `:spread`), `Hotcode.Cluster.Members` pulls the signed envelopes it lacks from a peer.
  Until it has, this node is **not ready**, so the load balancer keeps sending traffic to the
  peers that already run the new code.

  The rules, in order:

    * convergence mode `:report` or `:off`: always ready (nothing would ever catch this node up,
      so waiting would mean waiting forever);
    * ready once, ready for good: a node that took traffic is never taken out of its Service
      again by what a peer does later (a deploy in progress, a peer that joins on other code).
      That is the platform's liveness probe's business, and the operator's;
    * for `settle_ms` after the VM started: not ready. Peers connect one by one, and the one that
      is ahead may not be in this node's table yet;
    * after that: ready unless this node is behind the cluster's head release
      (`Hotcode.Cluster.Members.lineage/0`), or runs it without an earlier patch the others have.
      A fork, or no peer at all, does not hold it back, and neither does a head release this
      node's image contains, declared (`config :hotcode, releases: [...]`) or found by comparing
      its code with a peer's (see `Hotcode.Cluster.contained_releases/0`).

      config :hotcode,
        convergence: [mode: :converge, after_ms: 10_000],
        readiness: [settle_ms: 15_000]

  A node behind pulls after the convergence `after_ms` (60 s by default; for pods, 10 s keeps a
  scale-up short). If the pull fails (`converge.state == :failed`: the patch does not fit this
  image, no peer has a `store_dir`), the node stays not ready: it never serves an older release
  beside the cluster's. See the guide "Containers and Kubernetes".

  `ready?/0` reads the membership table (ETS) and a `:persistent_term`: it never waits on a
  process, so a probe answers at once whatever the cluster is doing.
  """

  @latch {__MODULE__, :ready}
  @catching_up [:converge, :auto, :spread]

  @doc "True when this node may take traffic (see the module docs). Never blocks."
  @spec ready?() :: boolean()
  def ready? do
    cond do
      :persistent_term.get(@latch, false) -> true
      mode() not in @catching_up -> true
      uptime_ms() < settle_ms() -> false
      behind?() -> false
      true -> latch()
    end
  end

  @doc """
  Why this node is or is not ready, for a status page or a log line:
  `:ready | :settling | :behind | :not_catching_up`.
  """
  @spec reason() :: :ready | :settling | :behind | :not_catching_up
  def reason do
    cond do
      :persistent_term.get(@latch, false) -> :ready
      mode() not in @catching_up -> :not_catching_up
      uptime_ms() < settle_ms() -> :settling
      behind?() -> :behind
      true -> :ready
    end
  end

  @doc false
  # for tests: forget the latch, as a freshly started VM would
  def reset, do: :persistent_term.erase(@latch)

  # behind the head release, unless this node's image contains it (baked); or on the head release
  # without an earlier patch that the others run
  defp behind? do
    lin = Hotcode.Cluster.Members.lineage()

    node() in lin.partial or
      (node() in lin.behind and lin.head not in Hotcode.Cluster.contained_releases())
  end

  defp latch do
    :persistent_term.put(@latch, true)
    true
  end

  defp mode do
    conf = Application.get_env(:hotcode, :convergence, [])
    if is_list(conf), do: Keyword.get(conf, :mode, :report), else: :report
  end

  defp settle_ms do
    conf = Application.get_env(:hotcode, :readiness, [])
    if is_list(conf), do: Keyword.get(conf, :settle_ms, 15_000), else: 15_000
  end

  # milliseconds since this VM started
  defp uptime_ms, do: :erlang.statistics(:wall_clock) |> elem(0)
end
