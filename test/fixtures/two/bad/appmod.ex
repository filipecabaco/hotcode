defmodule Demo.AppMod do
  @moduledoc "Application callback of a test app. v2 also starts a Box worker: only a restart of the app can apply it."
  use Application

  @impl true
  def start(_type, _args) do
    echo = Application.get_env(:hotcode_test, :echo_mod, Hotcode.Demo.Echo)
    extra = Application.get_env(:hotcode_test, :extra_children, [])

    Supervisor.start_link(
      [
        %{id: :echo, start: {echo, :start_link, [nil]}},
        %{id: :box, start: {Hotcode.Demo.Box, :start_link, [7]}},
        {DynamicSupervisor, name: Demo.AppDyn, strategy: :one_for_one}
      ] ++ extra,
      strategy: :one_for_one,
      name: Demo.AppSup
    )
  end
end
