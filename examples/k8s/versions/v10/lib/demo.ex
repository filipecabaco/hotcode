defmodule Demo do
  @moduledoc """
  A clustered Phoenix LiveView dashboard. Client pods hold websockets open and stream random
  readings; every reading is written to Postgres; every node reports what it runs once a second.
  Each release has its own colour, so a hot upgrade is visible at a glance.
  """

  @doc "The release that is answering."
  def version, do: 10
  def accent, do: "#f87171"
end
