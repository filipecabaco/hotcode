# CI recipes

## Rules

* The patch is compiled by the build's OTP and Elixir and loaded by the node's. Pin the release's
  exact pair everywhere: `mise.toml` or `.tool-versions`, the Dockerfile `ARG`s, and the CI setup
  step (`otp-version: "28.5.0.5"`, not `"28"`). The plan only checks the OTP major
  (`:otp_mismatch`, block) and the Elixir minor (`:elixir_mismatch`, warn). The exact pin makes
  the beams byte-for-byte what the release has. `docker/Dockerfile` in Hotcode's repository takes
  `ELIXIR=1.20 OTP=29` style arguments: to pin a minor OTP version, build the builder image from
  the release's own Dockerfile instead.
* Build patches with the release's `MIX_ENV`, the same `mix.lock`, the same `config/*.exs`, and
  ideally in the same path as the release (`/app`). The simplest way: run the build inside the
  builder stage of the release's own Dockerfile (`docker build --target build ...`).
* The private key lives in the CI secret store, in a protected environment, handed only to the
  step that signs or deploys (`--key env:HOTCODE_KEY`). Never to the step that runs
  `mix deps.get` or compiles: that step runs dependency code.
* Never pass the key itself as an argument (`--key "$HOTCODE_KEY"` is refused).
* Every `uses:` must be an action whose runtime is `node24`. Verify the exact ref before pinning:

  ```sh
  gh api "repos/OWNER/REPO/contents/action.yml?ref=TAG" -q .content \
    | tr -d '\n' | base64 --decode | grep -E '^[[:space:]]*using:'
  ```

  Pin the newest major that prints `node24`. Read the release notes when you jump several majors.
  If no `node24` release exists, keep the current pin, add a comment naming it as a `node20`
  holdout, and tell the human. Some actions publish `action.yaml` instead of `action.yml`.
  On 2026-12-04 these printed `node24`: `actions/checkout@v7`, `actions/upload-artifact@v7`,
  `actions/cache@v6`, `erlef/setup-beam@v1`, `tailscale/github-action@v4`. Check again: majors move.

## Exit codes and JSON

Every `mix hotcode.*` and `hotcode` command:

| code | meaning | nodes |
|---|---|---|
| 0 | success, including "nothing to deploy" (read `status`) | as reported |
| 1 | unexpected error | unknown: read the log |
| 2 | usage: bad flag, missing or unreadable key or file | nothing |
| 3 | node unreachable (network, TLS, cookie, epmd, 502/503/504) | nothing; safe to retry |
| 4 | refused (signatures, audience, expiry, replay, base, requires, major bump, preflight) | nothing ran |
| 5 | a roll started and failed, or the request timed out or lost its connection (outcome unknown); `hotcode wait`: halted | rolled back where possible; read `rolled_back`, `needs_attention` |
| 6 | `hotcode wait` only: time ran out, the spread is still going | as reported |

`mix hotcode.check` exits 0, or 16 when a rule found something (Credo's codes).

`--json` prints one JSON line, the last line of stdout. Under `mix`, Mix may print lines before it:
read `tail -n 1`. Retry only after 3. After 5, run `hotcode status` before anything else.

## The toolchain image and the `hotcode` command

`hotcode` is an escript that signs, pushes, rolls back, reports status and waits, without your
project. Build the CI image from Hotcode's repository, one tag per OTP and Elixir pair:

```sh
docker build -f docker/Dockerfile --build-arg ELIXIR=1.20 --build-arg OTP=29 -t hotcode-ci .
```

or copy the command into your own builder image from a published tag (check that the tag for your
pair exists before you rely on it):

```dockerfile
COPY --from=ghcr.io/OWNER/hotcode-ci:otp29-elixir1.20 /usr/local/bin/hotcode /usr/local/bin/hotcode
```

Pin the image by version tag or digest: it runs in jobs that hold the key.

## Static checks job (every pull request)

```yaml
- run: mix deps.get && mix compile --warnings-as-errors
- run: mix hotcode.check --strict lib/
```

`mix hotcode.check` reads the files your `.credo.exs` includes (often `test/` and `dev/` too,
where deliberate loops in test helpers fail the job). A directory argument (`lib/`) narrows it.
Plain `mix credo lib/` reads **zero files** and reports "no issues": use `"lib/**/*.ex"` there.

Add a "needs a release" gate: a diff that touches `lib/*/application.ex`, `config/`, `priv/`,
`assets/`, `rel/`, `mix.lock` (NIF or `.app` changes), the Dockerfile or the toolchain pins goes
out as a normal release.

## GitHub Actions: one signer

```yaml
name: hot-deploy
on: workflow_dispatch

jobs:
  deploy:
    runs-on: ubuntu-latest
    environment: production            # holds HOTCODE_KEY; required reviewers go here
    container:
      image: ghcr.io/OWNER/hotcode-ci:VERSION-otp29-elixir1.20   # the release's exact pair
      options: --user root
    steps:
      - uses: actions/checkout@v7      # node24 checked on 2026-12-04: check again
      - uses: tailscale/github-action@v4   # skip if the endpoint is reachable otherwise
        with:
          oauth-client-id: ${{ secrets.TS_OAUTH_CLIENT_ID }}
          oauth-secret: ${{ secrets.TS_OAUTH_SECRET }}
          tags: tag:ci
      # dependency code runs here: no key in this step
      - run: |
          mix local.hex --force && mix local.rebar --force
          mix deps.get && mix compile
        env: { MIX_ENV: prod }
      - run: |
          set +e
          mix hotcode.deploy "$TARGET" --key env:HOTCODE_KEY --dry-run --json > plan.txt
          code=$?
          tail -n 1 plan.txt
          # a plan with a `block` finding still exits 0 ("planned"): stop on it here, the
          # deploy below would be refused anyway
          tail -n 1 plan.txt | jq -e '[.. | objects | select(.severity? == "block")] | length == 0' > /dev/null || exit 4
          exit $code
        env: { MIX_ENV: prod, TARGET: "https://app-1.tailnet.ts.net:4747", HOTCODE_KEY: "${{ secrets.HOTCODE_KEY }}" }
      - run: |
          set +e
          mix hotcode.deploy "$TARGET" --key env:HOTCODE_KEY --json > out.txt
          code=$?
          tail -n 1 out.txt > result.json
          exit $code
        env: { MIX_ENV: prod, TARGET: "https://app-1.tailnet.ts.net:4747", HOTCODE_KEY: "${{ secrets.HOTCODE_KEY }}" }
      - if: always()
        uses: actions/upload-artifact@v7
        with: { name: deploy-result, path: result.json }
```

## GitHub Actions: CI builds, a person signs second (`threshold: 2`)

```yaml
      - run: mix hotcode.build "$TARGET" --out patch.hcp --key env:HOTCODE_KEY --ttl-minutes 60 --json
        env: { MIX_ENV: prod, TARGET: "...", HOTCODE_KEY: "${{ secrets.HOTCODE_KEY }}" }
      - run: hotcode describe patch.hcp          # the log records what is authorized
      - run: hotcode sign patch.hcp --key env:HOTCODE_KEY --yes
        env: { HOTCODE_KEY: "${{ secrets.HOTCODE_KEY }}" }
      - uses: actions/upload-artifact@v7
        with: { name: patch, path: patch.hcp }
```

The person downloads `patch.hcp`, reads `hotcode describe patch.hcp`, signs with their own key
(`hotcode sign patch.hcp --key me.key`, it shows what it authorizes and asks), and pushes
(`hotcode push patch.hcp TARGET --key me.key`). The envelope expires: build with `--ttl-minutes`
long enough for review.

## Branching on the result

```bash
set +e
hotcode push patch.hcp "$TARGET" --key env:HOTCODE_KEY --json > result.json
code=$?
set -e
case $code in
  0) jq -r .status result.json ;;
  3) echo "unreachable, nothing changed: retry later"; exit 1 ;;
  4) echo "refused, nothing changed:"; jq -r .error.message result.json; exit 1 ;;
  5) echo "ROLL FAILED or outcome unknown: run hotcode status"; jq .error.detail result.json; exit 1 ;;
  *) exit "$code" ;;
esac
```

## Independent nodes: `push --targets`

```bash
hotcode sign patch.hcp --key env:HOTCODE_KEY --yes
set +e
hotcode push patch.hcp --targets targets.txt --key env:HOTCODE_KEY \
  --canary 1 --soak 5m --max-parallel 4 --max-failures 0 \
  --health-url "https://{host}/healthz" --json > fleet.json
code=$?
set -e
case $code in
  0) jq -r '.counts' fleet.json ;;                                   # every node on the release
  3|4) echo "nothing changed:"; jq -r .error.message fleet.json; exit 1 ;;
  5) echo "HALTED or failures:"; jq '.error.detail | {halted, needs_attention, counts}' fleet.json; exit 1 ;;
  *) exit "$code" ;;
esac
```

`targets.txt`: one `https://host:4747` per line, then optional `key=value` metadata and
`health=URL` (`#` comments). `k8s://`, `ssh://` and `cmd:` targets are not accepted here.
`--targets-cmd CMD` reads the list from a command, `--target URL` adds one.
A rerun skips nodes already on the release. On a halt the nodes it changed are rolled back with a
rollback signed by the same keys; with `threshold: 2` prepare one in advance
(`mix hotcode.rollback https://node-1:4747 --key a.key --out rb.hcp`, `hotcode sign rb.hcp`) and
pass `--rollback-file rb.hcp`. `hotcode status --targets targets.txt --key ... --json` shows every
node. Recipes for Fly.io machines (their `.internal` IPv6 names over WireGuard), ECS tasks
(`aws ecs list-tasks` + `describe-tasks` as `--targets-cmd`) and boxes behind SSH (one `ssh -L`
per box): Hotcode's `docs/guides/ci.md#a-fleet-that-is-not-an-erlang-cluster`.

## Building without reaching production

Save the manifest with the release, build patches against it: `mix hotcode.manifest --release
_build/prod/rel/APP --out manifest.json` in the release job, `mix hotcode.build --manifest
manifest.json --out patch.hcp` later (`docs/guides/ci.md#building-without-reaching-the-node`).

## A large cluster: canaries, then wait

```bash
mix hotcode.build "$TARGET" --key env:HOTCODE_KEY --out r.hcp --version "$GITHUB_SHA" --ttl-minutes 240 \
  --rollout-canary 2 --rollout-soak 10m --rollout-success 0.99 \
  --rollout-max-unavailable 10% --rollout-halt-failures 3 --auto-rollback-after 15m --json
hotcode sign r.hcp --key env:HOTCODE_KEY --yes --json
hotcode push r.hcp "$TARGET" --key env:HOTCODE_KEY --canary 2 --json
hotcode wait "$TARGET" --key env:HOTCODE_KEY --timeout 180m --interval 15s --json    # 0 done, 5 halted, 6 still going
```

In `:spread` mode a halted release is undone only if it was built with `--auto-rollback-after`.

## Argo CD

A hot deploy is an action, not a state. Run it as a `PostSync` hook `Job` with `backoffLimit: 0`
(never retry automatically), from a builder image that already has the app compiled (so the key is
not present while dependencies compile), with the key from a Kubernetes Secret as an env var and
the node's CA mounted for `--cacert`. Argo CD must not compile code. The manifests in Hotcode's
`docs/guides/ci.md` have not been run on those systems.

## Kubernetes: the deploy job

The job's image is the release Dockerfile's build stage plus `kubectl` (same OTP, Elixir and
paths as the image the pods run), with a kubeconfig or service account bound to the deployer Role
(`pods/portforward`, the workload get/patch). Then:

```
MIX_ENV=prod mix hotcode.deploy k8s://NS/statefulset/APP --key env:HOTCODE_KEY --json
# 0 deployed (the workload is annotated with the release), 3 the tunnel did not open,
# 4 refused (nothing ran), 5 the roll failed: read rolled_back and needs_attention
```

After a successful hot deploy, the same pipeline (or the next merge) builds the next image from
that tree, passes the pods' releases (`mix hotcode.status ... --json`, `history`) as
`--build-arg HOTCODE_RELEASES=...`, and rolls the image out with a new tag. See `kubernetes.md`.

