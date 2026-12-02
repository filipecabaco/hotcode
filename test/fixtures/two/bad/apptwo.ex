defmodule Demo.AppTwo do
  @moduledoc "A second application whose new start/2 fails."
  use Application

  @impl true
  def start(_type, _args), do: {:error, :second_app_boom}
end
