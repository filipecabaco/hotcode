# Hotcode adoption audit: a read-only scan of an Elixir project.
#
#     elixir skills/hotcode/scripts/audit.exs PROJECT_DIR [--json] [--all] [--exclude DIR]...
#
# It reads source, config and deployment files and prints, grouped by hazard, what a hot
# deploy with Hotcode would trip on, with file:line and a one-line fix, plus the clues about
# how the project is deployed. It never writes to the project. Built-ins only (no Mix.install),
# so it runs with plain `elixir` on Elixir 1.17 or later.
#
# The scan is textual: a finding is a lead to read, not a verdict. Comments and heredocs
# (@moduledoc, @doc, ~H""" templates) are skipped.

defmodule HotcodeAudit do
  @skip_dirs ~w(deps _build node_modules .git .elixir_ls .expert .lexical cover tmp test
                .hex .mix .cache target dist .svelte-kit .next .turbo .venv vendor)

  # hazard => {severity, title, fix, restart_only?}
  @hazards %{
    application_callback:
      {:warn, "Application callback module",
       "any change to this module is blocked (:application_callback); keep it tiny and move logic out, or ship it with a restart",
       true},
    app_start_side_effect:
      {:info, "side effect in Application.start/2",
       "runs once at boot; a hot deploy never re-runs it (use a Hotcode.Hook after_deploy/1 to redo it)",
       true},
    inline_root_supervisor:
      {:info, "children listed inline in Application.start/2",
       "adding or removing a top-level child needs a restart; move the list into a Supervisor module with init/1",
       true},
    closure_kept:
      {:warn, "anonymous function or local capture that may be kept",
       "if it is stored (state, opts of a long-lived process, ETS, persistent_term, a message), use &Mod.fun/n or {M, F, A}",
       false},
    telemetry_closure:
      {:warn, ":telemetry handler attached with a closure or local capture",
       "attach &__MODULE__.handle/4 (an external capture); telemetry detaches a handler whose module was replaced twice",
       false},
    logger_closure:
      {:warn, "logger filter or handler given a closure or local capture",
       "pass &__MODULE__.filter/2 (external capture)", false},
    handler_closure:
      {:warn, "handler registered as fn for a route, socket or event",
       "a library that keeps it in each connection or in a registry calls it after the second deploy of this module: :badfun; pass &Mod.fun/n",
       false},
    local_loop:
      {:warn, "process loop that calls itself locally",
       "call __MODULE__.name(...) so the loop moves to new code; until then a deploy of this module is refused while it runs (:lingering_old_code)",
       false},
    plain_process:
      {:info, "plain process (spawn / Task.start / start_child with fn)",
       "not migrated; while it runs on displaced code the next deploy of its module is refused (:lingering_old_code)",
       false},
    ets_plain:
      {:info, "plain :ets.new table",
       "rows are not migrated and the table dies with its owner; use Hotcode.Table if rows change shape or must outlive a replaced owner",
       false},
    ets_restricted:
      {:warn, ":protected or :private ETS table",
       "Hotcode.Table needs :public; keep it plain (rebuild or flush in after_deploy/1) or make it public",
       false},
    persistent_term:
      {:info, ":persistent_term write",
       "not migrated; a value written at boot keeps its old shape after a deploy (re-put it in Hotcode.Hook.after_deploy/1)",
       false},
    supervisor_init_side_effect:
      {:warn, "side effect in a Supervisor init/1",
       "a deploy that changes this supervisor runs init/1 again; move :ets.new/persistent_term/attach into a worker or Application.start/2",
       false},
    terminate_closes:
      {:warn, "terminate/2 closes a socket, port or OS process without Hotcode.Swap.swapping?/0",
       "wrap the close in `unless Hotcode.Swap.swapping?()`", false},
    nif:
      {:warn, "NIF or @on_load module",
       "replacing it is blocked; ship a new module beside the old one (NIF facade) or restart",
       true},
    port_or_os_process:
      {:info, "port or external OS process owned by a process",
       "never swap or restart the owner (the OS process dies with it); upgrade it in place only",
       false},
    protocol_impl:
      {:warn, "protocol implementation outside your prefixes (defimpl or @derive)",
       "it is not shipped in a patch (:protocol_impl_not_shipped); changes to it need a release",
       true},
    compile_time_config:
      {:info, "value read at compile time",
       "a patch carries the value of the machine that built it: build in the release's toolchain and config, MIX_ENV=prod",
       false},
    external_resource:
      {:info, "file embedded at compile time",
       "the patch build must have the same file; content changes ship as module changes", false},
    priv_runtime:
      {:info, "reads priv/ at runtime",
       "a patch carries beams only: priv/ files (static assets, templates, migrations) change only with a release",
       true},
    process_dictionary:
      {:info, "Process.put (process dictionary)",
       "not migrated; keep long-lived state in the callback state instead", false},
    agent:
      {:warn, "Agent",
       "Agent state is never migrated; convert to a GenServer if its shape changes", false},
    hosted_behaviour:
      {:warn, "behaviour hosted by a library",
       "list the host in config :hotcode, hosts: [...] or its code_change/state migration is skipped; see the hazard reference",
       false},
    gen_statem:
      {:info, "gen_statem",
       "use Hotcode.Versioned does not fit (it is a GenServer); write code_change/4 by hand",
       false},
    phoenix_process:
      {:info, "Phoenix channel or LiveView",
       "a deploy runs the module's code_change/3 on the socket; without one a new assign is not added: use Hotcode.Versioned, vsn: N, gen_server: false, or read new assigns with defaults",
       false},
    module_registry:
      {:warn, "module list read from the .app file",
       "a hot-loaded module is not in Application.spec(app, :modules); build such registries from Hotcode.Loader.modules(app) and rebuild them in after_deploy/1 when report.new or report.removed is set",
       false},
    dynamic_children:
      {:info, "dynamic or :temporary child",
       "Hotcode.Swap cannot replace it; it can only be upgraded in place", false},
    cross_node:
      {:info, "call or message across nodes",
       "during a roll both releases must understand it: change formats in three releases (readers, writers gated by Hotcode.Cluster.applied?/1, cleanup)",
       false},
    jobs:
      {:info, "job queue or scheduler",
       "a long job runs displaced code; veto deploys while jobs run (Hotcode.Hook.before_deploy/1) or drain first",
       false},
    existing_code_change:
      {:info, "hand-written code_change",
       "keep it, or port its steps to Hotcode.Versioned upgrade/2 and downgrade/2", false},
    hotcode_in_use:
      {:info, "already uses Hotcode", "check the module is covered by tests (Hotcode.Test)",
       false}
  }

  @order ~w(application_callback app_start_side_effect inline_root_supervisor
            closure_kept telemetry_closure logger_closure handler_closure local_loop
            plain_process supervisor_init_side_effect terminate_closes nif port_or_os_process
            ets_restricted ets_plain persistent_term protocol_impl compile_time_config
            external_resource priv_runtime process_dictionary agent hosted_behaviour gen_statem
            phoenix_process module_registry dynamic_children cross_node jobs existing_code_change
            hotcode_in_use)a

  # -- entry point ---------------------------------------------------------------------------

  def main(argv) do
    {opts, args, _} =
      OptionParser.parse(argv,
        strict: [json: :boolean, all: :boolean, exclude: :keep, max: :integer, help: :boolean]
      )

    case {opts[:help], args} do
      {true, _} ->
        usage(0)

      {_, [dir]} ->
        root = Path.expand(dir)

        unless File.dir?(root) do
          IO.puts(:stderr, "not a directory: #{root}")
          System.halt(2)
        end

        t0 = System.monotonic_time(:millisecond)
        excludes = Keyword.get_values(opts, :exclude)
        report = run(root, excludes)
        report = Map.put(report, :elapsed_ms, System.monotonic_time(:millisecond) - t0)

        if opts[:json],
          do: IO.puts(json(report)),
          else: print(report, if(opts[:all], do: :infinity, else: opts[:max] || 8))

      _ ->
        usage(2)
    end
  end

  defp usage(code) do
    IO.puts(
      :stderr,
      "usage: elixir audit.exs PROJECT_DIR [--json] [--all] [--max N] [--exclude DIR]..."
    )

    System.halt(code)
  end

  # -- the scan ------------------------------------------------------------------------------

  def run(root, excludes \\ []) do
    files = walk(root, root, MapSet.new(excludes), [])
    sources = Enum.filter(files, &source?(Path.relative_to(&1, root)))

    parsed =
      sources
      |> Task.async_stream(&parse(root, &1), ordered: true, timeout: 60_000)
      |> Enum.map(fn {:ok, p} -> p end)

    prefixes = prefixes(parsed)
    own = MapSet.new(Enum.map(prefixes, & &1.prefix))

    findings =
      parsed
      |> Enum.flat_map(&scan_file(&1, own))
      |> Enum.sort_by(&{order_index(&1.hazard), &1.file, &1.line})

    %{
      project: root,
      scanned_files: length(sources),
      shape: shape(root, files, parsed),
      prefixes: prefixes,
      findings: findings,
      summary: summary(findings)
    }
  end

  defp order_index(h), do: Enum.find_index(@order, &(&1 == h)) || 999

  defp walk(root, dir, excludes, acc) do
    case File.ls(dir) do
      {:ok, names} ->
        Enum.reduce(names, acc, fn name, acc ->
          path = Path.join(dir, name)
          rel = Path.relative_to(path, root)

          cond do
            File.dir?(path) and not symlink?(path) ->
              if name in @skip_dirs or MapSet.member?(excludes, name) or
                   MapSet.member?(excludes, rel),
                 do: acc,
                 else: walk(root, path, excludes, acc)

            regular?(path) ->
              [path | acc]

            true ->
              acc
          end
        end)

      _ ->
        acc
    end
  end

  defp symlink?(path), do: match?({:ok, %File.Stat{type: :symlink}}, File.lstat(path))

  # a regular file itself, not a symlink to one (lstat): a link may point outside the project or
  # at a device
  defp regular?(path), do: match?({:ok, %File.Stat{type: :regular}}, File.lstat(path))

  # A source file larger than this is read only up to it: a scan reads text, and one generated
  # or hostile file must not make it slow or large.
  @max_file_bytes 2_000_000

  defp read_capped(path, max \\ @max_file_bytes) do
    with true <- regular?(path),
         {:ok, {:ok, bin}} <- File.open(path, [:read, :binary, :raw], &:file.read(&1, max)) do
      bin
    else
      _ -> ""
    end
  end

  # .ex/.exs under a lib/ directory (any depth: umbrellas, path deps, monorepos); not
  # scripts, configs or tests, which are not shipped in a patch
  defp source?(rel) do
    ext = Path.extname(rel)
    parts = Path.split(rel)

    (ext == ".ex" or ext == ".exs") and "lib" in parts and Path.basename(rel) != "mix.exs" and
      not String.contains?("/" <> rel, "/lib/mix/")
  end

  # -- parsing: lines, heredocs, comments, modules, function blocks ------------------------

  defp parse(root, path) do
    raw = read_capped(path)

    lines = raw |> String.split("\n") |> code_lines()
    modules = modules(lines)
    %{file: Path.relative_to(path, root), lines: lines, modules: modules}
  end

  # [{line_no, indent, code}] with heredoc content and comments blanked out
  defp code_lines(lines) do
    {out, _} =
      lines
      |> Enum.with_index(1)
      |> Enum.map_reduce(false, fn {line, n}, in_doc ->
        quotes = count_heredoc_quotes(line)

        cond do
          in_doc and quotes > 0 and rem(quotes, 2) == 1 -> {{n, 0, ""}, false}
          in_doc -> {{n, 0, ""}, true}
          quotes > 0 and rem(quotes, 2) == 1 -> {{n, indent(line), before_heredoc(line)}, true}
          true -> {{n, indent(line), strip_comment(line)}, false}
        end
      end)

    out
  end

  defp count_heredoc_quotes(line),
    do: length(Regex.scan(~r/"""|'''/, line))

  defp before_heredoc(line) do
    [head | _] = String.split(line, ~r/"""|'''/, parts: 2)
    strip_comment(head)
  end

  defp indent(line), do: byte_size(line) - byte_size(String.trim_leading(line))

  defp strip_comment(line) do
    if String.starts_with?(String.trim_leading(line), "#"),
      do: "",
      else: Regex.replace(~r/\s#(?!\{).*$/, line, "")
  end

  # [%{name, indent, from, to, uses}] from `defmodule X do` ... matching `end`
  defp modules(lines) do
    {done, stack} =
      Enum.reduce(lines, {[], []}, fn {n, ind, code}, {done, stack} ->
        cond do
          m = Regex.run(~r/^\s*defmodule\s+([A-Z][\w.]*)\s+do\b/, code) ->
            name =
              case stack do
                [%{name: parent} | _] -> parent <> "." <> Enum.at(m, 1)
                [] -> Enum.at(m, 1)
              end

            {done, [%{name: name, indent: ind, from: n, to: nil} | stack]}

          match?([%{indent: ^ind} | _], stack) and Regex.match?(~r/^\s*end\b/, code) ->
            [top | rest] = stack
            {[%{top | to: n} | done], rest}

          true ->
            {done, stack}
        end
      end)

    last = lines |> List.last() |> elem(0)
    Enum.map(stack, &%{&1 | to: last}) ++ done
  end

  defp module_at(%{modules: mods}, n) do
    mods
    |> Enum.filter(&(&1.from <= n and n <= &1.to))
    |> Enum.max_by(& &1.from, fn -> nil end)
  end

  defp module_lines(%{lines: lines}, mod),
    do: Enum.filter(lines, fn {n, _, _} -> n >= mod.from and n <= mod.to end)

  # the lines of each `def name(` clause: [{name, [line]}]
  defp defs(lines, kinds \\ ~w(def defp)) do
    idx = List.to_tuple(lines)
    size = tuple_size(idx)

    for i <- 0..(size - 1)//1,
        {_n, ind, code} = elem(idx, i),
        [_, kind, name] <- [Regex.run(~r/^\s*(defp?)\s+([a-z_][\w?!]*)\s*\(/, code)],
        kind in kinds do
      {name, block(idx, i, ind, size)}
    end
  end

  defp block(idx, i, ind, size) do
    Enum.reduce_while((i + 1)..(size - 1)//1, [elem(idx, i)], fn j, acc ->
      {_, jind, code} = line = elem(idx, j)

      cond do
        String.trim(code) == "" -> {:cont, acc}
        jind > ind -> {:cont, [line | acc]}
        jind == ind and Regex.match?(~r/^\s*end\b/, code) -> {:halt, [line | acc]}
        true -> {:halt, acc}
      end
    end)
    |> Enum.reverse()
  end

  # a statement that may span lines: join until the parentheses balance (at most 10 lines)
  defp statement(lines, n) do
    lines
    |> Enum.drop_while(fn {m, _, _} -> m < n end)
    |> Enum.take(10)
    |> Enum.reduce_while({"", 0}, fn {_, _, code}, {acc, depth} ->
      depth = depth + count(code, "(") - count(code, ")")
      acc = acc <> " " <> String.trim(code)
      if depth <= 0, do: {:halt, {acc, depth}}, else: {:cont, {acc, depth}}
    end)
    |> elem(0)
  end

  defp count(s, ch), do: length(String.split(s, ch)) - 1

  # -- hazard detection ----------------------------------------------------------------------

  @closure ~S"(?:fn\b|&\s*&\d|&[a-z_][\w?!]*/\d)"
  @kw_closure Regex.compile!(~S"(?<![\w:])([a-z_][\w?!]*):\s*" <> @closure)
  # keys whose function is called on the spot (Req `into:`, Cachex `fallback`, Ecto `with:` and
  # `message:`, Enum options), not kept by a long-lived process
  @kw_skip ~w(into fallback do else after rescue catch with message by sorter mapper)
  @map_closure Regex.compile!(~S"=>\s*" <> @closure)
  @default_closure Regex.compile!(~S"Keyword\.get\([^)]*,\s*" <> @closure)
  @store_closure Regex.compile!(
                   ~S"(?::ets\.insert(?:_new)?|:persistent_term\.put|Process\.put|GenServer\.cast|GenServer\.call|Process\.send_after|(?<![\w.])send)\(.*" <>
                     @closure
                 )
  @child_closure ~r/\{\s*(Task|Agent)\s*,\s*(fn\b|&)/
  @local_capture ~r/&(?!__MODULE__)([a-z_][\w?!]*)\/\d/

  defp scan_file(%{lines: lines} = file, own) do
    per_line =
      Enum.flat_map(lines, fn {n, _ind, code} ->
        if code == "", do: [], else: line_findings(file, n, code, own)
      end)

    per_line ++ module_findings(file) ++ block_findings(file)
  end

  defp line_findings(file, n, raw, own) do
    f = &finding(file, n, raw, &1)
    stmt = fn -> statement(file.lines, n) end
    # string contents blanked, so text inside messages and docs does not match code patterns
    code = Regex.replace(~r/"(?:[^"\\]|\\.)*"/, raw, "\"\"")
    telemetry_attach? = Regex.match?(~r/:telemetry\.attach(_many)?\(/, code)

    logger_attach? =
      Regex.match?(
        ~r/:logger\.(add_primary_filter|add_handler_filter|add_handler)\(|Logger\.add_translator\(/,
        code
      )

    [
      # closures kept
      closure_line(code) && f.(:closure_kept),
      Regex.match?(@child_closure, code) && f.(:closure_kept),
      Regex.match?(
        ~r/(?:^|[\s(])(ws|sse|websocket|socket|subscribe|register|on)\(?\s*"[^"]*"\s*,\s*fn\b/,
        raw
      ) && f.(:handler_closure),
      if(telemetry_attach? and closure_in?(stmt.()), do: f.(:telemetry_closure)),
      if(logger_attach? and closure_in?(stmt.()), do: f.(:logger_closure)),

      # plain processes
      Regex.match?(
        ~r/(?<![\w.])(spawn|spawn_link|spawn_monitor)\(\s*fn\b|Task\.start(_link)?\(\s*fn\b|Task\.Supervisor\.start_child\(/,
        code
      ) && f.(:plain_process),

      # ETS and persistent_term
      ets_line(code, f),
      Regex.match?(~r/:persistent_term\.put\(/, code) && f.(:persistent_term),

      # NIFs and ports
      Regex.match?(
        ~r/@on_load\b|:erlang\.load_nif\(|use Rustler\b|use Zig\b|use Rustler\.Precompiled/,
        code
      ) &&
        f.(:nif),
      Regex.match?(
        ~r/Port\.open\(|:erlang\.open_port\(|:exec\.run(_link)?\(|MuonTrap\.Daemon/,
        code
      ) &&
        f.(:port_or_os_process),

      # protocols
      protocol_line(code, own) && f.(:protocol_impl),

      # compile time
      Regex.match?(
        ~r/Application\.compile_env!?\(|^\s*@(?!doc|moduledoc|spec|type|impl|derive|external_resource)\w+\s+(Application\.(get|fetch)_env|System\.(get|fetch)_env|Mix\.env|Mix\.Project\.config)/,
        code
      ) && f.(:compile_time_config),
      Regex.match?(~r/@external_resource\b|^\s*@\w+\s+File\.read!?\(/, code) &&
        f.(:external_resource),

      # priv
      Regex.match?(
        ~r/:code\.priv_dir\(|Application\.app_dir\([^)]*priv|plug\s*\(?\s*Plug\.Static|cache_static_manifest/,
        raw
      ) && f.(:priv_runtime),

      # hidden state
      Regex.match?(~r/(?<![\w.])Process\.put\(/, code) && f.(:process_dictionary),
      Regex.match?(~r/^\s*use Agent\b|(?<![\w.])Agent\.start(_link)?\(/, code) && f.(:agent),

      # hosted behaviours and special processes
      Regex.match?(
        ~r/^\s*use (GenStage|Broadway|Postgrex\.ReplicationConnection|Postgrex\.SimpleConnection|ThousandIsland\.Handler)\b|@behaviou?r\s+:(gen_event|ranch_protocol|gen_smtp_server_session)\b|:gen_server\.enter_loop\(/,
        code
      ) && f.(:hosted_behaviour),
      Regex.match?(~r/@behaviou?r\s+:gen_statem\b|^\s*use GenStateMachine\b/, code) &&
        f.(:gen_statem),
      Regex.match?(
        ~r/^\s*use Phoenix\.(Channel|LiveView|LiveComponent)\b|^\s*use \w+Web,\s*:(live_view|channel|live_component)\b/,
        code
      ) && f.(:phoenix_process),
      Regex.match?(
        ~r/:application\.get_key\([^)]*:modules|Application\.spec\([^)]*:modules/,
        code
      ) && f.(:module_registry),
      Regex.match?(~r/restart:\s*:temporary|DynamicSupervisor\.start_child\(/, code) &&
        f.(:dynamic_children),
      Regex.match?(
        ~r/:erpc\.(call|cast|multicall|send_request)|:rpc\.(call|cast|multicall|abcast)|GenRpc\.|:gen_rpc\.|Node\.spawn|GenServer\.(call|cast)\(\s*\{[^}]*,\s*node|:global\.(send|register_name|whereis_name)|FLAME\.(call|cast)/,
        code
      ) && f.(:cross_node),
      Regex.match?(~r/^\s*use (Oban\.Worker|Oban\.Pro\.Worker|Quantum)\b/, code) && f.(:jobs),
      Regex.match?(~r/^\s*def code_change\(/, code) && f.(:existing_code_change),
      Regex.match?(
        ~r/use Hotcode\.(Versioned|Table)\b|Hotcode\.Swap\.|@behaviour Hotcode\.Hook\b/,
        code
      ) &&
        f.(:hotcode_in_use)
    ]
    |> Enum.filter(&is_map/1)
  end

  defp closure_line(code) do
    kw =
      Regex.scan(@kw_closure, code)
      |> Enum.any?(fn [_, key] -> key not in @kw_skip end)

    kw or Regex.match?(@map_closure, code) or Regex.match?(@default_closure, code) or
      Regex.match?(@store_closure, code)
  end

  defp closure_in?(stmt),
    do: Regex.match?(~r/\bfn\b/, stmt) or Regex.match?(@local_capture, stmt)

  defp ets_line(code, f) do
    if Regex.match?(~r/:ets\.new\(/, code) do
      if Regex.match?(~r/:protected|:private/, code),
        do: f.(:ets_restricted),
        else: f.(:ets_plain)
    end
  end

  @std_protocols ~w(Enumerable Collectable Inspect String.Chars List.Chars JSON.Encoder)

  defp protocol_line(code, own) do
    cond do
      m = Regex.run(~r/^\s*defimpl\s+([A-Z][\w.]*)/, code) ->
        foreign?(Enum.at(m, 1), own)

      m = Regex.run(~r/^\s*@derive\s+(.*)$/, code) ->
        Regex.scan(~r/(?<![\w.])([A-Z][\w]*(?:\.[A-Z]\w*)*)/, Enum.at(m, 1))
        |> Enum.any?(fn [_, proto] -> foreign?(proto, own) end)

      true ->
        false
    end
  end

  defp foreign?(proto, own),
    do: proto in @std_protocols or not MapSet.member?(own, top(proto))

  defp top(name), do: name |> String.split(".") |> hd()

  # findings that depend on the module a line is in
  defp module_findings(file) do
    Enum.flat_map(file.modules, fn mod ->
      lines = module_lines(file, mod)
      own = Enum.filter(lines, fn {n, _, _} -> module_at(file, n) == mod end)
      text = Enum.map_join(own, "\n", &elem(&1, 2))
      head = Enum.find(lines, fn {n, _, _} -> n == mod.from end)

      app? = Regex.match?(~r/^\s*use Application\b|^\s*@behaviou?r\s+Application\b/m, text)
      sup? = Regex.match?(~r/^\s*use Supervisor\b|^\s*@behaviou?r\s+:supervisor\b/m, text)

      app_findings =
        if app?, do: [finding(file, mod.from, elem(head, 2), :application_callback)], else: []

      start =
        if app? do
          for {name, block} <- defs(own, ~w(def)),
              name == "start",
              {n, _, code} <- block,
              hazard <- start_hazards(code),
              do: finding(file, n, code, hazard)
        else
          []
        end

      init =
        if sup? do
          for {name, block} <- defs(own, ~w(def)),
              name == "init",
              {n, _, code} <- block,
              Regex.match?(
                ~r/:ets\.new\(|:persistent_term\.put\(|:telemetry\.attach|Application\.put_env\(|:logger\.add|Logger\.add_backend|:syn\.(set_event_handler|add_node_to_scopes)/,
                code
              ),
              do: finding(file, n, code, :supervisor_init_side_effect)
        else
          []
        end

      app_findings ++ start ++ init
    end)
  end

  defp start_hazards(code) do
    [
      Regex.match?(
        ~r/:ets\.new\(|:persistent_term\.put\(|:telemetry\.attach|:logger\.(add|set)|Logger\.add_backend|Application\.put_env\(|:syn\.set_event_handler|\.attach\(\)|\.install\(\)|\.warm!?\(\)|\.init\(\)/,
        code
      ) && :app_start_side_effect,
      # a bare `Supervisor.start_link(children | [...])`; `MyApp.Supervisor.start_link([])` is the fix
      Regex.match?(~r/(?<![\w.])Supervisor\.start_link\(\s*(children|\[)/, code) &&
        :inline_root_supervisor
    ]
    |> Enum.filter(&is_atom/1)
    |> Enum.reject(&(&1 == false))
  end

  # findings that need a whole function: local loops and terminate/2
  defp block_findings(file) do
    all = Enum.map_join(file.lines, "\n", &elem(&1, 2))

    Enum.flat_map(defs(file.lines), fn {name, [{n, _, head} | rest]} ->
      body = Enum.map_join(rest, "\n", &elem(&1, 2))
      whole = head <> "\n" <> body
      name_re = Regex.escape(name)

      loop =
        cond do
          not Regex.match?(
            ~r/\breceive\b|:gen_tcp\.(accept|recv)\(|:gen_udp\.recv\(|:ssl\.(transport_accept|recv)\(|:socket\.(accept|recv|recvfrom|recvmsg)\(/,
            body
          ) ->
            []

          not Regex.match?(~r/(?<![\w.:&])#{name_re}\(/, body) ->
            []

          # `receive ... after 0` drains a mailbox and returns: not a process's main loop
          Regex.match?(~r/after\s+0\s*->/, body) ->
            []

          # started as a process in this file (spawn(fn -> loop(...)), proc_lib, Task): its main loop
          Regex.match?(
            ~r/(spawn\w*|proc_lib\.\w+|Task\.[\w.]+)\(.*(\b#{name_re}\(|:#{name_re}\b)/,
            all
          ) ->
            [finding(file, n, head, :local_loop)]

          # recurses locally around a receive or accept, but nothing here shows it is the
          # main loop of a long-lived process: a lead, not a warning
          true ->
            [%{finding(file, n, head, :local_loop) | severity: :info}]
        end

      term =
        if name == "terminate" and
             Regex.match?(
               ~r/:gen_tcp\.close|:ssl\.close|:gen_udp\.close|:socket\.close|Port\.close|:exec\.stop|ThousandIsland\.Socket\.close|:ranch\.stop_listener/,
               whole
             ) and not String.contains?(whole, "swapping?"),
           do: [finding(file, n, head, :terminate_closes)],
           else: []

      loop ++ term
    end)
  end

  defp finding(file, n, code, hazard) do
    {severity, _title, fix, _restart} = Map.fetch!(@hazards, hazard)
    text = code |> String.trim() |> String.slice(0, 140)
    %{hazard: hazard, severity: severity, file: file.file, line: n, text: text, fix: fix}
  end

  # -- module prefixes -----------------------------------------------------------------------

  defp prefixes(parsed) do
    parsed
    |> Enum.flat_map(fn %{modules: mods} -> mods end)
    |> Enum.map(&top(&1.name))
    |> Enum.reject(&(&1 in ["Mix"]))
    |> Enum.frequencies()
    |> Enum.map(fn {p, c} -> %{prefix: p, modules: c} end)
    |> Enum.sort_by(&(-&1.modules))
  end

  # -- deployment shape ----------------------------------------------------------------------

  defp shape(root, files, parsed) do
    rel = fn path -> Path.relative_to(path, root) end
    named = fn pattern -> Enum.filter(files, &Regex.match?(pattern, Path.basename(&1))) end
    read = fn path -> (File.stat!(path).size < 512_000 && read_capped(path)) || "" end

    mix_files = named.(~r/^mix\.exs$/)
    mix_text = Enum.map_join(mix_files, "\n", read)
    lock_text = Enum.map_join(named.(~r/^mix\.lock$/), "\n", read)

    deps =
      Regex.scan(~r/\{:([a-z_0-9]+)\s*,/, mix_text) |> Enum.map(&Enum.at(&1, 1)) |> Enum.uniq()

    locked = Regex.scan(~r/^\s*"([a-z_0-9]+)":/m, lock_text) |> Enum.map(&Enum.at(&1, 1))
    has = fn dep -> dep in deps or dep in locked end

    dockerfiles = named.(~r/^(Dockerfile.*|.*\.Dockerfile|Containerfile)$/)
    docker = Enum.map(dockerfiles, &dockerfile(rel.(&1), read.(&1)))
    fly = named.(~r/^fly.*\.toml$/) |> Enum.map(&fly(rel.(&1), read.(&1)))

    workflows =
      files
      |> Enum.filter(&String.contains?(&1, "/.github/workflows/"))
      |> Enum.filter(&String.ends_with?(&1, [".yml", ".yaml"]))

    ci = ci(workflows, rel, read)
    pins = pins(root, docker, ci)

    yaml = Enum.filter(files, &String.ends_with?(&1, [".yml", ".yaml"]))

    k8s =
      Enum.filter(
        yaml,
        &Regex.match?(~r/^kind:\s*(Deployment|StatefulSet|DaemonSet)/m, read.(&1))
      )

    infra =
      Enum.filter(files, &String.ends_with?(&1, [".ts", ".tf", ".json", ".yml", ".yaml"]))
      |> Enum.reject(&String.contains?(&1, ["/assets/", "/priv/", "/.github/"]))

    ecs =
      Enum.find(infra, &Regex.match?(~r/TaskDefinition|aws_ecs_|FARGATE|ecs\.Service/, read.(&1)))

    systemd = named.(~r/\.service$/)
    rel_env = Enum.find(files, &String.ends_with?(&1, "rel/env.sh.eex"))
    rel_env_text = (rel_env && read.(rel_env)) || ""
    runtime = Enum.find(files, &String.ends_with?(&1, "config/runtime.exs"))
    runtime_text = (runtime && read.(runtime)) || ""

    priv_static = Enum.any?(files, &String.contains?(&1, "/priv/static/"))
    migrations = Enum.count(files, &String.contains?(&1, "/priv/repo/migrations/"))

    %{
      mix_projects: Enum.map(mix_files, rel),
      umbrella: String.contains?(mix_text, "apps_path"),
      release:
        Regex.match?(~r/releases:\s*(\[|releases\(\))|def releases|defp releases/, mix_text),
      strip_beams: strip_beams(mix_text),
      library: String.contains?(mix_text, "package:") and not String.contains?(mix_text, "mod:"),
      desktop_or_cli:
        Enum.filter(
          [
            Enum.any?(files, &String.contains?(&1, "/src-tauri/")) && "src-tauri/",
            has.("ex_tauri") && "ex_tauri",
            (has.("burrito") or String.contains?(mix_text, "Burrito.wrap")) && "burrito",
            String.contains?(mix_text, "ampoule") && "ampoule",
            Regex.match?(~r/escript:\s*(\[|escript\(\))/, mix_text) && "escript"
          ],
          &is_binary/1
        ),
      elixir_requirement:
        (Regex.run(~r/elixir:\s*"([^"]+)"/, mix_text) || [nil, nil]) |> Enum.at(1),
      deps:
        Enum.filter(
          ~w(phoenix phoenix_live_view plug_cowboy cowboy bandit thousand_island libcluster
             dns_cluster libcluster_postgres syn horde gen_rpc oban oban_pro broadway gen_stage
             quantum rustler cachex ecto_sql postgrex flame hotcode credo igniter jason stream_data),
          has
        ),
      web_server:
        cond do
          has.("plug_cowboy") or (has.("cowboy") and not has.("bandit")) -> "cowboy"
          has.("bandit") -> "bandit"
          true -> nil
        end,
      clustering:
        Enum.filter(~w(libcluster dns_cluster libcluster_postgres syn horde gen_rpc), has),
      dockerfiles: docker,
      fly: fly,
      kubernetes: Enum.map(k8s, rel),
      ecs: ecs && rel.(ecs),
      systemd: Enum.map(systemd, rel),
      distribution: distribution(rel_env_text),
      runtime_exs: runtime && rel.(runtime),
      hotcode_configured: String.contains?(runtime_text, "config :hotcode"),
      priv_static: priv_static,
      ecto_migrations: migrations,
      ci: ci,
      toolchain: pins,
      phoenix_web_prefix: web_prefix(parsed)
    }
  end

  defp strip_beams(mix_text) do
    case Regex.run(~r/strip_beams:\s*(\w+)/, mix_text) do
      [_, v] -> v
      nil -> "default (true)"
    end
  end

  defp web_prefix(parsed) do
    names = parsed |> Enum.flat_map(& &1.modules) |> Enum.map(&top(&1.name)) |> MapSet.new()
    for p <- names, MapSet.member?(names, p <> "Web"), do: p
  end

  defp dockerfile(path, text) do
    %{
      file: path,
      from: Regex.scan(~r/^FROM\s+(\S+)/mi, text) |> Enum.map(&Enum.at(&1, 1)),
      args:
        Regex.scan(~r/^ARG\s+((?:ELIXIR|OTP|ERLANG|ERTS)[A-Z_]*)=(\S+)/m, text)
        |> Enum.map(fn [_, k, v] -> "#{k}=#{v}" end),
      mix_release: String.contains?(text, "mix release"),
      volumes: Regex.scan(~r/^VOLUME\s+(.+)$/m, text) |> Enum.map(&Enum.at(&1, 1)),
      expose: Regex.scan(~r/^EXPOSE\s+(.+)$/m, text) |> Enum.map(&Enum.at(&1, 1))
    }
  end

  defp fly(path, text) do
    get = fn key ->
      case Regex.run(~r/^\s*#{key}\s*=\s*(.+)$/m, text) do
        [_, v] -> String.trim(v)
        nil -> nil
      end
    end

    %{
      file: path,
      auto_stop_machines: get.("auto_stop_machines"),
      min_machines_running: get.("min_machines_running"),
      mounts: Regex.match?(~r/^\s*\[\[?mounts\]\]?/m, text),
      processes: Regex.match?(~r/^\s*\[processes\]/m, text),
      release_command: get.("release_command"),
      primary_region: get.("primary_region")
    }
  end

  defp ci(workflows, rel, read) do
    texts = Enum.map(workflows, &{rel.(&1), read.(&1)})

    %{
      workflows: Enum.map(texts, &elem(&1, 0)),
      otp:
        texts
        |> Enum.flat_map(fn {_, t} ->
          Regex.scan(~r/(?:otp-version|OTP_VERSION)['"]?\s*:\s*['"]?([\w.\-]+)/, t)
        end)
        |> Enum.map(&Enum.at(&1, 1))
        |> Enum.uniq(),
      elixir:
        texts
        |> Enum.flat_map(fn {_, t} ->
          Regex.scan(~r/(?:elixir-version|ELIXIR_VERSION)['"]?\s*:\s*['"]?([\w.\-]+)/, t)
        end)
        |> Enum.map(&Enum.at(&1, 1))
        |> Enum.uniq(),
      uses:
        texts
        |> Enum.flat_map(fn {_, t} -> Regex.scan(~r/uses:\s*['"]?([^\s'"#]+)/, t) end)
        |> Enum.map(&Enum.at(&1, 1))
        |> Enum.uniq()
        |> Enum.sort()
    }
  end

  # every place that pins OTP or Elixir; a patch must be built with exactly the release's pair
  defp pins(root, docker, ci) do
    tool = fn file, pattern ->
      path = Path.join(root, file)

      if regular?(path) do
        Regex.scan(pattern, read_capped(path))
        |> Enum.map(fn [_, k, v] -> {norm_tool(k), file, v} end)
      else
        []
      end
    end

    from_docker =
      Enum.flat_map(docker, fn d ->
        args =
          Enum.flat_map(d.args, fn a ->
            [k, v] = String.split(a, "=", parts: 2)

            cond do
              String.starts_with?(k, "ELIXIR") -> [{:elixir, d.file, v}]
              String.starts_with?(k, ["OTP", "ERLANG"]) -> [{:otp, d.file, v}]
              true -> []
            end
          end)

        images =
          Enum.flat_map(d.from, fn img ->
            e = Regex.run(~r/elixir:(\d+\.\d+(?:\.\d+)?)/, img)
            o = Regex.run(~r/(?:erlang|otp)-(\d+(?:\.\d+)*)/, img)
            [e && {:elixir, d.file, Enum.at(e, 1)}, o && {:otp, d.file, Enum.at(o, 1)}]
          end)
          |> Enum.filter(& &1)

        args ++ images
      end)

    all =
      tool.("mise.toml", ~r/^\s*(erlang|elixir)\s*=\s*"([^"]+)"/m) ++
        tool.(".mise.toml", ~r/^\s*(erlang|elixir)\s*=\s*"([^"]+)"/m) ++
        tool.(".tool-versions", ~r/^(erlang|elixir)\s+(\S+)/m) ++
        from_docker ++
        Enum.map(ci.otp, &{:otp, ".github/workflows", &1}) ++
        Enum.map(ci.elixir, &{:elixir, ".github/workflows", &1})

    for kind <- [:otp, :elixir], into: %{} do
      found =
        for {^kind, file, v} <- all, not String.contains?(v, "$"), do: %{file: file, value: v}

      values = found |> Enum.map(&norm_version(kind, &1.value)) |> Enum.uniq()
      {kind, %{pins: found, agree: length(values) <= 1}}
    end
  end

  defp norm_tool("erlang"), do: :otp
  defp norm_tool("elixir"), do: :elixir

  # "1.19.7-otp-28" -> "1.19.7"; OTP kept as written
  defp norm_version(:elixir, v), do: v |> String.split("-") |> hd()
  defp norm_version(:otp, v), do: v

  defp distribution(text) do
    %{
      release_distribution:
        (Regex.run(~r/RELEASE_DISTRIBUTION=?"?(\w+)/, text) || [nil, nil]) |> Enum.at(1),
      cookie_from_env: String.contains?(text, "RELEASE_COOKIE"),
      tls_dist: String.contains?(text, "inet_tls"),
      ipv6: String.contains?(text, "inet6")
    }
  end

  # -- summary and output --------------------------------------------------------------------

  defp summary(findings) do
    %{
      block: Enum.count(findings, &(&1.severity == :block)),
      warn: Enum.count(findings, &(&1.severity == :warn)),
      info: Enum.count(findings, &(&1.severity == :info)),
      by_hazard: findings |> Enum.frequencies_by(& &1.hazard)
    }
  end

  def print(r, max) do
    s = r.shape
    say = &IO.puts/1

    say.("Hotcode audit of #{r.project}")
    say.("#{r.scanned_files} source files under lib/ scanned in #{r.elapsed_ms} ms (read only)\n")
    say.("DEPLOYMENT SHAPE (clues; confirm with the human)")

    say.(
      "  mix projects:   #{Enum.join(s.mix_projects, ", ")}#{if s.umbrella, do: " (umbrella)", else: ""}"
    )

    say.(
      "  release:        #{yn(s.release)}; strip_beams: #{s.strip_beams}#{if s.library, do: "; looks like a LIBRARY (package:, no mod:)", else: ""}"
    )

    if s.desktop_or_cli != [],
      do: say.("  desktop/CLI:    #{Enum.join(s.desktop_or_cli, ", ")} (not a hot-deploy target)")

    say.("  elixir req:     #{s.elixir_requirement || "?"}")
    say.("  toolchain OTP:  #{pins_text(s.toolchain.otp)}")
    say.("  toolchain Elixir: #{pins_text(s.toolchain.elixir)}")

    Enum.each(s.dockerfiles, fn d ->
      say.(
        "  docker:         #{d.file}: FROM #{Enum.join(d.from, ", ")}#{if d.mix_release, do: "; mix release", else: ""}#{if d.volumes != [], do: "; VOLUME #{Enum.join(d.volumes, " ")}", else: ""}"
      )
    end)

    Enum.each(s.fly, fn f ->
      say.(
        "  fly:            #{f.file}: auto_stop_machines=#{f.auto_stop_machines || "-"} min_machines_running=#{f.min_machines_running || "-"} mounts=#{yn(f.mounts)}#{if f.release_command, do: " release_command", else: ""}#{if f.processes, do: " [processes]", else: ""}"
      )

      if f.min_machines_running in ["0", nil] and
           f.auto_stop_machines not in [nil, "false", "\"off\"", "'off'"] and
           not f.mounts,
         do:
           say.(
             "                  -> scale to zero without a volume: patches are lost when a machine stops"
           )
    end)

    if s.kubernetes != [],
      do: say.("  kubernetes:     #{Enum.join(Enum.take(s.kubernetes, 5), ", ")}")

    if s.ecs, do: say.("  ECS hint:       #{s.ecs}")
    if s.systemd != [], do: say.("  systemd:        #{Enum.join(s.systemd, ", ")}")

    d = s.distribution

    if d.release_distribution || d.cookie_from_env || d.tls_dist,
      do:
        say.(
          "  distribution:   RELEASE_DISTRIBUTION=#{d.release_distribution || "?"} cookie_from_env=#{yn(d.cookie_from_env)} tls=#{yn(d.tls_dist)} ipv6=#{yn(d.ipv6)}"
        )

    say.("  clustering:     #{list(s.clustering)}")
    say.("  web server:     #{s.web_server || "none found"}")
    say.("  notable deps:   #{list(s.deps)}")

    say.(
      "  runtime.exs:    #{s.runtime_exs || "MISSING (create config/runtime.exs)"}#{if s.hotcode_configured, do: " (has config :hotcode)", else: ""}"
    )

    say.("  priv/static:    #{yn(s.priv_static)}; Ecto migrations: #{s.ecto_migrations}")

    say.(
      "  CI workflows:   #{length(s.ci.workflows)}; actions: #{list(Enum.take(s.ci.uses, 12))}"
    )

    say.("\nMODULE PREFIXES (candidates for allowed_prefixes)")

    Enum.each(
      r.prefixes,
      &say.("  #{String.pad_trailing(&1.prefix, 28)} #{&1.modules} module(s)")
    )

    if s.phoenix_web_prefix != [],
      do:
        say.(
          "  note: #{Enum.map_join(s.phoenix_web_prefix, ", ", &"\"#{&1}\" does not match #{&1}Web")}: list both"
        )

    say.("\nHAZARDS")

    r.findings
    |> Enum.group_by(& &1.hazard)
    |> Enum.sort_by(fn {h, _} -> order_index(h) end)
    |> Enum.each(fn {hazard, fs} ->
      {sev, title, fix, restart?} = Map.fetch!(@hazards, hazard)

      say.(
        "\n[#{sev}] #{hazard}: #{title} (#{length(fs)})#{if restart?, do: " [restart-only]", else: ""}"
      )

      say.("  fix: #{fix}")
      say.("  ref: references/hazards.md##{hazard}")

      {shown, rest} = if max == :infinity, do: {fs, []}, else: Enum.split(fs, max)
      Enum.each(shown, &say.("  #{&1.file}:#{&1.line}  #{&1.text}"))
      if rest != [], do: say.("  ... and #{length(rest)} more (--all)")
    end)

    sum = r.summary
    say.("\nSUMMARY: #{sum.block} block, #{sum.warn} warn, #{sum.info} info")
    say.("A finding is a lead from a text scan: read the code before changing it.")
  end

  defp pins_text(%{pins: []}), do: "no pin found"

  defp pins_text(%{pins: pins, agree: agree}) do
    Enum.map_join(pins, ", ", &"#{&1.file}=#{&1.value}") <>
      if(agree,
        do: "",
        else: "  <- DIFFER: a patch must be built with exactly the release's pair"
      )
  end

  defp yn(true), do: "yes"
  defp yn(_), do: "no"
  defp list([]), do: "none"
  defp list(xs), do: Enum.join(xs, ", ")

  # -- a small JSON encoder (Elixir 1.17 has no JSON module) ---------------------------------

  def json(nil), do: "null"
  def json(true), do: "true"
  def json(false), do: "false"
  def json(a) when is_atom(a), do: json(Atom.to_string(a))
  def json(n) when is_integer(n) or is_float(n), do: to_string(n)

  def json(s) when is_binary(s) do
    escaped =
      s
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")
      |> String.replace("\n", "\\n")
      |> String.replace("\r", "\\r")
      |> String.replace("\t", "\\t")
      |> then(&Regex.replace(~r/[\x00-\x1f]/, &1, fn c -> "\\u00" <> Base.encode16(c) end))

    "\"" <> escaped <> "\""
  end

  def json(l) when is_list(l), do: "[" <> Enum.map_join(l, ",", &json/1) <> "]"

  def json(m) when is_map(m),
    do: "{" <> Enum.map_join(m, ",", fn {k, v} -> json(to_string(k)) <> ":" <> json(v) end) <> "}"
end

HotcodeAudit.main(System.argv())
