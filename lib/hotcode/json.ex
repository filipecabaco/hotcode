defmodule Hotcode.JSON do
  @moduledoc false
  # `JSON` is in Elixir from 1.18. On 1.17 (OTP 26 has no `:json` either) this module uses
  # Jason, an optional dependency your application then has to list. Only the three functions
  # Hotcode needs; same shapes on both.

  if Code.ensure_loaded?(JSON) do
    defdelegate encode!(term), to: JSON
    defdelegate decode(binary), to: JSON
    defdelegate decode!(binary), to: JSON
  else
    defdelegate encode!(term), to: Jason
    defdelegate decode(binary), to: Jason
    defdelegate decode!(binary), to: Jason
  end
end
