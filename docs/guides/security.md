# Security

Hot loading hands whoever can trigger it **arbitrary code execution** on production. That
is not a flaw of this library; it is what hot loading is. So security is not a feature added
to Hotcode, it is the shape of it: the node is default-deny, holds no secret, and every
decision about running code is made by signatures from people, not by network position.

The question this guide answers is: *who can make a node load code, and what stops everyone
else?*

## Threat model

**What an attacker may be:**

| attacker | can they deploy? |
|---|---|
| anyone who can reach the deploy port | no. They get an identical `401` for every failure and learn nothing, not even the module list |
| someone who steals the node's disk, memory or config | no. It holds only public keys |
| a compromised node in the cluster | no. Each node verifies the signed patch itself and never trusts the one that forwarded it |
| a network attacker who captures a request | no. Requests are signed over a challenge only that node issued, single-use |
| someone who captures a *signed patch* | not without the audience, inside 15 minutes, once, and only on top of the exact code it was built against |
| one stolen signing key, with `threshold: 2` | no. A second distinct key is required |
| one stolen signing key, with `threshold: 1` | **yes**, within the module policy. This is why you should use `threshold: 2` for anything that matters |

**What is out of scope**, and why:

* **The Erlang distribution cookie.** Anyone holding it can already `:erpc` anything on the
  node. No deploy check can matter to them. Keep distribution off untrusted networks, use TLS
  distribution, and prefer the HTTP transport for deploys.
* **A compromised signer's machine.** If the signer's key can be used, it can be used. Use a
  second signer, and keep keys off CI unless CI is the deliberate signer.
* **A malicious patch its signers approved.** A signature means "run exactly this". Read what
  you sign.
* **Write access to `store_dir`.** See [below](#the-store-directory).

## What a signature binds

A deploy is a signed *statement* plus the patch it describes. The statement binds:

| field | defeats |
|---|---|
| `bundle_sha256` | swapping the patch under a valid signature |
| `audience` | replaying a staging patch against production |
| `issued_at`, `expires_at` (15 min by default) | using an old or intercepted envelope later |
| `seq`, which must equal `issued_at`, strictly increasing and persisted | replay of an old envelope, and a dishonest signer pushing the counter sky-high to block all later deploys |
| `base`: the MD5 of every module the patch replaces, which must cover *all* of them | applying a patch built for a different release, or on code its signers never looked at |
| `force` | overriding the analyzer's safety blocks without the signers saying so |
| `restart_apps` | restarting an application in place without the signers saying so |
| `accept_major` | a semver-major bump, a downgrade or a non-semver version of an application (usually a dependency) without the signers saying so |

The signed bytes are the statement exactly as written, prefixed with `hotcode-v1-deploy\n`.
HTTP requests use a different prefix (`hotcode-v1-req\n`), so a signature can never be reused
across the two.

## In practice

A node that trusts two people and needs both for every deploy and rollback:

```elixir
# config/runtime.exs
config :hotcode,
  trusted_keys: [
    %{name: "alice", public: "QwsIC7hunlG7..."},          # PUBLIC keys only
    %{name: "bob", public: "8mH2x0Zr1d9..."}
  ],
  threshold: 2,
  audience: "prod",
  allowed_prefixes: ["MyApp", "Jason"],                   # a patch may touch these, nothing else
  store_dir: "/var/lib/my_app/hotcode"
```

```
mix hotcode.build https://prod:4747 --out patch.hcp --key alice.key
mix hotcode.sign patch.hcp --key alice.key       # prints what it authorizes, asks first
mix hotcode.sign patch.hcp --key bob.key         # bob sees the same list, refuses a mismatch
mix hotcode.push patch.hcp https://prod:4747 --key alice.key
```

What bob sees before signing (and what a forged envelope cannot hide):

```
  type:        deploy
  audience:    prod
  version:     8f2c1d0
  expires:     2026-12-02 18:45:00Z
  app version: jason 1.4.4
  ACCEPTS:     breaking version changes of jason       <- only if alice passed --accept-major jason
  replaces:    MyApp.Billing
  signatures:  1 so far
```

What each refusal looks like to the caller:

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
2. At least `threshold` **distinct** trusted keys signed. One person signing twice counts
   once; a key whose fingerprint merely collides is useless, because verification uses the
   trusted public key looked up by fingerprint.
3. The statement is a deploy for this `audience`, inside its time window, with `seq`
   strictly above the last accepted value.
4. The patch's SHA-256 equals the signed `bundle_sha256`.
5. The patch unpacks and its manifest matches its beams.
6. **Module policy**: every module touched must match `allowed_prefixes`, and none may be
   part of Hotcode, Erlang/OTP or the Elixir standard library.
7. The `base` covers every touched module and equals what the node runs right now.

Nothing allocates atoms or decodes untrusted terms before step 4, archives are inflated in
capped steps before anything else, and every field of a signed statement is type-checked
once, so a malformed envelope cannot crash the verifier.

### The module policy is blast-radius control, not isolation

Code you are allowed to deploy can still do anything your application can. What the policy
prevents is a stolen key being used to replace `:crypto`, `:ssl`, `:code`, or Hotcode's own
checks. Keep `allowed_prefixes` as narrow as your deploys need.

## Rollback is a deploy

Undoing code is as powerful as installing it (an attacker would happily roll back a security
fix), so a rollback is a signed statement that names the version it undoes and needs the same
threshold, audience, expiry and replay protection as a deploy.

## Signing is informed consent

The weak point of any multi-party signing scheme is the second signer who signs without
looking. Hotcode defends it in two places:

* `mix hotcode.sign` prints what the signature authorizes (type, audience, version, issue and
  expiry time, whether it overrides safety checks, applications that may be restarted, breaking
  version changes accepted, the version of every application whose modules change, every
  module replaced or removed) and asks first.
* `Hotcode.Envelope.sign/2` **refuses** to sign unless the statement really describes the
  code in the envelope. Otherwise a malicious first signer could hand the second an envelope
  whose statement is for different code than the one inspected, then swap the evil patch
  back in.

`--yes` skips the question for automation. It still refuses an inconsistent envelope.

## The HTTP endpoint

Every request, including `GET /manifest`, is authenticated before the server reads a byte of
its body:

1. The client asks `GET /challenge` (the only unauthenticated route). The reply is a
   stateless token: random bytes, an expiry and an HMAC under a secret generated at node
   boot. Issuing one stores nothing, so flooding it can neither exhaust memory nor evict an
   operator's challenge.
2. The client signs `method`, `path`, the body's **length and SHA-256** and the challenge
   with its private key.
3. The server checks a trusted key, a live challenge and the signature **using the claimed
   length and hash**, consumes the challenge, and only then reads the body, which must match
   what was signed.

Consequences: without a trusted key nothing is ever buffered; a captured request cannot be
replayed and cannot be aimed at another node (its secret differs); no clocks are involved;
and every failure produces an identical `401`.

Plain HTTP is refused off loopback. The client always verifies TLS certificates (pin a
private CA with `cacertfile:`).

## Brakes

* **Kill switch.** `Hotcode.lock/0` refuses every deploy until `Hotcode.unlock/0`
  (`config :hotcode, locked: true` starts locked). It is held in memory.
* **Failure lockout.** Five rejected *envelopes* in a minute lock deploys for five minutes.
  Rejections that reach this point already carry a valid request signature (or came over
  distribution), so only key or cookie holders can trigger it; anonymous traffic never counts, so strangers cannot lock operators
  out. A signed rollback still works during a lockout.
* **Self-lock.** If an undo cannot be completed or a crash cannot be recovered from, the
  node locks itself until an operator has inspected it.

## Audit

Every attempt, accepted or refused, goes to three places: `Logger` (at `:notice`), telemetry
(`[:hotcode, :audit]`) and an append-only JSON-lines `audit.log` in `store_dir`. Unauthenticated
request noise goes to Logger and telemetry only, so anyone can flood the file. Alert on
`rejected`, `lockout`, `node_locked`, `deploy_crashed`, `persist_failed` and
`app_restore_degraded`.

## The store directory

Persisted patches are *untrusted input*:

* only the raw signed envelope is stored; what loads, what it replaces and in which order are
  derived from the verified statement, never from other fields in the file;
* each envelope is re-verified against the trusted keys at boot, with sequence numbers
  required to strictly increase across files;
* files are never decoded as Erlang terms in production;
* rolled-back patches are recorded in a revoked set, so one cannot return at the next boot;
* the replay counter and revoked set are written atomically.

Someone who can write to the directory therefore cannot run code or choose what runs. They
**can** delete patches (the node boots the release's own code) and delete the `seq` or
`revoked` files (reopening the replay window for a still-valid envelope). Protect the
directory: owned by the service user, mode `0700`.

## Key management

* One key per person, generated on their own machine. Never share a private key; never put
  one on a server.
* Prefer an encrypted disk or a hardware-backed store for the key file. `gen_key` creates it
  with mode `0600` and never overwrites.
* **Rotation and revocation** are config changes: replace the entry in `trusted_keys` and
  restart (or `Application.put_env/3` at runtime; keys are read on every verification). A key
  removed from `trusted_keys` stops counting immediately, including for stored patches at the
  next boot.
* Use `threshold: 2` for production, and give the two keys to people who do not share a
  machine.

## Deployment checklist

- [ ] `trusted_keys`, `audience` and a narrow `allowed_prefixes` set
- [ ] `threshold: 2` in production
- [ ] the HTTP endpoint behind TLS (or loopback behind your own proxy), not plain HTTP
- [ ] `store_dir` set, owned by the service user, mode `0700`, on durable storage
- [ ] the distribution cookie secret, distribution not exposed, ideally TLS distribution
- [ ] alerting on audit events `rejected`, `lockout`, `node_locked`, `deploy_crashed`
- [ ] `allow_app_restart` **empty** unless you have tested in-place restarts against your
      real application tree
- [ ] `unsafe_allow_unsigned` **not** set (the node logs an error at boot if it is)
- [ ] a documented procedure for revoking a key and for the [runbook](operations.md#runbook)

## Reporting a vulnerability

See the [security policy](../../SECURITY.md).
