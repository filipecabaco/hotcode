defmodule Demo.WithOnLoad do
  @moduledoc "Risky when REPLACING the loaded one: a changed module with an @on_load hook."
  @on_load :boot
  def boot, do: :ok
  def hi, do: :hi_again
end
