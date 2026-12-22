defmodule Mcp.DocsWikiTest do
  @moduledoc """
  Locks the tracked GitHub Wiki source against the runtime contracts it documents.

  `docs/wiki` is the versioned source. The remote GitHub Wiki is a publication
  target, so this test checks source completeness by default and checks mirror
  parity only when `GITHUB_WIKI_WORKTREE` points at a local Wiki checkout.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../../../../", __DIR__)
  @wiki_dir Path.join(@root, "docs/wiki")
  @scope_reference Path.join(@wiki_dir, "Scope-Reference.md")

  @required_pages ~w(
    Home.md
    Getting-Started.md
    Architecture.md
    Authentication-and-Scopes.md
    Scope-Reference.md
    Tool-Naming-and-Discovery.md
    Approvals-and-Delegation.md
    Cross-Domain-Surfaces.md
    Insights-and-Pattern-Discovery.md
    Domain-Agent-Persona.md
    Domain-Health-Mood-Music-and-Food.md
    Health-Ingestion-Architecture.md
    Domain-Knowledge-Notes-and-Vault.md
    Domain-Timeline-Environment-and-Location.md
    Domain-Tasks-Calendar-and-Automation.md
    Domain-Contacts-and-CRM.md
    Domain-Finance-Bank-Parqet-and-Alpaca.md
    Domain-Email-and-Search.md
    Configuration.md
    Security-Model.md
    Persistence-and-Data-Lifecycle.md
    Console-and-Operations.md
    Deployment.md
    Testing-and-Contributing.md
    Troubleshooting-and-Recovery.md
    Glossary.md
    _Sidebar.md
    _Footer.md
    README.md
  )

  test "required core Wiki source pages exist" do
    assert File.dir?(@wiki_dir), "docs/wiki must be tracked as the canonical Wiki source"

    missing =
      @required_pages
      |> Enum.reject(&File.regular?(Path.join(@wiki_dir, &1)))

    assert missing == [], "Missing required docs/wiki pages: #{inspect(missing)}"
  end

  test "README is source-only metadata and is excluded from publishable pages" do
    readme = Path.join(@wiki_dir, "README.md")

    assert File.regular?(readme)
    assert File.read!(readme) =~ "maintainer-only"
    refute "README.md" in publishable_page_names(@wiki_dir)
  end

  test "internal Markdown Wiki links resolve to source pages" do
    page_stems = page_stems(@wiki_dir)

    broken =
      @wiki_dir
      |> markdown_files()
      |> Enum.flat_map(fn file ->
        file
        |> File.read!()
        |> markdown_links()
        |> Enum.reject(&external_or_anchor?/1)
        |> Enum.reject(&link_resolves?(&1, page_stems, file))
        |> Enum.map(&"#{relative(file)} -> #{&1}")
      end)

    assert broken == [], "Broken internal Wiki links:\n#{Enum.join(broken, "\n")}"
  end

  test "Scope Reference documents every supported scope with matching sensitivity" do
    documented = documented_scopes()

    expected =
      Mcp.Auth.Config.scopes_supported()
      |> Map.new(&{&1, if(Mcp.Auth.Config.sensitive_scope?(&1), do: "Yes", else: "No")})

    assert Map.keys(documented) |> Enum.sort() == Map.keys(expected) |> Enum.sort()

    mismatched =
      expected
      |> Enum.reject(fn {scope, sensitive} -> documented[scope] == sensitive end)

    assert mismatched == [],
           "Sensitive grant mismatch in Scope-Reference.md: #{inspect(mismatched)}"
  end

  test "Scope Reference includes every Registry tool wire name and tool scopes are supported" do
    scope_reference = File.read!(@scope_reference)
    scope_sections = documented_scope_sections()
    supported = MapSet.new(Mcp.Auth.Config.scopes_supported())

    missing_tools =
      Mcp.Registry.tools()
      |> Enum.map(fn mod -> mod.name() |> Mcp.Tool.wire_name() end)
      |> Enum.reject(&String.contains?(scope_reference, "<code>#{&1}</code>"))

    unsupported_scopes =
      Mcp.Registry.tools()
      |> Enum.flat_map(fn mod -> Enum.map(mod.scopes(), &{mod.name(), &1}) end)
      |> Enum.reject(fn {_tool, scope} -> MapSet.member?(supported, scope) end)

    missing_scope_bindings =
      Mcp.Registry.tools()
      |> Enum.flat_map(fn mod ->
        wire_name = mod.name() |> Mcp.Tool.wire_name()

        Enum.map(mod.scopes(), fn scope ->
          {wire_name, scope, Map.get(scope_sections, scope, "")}
        end)
      end)
      |> Enum.reject(fn {wire_name, _scope, section} ->
        String.contains?(section, "<code>#{wire_name}</code>")
      end)
      |> Enum.map(fn {wire_name, scope, _section} -> {wire_name, scope} end)

    assert missing_tools == [],
           "Missing tool wire names in Scope-Reference.md: #{inspect(missing_tools)}"

    assert unsupported_scopes == [],
           "Registry tools declare unsupported scopes: #{inspect(unsupported_scopes)}"

    assert missing_scope_bindings == [],
           "Tools listed outside their declared scope section: #{inspect(missing_scope_bindings)}"
  end

  test "Wiki source does not contain obvious PII, private infrastructure, or secret literals" do
    findings =
      @wiki_dir
      |> markdown_files()
      |> Enum.flat_map(&privacy_findings/1)

    assert findings == [], "Potential private data in docs/wiki:\n#{Enum.join(findings, "\n")}"
  end

  if System.get_env("GITHUB_WIKI_WORKTREE") do
    test "optional GitHub Wiki mirror matches publishable source" do
      mirror = System.fetch_env!("GITHUB_WIKI_WORKTREE")

      source =
        @wiki_dir
        |> publishable_markdown_files()
        |> Map.new(&{Path.basename(&1), File.read!(&1)})

      mirrored =
        mirror
        |> markdown_files()
        |> Map.new(&{Path.basename(&1), File.read!(&1)})

      assert File.dir?(mirror), "GITHUB_WIKI_WORKTREE does not point to a directory"

      refute File.exists?(Path.join(mirror, "README.md")),
             "Wiki mirror must not publish README.md"

      assert Map.keys(mirrored) |> Enum.sort() == Map.keys(source) |> Enum.sort()
      assert mirrored == source
    end
  else
    @tag :skip
    test "optional GitHub Wiki mirror matches publishable source" do
      :ok
    end
  end

  defp documented_scopes do
    @scope_reference
    |> File.read!()
    |> String.split("\n")
    |> Enum.flat_map(fn line ->
      case Regex.run(~r/^\| <code>([^<]+)<\/code> \| (Yes|No) \|/, line) do
        [_, scope, sensitive] -> [{scope, sensitive}]
        _ -> []
      end
    end)
    |> Map.new()
  end

  defp documented_scope_sections do
    @scope_reference
    |> File.read!()
    |> then(
      &Regex.scan(
        ~r/^### <code>([^<]+)<\/code>[^\n]*\n(.*?)(?=^### <code>|^## |\z)/ms,
        &1,
        capture: :all_but_first
      )
    )
    |> Map.new(fn [scope, section] -> {scope, section} end)
  end

  defp page_stems(dir) do
    dir
    |> markdown_files()
    |> Enum.map(&(&1 |> Path.basename(".md")))
    |> MapSet.new()
  end

  defp markdown_files(dir) do
    dir
    |> Path.join("*.md")
    |> Path.wildcard()
    |> Enum.sort()
  end

  defp publishable_markdown_files(dir) do
    dir
    |> markdown_files()
    |> Enum.reject(&(Path.basename(&1) == "README.md"))
  end

  defp publishable_page_names(dir),
    do: Enum.map(publishable_markdown_files(dir), &Path.basename/1)

  defp markdown_links(markdown) do
    markdown
    |> String.replace(~r/!\[[^\]]*\]\([^)]+\)/, "")
    |> then(&Regex.scan(~r/\[[^\]]+\]\(([^)]+)\)/, &1, capture: :all_but_first))
    |> List.flatten()
    |> Enum.map(&(&1 |> String.trim() |> String.split(~r/\s+/, parts: 2) |> hd()))
  end

  defp external_or_anchor?("#" <> _), do: true
  defp external_or_anchor?(target), do: String.contains?(target, "://")

  defp link_resolves?(target, stems, from_file) do
    target = target |> String.split("#", parts: 2) |> hd() |> URI.decode()

    cond do
      target == "" ->
        true

      String.ends_with?(target, ".md") ->
        Path.join(Path.dirname(from_file), target) |> Path.expand() |> File.regular?()

      true ->
        MapSet.member?(stems, target)
    end
  end

  defp privacy_findings(file) do
    text = File.read!(file)

    []
    |> findings_for(file, text, ~r/[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}/i, "email address")
    |> findings_for(
      file,
      text,
      ~r/(?<![A-Z0-9_])\/(?:Users|home)\/[^\s)`'"<>]+/,
      "absolute user path"
    )
    |> findings_for(
      file,
      text,
      ~r/\b(?:gh[pousr]_|github_pat_|sk-[A-Za-z0-9]|mcpt_[A-Za-z0-9])/,
      "credential/token literal"
    )
    |> findings_for(
      file,
      text,
      ~r/\b-?\d{1,3}\.\d{4,}\s*,\s*-?\d{1,3}\.\d{4,}\b/,
      "exact coordinate pair"
    )
    |> findings_for(
      file,
      text,
      ~r/\b(?:root|admin)@[a-z0-9][a-z0-9.-]*\.[a-z]{2,}\b/i,
      "private-host login example"
    )
    |> findings_for(file, text, ~r/\b[a-z0-9.-]+\.ts\.net\b/i, "private-network hostname")
    |> findings_for(file, text, ~r/\b[a-z0-9.-]+\.(?:local|lan|internal)\b/i, "private hostname")
    |> url_findings(file, text)
    |> ip_findings(file, text)
  end

  defp findings_for(findings, file, text, regex, label) do
    regex
    |> Regex.scan(text)
    |> Enum.map(&List.first/1)
    |> Enum.reduce(findings, fn match, acc ->
      ["#{relative(file)}: #{label}: #{match}" | acc]
    end)
  end

  defp ip_findings(findings, file, text) do
    ~r/\b(?:\d{1,3}\.){3}\d{1,3}\b/
    |> Regex.scan(text)
    |> Enum.map(&List.first/1)
    |> Enum.reject(&placeholder_ip?/1)
    |> Enum.reduce(findings, fn ip, acc ->
      ["#{relative(file)}: non-placeholder IP address: #{ip}" | acc]
    end)
  end

  defp url_findings(findings, file, text) do
    ~r{https?://([^\s/<>)`]+)}
    |> Regex.scan(text, capture: :all_but_first)
    |> List.flatten()
    |> Enum.reject(&placeholder_host?/1)
    |> Enum.reduce(findings, fn host, acc ->
      ["#{relative(file)}: non-placeholder URL host: #{host}" | acc]
    end)
  end

  defp placeholder_host?(host) do
    # Scalable's provider-approved native callback is code-owned protocol
    # metadata, not deployment infrastructure. Keep the exception exact so
    # other loopback ports remain review findings.
    host in ["mcp.example", "localhost", "mcp.scalable.capital", "127.0.0.1:49179"] or
      String.starts_with?(host, "&lt;") or
      String.starts_with?(host, "<")
  end

  defp placeholder_ip?(ip), do: ip in ~w(0.0.0.0 127.0.0.1 192.0.2.0 198.51.100.0 203.0.113.0)

  defp relative(path), do: Path.relative_to(path, @root)
end
