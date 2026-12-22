defmodule Mcp.SkillsTest do
  use ExUnit.Case, async: true

  alias Mcp.Skills

  @scopes ["diagnostics:read"]
  @uri "skill://umbrella-provider-diagnostics/SKILL.md"

  test "the listed and directly addressable skill describes the exact portable file" do
    assert {:ok, %{"skill" => entry}} = Skills.handle("skills/get", %{"uri" => @uri}, @scopes)

    assert {:ok,
            %{
              "skills" => [^entry],
              "resultType" => "complete",
              "cacheScope" => "private",
              "ttlMs" => 0
            }} = Skills.handle("skills/list", %{}, @scopes)

    assert %{"uri" => @uri, "resources" => [manifest], "frontmatter" => frontmatter} = entry

    assert {:ok, %{"contents" => [content]}} =
             Skills.handle("resources/read", %{"uri" => @uri}, @scopes)

    assert %{"uri" => @uri, "mimeType" => "text/markdown", "text" => text} = content
    skill_dir = Application.app_dir(:mcp, "priv/skills/umbrella-provider-diagnostics")
    assert File.ls!(skill_dir) == ["SKILL.md"]
    assert text == File.read!(Path.join(skill_dir, "SKILL.md"))
    assert Map.keys(frontmatter) |> Enum.sort() == ["description", "name"]
    assert frontmatter["name"] == Path.basename(skill_dir)

    assert String.starts_with?(
             text,
             "---\nname: #{frontmatter["name"]}\ndescription: #{frontmatter["description"]}\n---\n"
           )

    assert manifest == %{
             "uri" => @uri,
             "digest" => "sha256:" <> Base.encode16(:crypto.hash(:sha256, text), case: :lower),
             "size" => byte_size(text)
           }

    assert {:ok, %{"resources" => [%{"uri" => @uri, "size" => size}]}} =
             Skills.handle("resources/list", %{}, @scopes)

    assert size == byte_size(text)

    assert {:ok, %{"resourceTemplates" => []}} =
             Skills.handle("resources/templates/list", %{}, @scopes)
  end

  test "every tool named in the guide is accessible with the guide's scope" do
    {:ok, %{"contents" => [%{"text" => text}]}} =
      Skills.handle("resources/read", %{"uri" => @uri}, @scopes)

    calls = Regex.scan(~r/`(diagnostics_\w+)`/, text, capture: :all_but_first) |> List.flatten()

    registered =
      Mcp.Registry.tools()
      |> Enum.filter(&(&1.scopes() == @scopes))
      |> Enum.map(&Mcp.Tool.wire_name(&1.name()))

    assert calls != []
    assert calls -- registered == []
  end

  test "list, lookup and read respect the scope on each request" do
    for scopes <- [[], ["health:read"], ["diagnostics:read-more"]] do
      assert {:ok, %{"skills" => []}} = Skills.handle("skills/list", %{}, scopes)
      assert {:ok, %{"resources" => []}} = Skills.handle("resources/list", %{}, scopes)

      for method <- ["skills/get", "resources/read"] do
        assert Skills.handle(method, %{"uri" => @uri}, scopes) ==
                 Skills.handle(method, %{"uri" => "skill://unknown/SKILL.md"}, @scopes)
      end
    end
  end

  test "unknown resources, malformed parameters and unsupported methods fail closed" do
    for method <- ["skills/get", "resources/read"],
        params <- [%{}, %{"uri" => nil}, %{"uri" => @uri <> "/.."}, %{"uri" => "file:///"}] do
      assert {:error, -32_602, _} = Skills.handle(method, params, @scopes)
    end

    for method <- ["skills/list", "resources/list", "resources/templates/list"] do
      assert {:error, -32_602, _} = Skills.handle(method, %{"cursor" => "unknown"}, @scopes)
      assert {:error, -32_602, _} = Skills.handle(method, nil, @scopes)
    end

    assert {:error, -32_601, _} = Skills.handle("resources/directory/read", %{}, @scopes)
  end
end
