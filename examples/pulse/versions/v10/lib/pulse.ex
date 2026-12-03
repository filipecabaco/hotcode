defmodule Pulse do
  @moduledoc """
  A small Phoenix Channels app. Clients join `room:lobby` and push `"inc"`; each gets back its
  own count and a checksum computed by a Rust NIF, and every request writes a row to Postgres.
  A ticker broadcasts a numbered tick to every client ten times a second.
  """

  @doc "The release that is answering. Ticks carry it, and replies from v2 on."
  def version, do: 10
end
