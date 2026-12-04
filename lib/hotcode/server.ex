if Code.ensure_loaded?(Plug.Router) do
  defmodule Hotcode.Server do
    @moduledoc """
    HTTP endpoint for deploys. Requires the optional `:plug` and `:bandit` deps.

        GET  /manifest                  what this node runs (for diffing)
        GET  /status
        GET  /spread                    the spread of a release, as this node sees the cluster
        POST /promote                   body = signed promote (Hotcode.Spread.promote/1)
        POST /resume                    body = signed resume (Hotcode.Spread.resume/1)
        POST /plan[?scope=local]        body = signed envelope; dry run
        POST /deploy[?scope=local]      body = signed envelope; `&wait_for_old_code=MS` waits
                                        for processes on displaced code first (`Hotcode.Drain`)
        POST /rollback[?scope=local]

    Two independent checks guard every deploy:

      1. **Request authentication**: each request carries a fresh Ed25519
         signature by a trusted key over method, path, timestamp and body hash
         (`x-hotcode-key`, `x-hotcode-sig`, `x-hotcode-ts`). It expires after a
         minute and cannot be replayed. This keeps strangers from even reading
         `/manifest`.
      2. **Envelope verification** inside `Hotcode.Loader`: signatures from
         `threshold` trusted keys over the exact patch, audience, expiry, replay
         counter, base code and module policy. See `Hotcode.Trust`.

    The transport is never trusted with a secret: there is none. Anyone who can
    reach the port and holds no trusted private key learns nothing and runs
    nothing. Refused requests are rate-limited and audited. Off loopback the server
    refuses to start without TLS.
    """

    use Plug.Router

    alias Hotcode.{Audit, Guard, Loader, Manifest, Rollout, Trust}

    plug(:authenticate)
    plug(:match)
    plug(:dispatch)

    get("/manifest", do: json(conn, 200, Manifest.local()))
    get("/status", do: json(conn, 200, %{nodes: Rollout.status_cluster(opts(conn))}))
    get("/spread", do: json(conn, 200, Hotcode.Spread.status()))

    post "/resume" do
      case Hotcode.Spread.resume(conn.assigns.body) do
        {:ok, info} -> json(conn, 200, info)
        {:error, reason} -> json(conn, 422, %{error: reason})
      end
    end

    post "/promote" do
      case Hotcode.Spread.promote(conn.assigns.body) do
        {:ok, info} -> json(conn, 200, info)
        {:error, reason} -> json(conn, 422, %{error: reason})
      end
    end

    post "/plan" do
      case Loader.plan_binary(conn.assigns.body) do
        {:ok, plan} -> json(conn, 200, plan)
        {:error, reason} -> json(conn, 422, %{error: reason})
      end
    end

    post "/deploy" do
      case Rollout.deploy_cluster(conn.assigns.body, opts(conn)) do
        {:ok, results} -> json(conn, 200, %{ok: true, nodes: Map.new(results)})
        {:error, failure} -> json(conn, 409, %{ok: false, failure: failure})
      end
    end

    # Authorized like a deploy: the body is a signed rollback statement, so one stolen
    # request key cannot undo a deploy that needed `threshold` signers.
    post "/rollback" do
      Audit.record(:rollback_requested, %{by: conn.assigns.signer})
      json(conn, 200, %{nodes: Rollout.rollback_cluster(conn.assigns.body, opts(conn))})
    end

    match(_, do: json(conn, 404, %{error: "not found"}))

    # The one unauthenticated route: hands out a single-use challenge. It reveals
    # nothing, is bounded in memory and expires in 30 s.
    defp authenticate(%{method: "GET", request_path: "/challenge"} = conn, _) do
      conn |> json(200, %{nonce: Guard.issue_nonce()}) |> Plug.Conn.halt()
    end

    defp authenticate(conn, _) do
      # Cheap checks first: nothing is read from the socket until the caller names a
      # key we trust and a fresh timestamp. Unauthenticated garbage therefore costs
      # us almost nothing, and (deliberately) does not feed the lockout, so an
      # anonymous client cannot lock out the real operators.
      with :ok <- not_manually_locked(),
           [fp] <- Plug.Conn.get_req_header(conn, "x-hotcode-key"),
           true <- Trust.known_key?(fp),
           [sig] <- Plug.Conn.get_req_header(conn, "x-hotcode-sig"),
           [nonce] <- Plug.Conn.get_req_header(conn, "x-hotcode-nonce"),
           true <- Guard.nonce_live?(nonce),
           [len] <- Plug.Conn.get_req_header(conn, "x-hotcode-length"),
           {len, ""} <- Integer.parse(len),
           true <- len >= 0 and len <= body_cap(conn),
           [sha] <- Plug.Conn.get_req_header(conn, "x-hotcode-body-sha256"),
           # the signature covers the claimed length and hash, so it is checked BEFORE
           # a single body byte is read: without a trusted key nothing is ever buffered
           {:ok, signer} <-
             Trust.verify_request(fp, sig, nonce, conn.method, signed_path(conn), len, sha),
           {:ok, body, conn} <- Plug.Conn.read_body(conn, length: len + 1),
           true <- byte_size(body) == len and Hotcode.Hash.sha256(body) == sha do
        conn |> Plug.Conn.assign(:body, body) |> Plug.Conn.assign(:signer, signer)
      else
        {:error, :locked} ->
          conn |> json(423, %{error: "locked"}) |> Plug.Conn.halt()

        _other ->
          # identical answer for every failure: no oracle for which part was wrong
          Audit.record(:rejected, %{stage: :request_auth, remote: remote(conn)}, file: false)
          conn |> json(401, %{error: "unauthorized"}) |> Plug.Conn.halt()
      end
    end

    defp not_manually_locked do
      case Guard.check() do
        {:error, :locked} = e -> e
        _ -> :ok
      end
    end

    # only patches are big; everything else is a handful of bytes
    defp body_cap(%{request_path: path}) when path in ["/deploy", "/plan"], do: 64 * 1024 * 1024
    defp body_cap(_), do: 64 * 1024

    defp signed_path(conn),
      do:
        if(conn.query_string == "",
          do: conn.request_path,
          else: conn.request_path <> "?" <> conn.query_string
        )

    defp remote(conn), do: conn.remote_ip |> :inet.ntoa() |> to_string()

    defp opts(conn) do
      q = Plug.Conn.fetch_query_params(conn).query_params
      scope_opts(q) ++ wait_opts(q)
    end

    # `?wait_for_old_code=MS`: see `Hotcode.Drain` (capped at its maximum)
    defp wait_opts(q) do
      case Integer.parse(q["wait_for_old_code"] || "") do
        {ms, ""} when ms >= 0 -> [wait_for_old_code: min(ms, Hotcode.Drain.max_wait_ms())]
        _ -> []
      end
    end

    defp scope_opts(q) do
      case q["scope"] do
        "local" -> [scope: :local]
        "canary" -> [scope: :canary] ++ canary_count(q["canary"]) ++ canary_region(q)
        _ -> [scope: :cluster]
      end
    end

    defp canary_count(text) do
      case Integer.parse(text || "") do
        {n, ""} when n > 0 -> [canary: n]
        _ -> []
      end
    end

    defp canary_region(%{"canary_region" => region}) when is_binary(region),
      do: [canary_region: region]

    defp canary_region(_q), do: []

    defp json(conn, status, data) do
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Hotcode.JSON.encode!(jsonable(data)))
    end

    defp jsonable(%{} = m) when not is_struct(m),
      do: Map.new(m, fn {k, v} -> {key(k), jsonable(v)} end)

    # a node's answer: the CLI and operators tell a refusal from a success by these shapes
    defp jsonable({:ok, value}), do: %{ok: true, result: jsonable(value)}
    defp jsonable({:error, reason}), do: %{ok: false, error: jsonable(reason)}

    defp jsonable(l) when is_list(l), do: Enum.map(l, &jsonable/1)
    defp jsonable(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v), do: v
    defp jsonable(v) when is_atom(v), do: key(v)
    defp jsonable(v), do: inspect(v)

    defp key(k) when is_binary(k), do: k

    defp key(k) when is_atom(k),
      do:
        if(String.starts_with?(Atom.to_string(k), "Elixir."),
          do: inspect(k),
          else: Atom.to_string(k)
        )

    defp key(k), do: inspect(k)
  end
end
