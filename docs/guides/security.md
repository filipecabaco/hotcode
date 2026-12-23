# Security

Whoever can trigger a hot load can run any code on your production nodes. So a Hotcode node refuses
everything by default, holds no key that can authorize a deploy, and loads code only when enough
people it trusts have signed it. Where a request comes from on the network is never a reason to
accept it.

A node loads a patch only if it is signed by the required number of keys it trusts, and then once,
for one environment, and before it expires (15 minutes by default). The HTTP endpoint authenticates
every request, reads included, before it reads the body, and answers every authentication failure
with the same `401`. Stored patches are kept as signed envelopes and verified again at boot. Every
deploy is audited.

Three things are not protected: the Erlang distribution cookie (it already grants full access), a
compromised signer's machine, and a malicious patch that its signers approved.

## Threat model

| attacker | can they deploy? |
|---|---|
| anyone who can reach the deploy port | no. They get the same `401` for every failure, and cannot read even the module list |
| someone who steals the node's disk, memory or config | not through Hotcode, which keeps only public keys there. They may also find the Erlang cookie, which is out of scope (below) |
| a compromised node in the cluster | not through Hotcode: each node verifies the signed patch itself, whoever forwarded it. It does hold the Erlang cookie (below) |
| a network attacker who captures a request | no. A request is signed over a single-use challenge from the node |
| a hostile node an operator lists in a fleet push (`--targets`) | nothing the signers did not sign. It can pass the operator's signed requests (a deploy, a rollback, a status read) on to another node, which refuses them if it sets `public_urls` (see [The HTTP endpoint](#the-http-endpoint)) |
| someone who captures a *signed patch* | no. Sending it takes a trusted key or the cookie, and it is good only for its audience, until it expires, once per node, and on top of the exact code it was built against |
| one stolen signing key, with `threshold: 2` | no. It can read `/manifest` and `/status`, plan patches, and lock deploys out for five minutes at a time by sending bad envelopes |
| one stolen signing key, with `threshold: 1` | **yes**, within the module policy. Use `threshold: 2` for anything that matters |

Out of scope:

* **The Erlang distribution cookie.** Anyone holding it can `:erpc` anything on any node that
  accepts it, so no deploy check can stop them. Every node of a cluster holds it, so a compromised
  node can reach the others this way. Keep distribution off untrusted networks, use TLS
  distribution, and prefer the HTTP transport for deploys.
* **A compromised signer's machine.** Whoever controls it can use the key. Require a second signer,
  and keep keys off CI unless CI is meant to be a signer.
* **A malicious patch its signers approved.** A signature means "run exactly this". Read what you
  sign.
* **Write access to `store_dir`.** See [The store directory](#the-store-directory).

## What a signature binds

A deploy is a signed *statement* plus the patch it describes. The statement binds:

| field | prevents |
|---|---|
| `bundle_sha256` | swapping the patch under a valid signature |
| `audience` | replaying a staging patch against production |
| `issued_at`, `expires_at` (15 min apart by default) | using an old or intercepted envelope later. The signers choose the expiry (`--ttl-minutes`); the node sets no maximum |
| `seq`, which must equal `issued_at` and be above the last one accepted | replaying an old envelope, and a dishonest signer pushing the counter so high that later deploys are blocked |
| `base`: the MD5 of every module the patch touches | applying a patch built for a different release, or on code its signers never looked at |
| `force` | overriding the analyzer's blocks without the signers saying so |
| `restart_apps` | restarting an application in place without the signers saying so |
| `accept_major` | a major bump, a downgrade or a non-semver version of an application without the signers saying so |
| `add_apps` (only when the patch adds one) | a new application being loaded and started without the signers saying so. The node has to allow it too: `allow_new_apps` names it, or `sync_deps: :signed` |
| `remove_apps` (only when the patch removes one) | a dependency being stopped and unloaded without the signers saying so, by name and version. The node needs `sync_deps: :signed`, and keeps what is still used |
| `requires` | applying a release before the one it depends on |
| `auto_rollback` (optional) | an automatic cluster-wide undo its signers did not authorize ([below](#the-deadman-rollback-and-a-stolen-key)) |
| `rollout` (optional) | nodes spreading the release among themselves without the signers saying so, or outside the limits they set ([below](#the-rollout-policy-and-a-compromised-node)) |

The last accepted `seq` is kept in `store_dir`. Without a `store_dir`, a restart forgets it, and an
envelope that has not expired and still fits the node's code is accepted again.

The signed bytes are the statement exactly as written, prefixed with `hotcode-v1-deploy\n`. HTTP
requests use a different prefix (`hotcode-v2-req\n`), so a signature on one cannot be used for the
other.

## In practice

A node that trusts two people and needs both for every deploy and rollback:

```elixir
# config/runtime.exs
config :hotcode,
  trusted_keys: [
    %{name: "alice", public: "QwsIC7hunlG7..."},          # PUBLIC keys only
    %{name: "bob", public: "8mH2x0Zr1d9..."}              # a different name for each key
  ],
  threshold: 2,
  audience: "prod",
  allowed_prefixes: ["MyApp", "MyAppWeb", "Jason"],       # a patch may touch these, nothing else
  store_dir: "/var/lib/my_app/hotcode"
```

Signers are counted by name, so two keys with the same name count as one signer.

```
mix hotcode.build https://prod:4747 --out patch.hcp --key alice.key --accept-major jason
mix hotcode.sign patch.hcp --key alice.key       # prints what it authorizes, asks first
mix hotcode.sign patch.hcp --key bob.key         # bob sees the same list, refuses a mismatch
mix hotcode.push patch.hcp https://prod:4747 --key alice.key
```

`examples/pulse` runs with `threshold: 2`. Its v10 is pushed with one signature (refused,
`insufficient_signatures`), then with both but without the application restart it needs (refused),
then built again with `--restart-app` and accepted.

What bob sees before signing:

```
  type:        deploy
  audience:    prod
  version:     8f2c1d0
  issued:      2026-12-02 18:30:00.000Z
  expires:     2026-12-02 18:45:00.000Z
  ACCEPTS:     breaking version changes of jason
  app version: jason 2.0.0
  replaces:    Jason
  replaces:    MyApp.Billing
  built with:  OTP 28 / Elixir 1.19.4
  patch sha256: 5f0c...
  signatures:  1 so far
```

What a refusal looks like to the caller:

```elixir
Hotcode.Loader.deploy_binary(envelope_with_one_signature)
#=> {:error, {:insufficient_signatures, %{required: 2, valid: 1}}}

Hotcode.Loader.deploy_binary(envelope_for_staging)
#=> {:error, {:wrong_audience, "staging"}}

Hotcode.Loader.deploy_binary(envelope_touching_erlang_ssl)
#=> {:error, {:policy_denied, [:ssl]}}
```

## What the node checks, in order

1. The node is not locked (kill switch) and not in failure lockout.
2. At least `threshold` **distinct** trusted keys signed. One person signing twice counts once.
   Signatures are verified with the configured public key whose fingerprint they name. The sender
   supplies the list of signatures, so a list of more than 64 is refused before any of them is
   checked, and an envelope costs at most 64 Ed25519 verifications.
3. The statement is a deploy for this `audience`, inside its time window, with `seq` above the last
   accepted value.
4. The patch's SHA-256 equals the signed `bundle_sha256`.
5. The patch unpacks and its manifest matches its beams.
6. **Module policy**: every module touched must match `allowed_prefixes` and must not be a
   [core module](#the-module-policy-limits-the-blast-radius).
7. The `base` covers every touched module and equals what the node runs right now.

No atom is created and no untrusted term decoded before step 4. Archives are inflated in capped
steps, and the fields of a statement are type-checked once, so a malformed envelope cannot crash the
verifier.

**A plan needs one signature** whatever the threshold (`POST /plan`, `hotcode push --dry-run`), so
the second signer can see what the first one built. Analyzing a plan creates every atom its beams
name, and a VM never frees atoms, so one key could otherwise fill the atom table. Below the
threshold, the node first counts the atoms it does not have yet, without creating them. It refuses
the plan (`{:too_many_atoms, count, limit}`) if it would create more than 20 000, or if all such
plans since boot would create more than 100 000 (`config :hotcode, plan_new_atoms: [per_plan:,
per_boot:]`). The patch's own module names are not part of that count: unpacking creates them, at
most 4096 per plan.

### The module policy limits the blast radius

The policy is not isolation: code you are allowed to deploy can do anything your application can.
It keeps a stolen key from replacing `:crypto`, `:ssl`, `:code` or Hotcode's own checks. Keep
`allowed_prefixes` as narrow as your deploys need.

Two sets of modules are refused even if a prefix matches them: names starting with `Hotcode`, and
the modules of the loaded applications among `kernel`, `stdlib`, `elixir`, `compiler`, `crypto`,
`erts`, `sasl`, `public_key`, `ssl`, `inets`, `asn1`, `logger`, `mix` and `iex`. Any other
application, OTP's included (`ssh`, `mnesia`), is protected only by not being in
`allowed_prefixes`. `"*"` matches every name, so never use it.

### Protocol implementations

With `allowed_prefixes: ["MyApp"]`, `defimpl String.Chars, for: MyApp.Money` cannot be hot deployed,
for two reasons:

1. It compiles to `String.Chars.MyApp.Money`, which does not start with `MyApp`.
2. Releases consolidate protocols: `String.Chars` dispatches on a list of types fixed when it was
   built. Loading the implementation alone changes nothing, and `to_string/1` still raises
   `Protocol.UndefinedError`. `String.Chars` itself would have to be replaced, and it is part of
   Elixir.

The build leaves the implementation out and says so (`warning: ... is NOT shipped`, finding
`:protocol_impl_not_shipped`). A signed patch that carries one is refused with `{:policy_denied,
[String.Chars, String.Chars.MyApp.Money]}`. Ship such implementations with a release. Protocols
under your own prefix ship like any other module, and so do implementations of a dependency's
protocol when its prefix is allowed (`"Jason"` covers `Jason.Encoder.MyApp.Money`).

**Why there is no exception.** An exception would let a signed patch replace a standard-library
module, which is safe only if the replacement is the protocol the node already runs plus
implementations for allowed types. The node cannot take the patch's word for that, because a crafted
beam can claim any list of implementations. It would have to consolidate the protocol itself, which
needs the protocol's debug info, and `mix release` strips that by default. It would also mean
replacing a module that every process calls (`String.Chars` is behind each interpolation, `Inspect`
behind each crash report). A stolen key's code would then run in any process that formats a value of
an allowed type, the logger and Hotcode's own error handling included, and a mistake would break the
whole VM.

## Rollback is a deploy

Undoing code is as risky as installing it: an attacker could roll back a security fix. So a rollback
is a signed statement that names the version it undoes, with the same threshold, audience, expiry
and replay protection as a deploy.

## The deadman rollback and a stolen key

A release built with `--auto-rollback-after` carries `"auto_rollback"` in its signed statement. A
cluster in `convergence: [mode: :auto]` undoes that release by itself if a reachable node cannot
follow it in time ([Deadman rollback](clusters.md#deadman-rollback)). The signatures on the deploy
authorize that undo; there is no separate one. `mix hotcode.sign` shows the policy on an
`AUTO-ROLLBACK:` line.

With one stolen key and `threshold: 2`, an attacker cannot:

* add a policy to a release, or remove or change one: that is a different statement and breaks the
  signatures;
* trigger an undo: it depends on what the nodes see of the cluster, and no message can ask for it.
  `Hotcode.Loader.auto_rollback/2` undoes only the release on top of the stack, only if it carries a
  signed policy, and only on a node whose own configuration allows it.

What the policy gives the signers is one conditional undo of that release, carried out later without
a new signature. They could already deploy any code and sign its rollback; with the policy, the undo
happens when the conditions hold instead of when a person decides. If you do not want that, keep the
default mode (`:report`) or `:converge`: the node then refuses the undo (`:auto_rollback_disabled`).
In `mode: :spread` only a release that also has a rollout policy can be undone, when its spread
halts; for any other the node answers `:no_rollout_policy`.

**Inside the cluster** the coordinator calls the other nodes over distribution, so the cookie is the
trust boundary. Each node still checks its own stack and policy before undoing anything.

**Partitions: do nothing, and alert.** The deadman acts only with a strict majority of the known
nodes reachable (`expected_nodes` counts), every lagging node answering that it gave up, no
unreachable node last seen on the release, and the roll lock on every node involved. Two halves of a
partition therefore never undo each other.

## The rollout policy and a compromised node

A release built with `--rollout-*` flags carries `"rollout"` in its signed statement, and nodes in
`convergence: [mode: :spread]` pass it to each other ([Rolling out to a large
cluster](epidemic-rollout.md)). Each node decides from a table its peers fill with their version,
role and metadata. That table is not trusted for what a node loads.

This section is about a node that lies in that table or serves forged bytes. A node that uses its
Erlang cookie against the others can do anything, as everywhere else. A lying node can:

* make other nodes **try** to pull from it. Each verifies the bytes like any deploy (signatures,
  audience, expiry, replay counter, base, `requires`, module policy, analyzer) and also requires a
  rollout policy and the release it expected. Refusals are audited and count toward the failure
  lockout, and a refused pull counts as a failed node;
* **speed up** a release the signers approved, by claiming to be a spreader before the canaries
  passed. Pending nodes may then pull it early. It cannot change the signed policy;
* **stop** a spread, by claiming a halt or failures, or by reporting a different policy for the
  release (`{:policy_conflict, nodes}`). If the release carries `auto_rollback` this can lead to its
  undo, which still needs a majority, the roll lock, and each node's own check;
* **push** to a node that asked for a push. The node accepts only the release it would pull right
  now and verifies the bytes like any deploy. A refused push does not mark it `:failed`.

It cannot make a node load code the signers did not sign for that node, bypass another node's kill
switch or lockout, resume a halted release, or keep one halted after a valid resume.
`test/cluster_spread_test.exs` forges pulls and pushes signed by an unknown key or for another
audience, and unsigned pushes.

A node that runs the release takes the policy (promote, `fanout`, soak, halt threshold) from its own
verified copy. A pending node has only what its peers report, and halts if they disagree. So a
forged row can loosen the limits a pending node sees (`max_unavailable_pct`, group order) only until
an honest node runs the release.

**A signed resume** needs the threshold of signatures, and lets a halted release go on. It is refused
once the undo has run (`:undone`). It lets a node that rolled the release back after its own failed
health check accept that same statement once more. The replay counter is not lowered, and no other
statement becomes acceptable. A restart clears the permission.

**A signed promote** (`--require-promote`, `mix hotcode.promote`) needs the threshold of signatures,
names the release by version and statement `seq`, and expires like a deploy. The signers of a
release see its rollout policy on the `ROLLOUT:` lines of `mix hotcode.sign`. As with
`auto_rollback`, one stolen key below the threshold cannot add or change it.

## Signing is informed consent

Requiring two signers is pointless if the second signs without looking.

* `mix hotcode.sign` prints what the signature authorizes and asks first: type, audience, version,
  issue and expiry time, safety overrides, application restarts, accepted version changes, required
  releases, rollback and rollout policies, the version of every application whose modules change,
  and every module replaced or removed.
* `Hotcode.Envelope.sign/2` refuses to sign unless the statement describes the code in the envelope.
  Otherwise a malicious first signer could show the second one patch and swap in another.

`--yes` skips the question for automation. It still refuses an inconsistent envelope.

## The HTTP endpoint

Every request, including `GET /manifest`, is authenticated before the server reads its body:

1. The client asks `GET /challenge`, the only unauthenticated route. The reply is a token made of
   random bytes, an expiry (30 s) and an HMAC under a secret generated at boot. The node stores
   nothing for it, so flooding the route cannot exhaust memory or push out an operator's challenge.
2. The client signs the method, the path with its query, the body's length and SHA-256, the
   challenge, and the **authority** it sent the request to (`host:port` as in its URL).
3. The server checks that the key is trusted, the challenge is live, the authority is its own (when
   `public_urls` is set) and the signature covers the claimed length and hash. It then uses up the
   challenge and reads the body, which must match.

So a caller without a trusted key never makes the node buffer anything, a captured request cannot be
replayed, a challenge is worthless on another node, and the client's clock does not matter.

**Relayed requests.** The client cannot tell which node issued a challenge. A hostile fleet target
could fetch one from another node, hand it to the operator's client as its own, and forward the
signed request there. Set `public_urls` on every node to the URLs operators and CI use to reach it:

```elixir
config :hotcode, public_urls: ["https://node-a.internal:4747", "https://10.0.0.5:4747"]
```

A node with `public_urls` answers `401` to a request signed for any other address. A node without it
accepts any address, so a hostile target can read that node's `/manifest` and `/status` and forward
the operator's deploy or rollback to it. It still cannot deploy anything the signers did not sign.

**TLS.** The server refuses to start on plain HTTP off loopback unless `insecure_http: true`. The
client only prints a warning for a plain `http://` target off loopback. For `https://` it always
verifies the certificate (for a private CA: `--cacert ca.pem`, `HOTCODE_CACERT`, or `cacertfile:` in
`Hotcode.Client.new/2`).

The client never follows a redirect, so a target cannot send the signed headers or the patch
elsewhere. On OTP 27 and later it reads at most 8 MB of an answer (64 MB for `/manifest`). On OTP
26, or when the answer ends by closing the connection, only the request's timeout bounds it.

A locked node answers `423` to an authenticated request, and the usual `401` to anyone else.

**Proxies.** A tunnel or reverse proxy can read a request but cannot alter or replay it. List the
URL operators use (the proxy's) in `public_urls`: the node checks the address the client signed, and
ignores the `Host` header. If TLS ends at the proxy (a Cloudflare tunnel, a load balancer), its
operator can read the patch. Keep the hop from proxy to node on loopback or on TLS. Setups:
[Reaching the node](getting-started.md#reaching-the-node).

## Brakes

* **Kill switch.** `Hotcode.lock/0` refuses every deploy and rollback that arrives from outside
  until `Hotcode.unlock/0`. It is held in memory; `config :hotcode, locked: true` starts the node
  locked.
* **Failure lockout.** Five rejected *envelopes* in a minute lock deploys, plans, promotes and
  resumes for five minutes. A signed rollback still works. Only key or cookie holders can trigger
  it, because anonymous requests never get that far. What counts is a failed verification of a
  deploy, plan, preflight, rollback, promote or resume (signatures, audience, expiry, replay, hash,
  archive, beams, module policy, too many atoms). Operational refusals (a base that moved,
  `requires`, a hook's veto, lingering old code) do not count.
* **Self-lock.** If an undo cannot be completed or a crash cannot be recovered from, the node locks
  itself until an operator has inspected it.

## Audit

Every deploy and rollback, accepted or refused, and every signed promote and resume goes to `Logger`
(at `:notice`), to telemetry (`[:hotcode, :audit]`), and, when `store_dir` is set, to an append-only
JSON-lines `audit.log` there. Unauthenticated requests (a `401`) go to telemetry and to `Logger` at
`:debug` only, so nobody can flood the file. Alert on `rejected`, `lockout`, `node_locked`,
`deploy_crashed`, `persist_failed` and `app_restore_degraded`.

## The store directory

Persisted patches are *untrusted input*:

* only the raw signed envelope is stored. What loads, what it replaces and in which order come from
  the verified statement;
* at boot each envelope is verified again (signatures, audience, hash, module policy) and must fit
  the code the node has. Its expiry is **not** checked, since a stored patch is old by design.
  Sequence numbers must increase from file to file;
* files are never decoded as Erlang terms in production;
* rolled-back patches go into a `revoked` set, so they do not return at the next boot;
* the replay counter and the revoked set are written atomically.

Someone who can write there cannot run code the signers did not sign. They **can**:

* delete patches, so the node boots the release's own code;
* delete `seq`, which after a restart lets an envelope that has not expired be deployed again;
* add an old signed envelope, or delete `revoked` and put back a patch that was rolled back. If it
  still fits the node's code it loads at the next boot, however old it is.

Protect the directory: owned by the service user, mode `0700`. The same applies to whoever controls
the list [`store_fetch`](operations.md#ephemeral-disks-and-immutable-images) returns.

**Pulled envelopes are verified like any other.** With `convergence: [mode: :converge]`, a node that
is behind reads the envelopes it lacks from a peer's store and deploys them through its own
`Hotcode.Loader.deploy_binary/2`, against its own keys and configuration. A peer can at most offer
bytes the node refuses.

**Catching up is not held to the expiry.** The expiry stops someone who gets hold of a signed patch
that was never deployed, or no longer is, from deploying it later. A node that catches up takes a
patch the cluster runs now, which was accepted within its deadline, as a restart takes it from
`store_dir`. So the check is waived for one case only: a pull by the node itself, from a connected
peer whose loader names that exact statement (version and `seq`) among its live patches. Signatures,
threshold, audience, hash, policy, base code and the replay counter are checked as always, and
nothing sent to the HTTP endpoint can ask for the exception. The peer's word is what an attacker
would have to forge, and whoever can do that holds the distribution cookie, which already runs code
on every node. Set `convergence: [expired: :refuse]` to hold every pull to the signers' deadline.

## Key management

* One key per person, generated on their own machine. Never share a private key or put one on a
  server.
* Prefer an encrypted disk or a hardware-backed store for the key file. `gen_key` creates it with
  mode `0600` and never overwrites it.
* To rotate or revoke a key, change `trusted_keys` and restart (or use `Application.put_env/3` on
  the running node: keys are read on every verification). A removed key stops counting at once. At
  the next boot, a stored patch that no longer has enough signatures is discarded **along with every
  later one**, and the node runs the release's own code for them. Ship a normal release first if
  that matters.
* Use `threshold: 2` for production, and give the two keys to people who do not share a machine.

## Deployment checklist

- [ ] `trusted_keys`, `audience` and a narrow `allowed_prefixes` set
- [ ] `threshold: 2` in production
- [ ] the HTTP endpoint behind TLS (or on loopback behind your own proxy), never plain HTTP
- [ ] `public_urls` set on every node to the URLs operators and CI use to reach it
- [ ] `store_dir` set, owned by the service user, mode `0700`, on durable storage
- [ ] the distribution cookie secret, distribution not exposed, ideally TLS distribution
- [ ] on Kubernetes, deployers have neither `pods/exec` nor patch on the workload
- [ ] alerting on audit events `rejected`, `lockout`, `node_locked`, `deploy_crashed`
- [ ] `allow_app_restart` **empty** unless you have tested in-place restarts against your
      real application tree
- [ ] `allow_new_apps` lists only applications you intend to add; an added application is new code
      running its own processes, so review it like any dependency
- [ ] `sync_deps: :signed` only if a signature is enough for you to add any library: a stolen signing
      key could then load new modules outside `allowed_prefixes`, though not replace existing ones
- [ ] `unsafe_allow_unsigned` **not** set (the node logs an error at boot if it is)
- [ ] a documented procedure for revoking a key and for the [runbook](operations.md#runbook)

## Reporting a vulnerability

See the [security policy](../../SECURITY.md).
