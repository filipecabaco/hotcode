# Refusals and failures: what the agent does

Find the reason of a refusal in the command's output (`error.message`, `error.detail` with
`--json`), in `{:error, reason}` from the API, or in `store_dir/audit.log`. This page says what
you, the agent, do about each. The full list is in Hotcode's `docs/guides/troubleshooting.md`.

Never respond to a refusal by weakening trust: no `--force`, no `unsafe_allow_unsigned`, no
`insecure_http`, no lower `threshold`, no wider `allowed_prefixes` than the code needs, no
`allow_app_restart` for the main application. If the only way forward is one of those, stop and
ask the human. Do not retry refused envelopes in a loop: five in a minute lock the node out of
deploys for five minutes.

## First checks

```
mix hotcode.status TARGET --key K          # version, history, accepting
mix hotcode.deploy TARGET --key K --dry-run
```

## Refused, nothing ran (exit 4)

| reason | do |
|---|---|
| `{:not_configured, _}` | the node lacks `trusted_keys`, `audience` or `allowed_prefixes`: fix `config/runtime.exs` and ship it as a normal release |
| `{:insufficient_signatures, %{valid: n, required: m}}` | the human's co-signer must sign; check each public key is in `trusted_keys` |
| `{:wrong_audience, name}` | wrong target or wrong environment: stop and confirm the target with the human |
| `:expired` | rebuild; ask for `--ttl-minutes` if review takes longer than 15 minutes |
| `{:replayed_or_stale, seq}` | this envelope (or a newer one) was already applied: rebuild |
| `{:base_mismatch, modules}` | the node runs other code than the patch was built against: someone deployed, or nodes differ. Rebuild against the node as it is now; on a fleet, find the odd node |
| `{:policy_denied, modules}` | the patch touches modules outside `allowed_prefixes`. If they are yours (a missed `MyAppWeb`), propose adding the prefix to the human; if they are a dependency's or OTP's, do not widen the policy: ship with a release |
| `{:requires_not_applied, names}` | a required release is not live on some node: deploy it first |
| `{:nodes_differ, _}` | a node missed an earlier patch: `hotcode status`, wait until it caught up, deploy again. Do not pass `--allow-uneven` without the human |
| `... is rolling out another image` | wait for the rollout, then deploy. Do not pass `--during-rollout` without the human |
| `--forward-only: ...` | the node runs a commit that is not an ancestor of `HEAD`: a newer deploy won. In CI check `fetch-depth: 0` and `config :hotcode, commit:` |
| "nothing to deploy ... but not every node does" | another node lacks a patch; it is named. Wait for it to catch up and run again |
| `:locked`, `{:locked_out, ms}` | the kill switch or the failure lockout: report to the human, do not unlock it yourself |
| HTTP 401 with no detail | key not in `trusted_keys`, or the URL is not in the node's `public_urls` (a `k8s://`/`ssh://`/`cmd:` tunnel never is), or a load balancer sent the challenge and the request to two nodes |
| HTTP 423 | the node is locked (`Hotcode.lock/0`, or it locked itself): report to the human, do not unlock it yourself |

## Analyzer blocks (`{:blocked, findings}`)

| code | do |
|---|---|
| `:otp_mismatch` | rebuild with the node's OTP. The finding names both; `hotcode describe` shows the patch's |
| `:application_callback` | the patch changes a module with the `Application` behaviour: move that change to a normal release, or move the logic out of the Application module first (in a release) |
| `:nif`, `:on_load` (replacing) | NIF and `@on_load` changes go out as a release, or as a new module beside the old one |
| `:major_bump` | a dependency's major, `0.x` minor, downgrade or non-semver change: show the human the changelog; only they decide `--accept-major APP` |
| "the dependencies cannot ship whole" (build) | a new dependency, or only part of one is allowed: show the human the list; they choose a release, the missing prefix, `--keep-dep APP` or `--sync-deps` |
| `{:new_app, app, reason}`, `{:unsigned_new_apps, apps}` | an added application was refused or did not start; nothing changed. `:not_permitted` means the node's `sync_deps` or `allow_new_apps` (the human's decision); otherwise see Hotcode's troubleshooting guide |
| `:no_rollback_binary` | the node's beams on disk differ from what is loaded (a dev node deploying from its own `_build`): deploy from another build directory, or restart the node onto a known release |
| `:self_upgrade` | Hotcode itself changed: upgrade it with a normal release |
| `:unloadable` | usually an OTP mismatch |
| `:closure_in_state` (only with `block_on_closure_in_state: true`) | a process the deploy touches keeps a closure of a patched module (`path` says where). Change the code that stores it to `&Mod.fun/n` or `{M, F, A}` in a release, or restart those processes first; do not turn the option off to get through |
| `:struct_scan_limit` | a struct change would read more process states than `struct_scan: [max_processes: n]`. Propose `struct_scan: [only: [...]]` naming the modules whose processes can hold the struct, or ship the struct change with a release; raising the limit is the human's call |

Warnings to read and report, not to silence: `:elixir_mismatch`, `:build_env` (not
`MIX_ENV=prod`), `:removed_exports` (check job args, messages in flight and config MFAs for the
removed functions), `:protocol_impl_not_shipped`, `:supervisor`, `:dependency_bump`,
`:closure_in_state` (a closure of a patched module kept in a process state: it raises `:badfun`
after the next deploy of that module; fix the storing code before then), `:cross_node_contract`
(a function the patch removes or adds is called on other nodes: during a roll that call gets
`:undef`; plan three releases), `:closure_scan_sampled` (only part of the processes were read).

A signed `--force` overrides blocks. Only the human may add it, after reading why.

## Deploy-time failures

| reason | do |
|---|---|
| `{:lingering_old_code, %{mod => pids}}` | processes still run displaced code of `mod`. Find them (`Process.info(pid, :current_stacktrace)` on the node, read-only), usually a local loop or a long task. Fix the loop (`__MODULE__.loop`). For a task that ends by itself, retry with `--wait-for-old-code 2m` (or propose `config :hotcode, wait_for_old_code:`, or a `before_deploy/1` drain with `Hotcode.Drain`: `docs/guides/operations.md#draining-long-running-work`) |
| `{:migration_failed, info}` with `loaded: false` | the `upgrade/2` or `downgrade/2` chain failed on a copy: fix the step (`info.message` names module, function and step), add a test with the failing state shape |
| `{:migration_failed, info}` with `loaded: true` | a plain `code_change/3` failed after load and the deploy was undone; same fix |
| `{:cannot_roll_back, {:no_step, :downgrade, n}}` | add `downgrade(n, _)` |
| `{:unsupported_transition, old, new}` | the module became `Hotcode.Versioned` at `vsn: 2` or higher in a hot deploy: deploy it at `vsn: 1` first (state kept), then change the state in `vsn: 2` |
| `{:table_migration_failed, info}` | fix the table's step; check writers the deploy does not suspend |
| `{:suspend_failed, pid, _}` | a process did not answer `:sys.suspend` in time (blocked in a call, or two processes calling each other). Nothing changed. Retry at a quieter time; check that `carriers` does not list request-handling processes |
| `{:vetoed_by_hook, hook, reason}` | your `before_deploy/1` said no: report the reason, retry when it clears |
| `{:app_restart_refused, app, _}` | the signers or the operator did not allow the restart: that is the intended state; ship with a release |
| `{:crashed, %{code_restored: false}}`, or a `node_locked` event in the audit log | the node locked itself. Stop. Tell the human to follow the runbook (`docs/guides/operations.md#runbook`) |
| exit 5 on a roll | read `rolled_back` and `needs_attention`. A node under `needs_attention` may still finish: look at it (`hotcode status`) before any further action |

## After the deploy

| symptom | cause and fix |
|---|---|
| `KeyError` on a new field right after a deploy | that process kept the old shape: a plain map (use `Hotcode.Versioned`), a library process outside `allowed_prefixes` (add it to `carriers`), a hosted behaviour (add `hosts:`), or a Phoenix channel/LiveView assign (read with a default) |
| `:badfun` after the second deploy | a stored closure (`hazards.md#closure_kept`) |
| telemetry metrics stop | a telemetry handler attached with a closure was detached |
| a new connector/plugin is not found | a registry built from `Application.spec(app, :modules)` (`hazards.md#module_registry`) |
| a changed template still shows old assets | assets in `priv/static` are not shipped |
| a node runs old code after a restart | `store_dir` unset, not writable, or on an ephemeral disk (propose `store_fetch` or baking the patch into the next image: `docs/guides/operations.md#ephemeral-disks-and-immutable-images`); or the release moved past the patch (`no_longer_fits_this_release`) |
| "N modules not shipped" at build | dependency beams that differ only by build path (harmless), or your own namespace missing from `allowed_prefixes` (`MyAppWeb`): read the module names |
| "nothing to deploy" though code changed | built with another `MIX_ENV`, or every change is outside `allowed_prefixes` |
| callers crash for a few milliseconds during a swap | add a bounded retry for idempotent calls (`conversion-templates.md`) |

## Kubernetes and containers

* A pod stays not Ready: read the `/readyz` body. `not ready: settling` clears after
  `readiness: [settle_ms: ...]` (15 s by default). `not ready: behind` means convergence has not
  caught it up. Ask someone who may exec into the pod to run
  `bin/APP rpc 'IO.inspect(Hotcode.Cluster.Members.report().converge)'` and read `last_error`:
  `:no_stored_envelope` (give every pod a `store_dir`), `{:base_mismatch, _}` on a new image (it
  contains newer code and does not declare its `releases:`). If `Members.lineage().partial` lists
  the pod, it lacks an earlier patch and cannot catch up: the human deletes the pod, with its
  volume. Do not force readiness.
* `k8s://` exits 3 at once: the tunnel did not open. The message is kubectl's (wrong name or
  context, missing `pods/portforward`). Report it; do not give deployers `pods/exec`.
* `superseded` at boot is expected after a bake: the image contains those patches.
