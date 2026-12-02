defmodule Demo.AppMod do
  @moduledoc "A start/2 that fails: the deploy must be undone."
  use Application

  @impl true
  def start(_type, _args), do: {:error, :boom}
end
