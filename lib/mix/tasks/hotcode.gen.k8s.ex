defmodule Mix.Tasks.Hotcode.Gen.K8s do
  @shortdoc "Generates Kubernetes manifests and release settings for hot upgrades"
  @moduledoc """
      mix hotcode.gen.k8s [--name NAME] [--namespace NS] [--image IMAGE] [--http-port 4000]
                          [--udp-port 4433] [--replicas 3] [--service-account NAME]
                          [--out k8s] [--force]

  Writes:

    * `OUT/hotcode.yaml`: a StatefulSet, a headless Service for clustering, a Service for HTTP,
      a NetworkPolicy that keeps Erlang distribution between your own pods, a
      PodDisruptionBudget, and a Role for deployers (port-forward, never exec, and nothing that
      can change the workload);
    * `rel/env.sh.eex` (unless it exists): node name from the pod IP and a pinned distribution
      port, so the NetworkPolicy can name it.

  and prints what to add to `config/runtime.exs`, your endpoint, and the Secret to create.
  Everything follows the guide "Containers and Kubernetes"; adapt the resources,
  the image and anything app-specific (database, ingress) to your app.

  `--force` overwrites both files; without it an existing `hotcode.yaml` is an error.

  Defaults: `--name` is the Mix app name (`_` becomes `-`), `--namespace` the name,
  `--image NAME:REPLACE-ME`.

  `--service-account NAME` (or `NAMESPACE/NAME`) gives the deployer Role to that ServiceAccount, for
  a pipeline that runs in the cluster; by default it goes to the group `hotcode-deployers`.

  `--udp-port` (may be repeated) opens a UDP port on the pod, the Service and the NetworkPolicy:
  HTTP/3, DNS, or any other UDP protocol the app serves. A port without a protocol is TCP in all
  three, so without it no datagram arrives.
  """
  use Mix.Task

  @dist_port 9100

  @impl true
  def run(argv) do
    {opts, _} =
      OptionParser.parse!(argv,
        strict: [
          name: :string,
          namespace: :string,
          image: :string,
          http_port: :integer,
          udp_port: :keep,
          replicas: :integer,
          service_account: :string,
          out: :string,
          force: :boolean
        ]
      )

    app = Mix.Project.config()[:app] || Mix.raise("run this inside your application's project")
    release = Atom.to_string(app)
    name = opts[:name] || String.replace(release, "_", "-")

    a = %{
      app: release,
      name: name,
      ns: opts[:namespace] || name,
      image: opts[:image] || "#{name}:REPLACE-ME",
      http: Keyword.get(opts, :http_port, 4000),
      udp: opts |> Keyword.get_values(:udp_port) |> Enum.map(&udp_port!/1),
      replicas: Keyword.get(opts, :replicas, 3),
      dist: @dist_port
    }

    a = Map.put(a, :subject, subject(opts[:service_account], a.ns))

    out = opts[:out] || "k8s"
    write!(Path.join(out, "hotcode.yaml"), manifest(a), opts[:force])

    if File.exists?("rel/env.sh.eex") and !opts[:force] do
      Mix.shell().info("""

      rel/env.sh.eex exists; make sure it contains:

      #{env_sh(a)}
      """)
    else
      write!("rel/env.sh.eex", env_sh(a), true)
    end

    Mix.shell().info(next_steps(a))
  end

  defp subject(nil, _ns),
    do: "{apiGroup: rbac.authorization.k8s.io, kind: Group, name: hotcode-deployers}"

  defp subject(account, ns) do
    {ns, name} =
      case String.split(account, "/") do
        [name] -> {ns, name}
        [ns, name] -> {ns, name}
        _ -> Mix.raise("--service-account expects NAME or NAMESPACE/NAME, got: #{account}")
      end

    "{kind: ServiceAccount, name: #{name}, namespace: #{ns}}"
  end

  defp udp_port!(text) do
    case Integer.parse(text) do
      {port, ""} when port in 1..65_535 -> port
      _ -> Mix.raise("--udp-port expects a port number, got: #{text}")
    end
  end

  defp udp_ports(a, fun, join), do: Enum.map_join(a.udp, "", &(join <> fun.(&1)))

  defp write!(path, content, force?) do
    if File.exists?(path) and !force?,
      do: Mix.raise("#{path} exists; pass --force to overwrite")

    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    Mix.shell().info("* wrote #{path}")
  end

  defp env_sh(a) do
    """
    #!/bin/sh
    # Node name = #{a.app}@<pod IP> (POD_IP comes from the downward API). DNSCluster resolves the
    # headless Service to pod IPs and connects to <basename>@<ip>, so the name must be the IP.
    export RELEASE_DISTRIBUTION=name
    export RELEASE_NODE="<%= @release.name %>@${POD_IP:-127.0.0.1}"

    # One fixed distribution port, so a NetworkPolicy can allow exactly 4369 + #{a.dist}. Only for
    # the node itself: `bin/#{a.app} rpc` / `remote` start a short-lived second node in the same
    # pod, which must take another port.
    case "$RELEASE_COMMAND" in
      start*|daemon*)
        export ELIXIR_ERL_OPTIONS="-kernel inet_dist_listen_min #{a.dist} inet_dist_listen_max #{a.dist} ${ELIXIR_ERL_OPTIONS:-}"
        ;;
    esac
    """
  end

  defp next_steps(a) do
    """

    Next:

    1. Dependencies: {:dns_cluster, "~> 0.2"} (and :plug, :bandit for Hotcode's endpoint).
       In your supervision tree, before the endpoint:

         {DNSCluster, query: System.get_env("DNS_CLUSTER_QUERY") || :ignore}

    2. config/runtime.exs:

         # NAME:KEY,NAME:KEY,...: to replace a key, trust the new one beside the old one first
         if public_keys = System.get_env("HOTCODE_PUBKEYS") do
           trusted_keys =
             for entry <- String.split(public_keys, [",", "\\n"], trim: true) do
               [name, key] = String.split(entry, ":", parts: 2)
               %{name: String.trim(name), public: String.trim(key)}
             end

           config :hotcode,
             trusted_keys: trusted_keys,
             # what a patch is signed for: must differ between staging and production
             audience: System.fetch_env!("HOTCODE_AUDIENCE"),
             allowed_prefixes: ["YourApp", "YourAppWeb"],
             store_dir: System.get_env("HOTCODE_STORE"),
             server: [port: 4747],          # loopback: reached with kubectl port-forward
             # what this image was built from (step 5)
             commit: System.get_env("HOTCODE_COMMIT"),
             releases: String.split(System.get_env("HOTCODE_RELEASES") || ""),
             # asked on every pod after the patch, before the next pod: without it a roll only
             # stops when the patch does not load. {:error, reason} undoes the roll
             health_check: {YourApp.Health, :check, []},
             settle: 5_000,                 # ms between the patch and that check
             # a pod started from the image pulls its peers' patches (and is not Ready until
             # then, see Hotcode.Readiness); 10 s instead of 60 keeps a scale-up short
             convergence: [mode: :converge, after_ms: 10_000]
         end

    3. Your endpoint, before the router (liveness /healthz, readiness /readyz):

         plug Hotcode.Probes

    4. The Secret (the node gets the PUBLIC key only):

         mix hotcode.gen_key deployer
         kubectl -n #{a.ns} create secret generic #{a.name}-hotcode \\
           --from-literal=RELEASE_COOKIE=$(openssl rand -hex 32) \\
           --from-literal=HOTCODE_PUBKEYS=deployer:$(cat deployer.pub)

    5. EVERY image says what it was built from, so its pods know which hot deploys they contain.
       In the Dockerfile's last stage:

         ARG HOTCODE_COMMIT
         ARG HOTCODE_RELEASES
         ENV HOTCODE_COMMIT=$HOTCODE_COMMIT HOTCODE_RELEASES=$HOTCODE_RELEASES

       and where it is built (a full clone; the names are those `--version` gives in step 6):

         docker build \\
           --build-arg HOTCODE_COMMIT=$(git rev-parse --short=12 HEAD) \\
           --build-arg HOTCODE_RELEASES="$(git log -n 200 --abbrev=12 --format=%h | xargs)" .

    6. Deploy a commit of your main branch, from where kubectl and your build toolchain (same
       OTP/Elixir as the image) are:

         MIX_ENV=prod mix hotcode.deploy k8s://#{a.ns}/statefulset/#{a.name} --key deployer.key \\
           --version $(git rev-parse --short=12 HEAD) --forward-only
         MIX_ENV=prod mix hotcode.status k8s://#{a.ns}/statefulset/#{a.name} --key deployer.key

       then roll out an image of the same commit.
    """
  end

  defp manifest(a) do
    """
    # Generated by `mix hotcode.gen.k8s`. Hot code upgrades for #{a.name}; adapt to your app.
    # Label the namespace for the "restricted" Pod Security Standard, which this satisfies:
    #   kubectl label namespace #{a.ns} pod-security.kubernetes.io/enforce=restricted
    ---
    # Hot deploys go through `kubectl port-forward` to Hotcode's loopback-only endpoint
    # (`mix hotcode.deploy k8s://#{a.ns}/statefulset/#{a.name}`). Bind this to whoever deploys.
    # NOT pods/exec: it runs anything in the pod, with no signature checked.
    apiVersion: rbac.authorization.k8s.io/v1
    kind: Role
    metadata: {name: hotcode-deployer, namespace: #{a.ns}}
    rules:
      - apiGroups: [""]
        resources: [pods]
        verbs: [get, list]
      - apiGroups: [""]
        resources: [pods/portforward]
        verbs: [create]
      - apiGroups: [apps]
        resources: [statefulsets]
        resourceNames: [#{a.name}]
        verbs: [get] # read only: patch would let a deployer run any image
      # the record of the last deploy, #{a.name}-hotcode-release (RBAC cannot limit create by name)
      - apiGroups: [""]
        resources: [configmaps]
        verbs: [create]
      - apiGroups: [""]
        resources: [configmaps]
        resourceNames: [#{a.name}-hotcode-release]
        verbs: [get, patch]
    ---
    apiVersion: rbac.authorization.k8s.io/v1
    kind: RoleBinding
    metadata: {name: hotcode-deployers, namespace: #{a.ns}}
    roleRef: {apiGroup: rbac.authorization.k8s.io, kind: Role, name: hotcode-deployer}
    subjects:
      - #{a.subject}
    ---
    # Erlang distribution (EPMD + the pinned port) between this app's pods only: with the
    # cookie it is full remote code execution. Add a default-deny policy for the namespace too.
    apiVersion: networking.k8s.io/v1
    kind: NetworkPolicy
    metadata: {name: #{a.name}-distribution, namespace: #{a.ns}}
    spec:
      podSelector: {matchLabels: {app: #{a.name}}}
      policyTypes: [Ingress]
      ingress:
        - from: [{podSelector: {matchLabels: {app: #{a.name}}}}]
          ports: [{port: 4369}, {port: #{a.dist}}]
        - ports: [{port: #{a.http}}#{udp_ports(a, &"{port: #{&1}, protocol: UDP}", ", ")}]
    ---
    # Clustering: one A record per pod. publishNotReadyAddresses: a new pod joins the cluster
    # (and pulls its peers' patches) BEFORE it is Ready.
    apiVersion: v1
    kind: Service
    metadata: {name: #{a.name}-headless, namespace: #{a.ns}}
    spec:
      clusterIP: None
      publishNotReadyAddresses: true
      selector: {app: #{a.name}}
      ports: [{name: epmd, port: 4369}, {name: dist, port: #{a.dist}}]
    ---
    apiVersion: v1
    kind: Service
    metadata: {name: #{a.name}, namespace: #{a.ns}}
    spec:
      selector: {app: #{a.name}}
      ports: [{name: http, port: #{a.http}, targetPort: #{a.http}}#{udp_ports(a, &"{name: udp-#{&1}, port: #{&1}, targetPort: #{&1}, protocol: UDP}", ", ")}]
    ---
    apiVersion: policy/v1
    kind: PodDisruptionBudget
    metadata: {name: #{a.name}, namespace: #{a.ns}}
    spec:
      maxUnavailable: 1
      selector: {matchLabels: {app: #{a.name}}}
    ---
    apiVersion: apps/v1
    kind: StatefulSet
    metadata: {name: #{a.name}, namespace: #{a.ns}}
    spec:
      serviceName: #{a.name}-headless
      replicas: #{a.replicas}
      podManagementPolicy: Parallel
      selector: {matchLabels: {app: #{a.name}}}
      template:
        metadata: {labels: {app: #{a.name}}}
        spec:
          enableServiceLinks: false # Services named like your env vars would inject *_PORT=tcp://...
          terminationGracePeriodSeconds: 45
          securityContext:
            runAsNonRoot: true
            runAsUser: 1000
            runAsGroup: 1000
            fsGroup: 1000
            seccompProfile: {type: RuntimeDefault}
          topologySpreadConstraints:
            - maxSkew: 1
              topologyKey: kubernetes.io/hostname
              whenUnsatisfiable: DoNotSchedule
              labelSelector: {matchLabels: {app: #{a.name}}}
          containers:
            - name: #{a.name}
              image: #{a.image} # pin by digest in production: image@sha256:...
              ports:
                - {name: http, containerPort: #{a.http}}
                - {name: epmd, containerPort: 4369}
                - {name: dist, containerPort: #{a.dist}}#{udp_ports(a, &"{name: udp-#{&1}, containerPort: #{&1}, protocol: UDP}", "\n            - ")}
              env:
                - name: POD_IP
                  valueFrom: {fieldRef: {fieldPath: status.podIP}}
                - {name: DNS_CLUSTER_QUERY, value: #{a.name}-headless.#{a.ns}.svc.cluster.local}
                - {name: HOTCODE_STORE, value: /data/hotcode}
                # the root filesystem is read-only: runtime config and crash dumps go here
                - {name: RELEASE_TMP, value: /tmp}
                - {name: ERL_CRASH_DUMP, value: /tmp/erl_crash.dump}
                # Many small nodes: load modules on first use (Hotcode handles not-yet-loaded
                # modules), one scheduler per node, no busy-waiting. Measured on a Phoenix +
                # Ecto release: about 126 MiB per node by default, about 55 MiB with these.
                # Drop them for a few large nodes instead.
                - {name: RELEASE_MODE, value: interactive}
                - {name: ERL_FLAGS, value: "+S 1:1 +SDcpu 1:1 +SDio 1 +A 1 +sbwt none +sbwtdcpu none +sbwtdio none"}
                - {name: RELEASE_COOKIE, valueFrom: {secretKeyRef: {name: #{a.name}-hotcode, key: RELEASE_COOKIE}}}
                - {name: HOTCODE_PUBKEYS, valueFrom: {secretKeyRef: {name: #{a.name}-hotcode, key: HOTCODE_PUBKEYS}}}
                # patches are signed for this name: give every environment its own
                - {name: HOTCODE_AUDIENCE, value: #{a.ns}}
              securityContext:
                allowPrivilegeEscalation: false
                readOnlyRootFilesystem: true
                capabilities: {drop: [ALL]}
              # Hotcode.Probes: /healthz touches no process a deploy suspends; /readyz is
              # Hotcode.ready?/0, false until a pod started from the image has caught up
              startupProbe:
                httpGet: {path: /healthz, port: http}
                periodSeconds: 2
                failureThreshold: 60
              readinessProbe:
                httpGet: {path: /readyz, port: http}
                periodSeconds: 2
              livenessProbe:
                httpGet: {path: /healthz, port: http}
                periodSeconds: 10
                failureThreshold: 6
              lifecycle:
                preStop: {exec: {command: [sleep, "5"]}}
              # a memory limit and no CPU limit: CFS throttling stalls BEAM schedulers
              resources:
                requests: {cpu: 250m, memory: 256Mi}
                limits: {memory: 1Gi}
              volumeMounts:
                - {name: data, mountPath: /data}
                - {name: tmp, mountPath: /tmp}
          volumes:
            - {name: tmp, emptyDir: {sizeLimit: 128Mi}}
      # Hotcode's store_dir: a restarted pod replays its own patches, and peers pull from it.
      # With convergence, peers re-supply what a pod lacks, so an emptyDir also works if you
      # prefer a Deployment.
      volumeClaimTemplates:
        - metadata: {name: data}
          spec:
            accessModes: [ReadWriteOnce]
            resources: {requests: {storage: 256Mi}}
    """
  end
end
