# Getting started

This guide takes an application to a first hot deploy, then to a two-person rule. It assumes Elixir
1.17 or later, and that you ship with `mix release` (or run `mix run` in development).

To watch it work first, run the three-node demo, `elixir examples/pulse/demo.exs` (about 4 minutes,
longer the first time; see the [examples](../../examples/README.md)). To follow one change from
code to rollback, read [A change, step by step](walkthrough.md).

## How the pieces fit

```
                 private key (yours, never on a server)
                       │ signs
   your machine ───▶ patch (only the beams that changed) ───▶ the node
   mix hotcode.*                                            holds PUBLIC keys only,
                                                            verifies, then loads
```

Signers hold private keys and decide what runs. The node holds public keys and a policy
(`allowed_prefixes`, `audience`): it can accept or refuse a signed patch, but cannot create one.

## 1. Add the dependency

Add Hotcode to your deps:

```elixir
# mix.exs
defp deps do
  [
    {:hotcode, "~> 0.1.0"},
    # only needed if you want the HTTP deploy endpoint
    {:plug, "~> 1.20"},
    {:bandit, "~> 1.12"}
  ]
end
```

On Elixir 1.17, also add `{:jason, "~> 1.4"}`: the built-in `JSON` module arrived in 1.18. Without
`:plug` and `:bandit` you can still deploy over Erlang distribution (see [Transports](#transports)),
but HTTP is the recommended transport. To try unreleased code, use
`{:hotcode, github: "filipecabaco/hotcode"}`.

### With Igniter

[Igniter](https://hex.pm/packages/igniter) can add the dependency and the node's `audience`,
`allowed_prefixes`, `store_dir` and `threshold` to `config/runtime.exs`:

```
mix archive.install hex igniter_new     # once, if you do not have it
mix igniter.install hotcode --audience prod
```

`allowed_prefixes` gets your module prefix, `MyAppWeb` for a Phoenix application, and every other
top-level namespace defined under `lib/`. The installer prints the list: check it. It also adds Credo
and the [Hotcode rules](static-analysis.md) (`--no-credo` to skip).

You still have to add `plug` and `bandit`, make a key (step 2), and add `trusted_keys` and `server` to
the configuration (step 3).

## 2. Create a signing key

Every person who may deploy makes their own key, on their own machine:

```
$ mix hotcode.gen_key alice
wrote alice.key (private, keep it secret) and alice.pub
fingerprint: 4a7cd66871f7376c

config :hotcode, trusted_keys: [%{name: "alice", public: "QwsIC7hunlG7OYwKtkI7..."}]
```

`alice.key` is created with mode `0600` and the task refuses to overwrite an existing key, or an
existing `alice.pub` unless you pass `--force`.
**Keep it off servers.** The line starting with `config` contains only the public half, and
goes on the node.

## 3. Configure the node

```elixir
# config/runtime.exs
config :hotcode,
  trusted_keys: [%{name: "alice", public: "QwsIC7hunlG7OYwKtkI7..."}],
  audience: "prod",
  # every top-level namespace you ship: a Phoenix app needs both, "MyApp" does not match "MyAppWeb"
  allowed_prefixes: ["MyApp", "MyAppWeb"],
  store_dir: "/var/lib/my_app/hotcode",
  # the server listens on loopback unless you give it an address, and plain HTTP is refused off
  # loopback: bind the interface the deploy tool reaches, with a certificate
  server: [
    port: 4747,
    ip: {0, 0, 0, 0},
    tls: [certfile: "/etc/ssl/app.pem", keyfile: "/etc/ssl/app.key"]
  ]
```

| key | what it does |
|---|---|
| `trusted_keys` | the public keys that may sign. **Required.** |
| `audience` | the environment's name; every signed patch must carry it, so production refuses a patch signed for staging. **Required.** |
| `allowed_prefixes` | which modules a patch may touch. `"MyApp"` matches `MyApp` and `MyApp.*`, not `MyAppWeb`: list every top-level namespace you ship (`MyAppWeb` for Phoenix controllers, LiveViews and channels). A changed module that no prefix matches is left out of the patch (*not shipped*). OTP, the Elixir standard library and Hotcode are always refused. **Required.** |
| `store_dir` | where applied patches, the replay counter and the audit log live. Without it a restart loses patches. Recommended. |
| `server` | the HTTP endpoint. Plain HTTP is refused off loopback, so use `tls:` for anything reachable. |
| `public_urls` | the URLs you use to reach this node, for example `["https://host:4747"]`. The node then refuses a request signed for another address, so nobody can relay one to it. Recommended ([Security](security.md#the-http-endpoint)). |

Until the three required keys are set, every deploy is refused.

The full list is in the [Operations guide](operations.md#configuration-reference).

## 4. Ship one normal release

Hotcode upgrades a node that is already running, so ship the first version the way you ship today.

## 5. Deploy a change

Change some code, then, from the project directory, built with **the same Elixir and OTP
as the running release** (normally `MIX_ENV=prod`):

```
$ mix hotcode.deploy https://host:4747 --key alice.key --dry-run
patch 8f2c1d0: 2 changed, 0 new, 0 removed (8185 bytes)
  ~ Elixir.MyApp.Session
  ~ Elixir.MyApp.Session.State
1 process(es) will be suspended and migrated
```

`--dry-run` asks the node what it would do, including anything risky (see
[Troubleshooting](troubleshooting.md) for what the findings mean), and changes nothing.
Remove it to deploy:

```
$ mix hotcode.deploy https://host:4747 --key alice.key
patch 8f2c1d0: 2 changed, 0 new, 0 removed (8185 bytes)
  ~ Elixir.MyApp.Session
  ~ Elixir.MyApp.Session.State
1 process(es) will be suspended and migrated
deployed: ...  "migrated" => 1, "ms" => 8, "ok" => true
```

What the deploy did:

1. the task compiled your project and asked the node what it runs;
2. it built the smallest patch (only beams whose code differs) and signed it;
3. the node verified the signature, audience, expiry, replay counter, the code the patch
   was built against and the module policy;
4. it suspended the processes of changed modules, loaded the new code atomically, migrated
   their state and resumed them, leaving open connections alone;
5. it saved the patch in `store_dir`, so a restart re-applies it, and wrote an audit entry.

To undo it, with the same authority a deploy needs:

```
$ mix hotcode.rollback https://host:4747 --key alice.key
```

## 6. Require two people

Set `threshold: 2` in the node config and add the second key to `trusted_keys`. Then each person
reviews and signs:

```
alice$ mix hotcode.build https://host:4747 --key alice.key --out patch.hcp
alice$ mix hotcode.sign  patch.hcp --key alice.key
        # hand patch.hcp to bob however you like: it is a file
bob$   mix hotcode.sign  patch.hcp --key bob.key      # shows what he is signing, asks first
bob$   mix hotcode.push  patch.hcp https://host:4747 --key bob.key
```

`mix hotcode.sign` prints the audience, version, expiry, whether it overrides safety
checks, which applications it may restart and every module it replaces or removes, then
asks. It refuses to sign an envelope whose statement does not match the code inside it, so a first
signer cannot trick a second one. The patch expires after 15 minutes
(`--ttl-minutes` on `build`), so review it promptly.

## Transports

| target | how | notes |
|---|---|---|
| `https://host:4747` | signed HTTP requests | **Recommended.** Needs `--key` (to sign requests) |
| `my_app@10.0.0.5` | Erlang distribution | Needs `--cookie`. The cookie is full trust: anyone with it can already run anything on the node, so only use this inside a network you control |

Either way, whether code is *accepted* is decided by the signatures inside the patch, never
by the transport.

The HTTP endpoint starts when the `Bandit` module can be loaded and trust is configured.
Hotcode does not start `:bandit` or `:plug` itself: keep them ordinary dependencies of your
application (a release that lists `bandit: :load` loads the module without starting its
application).

### Reaching the node

The server listens on loopback (`127.0.0.1`) unless `server: [ip: ...]` says otherwise, and
serves plain HTTP only on a loopback address (`127.x.x.x` or `::1`). Anything else needs `tls:`.
Ways to reach it from the machine that deploys:

* **SSH tunnel.** Keep the default loopback listener, no certificate needed:
  `ssh -N -L 4747:127.0.0.1:4747 deploy@host`, then deploy to `http://127.0.0.1:4747`.
* **`fly proxy`.** `fly proxy 4747:4747 -a my-app` forwards a local port to one Machine's
  private address (`--select` picks which Machine), so the server must listen there
  (`ip: {0, 0, 0, 0, 0, 0, 0, 0}` on Fly's IPv6 network) and, being off loopback, needs `tls:`.
  The client checks the certificate's name: issue it for `localhost`, deploy to
  `https://localhost:4747` and trust it with `--cacert`. One proxy per Machine.
* **A tunnel sidecar** (Cloudflare Tunnel, Tailscale Funnel, ngrok) running on the same host:
  point it at `http://127.0.0.1:4747`, so the node keeps a loopback listener and TLS ends at
  the tunnel; deploy to the tunnel's `https://` hostname. Put the hostname behind the tunnel's
  access control as well if it offers one that a command-line client can pass (Cloudflare
  Access service tokens need headers the `hotcode` client does not send: use an IP allow-list,
  or Tailscale, instead).
* **A reverse proxy** (nginx, Caddy, a load balancer). On the same host, forward to
  `http://127.0.0.1:4747`; on another host, forward HTTPS to the node's TLS listener (plain HTTP
  to a non-loopback address is refused unless `insecure_http: true`). Forward the path unchanged
  (the client signs `/deploy`, `/plan`, ...; a path prefix on the proxy must be stripped before
  the node sees it), pass the `x-hotcode-*` headers through, allow request bodies up to 64 MB,
  and route to one node: each node issues its own challenge, so a load balancer that sends the
  challenge and the signed request to two different nodes gets a `401`. Deploy to each node by
  its own address.
* **Tailscale or a VPN**: bind the tailnet address with `tls:`. See
  [Deploying from CI](ci.md#tailscale).

**IPv6.** The server listens on an IPv6 address given as an 8-tuple (`{0, 0, 0, 0, 0, 0, 0, 1}`,
`{0, 0, 0, 0, 0, 0, 0, 0}`), without an `:inet6` option. The `hotcode` client and `mix hotcode.*` tasks try IPv6 first, then IPv4 (their own `:httpc`
profile with `ipfamily: :inet6fb4`), so an IPv6 literal such as `http://[::1]:4747`, or a name
that resolves only to IPv6, works as well as an IPv4 address.

## Releases and development nodes

* **Release (`mix release`).** Loads all modules at boot. Build deploys in the same
  environment as the release (same OTP and Elixir; ideally the same path, see
  [Troubleshooting](troubleshooting.md#modules-outside-your-prefix-are-not-shipped)).
* **Development (`mix run`).** Modules load lazily. Hotcode handles this (it reports the
  on-disk hash of modules that are not yet loaded), but you must deploy from a *different*
  build directory than the node runs from. If you deploy from the node's own `_build`, the
  code on disk no longer matches what is loaded, and the deploy is refused because rollback
  could not be guaranteed. The `examples/pulse` project shows the right layout.

## Where next

* [How it works](how-it-works.md): what happens inside a deploy, and when a step fails.
* [State migration](state-migration.md): structs, `Hotcode.Versioned`, `code_change/3`.
* [Testing your hot deploys](testing.md): deploy the next version under your processes in a
  test, before a node sees it.
* [Security](security.md): the threat model and a deployment checklist.
* [Operations](operations.md): configuration, audit log, kill switch, clusters.
