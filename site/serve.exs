#!/usr/bin/env elixir
# Serves site/_out/ the way GitHub Pages does, under the same base path.
#
#     HOTCODE_SITE_BASE=/hotcode/ elixir site/serve.exs [--port 4040]
#
# Open http://localhost:4040/hotcode/ (or / when no base is set).

Mix.install([
  {:bandit, "~> 1.12"},
  {:plug, "~> 1.20"}
])

defmodule Site.Static do
  @behaviour Plug
  import Plug.Conn

  @out Path.expand("_out", __DIR__)

  def init(base), do: base

  def call(conn, base) do
    case strip_base(conn.request_path, base) do
      {:ok, rest} -> serve(conn, rest)
      :error -> not_found(conn)
    end
  end

  defp strip_base(path, base) do
    prefix = String.trim_trailing(base, "/")

    cond do
      path == prefix -> {:ok, ""}
      String.starts_with?(path, base) -> {:ok, String.replace_prefix(path, base, "")}
      true -> :error
    end
  end

  defp serve(conn, rest) do
    parts = rest |> String.split("/", trim: true)

    if ".." in parts do
      not_found(conn)
    else
      file = Path.join([@out | parts])

      cond do
        File.regular?(file) ->
          send_file(conn, file)

        File.dir?(file) and (rest == "" or String.ends_with?(rest, "/")) ->
          index = Path.join(file, "index.html")
          if File.regular?(index), do: send_file(conn, index), else: not_found(conn)

        File.dir?(file) ->
          conn |> put_resp_header("location", conn.request_path <> "/") |> send_resp(301, "")

        true ->
          not_found(conn)
      end
    end
  end

  defp send_file(conn, file) do
    conn
    |> put_resp_content_type(MIME.from_path(file))
    |> send_resp(200, File.read!(file))
  end

  defp not_found(conn) do
    page = Path.join(@out, "404.html")
    body = if File.regular?(page), do: File.read!(page), else: "not found"
    conn |> put_resp_content_type("text/html") |> send_resp(404, body)
  end
end

{opts, _} = OptionParser.parse!(System.argv(), strict: [port: :integer])
port = Keyword.get(opts, :port, 4040)

base =
  System.get_env("HOTCODE_SITE_BASE", "/")
  |> then(&if String.starts_with?(&1, "/"), do: &1, else: "/" <> &1)
  |> then(&if String.ends_with?(&1, "/"), do: &1, else: &1 <> "/")

{:ok, _} = Bandit.start_link(plug: {Site.Static, base}, port: port)
IO.puts("serving site/_out at http://localhost:#{port}#{base}")
Process.sleep(:infinity)
