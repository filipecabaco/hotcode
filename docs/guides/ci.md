# Deploying from CI

A hot deploy is three steps, and only the first needs your code:

| step | command | needs |
|---|---|---|
| build | `mix hotcode.build TARGET --out patch.hcp --key env:HOTCODE_KEY` | your project, its deps, the **same OTP and Elixir** as production, and either a route to the node or [a saved manifest](#building-without-reaching-the-node) |
| sign | `hotcode sign patch.hcp --key env:HOTCODE_KEY --yes` | the patch and a private key |
| push | `hotcode push patch.hcp TARGET --key env:HOTCODE_KEY` | the signed patch and a route to the node |

`hotcode` is a stand-alone command that runs without your project, so a job that only signs and
pushes compiles nothing. With a single signer, `mix hotcode.deploy` does all three steps inside
your project.

## The image

Release tags of Hotcode publish an image for each supported OTP and Elixir pair:

```
ghcr.io/filipecabaco/hotcode-ci:0.1.0-otp29-elixir1.20   # this version
ghcr.io/filipecabaco/hotcode-ci:otp29-elixir1.20         # follows the latest release
```

You can also build it from a checkout of the Hotcode repository:

```
docker build -f docker/Dockerfile --build-arg ELIXIR=1.20 --build-arg OTP=29 -t hotcode-ci .
```

**Pick the pair your release runs.** The build's OTP and Elixir compile the patch and the node's
load it. `hotcode describe` prints both. A node blocks a patch built on another OTP release
(`:otp_mismatch`) and warns about another Elixir (`:elixir_mismatch`), but only at deploy time.

The image has Elixir, Hex, Rebar, git, and `hotcode` on the `PATH`. It runs as a non-root user
(uid 10001) and its entrypoint is `hotcode`:

```
docker run --rm -v "$PWD:/work" hotcode-ci describe /work/patch.hcp
```

To compile your project, copy the command into your own builder image, which already has your
toolchain and caches:

```dockerfile
FROM elixir:1.20-otp-29-slim AS builder
COPY --from=ghcr.io/filipecabaco/hotcode-ci:0.1.0-otp29-elixir1.20 /usr/local/bin/hotcode /usr/local/bin/hotcode
```

The image also works as a GitHub Actions job container. It must run as root there, because the
runner mounts the workspace as its own user and sets another `HOME`:

```yaml
container:
  image: ghcr.io/filipecabaco/hotcode-ci:0.1.0-otp29-elixir1.20
  options: --user root
steps:
  - run: mix local.hex --force && mix local.rebar --force
```

The `mix hotcode.*` tasks come from your project's `:hotcode` dependency, not from the image.

## The key lives in the secret manager

```
mix hotcode.gen_key ci            # once, on a trusted machine; prints the public key
```

Put the **public** key in the nodes' `trusted_keys`. Put the contents of the **private** key file
in your CI's secret store (a GitHub environment secret, a Kubernetes Secret, Vault), hand it to
the job as an environment variable, and name it with `env:`:

```
hotcode sign patch.hcp --key env:HOTCODE_KEY --yes
```

The key never touches the disk, and a malformed value is reported without echoing it. Every
command that takes `--key` accepts a file or `env:NAME`. Do not write `--key "$HOTCODE_KEY"`: that
passes the key itself as a file name, and is refused.

A signature authorizes running code on production, so whoever can run your pipeline holds that
power. To limit it:

* Store the secret only in the environment that deploys, such as a GitHub environment with
  required reviewers and branch rules, and give every job that uses it that `environment:`. A
  repository secret is readable by every workflow.
* Keep the key out of steps that run other people's code. `mix deps.get` and compilation run code
  from your dependencies, so give the key only to the step that signs or deploys. The examples
  below do.
* Pin the image, which runs in the jobs that hold the key. Use a version tag or a digest
  (`@sha256:...`), not the floating `otpNN-elixirNN` tag.
* Use `threshold: 2` with a person as the second signer, as in
  [Two signers](#two-signers-ci-builds-a-person-approves). A stolen CI key alone then cannot
  deploy. This does not catch a compromised build: the second signer approves what `describe`
  shows (module names, versions, the patch's sha256), not the beams. To check the build, rebuild
  the patch independently and compare its `patch sha256` with CI's.

## Reaching the node

* **HTTP(S)**, `https://host:4747`, is recommended. Each request is signed with the private key
  and only one port is open. The node serves plain HTTP on loopback only (unless
  `insecure_http: true`, which you should not set), so off the machine it needs `https` with a
  certificate. Trust a private CA with `--cacert ca.pem` or `HOTCODE_CACERT=ca.pem`; verification
  cannot be switched off. Put the endpoint behind Tailscale or a VPN rather than on the public
  internet.
* **Erlang distribution**, `app@host`, needs the cluster cookie in the job, a second secret that
  grants far more than a deploy. epmd on 4369 and the distribution port must be reachable both
  ways. Pass the cookie as `--cookie env:NAME` or `HOTCODE_COOKIE` to keep it out of process
  listings. The command starts epmd if it is missing and names itself with the local address the
  operating system routes to the target. Set `HOTCODE_CLI_HOST` when the node cannot reach that
  address, for example behind a NAT.

### Tailscale

```yaml
- uses: tailscale/github-action@v4
  with:
    oauth-client-id: ${{ secrets.TS_OAUTH_CLIENT_ID }}
    oauth-secret: ${{ secrets.TS_OAUTH_SECRET }}
    tags: tag:ci
```

The target is then `https://app-1.your-tailnet.ts.net:4747`, or its `100.x` address. Give `tag:ci`
an ACL that reaches the deploy port and nothing else. The node still has to serve `https`, because
the loopback rule does not know about your tailnet.

The action calls `sudo`, which the `hotcode-ci` image does not have, so run it on the runner and
not in a job container.

## Building without reaching the node

A job that builds patches often has no route to production. Save the manifest where the release is
built, then build against the file:

```bash
# in the release build (the same step, the same image, the same MIX_ENV)
MIX_ENV=prod mix release
MIX_ENV=prod mix hotcode.manifest --release _build/prod/rel/my_app --out manifest.json
# keep manifest.json with the release (an artifact, the image, a bucket)

# later, in the job that builds a patch: no route to any node
MIX_ENV=prod mix hotcode.build --manifest manifest.json --out patch.hcp --json
hotcode describe manifest.json        # audience, OTP/Elixir, release, counts
```

The manifest lists every module with its MD5, code digest and application. It also has the
application versions, the OTP and Elixir versions, `MIX_ENV`, the release name and version, the
`audience` and the `allowed_prefixes`. The last two come from `--audience` and `--allowed-prefix`,
else from `config :hotcode`, else from `config/runtime.exs` when the build machine can read it.
Without an audience the task exits 2.

`--release DIR` reads the assembled release, which is the code the node boots. Without it the task
reads `_build/MIX_ENV`, which also has dependencies a release leaves out.

**Trust.** The node does not rely on the manifest. The patch carries `base`, the MD5 of every
module it replaces, copied from the manifest. The node compares that with the code it runs, and
checks its OTP release, audience, `allowed_prefixes` and the signatures, as for any patch. A stale
or wrong manifest makes the node refuse the patch with exit 4 (`:base_mismatch`, `:otp_mismatch`,
`:wrong_audience`) and load nothing.

After a hot deploy, the release's manifest no longer describes the nodes. Build the next patch
against a node, or bake the patch into the next release and save that release's manifest.

### Several environments, several images

Staging and production are often built separately, with their own `MIX_ENV` or `config/*.exs`.
Everything read at compile time (`Application.compile_env`, `@attr Application.get_env(...)`,
`Mix.env()`) is compiled into the beams, so a patch belongs to one environment:

* Build one patch per environment, against that environment's manifest or one of its nodes, with
  its `MIX_ENV` and config. Never reuse the staging patch for production.
* Give each environment its own `audience`. A node refuses an envelope for another one
  (`:wrong_audience`), so a staging patch cannot land on production by mistake. The signing keys
  can differ too.
* A patch built in a `MIX_ENV` other than `prod` gets a `:build_env` warning from the node. On a
  staging node built with `MIX_ENV=staging` that is expected on every patch.

```bash
for env in staging prod; do
  MIX_ENV=$env mix hotcode.build --manifest manifests/$env.json --out patch-$env.hcp --json
done
hotcode sign patch-prod.hcp --key env:HOTCODE_KEY_PROD --yes   # each with its own keys
```

Staging tests the source change and its state migration, not the production beams. Keep
compile-time differences between environments small, and do a dry run against a production node
before pushing.

## Exit codes and `--json`

Every `mix hotcode.*` and `hotcode` command uses these exit codes, except `mix hotcode.check`,
which exits with Credo's status (0 when no rule found anything):

| code | meaning | what changed on the nodes |
|---|---|---|
| `0` | success, **including "nothing to deploy"** (check `status` in the JSON) | as reported |
| `1` | unexpected error, including a plain HTTP 500 | unknown: read the log |
| `2` | usage: a bad flag, a missing or unreadable key or file | nothing |
| `3` | the node cannot be reached: network, TLS, cookie, epmd, a gateway (502/503/504) | nothing, unless the connection broke or a gateway gave up **during** a roll: check `status` |
| `4` | **refused**: signatures, audience, expiry, replay, base, `requires`, a major bump, the preflight (including a node that did not answer it) | **nothing**, no node ran the new code |
| `5` | a roll **started and failed**: health check, a load error, a node timeout; or the request to a running roll timed out (**outcome unknown**: check `status`). For `hotcode wait`: the spread of the release **halted** | rolled back where possible; the report lists `rolled_back` and `needs_attention`. After a halt: undone if the release carries `auto_rollback` (`detail.undone`) |
| `6` | `hotcode wait` only: the time ran out and the spread is **still going**; with `--halted`, also a spread that finished without halting | as reported in `detail` |

`--json` prints the result as one JSON line, **the last line of stdout**. Human text goes to
stderr. Mix itself may print `==> dep` lines first when it recompiles a dependency, so read the
last line (`tail -n 1`):

```json
{"ok": true, "status": "deployed", "plan": {"processes": 12, "findings": []}, "result": {...}}
{"ok": true, "status": "no_changes"}
{"ok": true, "status": "built", "out": "patch.hcp", "patch": {"version": "...", "changed": ["MyApp.Worker"], "new": [], "removed": [], "bytes": 4210}}
{"ok": true, "status": "planned", "plan": {...}}
{"ok": false, "error": {"kind": "refused", "exit_code": 4, "message": "plan refused: ...", "detail": ...}}
```

`result` and `detail` are what the node answered. Over HTTP that is an object
(`{"ok": true, "nodes": {...}}` for a roll), or `[status, body]` for a failure. Over distribution
it is the roll's own terms as JSON. `kind` is one of `usage`, `unreachable`, `refused`, `failed`,
`pending` (exit 6) and `error`. A step that branches on the code:

```bash
set +e
hotcode push patch.hcp "$TARGET" --key env:HOTCODE_KEY --json > result.json
code=$?
set -e
case $code in
  0) jq -r .status result.json ;;
  4) echo "refused, nothing changed:"; jq -r .error.message result.json; exit 1 ;;
  5) echo "ROLL FAILED or outcome unknown, check status:"; jq .error.detail result.json; exit 1 ;;
  *) exit "$code" ;;
esac
```

Retry automatically only after `3`. If the first attempt did land, the retry is refused with `4`,
because a node applies an envelope once. After `5`, look at `hotcode status` first.

`--auto-rollback-after 120s`, on `mix hotcode.build` or `mix hotcode.deploy`, adds a
[deadman policy](clusters.md#deadman-rollback) to the signed statement. The exit code does not
change: `0` still means that the roll finished and every health check passed at that moment. If the
cluster later fails to follow the release, in `convergence: [mode: :auto]`, the undo happens after
the pipeline has exited. Watch the audit event `:cluster_auto_rollback` or the telemetry event
`[:hotcode, :cluster, :auto_rollback]` for it. The duration is whole seconds or minutes, from 10 s
to 24 h; a bad value (`0s`, `2h`, `120`) exits `2` before anything is built or sent.

A rollback answers once per node. If any node refused it, `rollback` exits `4` and `detail` has
the per-node results.

## A large cluster: deploy to the canaries, then wait

With a rollout policy in the release (see [Rolling out to a large cluster](epidemic-rollout.md)),
the job deploys to the canaries and then waits for the nodes to spread it. Every few seconds it
asks one node how the whole cluster looks from there.

```bash
mix hotcode.build "$TARGET" --key env:HOTCODE_KEY --out r.hcp --version "$GITHUB_SHA" \
  --ttl-minutes 240 --rollout-canary 2 --rollout-soak 10m --rollout-success 0.99 \
  --rollout-max-unavailable 10% --rollout-halt-failures 3 --auto-rollback-after 15m --json
hotcode sign r.hcp --key env:HOTCODE_KEY --yes --json
hotcode push r.hcp "$TARGET" --key env:HOTCODE_KEY --canary 2 --json   # 0: the canaries run it

set +e
hotcode wait "$TARGET" --key env:HOTCODE_KEY --timeout 180m --interval 15s --json > spread.json
code=$?
set -e
case $code in
  0) jq -r '.spread.counts' spread.json ;;                 # every reachable node has it, or failed
  5) echo "HALTED:"; jq '.error.detail | {halted, failed, undone}' spread.json; exit 1 ;;
  6) echo "still going; check later: hotcode status $TARGET --spread"; exit 1 ;;
  *) exit "$code" ;;
esac
```

`hotcode status TARGET --spread --json` prints the same view once: `phase` (`canary`,
`spreading`, `done`, `halted`, `idle`), the count of nodes per role (and per group, with
`group_by`), the canaries' health, the failed nodes, and `eta_ms`, a rough time left at the rate so
far.

A release built with `--require-promote` waits after its canaries passed until someone runs
`hotcode promote TARGET --key ...`. With two signers, use `--out`, `hotcode sign`, then `--file`.

After exit 5 with `detail.undone` false, someone who has fixed the cause can let the release go on
with `hotcode resume TARGET --key ...` (same signing options) and run `hotcode wait` again. Once the
release has been undone, resume is refused (exit 4, `:undone`).

## A fleet that is not an Erlang cluster

Independent nodes (releases behind a load balancer, ECS tasks, Fly machines without clustering,
boxes behind SSH) get the same signed envelope one by one from the job:

```bash
hotcode push patch.hcp --targets targets.txt --key env:HOTCODE_KEY \
  --canary 1 --soak 5m --max-parallel 4 --max-failures 0 \
  --health-url "https://{host}/healthz" --wait-for-old-code 60s --json > fleet.json
```

`targets.txt` has one node's Hotcode endpoint per line, then any `key=value` metadata to select or
group the nodes by (the keys are yours: `region`, `zone`, `tier`), and an optional `health=URL`.
`#` starts a comment:

```
https://10.0.1.5:4747 region=eu-west tier=canary
https://10.0.1.6:4747 region=eu-west
https://10.0.2.7:4747 region=us-east health=https://10.0.2.7/healthz
```

`--targets -` reads the list from standard input, `--targets-cmd CMD` from a command's output, and
`--target URL[,key=value,...]` (repeatable) from the command line. They combine. A `--target` value
with whitespace, a control character, a `#` or a `health=` pair is refused, so that a CI variable
holding a newline cannot add targets. `--targets-cmd` runs without `HOTCODE_KEY`, `HOTCODE_COOKIE`,
`RELEASE_COOKIE` and the variables named by `--key env:NAME` in its environment.

What happens:

1. **Survey.** Each target is asked its status and a dry run, `--max-parallel` at a time
   (default 1). One already on the release is `skipped`, so running the same command again
   resumes. A target that refuses the plan or does not answer is a failure. With more than
   `--max-failures`, nothing is deployed anywhere (exit 4, or 3 when every failure is
   "unreachable").
2. **Canaries.** The first `--canary N` targets (default 1) are deployed and checked. With
   `--canary-match KEY=VALUE` (repeatable) they are the targets whose metadata matches: all of
   them, or the first N with `--canary`. A checked node's status must list the release and accept
   deploys, and its health URL must answer 2xx within `--health-timeout` (default 30 s). Then
   `--soak` passes and they are checked again. Any canary failure halts the push. This `--canary`
   picks targets from the list; it is not the spread's canary of a cluster.
3. **The rest**, in the list's order, at most `--max-parallel` at a time. `--group-by KEY` goes
   group by group of that metadata key's value, finishing one before starting the next. The order
   is that of first appearance, or `--group-order eu,us` first. When the failures exceed
   `--max-failures` (default 0), no new target starts.
4. **Undo.** On a halt, every target this push changed is rolled back, newest first, with a
   rollback signed by the same `--key`s. `--no-rollback` leaves them on the release instead. A
   target whose request timed out is `unknown`: it may still finish, so it is not rolled back and
   is listed under `needs_attention`. A target whose own `health_check` failed has already undone
   its deploy.

When your keys are below the nodes' threshold, the undo needs a rollback signed beforehand and
passed with `--rollback-file rb.hcp`. `mix hotcode.rollback` builds one for the release a node
**runs**, so push to one target first:

```bash
hotcode push patch.hcp --target https://node-1:4747 --key a.key
hotcode rollback https://node-1:4747 --key a.key --out rb.hcp    # expires after 15 minutes
hotcode sign rb.hcp --key b.key
hotcode push patch.hcp --targets targets.txt --key a.key --rollback-file rb.hcp
```

The second push skips `node-1`. Before deploying anything it checks that the file is a rollback of
this release's version and audience that outlives `--soak`, and exits 2 otherwise. A halt after
the file has expired leaves the changed targets as `rollback_failed`.

The JSON report has `status` (`deployed`, `no_changes`, `planned`, `failed`, `halted`), `halted`
(why), `counts`, `needs_attention` and `targets`. On a failure the report is under `error.detail`.
Each entry of `targets` has a `status` (`deployed`, `skipped`, `planned`, `failed`, `unknown`,
`not_started`, `rolled_back`, `rollback_failed`), with `kind` and `reason` for a failure. The exit
code is `0` when every target is on the release, `3` or `4` when the push changed nothing
anywhere, and `5` when a target failed after something was changed.

A node cannot apply again an envelope that was rolled back there (replay protection), so after a
halt build a new patch. After a halt with `--no-rollback`, or a job that died, the same command
resumes. Build with `--ttl-minutes` long enough for the whole fleet: a target that the envelope
reaches after it expired refuses it, which counts as a failure.

`hotcode status --targets targets.txt --key env:HOTCODE_KEY --json` prints each node's version
and history, and exits 3 if any of them did not answer.

Independent nodes have no `Hotcode.Cluster.applied?/1`, no convergence and no deadman between
them. A change to a message or storage format that another node reads still needs its readers on
every node before any writer, as in
[Clusters and mixed versions](clusters.md#the-mixed-cluster-and-why-the-receiver-cannot-translate).

### Fly.io machines

Without clustering, each machine is its own node. From a runner on the app's private network
(WireGuard, `fly wireguard create`), each machine is reachable at `MACHINE_ID.vm.APP.internal`,
an IPv6 address; the `hotcode` client tries IPv6 first, then IPv4. Bind the server on the IPv6
wildcard with TLS (`server: [ip: {0, 0, 0, 0, 0, 0, 0, 0}, port: 4747, tls: [...]]`) and a
certificate valid for those names (`*.vm.APP.internal` from a private CA, `--cacert` on the
client). List the started machines, with their region as metadata:

```bash
fly machines list -a my-app --json \
  | jq -r '.[] | select(.state == "started") | "https://\(.id).vm.my-app.internal:4747 region=\(.region)"' \
  > targets.txt

hotcode push patch.hcp --targets targets.txt --key env:HOTCODE_KEY --cacert ca.pem \
  --group-by region --group-order ams,iad --json
```

Without a route to the private network, open one `fly proxy` per machine
(`fly proxy 14747:4747 MACHINE_ID.vm.my-app.internal -a my-app &`) and list
`https://localhost:14747 region=REGION` and so on, with a certificate valid for `localhost`.

A stopped machine (`auto_stop_machines`) restarts on the image: see
[Ephemeral disks and immutable images](operations.md#ephemeral-disks-and-immutable-images).

### ECS tasks

A self-hosted runner inside the VPC (or a VPN, or Tailscale) reaches each task's private
address. List the running tasks of a service with the AWS CLI:

```bash
list_tasks() {
  arns=$(aws ecs list-tasks --cluster prod --service-name my-app --desired-status RUNNING \
    --query 'taskArns[]' --output text)
  aws ecs describe-tasks --cluster prod --tasks $arns \
    --query 'tasks[].[containers[0].networkInterfaces[0].privateIpv4Address, availabilityZone]' \
    --output text | awk '{print "https://" $1 ":4747 zone=" $2}'
}
list_tasks > targets.txt
hotcode push patch.hcp --targets targets.txt --key env:HOTCODE_KEY --cacert ca.pem \
  --group-by zone --json
```

The certificate the node serves must be valid for the address you use (an IP SAN, or a private
DNS name per task). A task replaced later boots the image: use `store_fetch` or bake the patch
into the next image.

### Boxes behind SSH

With the server on loopback (plain HTTP allowed there, no certificate), open one tunnel per box
and push through the local ports:

```bash
i=0; : > targets.txt
for host in app-1 app-2 app-3; do
  port=$((14747 + i)); i=$((i + 1))
  ssh -f -N -o ExitOnForwardFailure=yes -L "$port:127.0.0.1:4747" "deploy@$host"
  echo "http://127.0.0.1:$port" >> targets.txt
done
hotcode push patch.hcp --targets targets.txt --key env:HOTCODE_KEY --json
```

The status and `--health-url` checks run from the job, so a health URL must be reachable from
there too. Forward another port, or leave it out and rely on each node's own `health_check`.

## GitHub Actions

### One signer: build, sign, push in one job

```yaml
name: hot-deploy
on:
  push:
    branches: [main]

jobs:
  deploy:
    runs-on: ubuntu-24.04
    environment: production                       # holds HOTCODE_KEY; required reviewers go here
    steps:
      - uses: actions/checkout@v7
      - uses: erlef/setup-beam@v1
        with: { otp-version: "29", elixir-version: "1.20" }   # the pair your release runs
      - uses: tailscale/github-action@v4          # skip if the endpoint is reachable otherwise
        with:
          oauth-client-id: ${{ secrets.TS_OAUTH_CLIENT_ID }}
          oauth-secret: ${{ secrets.TS_OAUTH_SECRET }}
          tags: tag:ci
      # fetching and compiling run your dependencies' code: no key in this step
      - run: mix deps.get && mix compile
        env:
          MIX_ENV: prod
      - run: |
          status=0
          mix hotcode.deploy "$TARGET" --key env:HOTCODE_KEY --json > out.txt || status=$?
          tail -n 1 out.txt > result.json        # the result is the last line; Mix may print before it
          exit $status
        env:
          MIX_ENV: prod
          TARGET: https://app-1.your-tailnet.ts.net:4747
          HOTCODE_KEY: ${{ secrets.HOTCODE_KEY }}
      - if: always()
        uses: actions/upload-artifact@v7
        with: { name: deploy-result, path: result.json }
```

`mix hotcode.deploy` exits non-zero on any failure, and the step passes that code on. Do not pipe
it into `tee`, whose exit code would replace it. The deploy step runs `mix compile` again, but the
earlier step already built everything, so no dependency compiles with the key in the environment.

### Two signers: CI builds, a person approves

```yaml
jobs:
  build:
    runs-on: ubuntu-24.04
    environment: production                       # the key is NOT a repository secret
    steps:
      - uses: actions/checkout@v7
      - uses: erlef/setup-beam@v1
        with: { otp-version: "29", elixir-version: "1.20" }
      - uses: tailscale/github-action@v4
        with: { oauth-client-id: "${{ secrets.TS_OAUTH_CLIENT_ID }}", oauth-secret: "${{ secrets.TS_OAUTH_SECRET }}", tags: "tag:ci" }
      - run: mix deps.get && mix compile
        env: { MIX_ENV: prod }
      - run: mix hotcode.build "$TARGET" --out patch.hcp --key env:HOTCODE_KEY --json
        env: { MIX_ENV: prod, TARGET: "https://app-1.your-tailnet.ts.net:4747", HOTCODE_KEY: "${{ secrets.HOTCODE_KEY }}" }
      - run: mix hotcode.describe patch.hcp                  # the log records what is being authorized
        env: { MIX_ENV: prod }
      - run: mix hotcode.sign patch.hcp --key env:HOTCODE_KEY --yes
        env: { MIX_ENV: prod, HOTCODE_KEY: "${{ secrets.HOTCODE_KEY }}" }
      - uses: actions/upload-artifact@v7
        with: { name: patch, path: patch.hcp }
```

A person then downloads `patch.hcp`, reads `hotcode describe patch.hcp`, signs with their own key
(`hotcode sign patch.hcp --key alice.key`) and pushes
(`hotcode push patch.hcp $TARGET --key alice.key`). Nothing deploys until the second signature
exists. The envelope expires after 15 minutes; pass `--ttl-minutes` to `mix hotcode.build` to give
the approver longer.

## Argo

**Argo Workflows** runs the same steps as pods. Give the pod the secret as an environment variable
and, for `https`, the CA that signed the node's certificate, mounted as a file. The node serves
plain HTTP on loopback only, also inside the cluster.

```yaml
apiVersion: argoproj.io/v1alpha1
kind: WorkflowTemplate
metadata: { name: hotcode-deploy }
spec:
  entrypoint: deploy
  templates:
    - name: deploy
      container:
        image: ghcr.io/<owner>/your-app-builder:otp29-elixir1.20   # your sources + deps compiled, FROM the CI image
        command: [sh, -c]
        args: ["mix hotcode.deploy https://app.prod.svc:4747 --cacert /etc/hotcode/ca.pem --key env:HOTCODE_KEY --json"]
        env:
          - { name: MIX_ENV, value: prod }
          - name: HOTCODE_KEY
            valueFrom: { secretKeyRef: { name: hotcode-ci, key: private.key } }
        volumeMounts:
          - { name: ca, mountPath: /etc/hotcode }
  volumes:
    - name: ca
      configMap: { name: hotcode-ca }
```

The builder image has the app compiled in it, so the key is not present while dependencies
compile. The pod's non-zero exit fails the workflow step.

**Argo CD** reconciles declared state, and a hot deploy is a one-off action. Run it as a
**PostSync hook**, a `Job` that Argo CD starts after a sync and reports on:

```yaml
apiVersion: batch/v1
kind: Job
metadata:
  generateName: hotcode-deploy-
  annotations:
    argocd.argoproj.io/hook: PostSync
    argocd.argoproj.io/hook-delete-policy: HookSucceeded
spec:
  backoffLimit: 0                 # never retry a deploy automatically: see the exit codes
  template:
    spec:
      restartPolicy: Never
      containers:
        - name: deploy
          image: ghcr.io/<owner>/your-app-builder:otp29-elixir1.20
          command: [sh, -c]
          args: ["mix hotcode.deploy https://app.prod.svc:4747 --cacert /etc/hotcode/ca.pem --key env:HOTCODE_KEY"]
          env:
            - { name: MIX_ENV, value: prod }
            - name: HOTCODE_KEY
              valueFrom: { secretKeyRef: { name: hotcode-ci, key: private.key } }
          volumeMounts:
            - { name: ca, mountPath: /etc/hotcode }
      volumes:
        - name: ca
          configMap: { name: hotcode-ca }
```

Build the app's builder image in CI and let the hook only run it. Without a hook, run the deploy
from the pipeline that builds the image and leave Argo CD to the manifests.

## What is tested, and what is not

The suite runs the `mix hotcode.*` tasks and the stand-alone `hotcode` command against two real
nodes: build in the project, `describe`, `sign` with a key from an environment variable, `push` by
HTTP, `rollback` by distribution, and a second push refused as a replay. It checks the exit codes
and the JSON. `mix test --include docker` also runs the image against a node over `https` with a
private CA. This repository's CI (`.github/workflows/ci.yml`) builds the image and runs
`hotcode --version` in it.

The workflow, Argo, Fly and ECS examples in this guide were written against the documented
behaviour of those systems and have not been run. Treat them as a starting point.

Before the first real deploy, run `hotcode push ... --dry-run --json` from your pipeline. It checks
the route, the key and one node's plan. It needs only one valid signature and does not check the
threshold, the replay counter or the other nodes; a real cluster deploy runs a stricter preflight
on every node first.
