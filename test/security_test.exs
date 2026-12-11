defmodule Hotcode.SecurityTest do
  @moduledoc "Default-deny: a node runs code only for signers it trusts, once, for it, now."
  use ExUnit.Case, async: false

  import Hotcode.Fixtures

  alias Hotcode.{Bundle, Client, Guard, Loader, Patch, Store}

  @session "Elixir.Demo.Session"

  setup_all do
    bundles()
    :ok
  end

  setup do
    reset()
    trust!()

    on_exit(fn ->
      untrust!()
      reset()
    end)

    :ok
  end

  defp vsn, do: Demo.Session.module_info(:attributes)[:vsn]

  describe "default deny" do
    test "nothing is accepted until keys, audience and prefixes are configured" do
      for k <- [:trusted_keys, :allowed_prefixes, :audience] do
        trust!()
        Application.delete_env(:hotcode, k)

        assert {:error, {:not_configured, _}} =
                 Loader.deploy_binary(signed(:v1, %{@session => nil}))
      end

      assert :code.is_loaded(Demo.Session) == false
    end

    test "an unsigned bundle handed to the loader is refused" do
      assert {:error, :unsigned_patch_rejected} = Loader.deploy(unpack!(bundles().v1))
      assert :code.is_loaded(Demo.Session) == false
    end

    test "a correctly signed envelope deploys" do
      assert {:ok, %{changed: [Demo.Session]}} =
               Loader.deploy_binary(signed(:v1, %{@session => nil}))

      assert [1] = vsn()
    end
  end

  describe "what a signature is bound to" do
    test "the same envelope cannot be replayed" do
      env = signed(:v1, %{@session => nil})
      assert {:ok, _} = Loader.deploy_binary(env)
      assert {:error, {:replayed_or_stale, _}} = Loader.deploy_binary(env)
    end

    test "an older signed patch cannot be applied after a newer one (no downgrade by replay)" do
      old = signed(:v1, %{@session => nil}, now: System.os_time(:millisecond) - 5_000)
      {:ok, _} = Loader.deploy_binary(signed(:v2, %{@session => nil}))
      assert {:error, {:replayed_or_stale, _}} = Loader.deploy_binary(old)
    end

    test "an expired envelope is refused" do
      env = signed(:v1, %{@session => nil}, now: System.os_time(:millisecond) - 2 * 900_000)
      assert {:error, :expired} = Loader.deploy_binary(env)
    end

    test "an envelope for another audience is refused" do
      env = signed(:v1, %{@session => nil}, audience: "staging")
      assert {:error, {:wrong_audience, "staging"}} = Loader.deploy_binary(env)
    end

    test "a patch is only valid on top of the code it was built against" do
      {:ok, _} = Loader.deploy_binary(signed(:v1, %{@session => nil}))
      stale = signed(:v3, %{@session => md5(:v2, Demo.Session)})
      assert {:error, {:base_mismatch, [@session]}} = Loader.deploy_binary(stale)
      assert [1] = vsn()
    end

    test "swapping the patch under a valid signature is detected" do
      env = signed(:v1, %{@session => nil})
      {:ok, %{statement: st, signatures: sigs}} = Hotcode.Envelope.unpack(env)

      forged =
        tar([
          {~c"bundle.tgz", bundles().v2},
          {~c"statement.json", st},
          {~c"signatures.json", Hotcode.JSON.encode!(sigs)}
        ])

      assert {:error, :bundle_hash_mismatch} = Loader.deploy_binary(forged)
      assert :code.is_loaded(Demo.Session) == false
    end

    test "editing the statement invalidates the signature" do
      env = signed(:v1, %{@session => nil})
      {:ok, %{statement: st, signatures: sigs}} = Hotcode.Envelope.unpack(env)
      st = String.replace(st, ~s("force":false), ~s("force":true))

      forged =
        tar([
          {~c"bundle.tgz", bundles().v1},
          {~c"statement.json", st},
          {~c"signatures.json", Hotcode.JSON.encode!(sigs)}
        ])

      assert {:error, {:insufficient_signatures, _}} = Loader.deploy_binary(forged)
    end
  end

  describe "who may sign" do
    test "a key that is not trusted does not count" do
      env = signed(:v1, %{@session => nil}, signers: [:mallory])

      assert {:error, {:insufficient_signatures, %{valid: 0, required: 1}}} =
               Loader.deploy_binary(env)
    end

    test "with threshold 2 one signer is not enough, two are" do
      trust!(threshold: 2)
      base = %{@session => nil}

      assert {:error, {:insufficient_signatures, %{valid: 1, required: 2}}} =
               Loader.deploy_binary(signed(:v1, base))

      # one person signing twice is still one person
      twice = signed(:v1, base, signers: [:alice, :alice])
      assert {:error, {:insufficient_signatures, %{valid: 1}}} = Loader.deploy_binary(twice)

      assert {:ok, _} = Loader.deploy_binary(signed(:v1, base, signers: [:alice, :bob]))
    end

    test "a dry run needs one trusted signer, not the whole threshold" do
      trust!(threshold: 2)
      assert {:ok, %{new: [Demo.Session]}} = Loader.plan_binary(signed(:v1, %{@session => nil}))
    end
  end

  describe "policy (limits a stolen key)" do
    defp envelope_for(modules) do
      entries =
        for m <- modules do
          {:ok, {_, bin}} = {:ok, :code.get_object_code(m) |> then(fn {^m, b, _} -> {m, b} end)}
          {m, bin}
        end

      {:ok, bundle} = Bundle.build(entries, "evil")

      bundle
      |> Hotcode.Envelope.build(audience: "test", base: %{})
      |> Hotcode.Envelope.sign(priv(:alice))
    end

    test "OTP and standard library modules cannot be replaced, even when signed" do
      assert {:error, {:policy_denied, [:crypto]}} = Loader.deploy_binary(envelope_for([:crypto]))
      assert {:error, {:policy_denied, [Enum]}} = Loader.deploy_binary(envelope_for([Enum]))
    end

    test "Hotcode cannot replace itself" do
      assert {:error, {:policy_denied, [Hotcode.Trust]}} =
               Loader.deploy_binary(envelope_for([Hotcode.Trust]))
    end

    test "modules outside allowed_prefixes are refused" do
      assert {:error, {:policy_denied, [Plug.Conn]}} =
               Loader.deploy_binary(envelope_for([Plug.Conn]))
    end
  end

  describe "overrides belong to the signers" do
    test "a caller cannot force past an analyzer block; a signed force works" do
      # a NEW on_load module is allowed; it is REPLACING a loaded one that needs the override
      {:ok, _} = Loader.deploy_binary(signed(:onload, %{"Elixir.Demo.WithOnLoad" => nil}))
      base = %{"Elixir.Demo.WithOnLoad" => md5(:onload, Demo.WithOnLoad)}

      assert {:error, {:blocked, [%{code: :on_load}]}} =
               Loader.deploy_binary(signed(:onload2, base), force: true)

      assert {:ok, _} = Loader.deploy_binary(signed(:onload2, base, force: true))
    end
  end

  describe "brakes" do
    test "the kill switch refuses everything until unlocked" do
      Hotcode.lock()
      assert {:error, :locked} = Loader.deploy_binary(signed(:v1, %{@session => nil}))
      Hotcode.unlock()
      assert {:ok, _} = Loader.deploy_binary(signed(:v1, %{@session => nil}))
    end

    test "repeated rejections lock the node out, even for a valid envelope" do
      bad = signed(:v1, %{@session => nil}, signers: [:mallory])
      for _ <- 1..5, do: Loader.deploy_binary(bad)
      Process.sleep(50)

      assert {:error, {:locked_out, ms}} = Loader.deploy_binary(signed(:v1, %{@session => nil}))
      assert ms > 0
      Guard.reset()
      assert {:ok, _} = Loader.deploy_binary(signed(:v1, %{@session => nil}))
    end

    test "operational refusals do not count towards the lockout" do
      {:ok, _} = Loader.deploy_binary(signed(:v1, %{@session => nil}))
      stale = signed(:v3, %{@session => md5(:v2, Demo.Session)})
      for _ <- 1..6, do: Loader.deploy_binary(stale)
      assert Guard.check() == :ok
    end
  end

  describe "audit and persistence" do
    setup do
      dir = Path.join(System.tmp_dir!(), "hotcode_sec_#{System.unique_integer([:positive])}")
      Application.put_env(:hotcode, :store_dir, dir)
      on_exit(fn -> File.rm_rf(dir) end)
      {:ok, dir: dir}
    end

    test "accepted and refused attempts are written to the audit log", %{dir: dir} do
      Loader.deploy_binary(signed(:v1, %{@session => nil}, signers: [:mallory]))
      {:ok, _} = Loader.deploy_binary(signed(:v1, %{@session => nil}))

      events =
        dir
        |> Path.join("audit.log")
        |> File.read!()
        |> String.split("\n", trim: true)
        |> Enum.map(&Hotcode.JSON.decode!/1)

      assert Enum.any?(events, &(&1["event"] == "rejected"))
      assert Enum.any?(events, &(&1["event"] == "deployed" and &1["signers"] == ["alice"]))
    end

    test "the replay counter survives a restart", %{dir: dir} do
      env = signed(:v1, %{@session => nil})
      {:ok, _} = Loader.deploy_binary(env)
      assert File.read!(Path.join(dir, "seq")) |> String.to_integer() > 0

      # a restarted loader re-reads it
      assert Store.read_seq() > 0
    end

    test "a stored patch is re-verified at boot: dropping the signer's trust discards it", %{
      dir: dir
    } do
      load_release(:v1)
      {:ok, _} = Loader.deploy_binary(signed(:v2, %{@session => md5(:v1, Demo.Session)}))
      assert [_] = patches(dir)

      # restart on the old release, but the signer's key has since been revoked
      load_release(:v1)
      Application.put_env(:hotcode, :trusted_keys, [%{name: "carol", public: pub(:carol)}])
      Store.reapply()

      assert [1] = vsn()
      assert patches(dir) == []
    end

    test "a stored patch someone edited on disk is not run", %{dir: dir} do
      load_release(:v1)
      {:ok, _} = Loader.deploy_binary(signed(:v2, %{@session => md5(:v1, Demo.Session)}))
      [file] = patches(dir) |> Enum.map(&Path.join(dir, &1))

      {:ok, %{statement: st, signatures: sigs}} = Hotcode.Envelope.unpack(File.read!(file))

      File.write!(
        file,
        tar([
          {~c"bundle.tgz", bundles().v3},
          {~c"statement.json", st},
          {~c"signatures.json", Hotcode.JSON.encode!(sigs)}
        ])
      )

      load_release(:v1)
      Store.reapply()
      assert [1] = vsn()
    end

    test "planting an older signed patch cannot downgrade the node", %{dir: dir} do
      load_release(:v1)
      {:ok, _} = Loader.deploy_binary(signed(:v2, %{@session => md5(:v1, Demo.Session)}))

      # the release was rebuilt with v2; someone replaces the store with an old,
      # genuinely signed patch that would put v1 back
      load_release(:v2)
      for f <- patches(dir), do: File.rm!(Path.join(dir, f))
      File.write!(Path.join(dir, "000001.hcp"), signed(:v1, %{@session => nil}))

      Store.reapply()
      assert [2] = vsn()
      assert patches(dir) == []
    end

    test "stored envelopes must keep strictly increasing sequence numbers", %{dir: dir} do
      load_release(:v1)

      first =
        signed(:v2, %{@session => md5(:v1, Demo.Session)}, now: System.os_time(:millisecond))

      later =
        signed(:v3, %{@session => md5(:v2, Demo.Session)}, now: System.os_time(:millisecond) + 10)

      File.mkdir_p!(dir)
      # swapped order on disk
      File.write!(Path.join(dir, "000001.hcp"), later)
      File.write!(Path.join(dir, "000002.hcp"), first)

      Store.reapply()
      assert [1] = vsn()
    end

    test "garbage in the store directory cannot crash boot or create atoms", %{dir: dir} do
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, "000001.hcp"), :crypto.strong_rand_bytes(5_000))
      File.write!(Path.join(dir, "000002.patch"), :erlang.term_to_binary(%{version: "x"}))
      assert :ok = Store.reapply()
      assert patches(dir) == []
    end

    test "rolling back the NEWEST patch must not make the next boot forget the older ones", %{
      dir: dir
    } do
      load_release(:v1)
      {:ok, _} = Loader.deploy_binary(signed(:v2, %{@session => md5(:v1, Demo.Session)}))
      {:ok, _} = Loader.deploy_binary(signed(:v3, %{@session => md5(:v2, Demo.Session)}))
      assert length(patches(dir)) == 2

      rollback =
        Hotcode.Envelope.build_rollback(audience: "test", target_version: "3")
        |> Hotcode.Envelope.sign(priv(:alice))

      assert {:ok, _} = Loader.rollback_signed(rollback)
      assert [2] = vsn()

      # reboot on the bare release: v2 must come back, v3 must not
      load_release(:v1)
      Store.reapply()

      assert [2] = vsn()
      assert [_] = patches(dir)
      assert MapSet.size(Store.revoked()) == 1
    end

    test "a rolled-back patch cannot come back from the store, even if its file is copied back",
         %{dir: dir} do
      load_release(:v1)
      {:ok, _} = Loader.deploy_binary(signed(:v2, %{@session => md5(:v1, Demo.Session)}))
      [file] = patches(dir) |> Enum.map(&Path.join(dir, &1))
      saved = File.read!(file)

      rollback =
        Hotcode.Envelope.build_rollback(audience: "test", target_version: "2")
        |> Hotcode.Envelope.sign(priv(:alice))

      assert {:ok, _} = Loader.rollback_signed(rollback)
      assert [1] = vsn()
      assert patches(dir) == []

      # an attacker with write access to the store puts the old, still-valid file back
      File.write!(file, saved)
      load_release(:v1)
      Store.reapply()

      assert [1] = vsn()
      assert patches(dir) == []
    end

    # Found while extending examples/pulse (it restarts the node, then rolls back the patches
    # the store re-applied): a patch re-applied at boot carried no sequence number, so rolling
    # it back did not revoke it, and a copy of its file came back at the next boot.
    test "a patch re-applied at boot and rolled back after it cannot come back either",
         %{dir: dir} do
      load_release(:v1)
      {:ok, _} = Loader.deploy_binary(signed(:v2, %{@session => md5(:v1, Demo.Session)}))
      [file] = patches(dir) |> Enum.map(&Path.join(dir, &1))
      saved = File.read!(file)

      # a reboot: v2 comes back from the store
      load_release(:v1)
      Store.reapply()
      assert [2] = vsn()

      rollback =
        Hotcode.Envelope.build_rollback(audience: "test", target_version: "2")
        |> Hotcode.Envelope.sign(priv(:alice))

      assert {:ok, _} = Loader.rollback_signed(rollback)
      assert [1] = vsn()
      assert MapSet.size(Store.revoked()) == 1

      # the old, still-valid file is put back
      File.write!(file, saved)
      load_release(:v1)
      Store.reapply()
      assert [1] = vsn()
    end

    defp patches(dir),
      do: dir |> File.ls!() |> Enum.filter(&(Path.extname(&1) in [".hcp", ".patch"]))

    defp load_release(key) do
      reset()

      for path <- Path.wildcard(Path.join(dir(key), "*.beam")) do
        {:ok, {mod, _}} = :beam_lib.md5(File.read!(path))
        {:module, ^mod} = :code.load_binary(mod, String.to_charlist(path), File.read!(path))
      end
    end
  end

  describe "HTTP endpoint" do
    setup do
      # a port of our own (a fixed one collides with a concurrent run); `challenge/0` reads it back
      port = Hotcode.E2E.free_port()
      {:ok, pid} = Hotcode.serve(port: port)
      on_exit(fn -> stop_child(pid) end)
      url = "http://127.0.0.1:#{port}"
      Process.put(:hc_url, url)
      {:ok, url: url}
    end

    defp raw(method, url, path, body, headers) do
      req =
        if method == :get,
          do: {String.to_charlist(url <> path), headers},
          else: {String.to_charlist(url <> path), headers, ~c"application/octet-stream", body}

      {:ok, {{_, status, _}, _, resp}} = :httpc.request(method, req, [], [])
      {status, to_string(resp)}
    end

    # a request signed over a challenge the node really issued (or any given nonce)
    defp headers(priv, method, path, body, nonce \\ nil) do
      nonce = nonce || challenge()
      authority = Client.authority(Process.get(:hc_url))
      {fp, sig, len, sha} = Hotcode.Trust.sign_request(priv, nonce, method, path, body, authority)

      [
        {~c"x-hotcode-key", String.to_charlist(fp)},
        {~c"x-hotcode-sig", String.to_charlist(sig)},
        {~c"x-hotcode-nonce", String.to_charlist(nonce)},
        {~c"x-hotcode-authority", String.to_charlist(authority)},
        {~c"x-hotcode-length", String.to_charlist(Integer.to_string(len))},
        {~c"x-hotcode-body-sha256", String.to_charlist(sha)}
      ]
    end

    defp challenge do
      {:ok, {{_, 200, _}, _, resp}} =
        :httpc.request(
          :get,
          {String.to_charlist(Process.get(:hc_url) <> "/challenge"), []},
          [],
          []
        )

      Hotcode.JSON.decode!(to_string(resp))["nonce"]
    end

    test "no credentials: nothing, not even the module list", %{url: url} do
      assert {401, body} = raw(:get, url, "/manifest", "", [])
      refute body =~ "Elixir"
    end

    test "a key that is not trusted gets the same answer as no key", %{url: url} do
      assert {401, a} =
               raw(:get, url, "/manifest", "", headers(priv(:mallory), :get, "/manifest", ""))

      assert {401, ^a} = raw(:get, url, "/manifest", "", [])
    end

    test "a captured request cannot be played twice", %{url: url} do
      h = headers(priv(:alice), :get, "/manifest", "")
      assert {200, _} = raw(:get, url, "/manifest", "", h)
      assert {401, _} = raw(:get, url, "/manifest", "", h)
    end

    test "a request signed for another path is refused", %{url: url} do
      h = headers(priv(:alice), :get, "/status", "")
      assert {401, _} = raw(:get, url, "/manifest", "", h)
    end

    test "a challenge this node never issued (e.g. one from another node) is refused", %{url: url} do
      h = headers(priv(:alice), :get, "/manifest", "", "made-up-by-somewhere-else")
      assert {401, _} = raw(:get, url, "/manifest", "", h)
    end

    test "a challenge is single use, even for a different request", %{url: url} do
      nonce = challenge()

      assert {200, _} =
               raw(
                 :get,
                 url,
                 "/manifest",
                 "",
                 headers(priv(:alice), :get, "/manifest", "", nonce)
               )

      assert {401, _} =
               raw(:get, url, "/status", "", headers(priv(:alice), :get, "/status", "", nonce))
    end

    test "issuing challenges stores nothing, and flooding cannot evict an operator's", %{url: url} do
      mine = challenge()
      before = Guard.used_count()
      for _ <- 1..5_000, do: Guard.issue_nonce()
      assert Guard.used_count() == before

      assert {200, _} =
               raw(:get, url, "/manifest", "", headers(priv(:alice), :get, "/manifest", "", mine))
    end

    test "a challenge from another node (different secret) is refused", %{url: url} do
      # structurally valid, but not signed with THIS node's secret
      payload = :crypto.strong_rand_bytes(16) <> <<System.os_time(:millisecond) + 30_000::64>>
      foreign = Base.url_encode64(payload <> :crypto.strong_rand_bytes(16), padding: false)
      refute Guard.nonce_live?(foreign)

      assert {401, _} =
               raw(
                 :get,
                 url,
                 "/manifest",
                 "",
                 headers(priv(:alice), :get, "/manifest", "", foreign)
               )
    end

    test "no body byte is read before the signature is verified", %{url: url} do
      # claims a 50 MB body but signs nothing valid: refused from the headers alone,
      # while the (tiny) body that actually arrives is irrelevant
      h =
        headers(priv(:mallory), :post, "/deploy", "x")
        |> Enum.reject(fn {k, _} -> k == ~c"x-hotcode-length" end)
        |> Kernel.++([{~c"x-hotcode-length", ~c"50000000"}])

      assert {401, _} = raw(:post, url, "/deploy", "x", h)

      # and with a trusted key but a signature over a DIFFERENT length: still refused
      forged =
        headers(priv(:alice), :post, "/deploy", "x")
        |> Enum.reject(fn {k, _} -> k == ~c"x-hotcode-length" end)
        |> Kernel.++([{~c"x-hotcode-length", ~c"60"}])

      assert {401, _} = raw(:post, url, "/deploy", "x", forged)
    end

    test "a body that does not match the signed hash is refused", %{url: url} do
      h = headers(priv(:alice), :post, "/plan", "the signed body")
      assert {401, _} = raw(:post, url, "/plan", "a different body", h)
    end

    test "full flow with the client: manifest, diff, sign, plan, deploy, rollback", %{url: url} do
      {:ok, _} = Loader.deploy_binary(signed(:v1, %{@session => nil}))
      client = Client.new(url, key: priv(:alice))

      {:ok, remote} = Client.manifest(client)
      assert remote["audience"] == "test"
      {:ok, patch, summary} = Patch.build(remote, [{:demo, dir(:v2)}])
      assert summary.changed == [@session]
      assert summary.base == %{@session => md5(:v1, Demo.Session)}

      envelope =
        patch
        |> Hotcode.Envelope.build(audience: remote["audience"], base: summary.base)
        |> Hotcode.Envelope.sign(priv(:alice))

      assert {:ok, %{"changed" => ["Demo.Session"]}} = Client.plan(client, envelope)
      assert {:ok, %{"ok" => true}} = Client.deploy(client, envelope, scope: :local)
      assert [2] = vsn()

      rollback =
        Hotcode.Envelope.build_rollback(audience: "test", target_version: Loader.status().version)
        |> Hotcode.Envelope.sign(priv(:alice))

      assert {:ok, _} = Client.rollback(client, rollback, scope: :local)
      assert [1] = vsn()
    end

    test "carriers that match Bandit handlers never capture Hotcode's own deploy endpoint", %{
      url: url
    } do
      # Bandit.DelegatingHandler also serves THIS endpoint. A deploy request is a process
      # blocked waiting for the loader; if it were a "carrier" the loader would try to suspend
      # it and deadlock until the suspend timed out.
      Application.put_env(:hotcode, :carriers, [Bandit.DelegatingHandler])
      on_exit(fn -> Application.delete_env(:hotcode, :carriers) end)

      {:ok, _} = Loader.deploy_binary(signed(:v1, %{@session => nil}))
      client = Client.new(url, key: priv(:alice))
      {:ok, remote} = Client.manifest(client)
      {:ok, patch, summary} = Patch.build(remote, [{:demo, dir(:v2)}])

      envelope =
        patch
        |> Hotcode.Envelope.build(audience: "test", base: summary.base)
        |> Hotcode.Envelope.sign(priv(:alice))

      assert {:ok, %{"ok" => true}} = Client.deploy(client, envelope, scope: :local)
      assert [2] = vsn()
    end

    test "an unsigned patch over HTTP is refused even with a valid request signature", %{url: url} do
      body = bundles().v1
      path = "/deploy?scope=local"
      assert {409, resp} = raw(:post, url, path, body, headers(priv(:alice), :post, path, body))
      assert resp =~ "malformed_envelope" or resp =~ "bad_envelope"
      assert :code.is_loaded(Demo.Session) == false
    end
  end

  describe "hostile input cannot take the loader down" do
    defp craft(statement, signers \\ [:alice], bundle \\ bundles().v1) do
      json = Hotcode.JSON.encode!(statement)

      sigs =
        for s <- signers do
          pub = priv(s) |> Hotcode.Trust.public_from_private()

          sig =
            :crypto.sign(:eddsa, :none, Hotcode.Envelope.signed_message(json), [priv(s), :ed25519])

          %{"fp" => Hotcode.Trust.fingerprint(pub), "sig" => Base.encode64(sig)}
        end

      tar([
        {~c"bundle.tgz", bundle},
        {~c"statement.json", json},
        {~c"signatures.json", Hotcode.JSON.encode!(sigs)}
      ])
    end

    defp good_statement(overrides \\ %{}) do
      now = System.os_time(:millisecond)

      Map.merge(
        %{
          "v" => 1,
          "type" => "deploy",
          "audience" => "test",
          "version" => "1",
          "bundle_sha256" => Hotcode.Hash.file(bundles().v1),
          "issued_at" => now,
          "seq" => now,
          "expires_at" => now + 900_000,
          "base" => %{@session => nil},
          "force" => false
        },
        overrides
      )
    end

    defp loader_survives(envelope) do
      before = Process.whereis(Loader)

      if :code.is_loaded(Demo.Session) == false,
        do: {:ok, _} = Loader.deploy_binary(signed(:v1, %{@session => nil}))

      assert {:error, _} = Loader.deploy_binary(envelope)
      assert Process.whereis(Loader) == before
      # history and the replay counter are intact
      assert %{history: ["1"]} = Loader.status()
    end

    test "a sequence number that is not the issue time cannot poison the replay counter" do
      # everything else about this statement is valid (nothing is loaded yet, base nil)
      assert :code.is_loaded(Demo.Session) == false
      huge = good_statement(%{"seq" => 9_000_000_000_000_000})
      assert {:error, :bad_statement} = Loader.deploy_binary(craft(huge))
      assert :code.is_loaded(Demo.Session) == false
      assert Loader.status().last_seq < 9_000_000_000_000_000

      # control: the same statement with seq == issued_at deploys
      assert {:ok, _} = Loader.deploy_binary(craft(good_statement()))
      assert Loader.status().last_seq < 9_000_000_000_000_000
    end

    test "a signature that is not a string" do
      sig_env = fn sig ->
        {:ok, %{statement: st}} = Hotcode.Envelope.unpack(signed(:v1, %{@session => nil}))
        fp = priv(:alice) |> Hotcode.Trust.public_from_private() |> Hotcode.Trust.fingerprint()

        tar([
          {~c"bundle.tgz", bundles().v1},
          {~c"statement.json", st},
          {~c"signatures.json", Hotcode.JSON.encode!([%{"fp" => fp, "sig" => sig}])}
        ])
      end

      loader_survives(sig_env.(5))
      loader_survives(sig_env.(%{"x" => 1}))
      loader_survives(sig_env.(nil))
    end

    test "a signed statement with fields of the wrong type" do
      for bad <- [
            %{"base" => []},
            %{"base" => %{"Elixir.X" => 5}},
            %{"base" => "nope"},
            %{"force" => "yes"},
            %{"audience" => 5},
            %{"seq" => "later"},
            %{"version" => nil},
            %{"bundle_sha256" => 7}
          ] do
        loader_survives(craft(good_statement(bad)))
      end
    end

    test "a statement that is not JSON, or an envelope that is not an archive" do
      loader_survives(
        tar([
          {~c"bundle.tgz", bundles().v1},
          {~c"statement.json", "{nope"},
          {~c"signatures.json", "[]"}
        ])
      )

      loader_survives("not an envelope")
      loader_survives(tar([{~c"statement.json", "{}"}]))
    end

    test "repeated hostile input never restarts the loader or the app" do
      before = Process.whereis(Loader)

      for _ <- 1..30 do
        Loader.deploy_binary(craft(good_statement(%{"base" => []})))
        Guard.reset()
      end

      assert Process.whereis(Loader) == before
      assert Process.whereis(Hotcode.Supervisor)
    end

    test "a decompression bomb is refused cheaply, before any signature is read" do
      bomb = :zlib.gzip(:binary.copy(<<0>>, 150_000_000))
      assert byte_size(bomb) < 1_000_000
      {micros, result} = :timer.tc(fn -> Loader.deploy_binary(bomb) end)
      assert {:error, {:bad_envelope, :too_large}} = result
      assert micros < 5_000_000
    end

    test "a patch whose base does not cover every module it touches is refused" do
      assert {:error, {:unbound_modules, [@session]}} = Loader.deploy_binary(signed(:v1, %{}))
    end
  end

  describe "rollback is authorized like a deploy" do
    defp rollback_env(signers, opts \\ []) do
      Hotcode.Envelope.build_rollback(
        audience: Keyword.get(opts, :audience, "test"),
        target_version: Keyword.get(opts, :target, Loader.status().version),
        now: Keyword.get(opts, :now, System.os_time(:millisecond))
      )
      |> then(fn env -> Enum.reduce(signers, env, &Hotcode.Envelope.sign(&2, priv(&1))) end)
    end

    setup do
      trust!(threshold: 2)
      {:ok, _} = Loader.deploy_binary(signed(:v1, %{@session => nil}, signers: [:alice, :bob]))

      {:ok, _} =
        Loader.deploy_binary(
          signed(:v2, %{@session => md5(:v1, Demo.Session)}, signers: [:alice, :bob])
        )

      :ok
    end

    test "one signer cannot undo a deploy that needed two" do
      assert {:error, {:insufficient_signatures, %{valid: 1, required: 2}}} =
               Loader.rollback_signed(rollback_env([:alice]))

      assert [2] = vsn()
    end

    test "two signers can" do
      assert {:ok, %{rolled_back: "2"}} = Loader.rollback_signed(rollback_env([:alice, :bob]))
      assert [1] = vsn()
    end

    test "it cannot be replayed to peel off the next deploy" do
      env = rollback_env([:alice, :bob])
      assert {:ok, _} = Loader.rollback_signed(env)
      assert {:error, {:replayed_or_stale, _}} = Loader.rollback_signed(env)
      assert [1] = vsn()
    end

    test "it names the version it undoes" do
      assert {:error, {:rollback_target_mismatch, %{asked: "1", running: "2"}}} =
               Loader.rollback_signed(rollback_env([:alice, :bob], target: "1"))
    end

    test "wrong audience and expiry are refused" do
      assert {:error, {:wrong_audience, "staging"}} =
               Loader.rollback_signed(rollback_env([:alice, :bob], audience: "staging"))

      assert {:error, :expired} =
               Loader.rollback_signed(
                 rollback_env([:alice, :bob], now: System.os_time(:millisecond) - 2_000_000)
               )
    end

    test "it still works during a failure lockout, but not while manually locked" do
      bad = signed(:v3, %{@session => md5(:v2, Demo.Session)}, signers: [:mallory])
      for _ <- 1..5, do: Loader.deploy_binary(bad)
      Process.sleep(50)
      assert {:error, {:locked_out, _}} = Guard.check()

      Hotcode.lock()
      assert {:error, :locked} = Loader.rollback_signed(rollback_env([:alice, :bob]))
      Hotcode.unlock()
      Guard.reset()
      assert {:ok, _} = Loader.rollback_signed(rollback_env([:alice, :bob]))
    end
  end

  describe "operators cannot be locked out by strangers" do
    setup do
      port = Hotcode.E2E.free_port()
      {:ok, pid} = Hotcode.serve(port: port)
      on_exit(fn -> stop_child(pid) end)
      {:ok, url: "http://127.0.0.1:#{port}"}
    end

    test "anonymous garbage does not feed the lockout", %{url: url} do
      for _ <- 1..20 do
        {:ok, {{_, 401, _}, _, _}} =
          :httpc.request(:get, {String.to_charlist(url <> "/manifest"), []}, [], [])
      end

      assert Guard.check() == :ok
      client = Client.new(url, key: priv(:alice))
      assert {:ok, %{"audience" => "test"}} = Client.manifest(client)
    end

    test "unknown keys are not even read", %{url: url} do
      client = Client.new(url, key: priv(:mallory))
      assert {:error, {401, _}} = Client.manifest(client)
      assert Guard.check() == :ok
    end
  end

  describe "runtime server and key handling" do
    test "Hotcode.serve refuses plain HTTP off loopback and an unconfigured node" do
      port = Hotcode.E2E.free_port()
      assert {:error, :refused} = Hotcode.serve(port: port, ip: {0, 0, 0, 0})

      untrust!()
      assert {:error, :refused} = Hotcode.serve(port: port)
    end

    test "a malformed key file raises without printing its contents" do
      path = Path.join(System.tmp_dir!(), "bad_#{System.unique_integer([:positive])}.key")
      File.write!(path, "hotcode-ed25519-private\r\nTOPSECRETMATERIAL12345==\r\n")

      error = assert_raise ArgumentError, fn -> Hotcode.Trust.read_private_key!(path) end
      refute error.message =~ "TOPSECRET"
    end

    test "a key file with Windows line endings is accepted" do
      {_pub, priv} = Hotcode.Trust.generate_key()
      path = Path.join(System.tmp_dir!(), "crlf_#{System.unique_integer([:positive])}.key")
      File.write!(path, "hotcode-ed25519-private\r\n" <> Base.encode64(priv) <> "\r\n")
      assert Hotcode.Trust.read_private_key!(path) == priv
    end

    test "gen_key never leaves the private key readable by others, and refuses to overwrite" do
      # unique per RUN (unique_integer repeats across VMs and old dirs are left behind)
      dir = Path.join(System.tmp_dir!(), "gk_" <> Base.url_encode64(:crypto.strong_rand_bytes(9)))
      on_exit(fn -> File.rm_rf(dir) end)
      ExUnit.CaptureIO.capture_io(fn -> Mix.Tasks.Hotcode.GenKey.run(["carol", "--dir", dir]) end)
      mode = File.stat!(Path.join(dir, "carol.key")).mode
      assert Bitwise.band(mode, 0o077) == 0

      err =
        ExUnit.CaptureIO.capture_io(:stderr, fn ->
          assert {:shutdown, 2} =
                   catch_exit(Mix.Tasks.Hotcode.GenKey.run(["carol", "--dir", dir]))
        end)

      assert err =~ "refusing to overwrite"
    end
  end

  describe "signing is informed consent" do
    test "a second signer cannot be tricked into signing a statement for different code" do
      # alice prepares a statement for EVIL, but hands bob an envelope carrying a benign patch
      {:ok, %{statement: evil_statement}} =
        Hotcode.Envelope.unpack(signed(:v2, %{@session => nil}, signers: []))

      trap =
        tar([
          {~c"bundle.tgz", bundles().v1},
          {~c"statement.json", evil_statement},
          {~c"signatures.json", "[]"}
        ])

      assert_raise ArgumentError, ~r/does not match/, fn ->
        Hotcode.Envelope.sign(trap, priv(:bob))
      end

      # and the honest case still works
      assert Hotcode.Envelope.sign(signed(:v1, %{@session => nil}, signers: []), priv(:bob))
    end

    test "an envelope that is not for a patch, or has a different version, is refused too" do
      env = signed(:v1, %{@session => nil}, signers: [])
      {:ok, %{statement: st}} = Hotcode.Envelope.unpack(env)
      no_patch = tar([{~c"statement.json", st}, {~c"signatures.json", "[]"}])

      assert_raise ArgumentError, ~r/no patch/, fn ->
        Hotcode.Envelope.sign(no_patch, priv(:bob))
      end
    end

    test "describe/1 shows removed modules even when they are not atoms on the signer's machine" do
      # a module name this VM has never seen
      name = "Elixir.Demo.NeverSeen" <> Integer.to_string(System.unique_integer([:positive]))
      {:ok, files} = Hotcode.Archive.extract(bundles().v1)

      manifest =
        files["manifest.json"]
        |> Hotcode.JSON.decode!()
        |> Map.put("removed", [name])
        |> Hotcode.JSON.encode!()

      bundle =
        tar([
          {~c"manifest.json", manifest},
          {~c"ebin/Elixir.Demo.Session.beam", files["ebin/Elixir.Demo.Session.beam"]}
        ])

      env = Hotcode.Envelope.build(bundle, audience: "test", base: %{})
      assert {:ok, %{removes: [removed]}} = Hotcode.Envelope.describe(env)
      assert removed == String.replace_prefix(name, "Elixir.", "")
    end

    test "describe/1 shows what a signature authorizes" do
      env = signed(:onload, %{"Elixir.Demo.WithOnLoad" => nil}, force: true, signers: [])
      assert {:ok, info} = Hotcode.Envelope.describe(env)

      assert %{type: "deploy", audience: "test", force: true, patch_matches_statement: true} =
               info

      assert info.replaces == ["Demo.WithOnLoad"]
    end

    test "mix hotcode.sign prints it, asks, and refuses a mismatched envelope" do
      dir = Path.join(System.tmp_dir!(), "sign_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      key = Path.join(dir, "bob.key")
      File.write!(key, "hotcode-ed25519-private\n" <> Base.encode64(priv(:bob)) <> "\n")

      good = Path.join(dir, "good.hcp")
      File.write!(good, signed(:v1, %{@session => nil}, signers: []))

      out =
        ExUnit.CaptureIO.capture_io(fn ->
          Mix.Tasks.Hotcode.Sign.run([good, "--key", key, "--yes"])
        end)

      assert out =~ "audience:    test"
      assert out =~ "replaces:    Demo.Session"

      {:ok, %{statement: st}} =
        Hotcode.Envelope.unpack(signed(:v2, %{@session => nil}, signers: []))

      bad = Path.join(dir, "bad.hcp")

      File.write!(
        bad,
        tar([
          {~c"bundle.tgz", bundles().v1},
          {~c"statement.json", st},
          {~c"signatures.json", "[]"}
        ])
      )

      err =
        ExUnit.CaptureIO.capture_io(:stderr, fn ->
          ExUnit.CaptureIO.capture_io(fn ->
            assert {:shutdown, 4} =
                     catch_exit(Mix.Tasks.Hotcode.Sign.run([bad, "--key", key, "--yes"]))
          end)
        end)

      assert err =~ "refusing to sign"
    end
  end

  describe "lazy-loading nodes" do
    test "the true base of a module that is on disk but not loaded yet is accepted; a nil base is not" do
      path = String.to_charlist(dir(:v1))
      true = :code.add_pathz(path)
      on_exit(fn -> :code.del_path(path) end)
      reset()
      trust!()
      assert :code.is_loaded(Demo.Session) == false

      # claiming the module is new would replace the code on disk unseen
      assert {:error, {:base_mismatch, [@session]}} =
               Loader.deploy_binary(signed(:v2, %{@session => nil}))

      assert {:ok, %{changed: [Demo.Session]}} =
               Loader.deploy_binary(signed(:v2, %{@session => md5(:v1, Demo.Session)}))
    end
  end

  describe "TLS" do
    setup do
      dir = Path.join(System.tmp_dir!(), "hc_tls_#{System.unique_integer([:positive])}")
      File.mkdir_p!(dir)
      cert = Path.join(dir, "cert.pem")
      key = Path.join(dir, "key.pem")
      ca = Path.join(dir, "ca.pem")
      ca_key = Path.join(dir, "ca.key")
      ext = Path.join(dir, "ext")
      File.write!(ext, "subjectAltName=IP:127.0.0.1\n")

      # OTP never accepts a self-signed leaf as its own trust anchor, so, like a real
      # deployment, use a CA and a certificate signed by it
      openssl = fn args ->
        {_, 0} = System.cmd("openssl", args, stderr_to_stdout: true, cd: dir)
      end

      openssl.(
        ~w(req -x509 -newkey rsa:2048 -nodes -days 1 -subj /CN=hc-test-ca -keyout #{ca_key} -out #{ca})
      )

      openssl.(~w(req -newkey rsa:2048 -nodes -subj /CN=localhost -keyout #{key} -out leaf.csr))

      openssl.(
        ~w(x509 -req -in leaf.csr -CA #{ca} -CAkey #{ca_key} -CAcreateserial -days 1 -extfile #{ext} -out #{cert})
      )

      port = Hotcode.E2E.free_port()
      {:ok, pid} = Hotcode.serve(port: port, tls: [certfile: cert, keyfile: key])
      on_exit(fn -> stop_child(pid) && File.rm_rf(dir) end)
      {:ok, cert: cert, ca: ca, port: port}
    end

    test "a client that trusts the CA works end to end", %{ca: ca, port: port} do
      client = Client.new("https://127.0.0.1:#{port}", key: priv(:alice), cacertfile: ca)
      assert {:ok, %{"audience" => "test"}} = Client.manifest(client)
    end

    test "a client that does not trust the CA refuses to talk", %{port: port} do
      # system CA store: our test CA is not in it
      client = Client.new("https://127.0.0.1:#{port}", key: priv(:alice))
      assert {:error, {:request_failed, _}} = Client.manifest(client)
    end

    test "plain HTTP against the TLS port gets nothing", %{port: port} do
      assert {:error, _} =
               :httpc.request(
                 :get,
                 {String.to_charlist("http://127.0.0.1:#{port}/challenge"), []},
                 [timeout: 2_000],
                 []
               )
    end

    test "TLS makes a non-loopback bind legal; without it it stays refused", %{cert: cert} do
      assert [{Bandit, _}] =
               Hotcode.Application.server_spec(
                 ip: {0, 0, 0, 0},
                 port: Hotcode.E2E.free_port(),
                 tls: [certfile: cert, keyfile: cert]
               )

      assert [] = Hotcode.Application.server_spec(ip: {0, 0, 0, 0}, port: Hotcode.E2E.free_port())

      assert [] =
               Hotcode.Application.server_spec(
                 ip: {0, 0, 0, 0},
                 port: Hotcode.E2E.free_port(),
                 tls: false
               )
    end
  end

  # -- helpers ---------------------------------------------------------------

  defp stop_child(pid) do
    for {id, ^pid, _, _} <- Supervisor.which_children(Hotcode.Supervisor) do
      Supervisor.terminate_child(Hotcode.Supervisor, id)
      Supervisor.delete_child(Hotcode.Supervisor, id)
    end
  end

  defp tar(files) do
    tmp = Path.join(System.tmp_dir!(), "forged_#{System.unique_integer([:positive])}.tgz")
    :ok = :erl_tar.create(String.to_charlist(tmp), files, [:compressed])
    File.read!(tmp) |> tap(fn _ -> File.rm(tmp) end)
  end
end
