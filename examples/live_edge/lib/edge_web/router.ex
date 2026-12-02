defmodule EdgeWeb.Router do
  @moduledoc false
  use Phoenix.Router, helpers: false
  import Phoenix.LiveView.Router
  import Phoenix.Controller

  pipeline :browser do
    plug(:accepts, ["html"])
    plug(:fetch_session)
    plug(:fetch_live_flash)
    plug(:put_root_layout, html: {EdgeWeb.Layouts, :root})
    plug(:protect_from_forgery)
  end

  scope "/" do
    pipe_through(:browser)
    live("/", EdgeWeb.CounterLive)
  end
end
