defmodule Hotcode.E2E.DockerTest do
  @moduledoc """
  The CI image against a real node: the container describes, signs (key from an environment
  variable) and pushes over HTTPS to a node on the host, the way a pipeline would. Off by
  default (needs a docker daemon): `mix test --include docker`.

  The node serves TLS with a private CA, because Hotcode refuses plain HTTP on a non-loopback
  address, and a container can only reach the host's non-loopback address.
  """
  use ExUnit.Case, async: false

  import Hotcode.E2E

  @moduletag :e2e
  @moduletag :docker
  @moduletag timeout: 600_000

  @fx Path.join(__DIR__, "fixtures/depbump")

  setup_all do
    work = workdir("docker")
    # the node and the developer's checkout are separate directories, as in production
    for side <- ["node", "dev"] do
      copy(Path.join(@fx, "app"), Path.join([work, side, "app"]))
      copy(Path.join(@fx, "dep_v1"), Path.join([work, side, "dep"]))
      mix!(["deps.get"], Path.join([work, side, "app"]))
      mix!(["compile"], Path.join([work, side, "app"]))
    end

    app = Path.join([work, "node", "app"])
    dev = Path.join([work, "dev", "app"])
    key = gen_key(work, dev, "alice")

    # a private CA, and a certificate for the names the host and the container use
    File.write!(
      Path.join(work, "ext.cnf"),
      "subjectAltName = DNS:localhost, DNS:host.docker.internal, IP:127.0.0.1\n"
    )

    for args <- [
          ~w(req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=hc-e2e-ca -keyout ca.key -out ca.pem),
          ~w(req -newkey rsa:2048 -nodes -subj /CN=localhost -keyout key.pem -out leaf.csr),
          ~w(x509 -req -in leaf.csr -CA ca.pem -CAkey ca.key -CAcreateserial -days 2 -extfile ext.cnf -out cert.pem)
        ] do
      {_, 0} = cmd("openssl", args, work)
    end

    {_, 0} =
      cmd("docker", ["build", "-f", "docker/Dockerfile", "-t", "hotcode-ci:e2e", "."], root())

    tcp = free_port()
    http = free_port()

    node =
      start_node(
        app,
        [
          {"DEMO_PUBKEY", key.public},
          {"THRESHOLD", "1"},
          {"DEMO_STORE", Path.join(work, "store")},
          {"TCP_PORT", "#{tcp}"},
          {"DEPLOY_PORT", "#{http}"},
          {"DEPLOY_IP", "0.0.0.0"},
          {"TLS_CERT", Path.join(work, "cert.pem")},
          {"TLS_KEY", Path.join(work, "key.pem")},
          {"ALLOWED", "DepApp,Fxdep"}
        ],
        [tcp, http]
      )

    on_exit(fn ->
      stop_node(node)
      File.rm_rf(work)
    end)

    File.chmod!(work, 0o777)
    {:ok, work: work, dev: dev, key: key, tcp: tcp, http: http}
  end

  defp docker(ctx, args) do
    cmd_stdout(
      "docker",
      [
        "run",
        "--rm",
        "--add-host",
        "host.docker.internal:host-gateway",
        "-e",
        "HC_KEY",
        "-v",
        "#{ctx.work}:/work",
        "hotcode-ci:e2e" | args
      ],
      ctx.work,
      [{"HC_KEY", File.read!(ctx.key.private)}]
    )
  end

  test "a container signs with a secret and pushes over https; a private CA is verified", ctx do
    sock = connect(ctx.tcp)
    assert ask(sock) =~ "greet=v1"

    # a v2 build of the dependency, in the project
    File.rm_rf!(Path.join([ctx.work, "dev", "dep"]))
    copy(Path.join(@fx, "dep_v2"), Path.join([ctx.work, "dev", "dep"]))
    mix!(["compile"], ctx.dev)

    cert = Path.join(ctx.work, "ca.pem")
    patch = Path.join(ctx.work, "patch.hcp")

    {_, 0} =
      cmd_stdout(
        "mix",
        [
          "hotcode.build",
          "https://localhost:#{ctx.http}",
          "--out",
          patch,
          "--key",
          ctx.key.private,
          "--cacert",
          cert
        ],
        ctx.dev
      )

    File.chmod!(patch, 0o666)
    target = "https://host.docker.internal:#{ctx.http}"

    {out, 0} = docker(ctx, ["describe", "/work/patch.hcp", "--json"])
    assert %{"envelope" => %{"signatures" => 0, "audience" => "e2e"}} = Hotcode.JSON.decode!(out)

    {out, 0} = docker(ctx, ["sign", "/work/patch.hcp", "--key", "env:HC_KEY", "--yes", "--json"])
    assert %{"signatures" => 1} = Hotcode.JSON.decode!(out)

    # without the CA the node is not trusted: unreachable (3), nothing sent
    {_, 3} = docker(ctx, ["push", "/work/patch.hcp", target, "--key", "env:HC_KEY"])
    assert ask(sock) =~ "greet=v1"

    {out, 0} =
      docker(ctx, [
        "push",
        "/work/patch.hcp",
        target,
        "--key",
        "env:HC_KEY",
        "--cacert",
        "/work/ca.pem",
        "--json"
      ])

    assert %{"ok" => true, "status" => "deployed"} = Hotcode.JSON.decode!(out)
    assert ask(sock) =~ "greet=v2"

    # the same envelope again is a replay: refused (4)
    {out, 4} =
      docker(ctx, [
        "push",
        "/work/patch.hcp",
        target,
        "--key",
        "env:HC_KEY",
        "--cacert",
        "/work/ca.pem",
        "--json"
      ])

    assert %{"error" => %{"kind" => "refused"}} = Hotcode.JSON.decode!(out)
  end
end
