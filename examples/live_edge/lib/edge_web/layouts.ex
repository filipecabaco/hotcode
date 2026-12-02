defmodule EdgeWeb.Layouts do
  @moduledoc false
  use Phoenix.Component

  def root(assigns) do
    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="csrf-token" content={Plug.CSRFProtection.get_csrf_token()} />
        <title>edge</title>
        <script src="/assets/phoenix/phoenix.js"></script>
        <script src="/assets/lv/phoenix_live_view.js"></script>
        <script>
          const token = document.querySelector("meta[name='csrf-token']").content;
          const live = new window.LiveView.LiveSocket("/live", window.Phoenix.Socket, {
            params: {_csrf_token: token},
            hooks: {Push: {mounted() { this.handleEvent("push", (p) => { document.title = "seq " + p.seq }) }}}
          });
          live.connect();
        </script>
      </head>
      <body>{@inner_content}</body>
    </html>
    """
  end
end
