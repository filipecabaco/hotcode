defmodule Site.Build do
  @moduledoc false

  alias Site.{Generated, Markdown, Source}

  @repo_url "https://github.com/filipecabaco/hotcode"
  @site_dir Path.expand("..", __DIR__)
  @out_dir Path.join(@site_dir, "_out")

  # Order here is the order of the sidebar and of the previous/next links.
  @pages [
    %{
      slug: "features",
      src: "docs/guides/features.md",
      label: "Features and support",
      group: "Get started"
    },
    %{
      slug: "getting-started",
      src: "docs/guides/getting-started.md",
      label: "Getting started",
      group: "Get started"
    },
    %{
      slug: "walkthrough",
      src: "docs/guides/walkthrough.md",
      label: "A change, step by step",
      group: "Get started"
    },
    %{
      slug: "agent-skill",
      src: "docs/guides/agent-skill.md",
      label: "With a coding agent",
      group: "Get started"
    },
    %{
      slug: "how-it-works",
      src: "docs/guides/how-it-works.md",
      label: "How it works",
      group: "How it works"
    },
    %{
      slug: "state-migration",
      src: "docs/guides/state-migration.md",
      label: "State migration",
      group: "How it works"
    },
    %{
      slug: "restart-free",
      src: "docs/guides/restart-free.md",
      label: "Replacing processes",
      group: "How it works"
    },
    %{slug: "udp", src: "docs/guides/udp.md", label: "UDP and HTTP/3", group: "How it works"},
    %{slug: "limits", src: "docs/guides/limits.md", label: "Limits", group: "How it works"},
    %{
      slug: "clusters",
      src: "docs/guides/clusters.md",
      label: "Clusters and mixed versions",
      group: "Clusters"
    },
    %{
      slug: "epidemic-rollout",
      src: "docs/guides/epidemic-rollout.md",
      label: "Large clusters",
      group: "Clusters"
    },
    %{slug: "operations", src: "docs/guides/operations.md", label: "Operations", group: "Run it"},
    %{slug: "ci", src: "docs/guides/ci.md", label: "Deploying from CI", group: "Run it"},
    %{
      slug: "containers",
      src: "docs/guides/containers.md",
      label: "Containers and Kubernetes",
      group: "Run it"
    },
    %{slug: "security", src: "docs/guides/security.md", label: "Security", group: "Run it"},
    %{
      slug: "troubleshooting",
      src: "docs/guides/troubleshooting.md",
      label: "Troubleshooting",
      group: "Run it"
    },
    %{
      slug: "testing",
      src: "docs/guides/testing.md",
      label: "Testing your deploys",
      group: "Test and check"
    },
    %{
      slug: "static-analysis",
      src: "docs/guides/static-analysis.md",
      label: "Catching mistakes early",
      group: "Test and check"
    },
    %{
      slug: "credo-rules",
      gen: :credo_rules,
      label: "Credo rules",
      group: "Test and check",
      desc: "all rules, what each catches, why it breaks a hot deploy, with examples",
      sources: ["lib/hotcode/credo/check/", "lib/hotcode/credo/checks.ex"]
    },
    %{
      slug: "test-helpers",
      gen: :test_helpers,
      label: "Test helpers",
      group: "Test and check",
      desc: "`Hotcode.Test` and `Hotcode.Test.Cluster`, from their docs",
      sources: ["lib/hotcode/test.ex", "lib/hotcode/test/cluster.ex"]
    },
    %{
      slug: "checks",
      gen: :checks,
      label: "Checks we run",
      group: "Test and check",
      desc:
        "analyzer findings, preflight, checks on copies, health gates, deadman rollback, the audit script",
      sources: [
        "lib/hotcode/analyzer.ex",
        "lib/hotcode/trust.ex",
        "lib/hotcode/guard.ex",
        "lib/hotcode/loader.ex",
        "lib/hotcode/shadow.ex",
        "lib/hotcode/health.ex",
        "skills/hotcode/scripts/audit.exs"
      ]
    },
    %{
      slug: "commands",
      gen: :commands,
      label: "Command reference",
      group: "Reference",
      desc: "the `hotcode` command and every `mix hotcode.*` task",
      sources: ["lib/hotcode/cli/main.ex", "lib/mix/tasks/"]
    },
    %{
      slug: "changelog",
      src: "CHANGELOG.md",
      label: "Changelog",
      group: "Reference",
      desc: "what changed, release by release"
    }
  ]

  def run do
    base = base_path()
    IO.puts("building the site, base path #{base}")

    File.rm_rf!(@out_dir)
    File.mkdir_p!(@out_dir)

    pages = @pages
    slugs = MapSet.new(pages, & &1.slug)
    descriptions = readme_descriptions()

    rendered =
      Enum.map(pages, fn page ->
        markdown = page_markdown(page)
        base_dir = if page[:src] in ["CHANGELOG.md", "README.md"], do: ".", else: "docs/guides"
        html = markdown |> Markdown.to_html() |> rewrite_links(base, base_dir, slugs, page.slug)
        {html, toc} = decorate(html)

        Map.merge(page, %{
          html: html,
          toc: toc,
          desc: page[:desc] || descriptions[page.slug] || ""
        })
      end)

    rendered
    |> Enum.with_index()
    |> Enum.each(fn {page, i} ->
      prev = if i > 0, do: Enum.at(rendered, i - 1)
      next = Enum.at(rendered, i + 1)
      write_doc(page, prev, next, rendered, base)
    end)

    write_docs_index(rendered, base)
    write_landing(rendered, base)
    write_not_found(base)
    copy_assets()
    File.write!(Path.join(@out_dir, ".nojekyll"), "")

    check_output(base)
    IO.puts("done: #{count_files()} files in #{Path.relative_to_cwd(@out_dir)}")
  end

  # -- configuration --------------------------------------------------------------------------

  defp base_path do
    base = System.get_env("HOTCODE_SITE_BASE", "/") |> String.trim()
    base = if String.starts_with?(base, "/"), do: base, else: "/" <> base
    if String.ends_with?(base, "/"), do: base, else: base <> "/"
  end

  # Open Graph and Twitter cards need absolute URLs: the origin the site is served from.
  defp site_origin do
    System.get_env("HOTCODE_SITE_ORIGIN", "https://filipecabaco.github.io")
    |> String.trim()
    |> String.trim_trailing("/")
  end

  # -- sources --------------------------------------------------------------------------------

  defp page_markdown(%{src: src}), do: Source.read!(src)
  defp page_markdown(%{gen: gen}), do: apply(Generated, gen, [])

  # The one-line description of each guide is the one in the README's documentation table.
  defp readme_descriptions do
    Source.read!("README.md")
    |> then(&Regex.scan(~r/^\| \[[^\]]+\]\(docs\/guides\/([a-z-]+)\.md\) \| (.*?) \|$/m, &1))
    |> Map.new(fn [_, slug, text] -> {slug, text} end)
  end

  # -- links ----------------------------------------------------------------------------------

  defp rewrite_links(html, base, base_dir, slugs, current) do
    Regex.replace(~r/href="([^"]*)"/, html, fn _, href ->
      ~s(href="#{resolve(href, base, base_dir, slugs, current)}")
    end)
  end

  defp resolve(href, base, base_dir, slugs, current) do
    cond do
      href == "" or String.starts_with?(href, "#") -> href
      Regex.match?(~r/^[a-z][a-z0-9+.-]*:/i, href) -> href
      true -> resolve_relative(href, base, base_dir, slugs, current)
    end
  end

  defp resolve_relative(href, base, base_dir, slugs, current) do
    {path, fragment} =
      case String.split(href, "#", parts: 2) do
        [path, fragment] -> {path, "#" <> fragment}
        [path] -> {path, ""}
      end

    target = base_dir |> Path.join(path) |> Path.expand("/") |> Path.relative_to("/")

    cond do
      slug = page_slug(target, slugs) ->
        base <> "docs/" <> slug <> "/" <> fragment

      Source.dir?(target) ->
        "#{@repo_url}/tree/main/#{target}#{fragment}"

      Source.exists?(target) ->
        "#{@repo_url}/blob/main/#{target}#{fragment}"

      true ->
        Source.fail("#{current}: link #{inspect(href)} points at #{target}, which does not exist")
    end
  end

  defp page_slug("CHANGELOG.md", slugs), do: if("changelog" in slugs, do: "changelog")

  defp page_slug(target, slugs) do
    case Regex.run(~r{^docs/guides/([a-z-]+)\.md$}, target) do
      [_, slug] -> if slug in slugs, do: slug
      nil -> nil
    end
  end

  # -- page decoration ------------------------------------------------------------------------

  @anchor ~r/<a href="#[^"]*"[^>]*class="anchor"><\/a>/

  # Wraps tables so they scroll on their own, and collects the h2 and h3 headings.
  defp decorate(html) do
    toc =
      ~r/<h([23]) id="([^"]+)">(.*?)<\/h\1>/s
      |> Regex.scan(html)
      |> Enum.map(fn [_, level, id, inner] ->
        %{
          level: String.to_integer(level),
          id: id,
          html: inner |> String.replace(@anchor, "") |> String.trim()
        }
      end)

    html =
      html
      |> String.replace(
        "<table>",
        ~s(<div class="table-wrap" role="region" aria-label="Scrollable table" tabindex="0"><table>)
      )
      |> String.replace("</table>", "</table></div>")

    {html, toc}
  end

  # -- writing pages --------------------------------------------------------------------------

  defp write_doc(page, prev, next, pages, base) do
    body =
      render("doc.html.eex",
        base: base,
        page: page,
        nav: nav(pages, page.slug, base),
        prev: prev,
        next: next,
        edit_url: edit_url(page),
        sources: Enum.map(page[:sources] || [], &{&1, source_url(&1)})
      )

    write(
      "docs/#{page.slug}/index.html",
      layout(base, page.label <> " · Hotcode", description(page), body, "docs", "docs/#{page.slug}/")
    )
  end

  defp edit_url(%{src: src}), do: "#{@repo_url}/blob/main/#{src}"
  defp edit_url(_), do: nil

  defp source_url(path) do
    kind = if String.ends_with?(path, "/"), do: "tree", else: "blob"
    unless Source.exists?(path), do: Source.fail("generated page names a missing source #{path}")
    "#{@repo_url}/#{kind}/main/#{path}"
  end

  defp description(%{desc: desc}) when desc != "" do
    desc |> Markdown.inline() |> strip_tags()
  end

  defp description(_), do: "Hotcode documentation"

  defp write_docs_index(pages, base) do
    groups =
      pages
      |> Enum.chunk_by(& &1.group)
      |> Enum.map(fn [first | _] = list -> {first.group, list} end)

    body =
      render("docs_index.html.eex",
        base: base,
        groups: groups,
        nav: nav(pages, nil, base),
        first: hd(pages),
        desc: fn page -> Markdown.inline(page.desc) end
      )

    write(
      "docs/index.html",
      layout(base, "Documentation · Hotcode", "Hotcode documentation", body, "docs", "docs/")
    )
  end

  defp write_landing(pages, base) do
    snippets = readme_snippets()

    body =
      render("landing.html.eex",
        base: base,
        repo: @repo_url,
        rule_count: Generated.credo_rule_count(),
        snippets: snippets,
        dev: dev_snippets(),
        pages: Map.new(pages, &{&1.slug, &1})
      )

    write(
      "index.html",
      layout(
        base,
        "Hotcode: update a running Elixir app without restarting it",
        "Hotcode ships a signed patch to running Elixir nodes without restarting them, so open connections and in-memory state are kept.",
        body,
        nil,
        ""
      )
    )
  end

  defp write_not_found(base) do
    body = render("not_found.html.eex", base: base)
    write("404.html", layout(base, "Page not found · Hotcode", "Page not found", body, nil, nil))
  end

  # The code blocks on the landing page come from the README, so they cannot drift.
  defp readme_snippets do
    section = Markdown.section(Source.read!("README.md"), "What it looks like")
    blocks = Regex.scan(~r/```(\w*)\n(.*?)```/s, section)

    cart =
      Enum.find_value(blocks, fn [_, lang, code] ->
        lang == "elixir" && String.trim_trailing(code)
      end) ||
        Source.fail("README.md: no Elixir example under \"What it looks like\"")

    commands =
      Enum.find_value(blocks, fn [_, lang, code] -> lang == "" && code end) ||
        Source.fail("README.md: no deploy commands under \"What it looks like\"")

    lines =
      commands
      |> String.split("\n")
      |> Enum.map(&String.replace(&1, ~r/\s{2,}#/, "  #"))

    pick = fn pattern, reject? ->
      Enum.find(lines, fn line ->
        String.match?(line, pattern) and not (reject? and String.contains?(line, "--dry-run"))
      end) ||
        Source.fail(
          "README.md: no command matching #{inspect(pattern)} under \"What it looks like\""
        )
    end

    code = fn lang, text -> Markdown.to_html("```#{lang}\n#{text}\n```") end

    %{
      cart: code.("elixir", cart),
      dry_run: code.("bash", pick.(~r/^mix hotcode\.deploy/, false) |> ensure_dry_run()),
      deploy: code.("bash", pick.(~r/^mix hotcode\.deploy/, true)),
      rollback: code.("bash", pick.(~r/^mix hotcode\.rollback/, false))
    }
  end

  # The development helpers section shows the first test in the testing guide and the
  # `mix hotcode.check` commands from the static analysis guide, read at build time.
  defp dev_snippets do
    test =
      first_block(
        Source.read!("docs/guides/testing.md"),
        "elixir",
        "docs/guides/testing.md: no Elixir example at the top"
      )

    check =
      Source.read!("docs/guides/static-analysis.md")
      |> Markdown.section("Set up")
      |> first_block("", "docs/guides/static-analysis.md: no `mix hotcode.check` commands in \"Set up\"")

    unless String.contains?(check, "mix hotcode.check"),
      do: Source.fail("docs/guides/static-analysis.md: the first command block is not mix hotcode.check")

    %{
      test: Markdown.to_html("```elixir\n#{test}\n```"),
      check: Markdown.to_html("```bash\n#{check}\n```")
    }
  end

  defp first_block(text, lang, error) do
    Regex.scan(~r/```(\w*)\n(.*?)```/s, text)
    |> Enum.find_value(fn [_, l, code] -> l == lang && String.trim_trailing(code) end) ||
      Source.fail(error)
  end

  defp ensure_dry_run(line) do
    if String.contains?(line, "--dry-run"),
      do: line,
      else: Source.fail("README.md: the first deploy command is not the dry run")
  end

  # -- templates ------------------------------------------------------------------------------

  defp render(template, assigns) do
    EEx.eval_file(Path.join([@site_dir, "templates", template]), assigns: assigns)
  end

  # `path` is the page's place under the base path ("" for the landing page), used for the
  # absolute URLs Open Graph needs; nil for a page with no fixed address (the 404 page).
  defp layout(base, title, description, body, current, path) do
    site = site_origin() <> base

    render("layout.html.eex",
      base: base,
      site: site,
      url: path && site <> path,
      title: title,
      description: description,
      body: body,
      repo: @repo_url,
      current: current
    )
  end

  defp nav(pages, current, base) do
    pages
    |> Enum.chunk_by(& &1.group)
    |> Enum.map_join("\n", fn [first | _] = group ->
      links =
        Enum.map_join(group, "\n", fn page ->
          aria = if page.slug == current, do: ~s( aria-current="page"), else: ""
          ~s(<li><a href="#{base}docs/#{page.slug}/"#{aria}>#{esc(page.label)}</a></li>)
        end)

      ~s(<div class="nav-group"><p class="nav-title">#{esc(first.group)}</p><ul>#{links}</ul></div>)
    end)
  end

  @doc false
  # The collapsible table of contents for narrow screens goes right after the page title.
  def with_inline_toc(%{toc: []} = page), do: page.html

  def with_inline_toc(page) do
    items =
      Enum.map_join(page.toc, "\n", fn item ->
        ~s(<li class="toc-#{item.level}"><a href="##{item.id}">#{item.html}</a></li>)
      end)

    toc =
      ~s(<details class="toc-inline"><summary>On this page</summary><ul>#{items}</ul></details>)

    String.replace(page.html, "</h1>", "</h1>\n" <> toc, global: false)
  end

  def esc(text) do
    text
    |> to_string()
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
  end

  defp strip_tags(html),
    do: html |> String.replace(~r/<[^>]*>/, "") |> String.replace("&quot;", "\"")

  # -- output ---------------------------------------------------------------------------------

  defp write(rel, content) do
    path = Path.join(@out_dir, rel)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
  end

  defp copy_assets do
    # The Open Graph image is referenced by an absolute URL, which the link check does not follow.
    unless File.regular?(Path.join([@site_dir, "assets", "og.png"])),
      do: Source.fail("site/assets/og.png is missing: run node site/og/render.js")

    File.cp_r!(Path.join(@site_dir, "assets"), Path.join(@out_dir, "assets"))
  end

  defp count_files,
    do:
      @out_dir
      |> Path.join("**/*")
      |> Path.wildcard(match_dot: true)
      |> Enum.count(&File.regular?/1)

  # -- checks on what was written -------------------------------------------------------------

  # Every internal link and image must reach a file, every fragment an id, and no page may use
  # the same id twice.
  defp check_output(base) do
    files = @out_dir |> Path.join("**/*.html") |> Path.wildcard() |> Enum.sort()
    ids = Map.new(files, fn file -> {file, page_ids(file)} end)

    errors =
      Enum.flat_map(files, fn file ->
        html = File.read!(file)
        rel = Path.relative_to(file, @out_dir)

        link_errors =
          ~r/(?:href|src)="([^"]*)"/
          |> Regex.scan(html)
          |> Enum.flat_map(fn [_, link] -> check_link(link, base, file, ids, rel) end)

        dup_errors =
          ids[file]
          |> Enum.frequencies()
          |> Enum.filter(fn {_, n} -> n > 1 end)
          |> Enum.map(fn {id, _} -> "#{rel}: duplicate id #{inspect(id)}" end)

        link_errors ++ dup_errors
      end)

    if errors != [] do
      Source.fail(
        "#{length(errors)} problem(s) in the output:\n  " <> Enum.join(Enum.uniq(errors), "\n  ")
      )
    end

    IO.puts("link check: #{length(files)} pages, every internal link and anchor resolves")
  end

  defp page_ids(file),
    do: ~r/\sid="([^"]+)"/ |> Regex.scan(File.read!(file)) |> Enum.map(&List.last/1)

  defp check_link(link, base, file, ids, rel) do
    cond do
      Regex.match?(~r/^([a-z][a-z0-9+.-]*:|\/\/)/i, link) ->
        []

      String.starts_with?(link, "#") ->
        check_fragment(String.trim_leading(link, "#"), file, ids, rel, link)

      String.starts_with?(link, base) ->
        {path, fragment} =
          case String.split(String.trim_leading(link, base), "#", parts: 2) do
            [path, fragment] -> {path, fragment}
            [path] -> {path, nil}
          end

        target = target_file(path)

        cond do
          is_nil(target) -> ["#{rel}: #{link} reaches no file"]
          fragment in [nil, ""] -> []
          Path.extname(target) != ".html" -> []
          true -> check_fragment(fragment, target, ids, rel, link)
        end

      true ->
        ["#{rel}: #{link} is neither inside the base path (#{base}) nor an external link"]
    end
  end

  defp target_file(path) do
    candidate = Path.join(@out_dir, path)

    cond do
      String.ends_with?(path, "/") or path == "" -> existing(Path.join(candidate, "index.html"))
      true -> existing(candidate)
    end
  end

  defp existing(path), do: if(File.regular?(path), do: path)

  defp check_fragment(fragment, file, ids, rel, link) do
    if fragment in Map.get(ids, file, []),
      do: [],
      else: ["#{rel}: #{link} has no matching anchor"]
  end
end
