defmodule Hotcode.Table.Keeper do
  @moduledoc false
  # Owns the registry of versioned tables and is the heir of every one of them: when the process
  # that owns a table dies or is replaced, the table moves here instead of disappearing, and the
  # next `Hotcode.Table.ensure/1` hands it to its new owner.
  use GenServer

  @registry Hotcode.Tables

  def start_link(_), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  def pid, do: Process.whereis(__MODULE__)

  def lookup(name) do
    case :ets.lookup(@registry, name) do
      [row] -> row
      [] -> nil
    end
  end

  def all, do: :ets.tab2list(@registry)

  def register(name, mod, vsn, tid), do: :ets.insert(@registry, {name, mod, vsn, tid})

  def unregister(name), do: :ets.delete(@registry, name)

  @doc "Hands the table the keeper holds to `pid`; `{:error, :not_orphaned}` when it holds none."
  def claim(name, pid), do: GenServer.call(__MODULE__, {:claim, name, pid})

  @impl true
  def init(nil) do
    # public: tables register from the processes that own them
    :ets.new(@registry, [:named_table, :public, :set])
    {:ok, nil}
  end

  @impl true
  def handle_call({:claim, name, pid}, _from, st) do
    reply =
      with {^name, _mod, _vsn, tid} <- lookup(name),
           true <- :ets.info(tid, :owner) == self() do
        :ets.give_away(tid, pid, {:hotcode_table, name})
        :ok
      else
        _ -> {:error, :not_orphaned}
      end

    {:reply, reply, st}
  end

  # the transfer message of a table whose owner went away: nothing to do, the registry knows it
  @impl true
  def handle_info({:"ETS-TRANSFER", _tid, _from, {:hotcode_table, _name}}, st), do: {:noreply, st}
  def handle_info(_other, st), do: {:noreply, st}
end
