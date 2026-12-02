defmodule Demo.AppMod do
  @moduledoc "Application callback of a test app. One static worker and a DynamicSupervisor."
  use Application

  @impl true
  def start(_type, _args) do
    echo = Application.get_env(:hotcode_test, :echo_mod, Hotcode.Demo.Echo)
    extra = Application.get_env(:hotcode_test, :extra_children, [])

    Supervisor.start_link(
      [
        %{id: :echo, start: {echo, :start_link, [nil]}},
        {DynamicSupervisor, name: Demo.AppDyn, strategy: :one_for_one}
      ] ++ extra,
      strategy: :one_for_one,
      name: Demo.AppSup
    )
  end
end
