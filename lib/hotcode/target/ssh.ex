defmodule Hotcode.Target.SSH do
  @moduledoc """
  `ssh://[USER@]HOST[:SSH_PORT][?port=4747]`: any machine you can `ssh` to (VMs, bare metal,
  a bastion in front of a private network), through `ssh -L`.

      mix hotcode.deploy ssh://deploy@10.0.0.5 --key alice.key

  Uses your ssh configuration and agent (`~/.ssh/config` host aliases, jump hosts, keys);
  runs non-interactively (`BatchMode`), so a host that needs a password fails fast. The node
  you reach rolls the patch over its Erlang cluster.
  """
  @behaviour Hotcode.Target

  defstruct [:host, :user, :ssh_port, port: 4747]

  @impl true
  def parse("ssh://" <> _ = target) do
    case URI.parse(target) do
      %URI{host: host} = uri when is_binary(host) and host != "" ->
        query = URI.decode_query(uri.query || "")

        {:ok,
         %__MODULE__{
           host: host,
           user: uri.userinfo,
           ssh_port: uri.port,
           port: String.to_integer(query["port"] || "4747")
         }}

      _ ->
        :error
    end
  end

  def parse(_), do: :error

  @impl true
  def tunnel(t) do
    dest = if t.user, do: "#{t.user}@#{t.host}", else: t.host

    {:command,
     ["ssh", "-N", "-o", "ExitOnForwardFailure=yes", "-o", "BatchMode=yes"] ++
       if(t.ssh_port, do: ["-p", Integer.to_string(t.ssh_port)], else: []) ++
       ["-L", "{port}:127.0.0.1:#{t.port}", dest]}
  end
end
