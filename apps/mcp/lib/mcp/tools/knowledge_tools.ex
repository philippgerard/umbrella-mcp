# Knowledge tools — federated search ACROSS the owner's corpora (zettel notes +
# docs, logbook, crm) and optionally the web (Kagi). One call, per-source
# results, no cross-source ranking. The per-corpus tools (zettel_search_notes,
# logbook_search, crm_search, kagi_search) stay as-is for direct, single-source
# access.

defmodule Mcp.Tools.KnowledgeSearch do
  @moduledoc """
  Search ALL of the owner's knowledge at once: zettel notes, zettel documents, logbook
  entries, and CRM contact notes + interaction summaries (internal, always on), the documents
  vault (OCR'd document text — ONLY when this connection also holds vault:read; vault hits use
  stable life:// refs and include page_no for page matches), plus the web via Kagi when
  `scopes` includes "web" and Kagi is configured. Results are grouped per source with
  provenance — there is no cross-source relevance ranking (the corpora aren't comparable).
  Each logbook hit carries its `agent`, and logbook entries are immutable, so a correction
  shows as flags on the hit: `corrected_by` (ids of later logbook entries) means the entry has
  been corrected by a later entry — prefer the later entry and treat the earlier wording as
  history; `corrected` is "full" when a correction covers the whole entry and "partial" when
  only quoted wording was corrected. Fully corrected hits rank behind every other logbook
  match and are never filtered out (a larger limit reaches them). To read the later entry,
  fetch the `corrected_by` ids with logbook_get (pass the hit's `agent`); it returns the
  corrected wording and the full flags. Read-only. Use this for "search my notes/knowledge
  for X"; use the per-source tools (zettel_search_notes, logbook_search, crm_search,
  vault_search, kagi_search) for one specific corpus.
  """
  use Anubis.Server.Component, type: :tool, scopes: ["knowledge:read"]
  use Mcp.Tool
  alias Anubis.Server.Frame
  alias Anubis.Server.Response
  @impl Mcp.Tool
  def name, do: "knowledge.search"
  @impl Mcp.Tool
  def scopes, do: ["knowledge:read"]

  schema do
    field :query, :string, required: true, description: "The search query."

    field :scopes, {:list, :string},
      required: false,
      description:
        "Which corpora to search: any of notes, docs, logbook, crm, vault, web. Default = the internal four plus vault when this connection holds vault:read. \"web\" uses Kagi and needs a key."

    field :limit, :integer,
      required: false,
      description: "Max results PER corpus (default 10, max 50)."

    field :agent, :string,
      required: false,
      description: "Restrict the logbook corpus to one agent (default: all agents)."
  end

  @impl true
  def execute(p, frame) do
    opts =
      %{
        "scopes" => Map.get(p, :scopes),
        "limit" => Map.get(p, :limit),
        "agent" => Map.get(p, :agent),
        # The vault corpus is scope-gated on the CONNECTION's grants — document
        # text must not become readable through knowledge:read alone.
        "granted_scopes" => Frame.scopes(frame)
      }

    {:reply, Response.json(Response.tool(), Mcp.Knowledge.search(p.query, opts)), frame}
  end
end
