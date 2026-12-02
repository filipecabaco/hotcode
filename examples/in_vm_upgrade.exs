#!/usr/bin/env elixir
#
# Upgrade a running GenServer in place, end to end, in one VM.
#
#   elixir examples/in_vm_upgrade.exs
#
# What it shows (every step is the real library, the same code `mix hotcode.deploy` runs):
#
#   1. a node trusting one signing key (default-deny: nothing else may deploy)
#   2. a "release" running Cart v1, with a live process and some state
#   3. building the smallest patch against what the node runs (Hotcode.Patch)
#   4. signing it and deploying it (Hotcode.Envelope + Hotcode.Loader)
#   5. the SAME process now runs v2 code, and its state changed MEANING
#      (items became {name, cents}), migrated by Hotcode.Versioned
#   6. a signed rollback that migrates the state back
#   7. a jump straight to v3: the migration chain v1 -> v2 -> v3 runs
#   8. an unsigned patch and a patch signed by a stranger are refused

Mix.install([{:hotcode, path: Path.expand("..", __DIR__)}])
Logger.configure(level: :warning)

defmodule Example do
  # --- the three versions of the application code ----------------------------------

  @v1 """
  defmodule Cart do
    use Hotcode.Versioned, vsn: 1

    def start_link(_), do: GenServer.start_link(__MODULE__, nil)
    def add(pid, item), do: GenServer.call(pid, {:add, item})
    def show(pid), do: GenServer.call(pid, :show)

    @impl true
    def init(_), do: {:ok, %{items: []}}

    @impl true
    def handle_call({:add, item}, _from, s), do: {:reply, :ok, %{s | items: [item | s.items]}}
    def handle_call(:show, _from, s), do: {:reply, {:v1, s.items}, s}
  end
  """

  # v2 changes what an item IS: a name becomes {name, price_in_cents}.
  # That is a change of meaning, which no tool can guess: migrate/2 says what to do.
  @v2 """
  defmodule Cart do
    use Hotcode.Versioned, vsn: 2

    def start_link(_), do: GenServer.start_link(__MODULE__, nil)
    def add(pid, item), do: GenServer.call(pid, {:add, item})
    def show(pid), do: GenServer.call(pid, :show)

    @impl true
    def init(_), do: {:ok, %{items: [], total: 0}}

    @impl true
    def migrate(1, s), do: %{items: Enum.map(s.items, &{&1, 0}), total: 0}

    @impl true
    def downgrade(2, s), do: %{items: Enum.map(s.items, &elem(&1, 0))}

    @impl true
    def handle_call({:add, name}, _from, s),
      do: {:reply, :ok, %{s | items: [{name, 100} | s.items], total: s.total + 100}}

    def handle_call(:show, _from, s), do: {:reply, {:v2, s.items, s.total}, s}
  end
  """

  # v3 adds a currency. Deploying v1 -> v3 runs migrate(1) THEN migrate(2).
  @v3 """
  defmodule Cart do
    use Hotcode.Versioned, vsn: 3

    def start_link(_), do: GenServer.start_link(__MODULE__, nil)
    def add(pid, item), do: GenServer.call(pid, {:add, item})
    def show(pid), do: GenServer.call(pid, :show)

    @impl true
    def init(_), do: {:ok, %{items: [], total: 0, currency: "EUR"}}

    @impl true
    def migrate(1, s), do: %{items: Enum.map(s.items, &{&1, 0}), total: 0}
    def migrate(2, s), do: Map.put(s, :currency, "EUR")

    @impl true
    def downgrade(3, s), do: Map.delete(s, :currency)
    def downgrade(2, s), do: %{items: Enum.map(s.items, &elem(&1, 0))}

    @impl true
    def handle_call({:add, name}, _from, s),
      do: {:reply, :ok, %{s | items: [{name, 100} | s.items], total: s.total + 100}}

    def handle_call(:show, _from, s), do: {:reply, {:v3, s.items, s.total, s.currency}, s}
  end
  """

  # --- helpers ----------------------------------------------------------------------

  def say(text), do: IO.puts("\n\e[1m#{text}\e[0m")
  def show(label, value), do: IO.puts("  #{String.pad_trailing(label, 34)} #{inspect(value)}")

  # Compile in a separate OS process, as a real build would: compiling in this VM would
  # load the new code before the loader had a chance to orchestrate it.
  def beams(version, source) do
    dir =
      Path.join(
        System.tmp_dir!(),
        "hotcode_example_#{version}_#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "cart.ex"), source)
    pa = Path.join(:code.lib_dir(:hotcode), "ebin")

    {_, 0} =
      System.cmd("elixirc", ["-pa", pa, "-o", dir, Path.join(dir, "cart.ex")],
        stderr_to_stdout: true
      )

    dir
  end

  # What `mix hotcode.build` does: ask the node what it runs, ship only what differs.
  def patch_for(dir, version) do
    {:ok, patch, summary} =
      Hotcode.Patch.build(Hotcode.Manifest.local(), [{:cart, dir}], version: version)

    {patch, summary}
  end

  def signed(patch, summary, key) do
    patch
    |> Hotcode.Envelope.build(audience: "example", base: summary.base)
    |> Hotcode.Envelope.sign(key)
  end

  def rollback_envelope(key) do
    Hotcode.Envelope.build_rollback(
      audience: "example",
      target_version: Hotcode.Loader.status().version
    )
    |> Hotcode.Envelope.sign(key)
  end

  def run do
    # ------------------------------------------------------------------------------
    say("1. The node trusts exactly one key. Nothing else may deploy.")
    {alice_pub, alice} = Hotcode.Trust.generate_key()
    {_, mallory} = Hotcode.Trust.generate_key()

    Application.put_env(:hotcode, :trusted_keys, [
      %{name: "alice", public: Base.encode64(alice_pub)}
    ])

    Application.put_env(:hotcode, :audience, "example")
    Application.put_env(:hotcode, :allowed_prefixes, ["Cart"])

    # patches and an audit trail are kept here, so a restart would re-apply them
    store =
      Path.join(
        System.tmp_dir!(),
        "hotcode_example_store_#{System.unique_integer([:positive])}_#{:crypto.strong_rand_bytes(3) |> Base.encode16()}"
      )

    Application.put_env(:hotcode, :store_dir, store)
    show("trusted signers", ["alice"])
    show("patches may only touch", ["Cart"])

    # ------------------------------------------------------------------------------
    say("2. A release is running Cart v1, with a live process")
    v1 = beams("v1", @v1)
    v2 = beams("v2", @v2)
    v3 = beams("v3", @v3)

    Code.prepend_path(v1)
    {:module, Cart} = Code.ensure_loaded(Cart)
    {:ok, cart} = Cart.start_link(nil)
    Cart.add(cart, "apples")
    Cart.add(cart, "pears")
    show("process", cart)
    show("Cart.show/1", Cart.show(cart))

    # ------------------------------------------------------------------------------
    say("3. Build the smallest patch against what the node runs, sign it, deploy it")
    {patch, summary} = patch_for(v2, "2")
    show("modules in the patch", summary.changed)
    show("bytes", summary.bytes)

    {:ok, report} = Hotcode.Loader.deploy_binary(signed(patch, summary, alice))
    show("processes migrated", "#{report.migrated}/#{report.processes}")
    show("took", "#{report.ms} ms")

    # ------------------------------------------------------------------------------
    say("4. The SAME process now runs v2, and its state changed meaning")
    show("process (unchanged)", cart)
    show("Cart.show/1", Cart.show(cart))
    Cart.add(cart, "plums")
    show("after adding plums", Cart.show(cart))

    # ------------------------------------------------------------------------------
    say("5. A signed rollback migrates the state back")
    {:ok, _} = Hotcode.Loader.rollback_signed(rollback_envelope(alice))
    show("Cart.show/1", Cart.show(cart))
    IO.puts("  (a downgrade can only keep what the old shape can hold: the prices are gone)")

    # ------------------------------------------------------------------------------
    say("6. Jump straight to v3: the chain v1 -> v2 -> v3 runs")
    {patch3, summary3} = patch_for(v3, "3")
    {:ok, _} = Hotcode.Loader.deploy_binary(signed(patch3, summary3, alice))
    show("Cart.show/1", Cart.show(cart))

    # ------------------------------------------------------------------------------
    say("7. Strangers get nothing")
    {patch2, summary2} = patch_for(v2, "evil")

    show(
      "unsigned envelope",
      Hotcode.Loader.deploy_binary(
        Hotcode.Envelope.build(patch2, audience: "example", base: summary2.base)
      )
    )

    show(
      "signed by someone untrusted",
      Hotcode.Loader.deploy_binary(signed(patch2, summary2, mallory))
    )

    show("still running", Cart.show(cart))

    say("8. Everything above left a trail")

    store
    |> Path.join("audit.log")
    |> File.stream!()
    |> Enum.each(fn line ->
      %{"event" => event} = e = JSON.decode!(line)

      IO.puts(
        "  #{String.pad_trailing(event, 10)} #{e["version"] || e["reason"] |> to_string() |> String.slice(0, 60)}"
      )
    end)

    File.rm_rf(store)

    say(
      "Done: one process, three versions, no restart, no state dropped except by an explicit downgrade."
    )
  end
end

Example.run()
