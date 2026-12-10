defmodule Hotcode.Http3E2ETest do
  @moduledoc """
  HTTP/3 (QUIC over UDP) through hot deploys, with a real client and server: the `quic` package.
  It runs as a script with its own dependencies, because `quic` needs OTP 27 and Hotcode runs on 26.
  """
  use ExUnit.Case, async: false

  @moduletag :e2e
  @moduletag timeout: 300_000

  if String.to_integer(System.otp_release()) < 27,
    do: @moduletag(skip: "the quic package needs OTP 27")

  @script Path.expand("fixtures/http3/http3.exs", __DIR__)

  test "connections stay open, and answer with the new code, across deploys and a rollback" do
    {out, status} =
      System.cmd("elixir", [@script],
        stderr_to_stdout: true,
        # not `mix test`'s own: Mix.install builds its own project
        env: [{"MIX_ENV", nil}, {"MIX_BUILD_PATH", nil}, {"MIX_DEPS_PATH", nil}]
      )

    assert status == 0, out
    assert length(Regex.scan(~r/^ok: /m, out)) == 7, out
  end
end
