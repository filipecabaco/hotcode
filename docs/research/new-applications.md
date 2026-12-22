# Adding applications without a restart

Implemented (`--add-app`, `Hotcode.NewApps`): see
[Adding an application](../guides/operations.md#adding-an-application). This note keeps what was
measured and what is still open.

## Measured (Elixir 1.20.5, plain `elixir` script)

| question | result |
|---|---|
| `:application.load/1` with a spec term, modules loaded from binaries, no directory on the code path | works |
| `Application.ensure_all_started/1` then starts its supervision tree | works, `.app` env is visible |
| `Application.spec/2`, `Application.get_application/1` | work |
| `:code.priv_dir/1`, `Application.app_dir/1` | fail (`:bad_name`, unknown application) |
| stop, `Application.unload/1`, purge | works, nothing left |
| start it from inside another application's `start/2` | works |
| the same when it depends on that booting application | **hangs** |

Checked on a real release with `examples/k8s` v13 (three pods): the app is added and started
without a restart, a replaced pod adds it during boot replay, a rollback removes it, and an image
baked afterwards boots it normally.

## Open

* **Configuration.** Only `.app` defaults apply. A node hook that sets the env before the start,
  or env values in the signed statement (they travel in the envelope, so no secrets).
* **`priv/`** cannot be found, which rules out NIFs, bundled data and most drivers. Shipping it
  means writing files to the node's disk: a different security surface. Refused.
