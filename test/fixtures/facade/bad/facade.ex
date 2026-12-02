defmodule Demo.Facade do
  def call, do: Demo.BadLoad.hi()
end

defmodule Demo.BadLoad do
  # a NEW module whose load hook FAILS (think: the native library cannot be loaded)
  @on_load :boot
  def boot, do: {:error, :native_library_missing}
  def hi, do: :never
end
