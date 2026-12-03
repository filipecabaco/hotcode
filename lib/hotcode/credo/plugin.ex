if Code.ensure_loaded?(Credo.Plugin) do
  defmodule Hotcode.Credo.Plugin do
    @moduledoc """
    The Hotcode rules as a Credo plugin: one line in `.credo.exs`, no list of checks to keep up
    to date as the rules grow.

        # .credo.exs
        %{
          configs: [
            %{
              name: "default",
              plugins: [{Hotcode.Credo.Plugin, []}]
            }
          ]
        }

    `mix hotcode.credo.install` adds that line for you, and `mix hotcode.check` runs the rules
    without touching your configuration. To turn one rule off, disable it by name in your
    `checks`, the way you would any Credo check:

        checks: %{disabled: [{Hotcode.Credo.Check.NoNif, []}]}
    """

    import Credo.Plugin

    @config """
    %{configs: [%{name: "default", checks: #{inspect(Hotcode.Credo.checks())}}]}
    """

    @doc false
    def init(exec), do: register_default_config(exec, @config)
  end
end
