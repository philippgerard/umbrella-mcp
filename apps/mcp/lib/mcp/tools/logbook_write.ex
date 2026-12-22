defmodule Mcp.Tools.LogbookWrite do
  @moduledoc """
  Appends a free-text entry to today's logbook for the given agent. Mutates: adds a new
  timestamped entry under today's date. Entries are never edited, replaced or deleted, so a
  correction is itself a new entry that LINKS to the earlier one. Pass `corrects` when this
  entry corrects, withdraws or supersedes a point from an earlier entry of the same agent:
  each item is {entry_id, quote?}, where quote is the exact earlier wording (a verbatim
  substring of that earlier entry, at most 500 characters) when only part of that entry is
  affected; omit quote when the whole earlier entry is superseded. Pass `resolves` (a list of
  earlier entry ids) when this entry answers an open question recorded earlier. At most 10
  links per call, and each earlier entry is named once: a recorded link is never changed, so
  a second corrects item for the same earlier entry with another quote is reported as
  already_linked. When the arguments match the declared types (corrects a list of objects,
  resolves a list of ids), the entry is ALWAYS written: each link is checked on its own and
  an invalid one is skipped and reported, never fatal. A call whose arguments do not match
  those types is rejected as a whole and nothing is written, so resend it. Returns id,
  log_date and created_at, plus, only when present: `links` (recorded links as {relation,
  entry_id, quote?}), `rejected_links` (each {relation, entry_id?, reason}; reason is one of
  invalid_link, self_link, target_not_found, different_agent, target_not_earlier,
  quote_empty, quote_too_long, quote_not_found, quote_not_supported, already_linked,
  too_many_links) and `possible_correction` ({hint, candidates: [{id, log_date, snippet?}]}),
  which appears when the entry uses correction wording without `corrects`; the candidates
  are keyword matches to check before linking (logbook.get returns a candidate's full text
  by id), snippet is included only when the connection also holds logbook:read, and
  logbook.link records the link afterwards. Link results and candidates reveal whether an
  earlier entry exists, belongs to the agent, shares keywords with this entry and contains a
  given quote. Later reads flag the earlier entry with corrected_by or resolved_by. Use
  logbook.read or logbook.search to retrieve content later, or logbook.get when the entry id
  is known. When the entry changes a commitment, open question or standing fact, also update
  the agent's current-state document (see zettel.doc_set) and cite this entry's id there.
  """
  use Anubis.Server.Component, type: :tool, scopes: ["logbook:write"]

  use Mcp.Tool

  alias Anubis.Server.Frame
  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "logbook.write"

  @impl Mcp.Tool
  def scopes, do: ["logbook:write"]

  schema do
    field :agent, :string,
      required: true,
      description: ~s(Canonical project-agent slug, e.g. "health" or "coaching".)

    field :content, :string,
      required: true,
      description: "Free-text content of the log entry to append."

    field :corrects, {:list, :map},
      required: false,
      description:
        "Earlier entries of the same agent that this entry corrects, withdraws or supersedes. Each: {entry_id, quote?}. quote = the exact earlier wording (verbatim substring of that entry, max 500 characters) when only part of it is affected; omit it when the whole earlier entry is superseded."

    # Ids are accepted as integers or digit strings: a string id must cost a
    # link at most, never the whole call and with it the entry.
    field :resolves, {:list, {:either, {:integer, :string}}},
      required: false,
      description:
        "Ids of earlier entries of the same agent whose open question this entry answers. Integers; digit strings are accepted too."
  end

  @impl true
  def execute(%{agent: agent, content: content} = params, frame) do
    response =
      case Mcp.AgentId.validate(agent) do
        {:ok, agent} ->
          Response.json(
            Response.tool(),
            Mcp.Logbook.write(agent, content,
              corrects: Map.get(params, :corrects),
              resolves: Map.get(params, :resolves),
              caller: Mcp.Observation.caller(frame),
              # Entry text is read back only to a connection that may read it.
              nudge_snippets: Frame.has_scope?(frame, "logbook:read")
            )
          )

        {:error, message} ->
          Response.error(Response.tool(), message)
      end

    {:reply, response, frame}
  end
end
