# Kagi tools (official API v1). Read-only (no local state) -> a single kagi:read
# scope. Both call out via Mcp.Finch with the KAGI_API_KEY; with no key set they
# return a clear "not set" error instead of failing opaquely.

defmodule Mcp.Kagi.ToolUtil do
  @moduledoc false
  alias Anubis.Server.Response

  def s(params), do: Map.new(params, fn {k, v} -> {to_string(k), v} end)
  def reply({:ok, data}, frame), do: {:reply, Response.json(Response.tool(), data), frame}
  def reply({:error, msg}, frame), do: {:reply, Response.error(Response.tool(), msg), frame}
end

defmodule Mcp.Tools.KagiSearch do
  @moduledoc "Kagi Search (API v1): ranked, ad-free results from Kagi's premium sources. Results group under `data` by type (search/news/video/image/...). Use workflow to focus a category; extract_top_n pulls full page markdown for the top N."
  use Anubis.Server.Component, type: :tool, scopes: ["kagi:read"]
  use Mcp.Tool
  import Mcp.Kagi.ToolUtil
  @impl Mcp.Tool
  def name, do: "kagi.search"
  @impl Mcp.Tool
  def scopes, do: ["kagi:read"]

  schema do
    field :query, :string,
      required: true,
      description: "Search query. Supports Kagi operators (site:, quotes, etc.)."

    field :workflow, :string,
      required: false,
      description: "search|images|videos|news|podcasts (default search)."

    field :limit, :integer,
      required: false,
      description: "Max results 1-1024 (keep small, e.g. 5-10, for agent use)."

    field :page, :integer, required: false, description: "1-based page (1-10)."

    field :include_domains, {:list, :string},
      required: false,
      description: ~s(Restrict to these domains, e.g. ["arxiv.org"].)

    field :exclude_domains, {:list, :string},
      required: false,
      description: "Drop results from these domains."

    field :file_type, :string,
      required: false,
      description: ~s(Restrict to a file type, e.g. "pdf".)

    field :recency, :string,
      required: false,
      description: "day|week|month — only results from the last day/week/month."

    field :published_after, :string,
      required: false,
      description: "Only results after this date (YYYY-MM-DD)."

    field :published_before, :string,
      required: false,
      description: "Only results before this date (YYYY-MM-DD)."

    field :region, :string,
      required: false,
      description: ~s(ISO-3166-1 alpha-2 country, e.g. "DE", "US".)

    field :lens_id, :string,
      required: false,
      description: "Apply a saved/built-in Kagi lens by ID or shareable URL."

    field :extract_top_n, :integer,
      required: false,
      description: "Fetch full markdown for the top N results (1-10). Extra Extract-API cost."

    field :safe_search, :boolean,
      required: false,
      description: "Omit NSFW content (default true)."
  end

  @impl true
  def execute(params, frame), do: reply(Mcp.Kagi.search(s(params)), frame)
end

defmodule Mcp.Tools.KagiExtract do
  @moduledoc "Kagi Extract (API v1): fetch up to 10 HTTPS URLs and return each page as clean markdown. Use when the user pasted a URL and you need its contents. Response is data:[{url, markdown, error}] per URL."
  use Anubis.Server.Component, type: :tool, scopes: ["kagi:read"]
  use Mcp.Tool
  import Mcp.Kagi.ToolUtil
  @impl Mcp.Tool
  def name, do: "kagi.extract"
  @impl Mcp.Tool
  def scopes, do: ["kagi:read"]

  schema do
    field :urls, {:list, :string},
      required: true,
      description: "1-10 HTTPS URLs to extract (fetched concurrently)."

    field :timeout, {:either, {:float, :integer}},
      required: false,
      description: "Time budget in seconds (0.5-10) for the whole bulk fetch."
  end

  @impl true
  def execute(params, frame), do: reply(Mcp.Kagi.extract(s(params)), frame)
end
