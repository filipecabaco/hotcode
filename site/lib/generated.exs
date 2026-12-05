defmodule Site.Generated do
  @moduledoc false
  # The pages that are written from the code: the Credo rules, the test helpers, the checks the
  # node runs and the command reference. Each returns Markdown; nothing here is copied by hand
  # except the one-line introductions.

  alias Site.{Markdown, Source}

  @doc_dir "docs/guides"

  # -- Credo rules ---------------------------------------------------------------------------

  def credo_rules do
    rules =
      Source.wildcard("lib/hotcode/credo/check/*.ex")
      |> Enum.map(&Path.relative_to(&1, Source.root()))
      |> Enum.map(&parse_rule/1)
      |> Enum.sort_by(& &1.id)

    table = credo_table()
    samples = rule_samples()
    plugin_doc = Source.moduledoc(Source.ast!("lib/hotcode/credo/checks.ex"))

    rules =
      Enum.map(rules, fn rule ->
        case table[rule.short] do
          {finds, why} -> Map.merge(rule, %{finds: finds, why: why, samples: samples[rule.short]})
          nil -> Source.fail("#{rule.module} is missing from the table in Hotcode.Credo")
        end
      end)

    ids = Enum.map(rules, & &1.id)

    if ids != Enum.map(1..length(rules), &"HC#{String.pad_leading("#{&1}", 4, "0")}") do
      Source.fail(
        "Credo rule ids are not HC0001..HC#{length(rules)} without gaps: #{inspect(ids)}"
      )
    end

    summary =
      Enum.map_join(rules, "\n", fn r ->
        "| [#{r.id}](##{slug("#{r.id} #{r.short}")}) `#{r.short}` | #{r.finds} |"
      end)

    """
    # Credo rules

    #{Markdown.paragraph(plugin_doc, "Credo rules for code")}

    There are #{length(rules)} rules, #{hc_range(rules)}. Run them with no configuration, or add them to every `mix credo` run. Setup is in [Catching hot-deploy mistakes while you write the code](static-analysis.md#set-up).

    ```bash
    mix hotcode.check
    mix hotcode.credo.install
    ```

    #{Markdown.paragraph(plugin_doc, "The checks read source")}

    This page is built from the rule modules in `lib/hotcode/credo/check/` and the table in `Hotcode.Credo`, so it matches the code.

    | rule | what it catches |
    |---|---|
    #{summary}

    #{Enum.map_join(rules, "\n\n", &rule_markdown/1)}
    """
  end

  def credo_rule_count do
    length(Source.wildcard("lib/hotcode/credo/check/*.ex"))
  end

  defp hc_range(rules), do: "#{hd(rules).id} to #{List.last(rules).id}"

  defp upcase_first(<<c::utf8, rest::binary>>), do: String.upcase(<<c::utf8>>) <> rest
  defp upcase_first(other), do: other

  defp sentence(text) do
    text = upcase_first(text)
    if String.ends_with?(text, [".", "`)", ")"]), do: text, else: text <> "."
  end

  defp parse_rule(rel) do
    ast = Source.ast!(rel)

    {_, module} =
      Macro.prewalk(ast, nil, fn
        {:defmodule, _, [{:__aliases__, _, parts}, _]} = node, nil -> {node, parts}
        node, acc -> {node, acc}
      end)

    {_, opts} =
      Macro.prewalk(ast, nil, fn
        {:use, _, [{:__aliases__, _, [:Credo, :Check]}, opts]} = node, nil -> {node, opts}
        node, acc -> {node, acc}
      end)

    unless module && opts, do: Source.fail("#{rel} is not a Credo check module")

    explanations = Keyword.get(opts, :explanations, [])
    defaults = Keyword.get(opts, :param_defaults, [])

    %{
      id: Keyword.fetch!(opts, :id),
      module: Enum.join(module, "."),
      short: module |> List.last() |> to_string(),
      priority: Keyword.fetch!(opts, :base_priority),
      category: Keyword.fetch!(opts, :category),
      explanation: Keyword.fetch!(explanations, :check),
      params: Keyword.get(explanations, :params, []),
      defaults: Map.new(defaults, fn {k, v} -> {k, Macro.to_string(v)} end),
      file: rel
    }
  end

  defp credo_table do
    doc = Source.moduledoc(Source.ast!("lib/hotcode/credo/checks.ex"))

    ~r/^\| `Hotcode\.Credo\.Check\.(\w+)` \| (.*?) \| (.*) \|$/m
    |> Regex.scan(doc)
    |> Map.new(fn [_, name, finds, why] -> {name, {finds, why}} end)
  end

  # The first source a rule flags and the first it leaves alone, from the rules' own tests.
  defp rule_samples do
    for rel <- ["test/credo/checks_test.exs", "test/credo/more_checks_test.exs"],
        Source.exists?(rel),
        reduce: %{} do
      acc ->
        {_, found} =
          Macro.prewalk(Source.ast!(rel), acc, fn
            {:describe, _, [name, [do: body]]} = node, found when is_binary(name) ->
              {node,
               Map.update(found, name, sample_pair(body), &Map.merge(&1, sample_pair(body)))}

            node, found ->
              {node, found}
          end)

        found
    end
  end

  defp sample_pair(body) do
    {_, tests} =
      Macro.prewalk(body, [], fn
        {:test, _, [title, [do: block]]} = node, acc when is_binary(title) ->
          {node, [{title, first_source(block)} | acc]}

        node, acc ->
          {node, acc}
      end)

    tests = Enum.reverse(tests)

    %{
      flagged: Enum.find_value(tests, fn {t, s} -> String.starts_with?(t, "flags") && s end),
      clean: Enum.find_value(tests, fn {t, s} -> String.starts_with?(t, "leaves") && s end)
    }
  end

  defp first_source({:__block__, _, [first | _]}), do: first_source(first)
  defp first_source({:|>, _, [left, _]}), do: first_source(left)
  defp first_source(text) when is_binary(text), do: String.trim(text)
  defp first_source(_), do: nil

  defp rule_markdown(rule) do
    explanation = rule.explanation |> String.trim() |> Markdown.fence_indented()
    has_code? = String.contains?(explanation, "```")

    """
    ## #{rule.id} `#{rule.short}`

    **Module** `#{rule.module}` · **Category** #{rule.category} · **Priority** #{rule.priority}

    **What it catches.** #{upcase_first(rule.finds)}

    **Why it breaks a hot deploy.** #{sentence(rule.why)}

    #{explanation}
    #{unless has_code?, do: samples_markdown(rule.samples)}
    #{params_markdown(rule)}
    """
  end

  defp samples_markdown(nil), do: ""

  defp samples_markdown(%{flagged: flagged, clean: clean}) do
    [
      flagged && "**Flagged** (from the rule's tests)\n\n```elixir\n#{flagged}\n```",
      clean && "**Left alone**\n\n```elixir\n#{clean}\n```"
    ]
    |> Enum.filter(& &1)
    |> Enum.join("\n\n")
  end

  defp params_markdown(%{params: []}), do: ""

  defp params_markdown(rule) do
    items =
      Enum.map_join(rule.params, "\n", fn {key, text} ->
        default = rule.defaults[key]
        suffix = if default, do: " Default: `#{default}`.", else: ""
        "* `#{key}:` #{text}#{suffix}"
      end)

    "**Options**\n\n#{items}"
  end

  # -- Test helpers ---------------------------------------------------------------------------

  def test_helpers do
    """
    # Test helpers

    ExUnit helpers to run a hot deploy inside your own test suite: build the next version of a module, deploy it into the test VM while your processes run, and assert that the deploy kept the process, migrated its state and left a way back. `Hotcode.Test.Cluster` does the same across real nodes on different versions.

    This page is built from the docs of `Hotcode.Test` and `Hotcode.Test.Cluster`. For a tour with explanations, read [Testing your hot deploys](testing.md).

    #{module_page("lib/hotcode/test.ex", "Hotcode.Test")}

    #{module_page("lib/hotcode/test/cluster.ex", "Hotcode.Test.Cluster")}
    """
  end

  defp module_page(rel, name) do
    ast = Source.ast!(rel)
    doc = Source.moduledoc(ast) || Source.fail("#{rel} has no moduledoc")

    functions =
      ast
      |> Source.functions()
      |> Enum.map_join("\n\n", fn fun ->
        code = fun.signature <> if(fun.spec, do: "\n@spec " <> fun.spec, else: "")
        body = fun.doc |> String.trim() |> Markdown.fence_indented() |> Markdown.demote(3)

        "### `#{fun.name}/#{fun.arity}`\n\n```elixir\n#{code}\n```\n\n#{body}"
      end)

    moduledoc = doc |> String.trim() |> Markdown.fence_indented() |> Markdown.demote(1)

    "## `#{name}`\n\n#{moduledoc}\n\n#{functions}"
  end

  # -- Checks we run --------------------------------------------------------------------------

  def checks do
    analyzer = Source.moduledoc(Source.ast!("lib/hotcode/analyzer.ex"))
    trust = Source.moduledoc(Source.ast!("lib/hotcode/trust.ex"))
    guard = Source.moduledoc(Source.ast!("lib/hotcode/guard.ex"))
    health = Source.moduledoc(Source.ast!("lib/hotcode/health.ex"))
    rollout = Source.moduledoc(Source.ast!("lib/hotcode/rollout.ex"))
    loader = Source.moduledoc(Source.ast!("lib/hotcode/loader.ex"))
    members = Source.moduledoc(Source.ast!("lib/hotcode/cluster/members.ex"))
    check_task = Source.moduledoc(Source.ast!("lib/mix/tasks/hotcode.check.ex"))

    shadow =
      "lib/hotcode/shadow.ex"
      |> Source.inline_comment_block("@moduledoc false")
      |> Enum.join("\n")
      |> String.split(~r/\n\s*\n/)
      |> Enum.take(4)
      |> Enum.join("\n\n")

    """
    # Checks we run

    A hot deploy is checked at several points: in your editor, in your tests, before a patch is built, when it reaches a node, before it is loaded, and after. This page lists them. Each section is built from the docs in the source, so it stays in step with the code.

    ## Before you ship

    ### Static checks

    #{credo_rule_count()} Credo rules read your source and flag what a hot deploy cannot handle. They are listed on [Credo rules](credo-rules.md).

    #{section_text(check_task, first: 2)}

    ### Test helpers

    `use Hotcode.Test` deploys the next version of your modules into the test VM and asserts that the process, its state and a way back survive. See [Test helpers](test-helpers.md).

    ### The adoption audit

    #{audit_section()}

    ## When a patch reaches a node

    ### Who may send it

    #{trust |> Markdown.section("What `verify/2` checks, in order") |> Markdown.fence_indented()}

    ### Brakes

    #{guard |> String.trim() |> Markdown.fence_indented() |> Markdown.demote(2)}

    ### Analyzer findings

    #{analyzer |> String.trim() |> Markdown.demote(2)}

    ### Preflight

    #{Markdown.paragraph(rollout, "Every node is asked for a preflight")}

    ### Checks on copies, before loading

    From the notes in `Hotcode.Shadow`:

    #{shadow}

    ### The deploy sequence

    #{loader |> Markdown.before("Which refusals") |> Markdown.fence_indented()}

    See [How it works](how-it-works.md#refused-before-or-after-loading) for which refusals come before loading and which after.

    ## After it loads

    ### Health gates

    #{health |> String.trim() |> Markdown.fence_indented()}

    #{Markdown.paragraph(rollout, "Rolls a patch across nodes one at a time")}

    ### Deadman rollback

    #{members |> Markdown.section("Deadman rollback") |> Markdown.fence_indented()}

    See [Clusters and mixed versions](clusters.md#deadman-rollback) for the whole story.
    """
  end

  defp section_text(doc, first: n) do
    doc
    |> String.trim()
    |> Markdown.fence_indented()
    |> String.split(~r/\n\s*\n/)
    |> Enum.take(n * 2)
    |> Enum.join("\n\n")
  end

  defp audit_section do
    rel = "skills/hotcode/scripts/audit.exs"
    intro = rel |> Source.leading_comment() |> Enum.join("\n") |> Markdown.fence_indented()
    hazards = Source.ast!(rel) |> Source.attribute(:hazards)

    unless is_map(hazards), do: Source.fail("no @hazards map found in #{rel}")

    rows =
      hazards
      |> Enum.map(fn {_key, {severity, title, fix, restart?}} ->
        {severity, title, fix, restart?}
      end)
      |> Enum.sort_by(fn {severity, title, _, _} -> {severity != :warn, title} end)
      |> Enum.map_join("\n", fn {severity, title, fix, restart?} ->
        "| #{cell(title)} | #{severity} | #{cell(fix)} | #{if restart?, do: "yes", else: "no"} |"
      end)

    """
    #{intro}

    It looks for these, and prints each with file, line and a one-line fix. A finding is a lead to read, not a verdict. The last column says whether a hot deploy cannot fix it and a release restart is needed. See [Using Hotcode with a coding agent](agent-skill.md).

    | finding | severity | what to do | needs a restart |
    |---|---|---|---|
    #{rows}
    """
  end

  defp cell(text),
    do: text |> String.replace("__MODULE__", "`__MODULE__`") |> String.replace("|", "\\|")

  # -- Command reference ----------------------------------------------------------------------

  @task_order ~w(gen_key build sign push deploy rollback status wait promote resume describe manifest
                 check credo.install install)

  def commands do
    tasks =
      Enum.map(@task_order, fn name ->
        rel = "lib/mix/tasks/hotcode.#{name}.ex"
        ast = Source.ast!(rel)
        task = "mix hotcode." <> name

        %{
          task: task,
          short: Source.shortdoc(ast) || Source.fail("#{rel} has no @shortdoc"),
          doc: Source.moduledoc(ast)
        }
      end)

    table = Enum.map_join(tasks, "\n", fn t -> "| `#{t.task}` | #{t.short} |" end)

    sections =
      Enum.map_join(tasks, "\n\n", fn t ->
        body =
          case t.doc do
            nil -> "Documented in the guides."
            doc -> doc |> String.trim() |> Markdown.fence_indented() |> Markdown.demote(2)
          end

        "### `#{t.task}`\n\n#{body}"
      end)

    """
    # Command reference

    Every command that talks to a node takes `--json`, `--key FILE` or `env:NAME`, and exits with a code that says what happened. This page is built from the command-line usage and the task docs in the source.

    ## The `hotcode` command

    A stand-alone command for what does not need your project: sign, push, inspect and roll back. It ships in the CI image ([Deploying from CI](ci.md)). `build` and `deploy` compile your code, so they stay Mix tasks.

    ```text
    #{cli_usage()}
    ```

    ## Mix tasks

    | task | what it does |
    |---|---|
    #{table}

    #{sections}
    """
  end

  # The usage text of the stand-alone command, as printed by `hotcode help`.
  defp cli_usage do
    text = Source.read!("lib/hotcode/cli/main.ex")

    case Regex.run(~r/IO\.puts\("""\n(.*?)\n\s*"""\)/s, text) do
      [_, usage] ->
        usage
        |> String.split("\n")
        |> Enum.map(&String.replace_prefix(&1, "    ", ""))
        |> Enum.reject(&String.contains?(&1, "\#{@version}"))
        |> Enum.join("\n")
        |> String.trim("\n")

      nil ->
        Source.fail("cannot find the usage text in lib/hotcode/cli/main.ex")
    end
  end

  @doc false
  def guides_dir, do: @doc_dir

  defp slug(text) do
    text
    |> String.downcase()
    |> String.replace(~r/[^a-z0-9 -]/, "")
    |> String.replace(" ", "-")
  end
end
