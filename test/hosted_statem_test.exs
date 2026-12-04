defmodule Hotcode.HostedStatemTest do
  @moduledoc """
  A `gen_statem` host (like `Postgrex.ReplicationConnection`) listed in `hosts:` with key
  readers: the deploy finds the process by its hosted user module in the `{state_name, data}`
  state, suspends it, and `:sys.change_code` runs the host's `code_change/4`, which forwards to
  the user module. And back on rollback.
  """
  use ExUnit.Case, async: false

  alias Hotcode.Fixtures.StatemHost
  alias Hotcode.Loader

  setup_all do
    {:ok,
     v1: Hotcode.Test.build("test/fixtures/statem/v1", version: "statem-v1").binary,
     v2: Hotcode.Test.build("test/fixtures/statem/v2", version: "statem-v2").binary}
  end

  setup do
    reset()
    Application.put_env(:hotcode, :hosts, [{StatemHost, :mod, :state}])

    on_exit(fn ->
      Application.delete_env(:hotcode, :hosts)
      reset()
    end)

    :ok
  end

  defp reset do
    Loader.reset()
    :code.purge(Demo.StatemUser)
    :code.delete(Demo.StatemUser)
    :code.purge(Demo.StatemUser)
  end

  defp deploy(bin) do
    {:ok, bundle} = Hotcode.Bundle.unpack(bin)
    Loader.deploy(bundle)
  end

  test "the host's code_change/4 runs the user module's, up and down", ctx do
    {:ok, _} = deploy(ctx.v1)
    {:ok, pid} = StatemHost.start(Demo.StatemUser)
    assert StatemHost.bump(pid) == %{count: 1}

    assert {:ok, report} = deploy(ctx.v2)
    assert report.processes == 1
    assert {:connected, %{state: %{count: 1, step: 10}}} = :sys.get_state(pid)
    assert StatemHost.bump(pid) == %{count: 11, step: 10}

    assert {:ok, _} = Loader.rollback()
    assert {:connected, %{state: state}} = :sys.get_state(pid)
    assert state == %{count: 11}
    assert StatemHost.bump(pid) == %{count: 12}
  end
end
