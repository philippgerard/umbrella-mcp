defmodule Mcp.Skills do
  @moduledoc """
  MCP Skills extension and resource reads for the packaged provider diagnostics
  guide. All lookups use exact, code-owned URIs and the caller's current scopes.
  """

  @name "umbrella-provider-diagnostics"
  @uri "skill://#{@name}/SKILL.md"
  @external_resource Path.expand("../../priv/skills/#{@name}/SKILL.md", __DIR__)
  @text File.read!(@external_resource)

  # The shipped file uses two plain YAML scalars. Reject other frontmatter at
  # compile time so the advertised fields always match the approved bytes.
  [_, name, description] =
    Regex.run(
      ~r/\A---\nname: ([a-z0-9-]+)\ndescription: ([A-Za-z][a-zA-Z0-9 ,.-]*)\n---\n/,
      @text
    )

  true = name == @name
  @frontmatter %{"name" => name, "description" => description}
  @resource %{
    "uri" => @uri,
    "name" => @name,
    "description" => description,
    "mimeType" => "text/markdown",
    "size" => byte_size(@text)
  }
  @manifest %{
    "uri" => @uri,
    "size" => byte_size(@text),
    "digest" => "sha256:" <> Base.encode16(:crypto.hash(:sha256, @text), case: :lower)
  }
  @entry %{"uri" => @uri, "frontmatter" => @frontmatter, "resources" => [@manifest]}
  @content %{"uri" => @uri, "mimeType" => "text/markdown", "text" => @text}
  @list_methods ~w(skills/list resources/list resources/templates/list)
  @lookup_methods ~w(skills/get resources/read)

  @doc "Dispatch a resource or skill request after transport authentication."
  def handle(method, %{"cursor" => _}, _scopes) when method in @list_methods,
    do: {:error, -32_602, "Invalid cursor"}

  def handle(method, params, scopes) when method in @list_methods and is_map(params) do
    {key, entries} =
      case method do
        "skills/list" -> {"skills", [@entry]}
        "resources/list" -> {"resources", [@resource]}
        "resources/templates/list" -> {"resourceTemplates", []}
      end

    complete(key, if(visible?(scopes), do: entries, else: []))
  end

  def handle(method, %{"uri" => @uri}, scopes) when method in @lookup_methods do
    if visible?(scopes) do
      case method do
        "skills/get" -> complete("skill", @entry)
        "resources/read" -> complete("contents", [@content])
      end
    else
      {:error, -32_602, "Unknown URI"}
    end
  end

  def handle(method, _params, _scopes) when method in @lookup_methods,
    do: {:error, -32_602, "Unknown URI"}

  def handle(method, _params, _scopes) when method in @list_methods,
    do: {:error, -32_602, "Invalid params"}

  def handle(_method, _params, _scopes), do: {:error, -32_601, "Method not found"}

  defp visible?(scopes), do: "diagnostics:read" in scopes

  defp complete(field, value) do
    {:ok, %{field => value, "resultType" => "complete", "ttlMs" => 0, "cacheScope" => "private"}}
  end
end
