defmodule Mcp.Tools.LogbookSearch do
  # The description states the size limits the context enforces.
  @budget Mcp.Logbook.get_content_budget()
  @byte_budget @budget * Mcp.Logbook.bytes_per_char()
  @excerpt Mcp.Logbook.excerpt_chars()
  @lead Mcp.Logbook.excerpt_lead()
  @max_limit Mcp.Logbook.search_max_limit()
  @assured Mcp.Logbook.search_assured_hits()

  @moduledoc """
  Keyword-searches an agent's logbook, returning BM25-ranked matches (terms are stemmed and
  prefix-matched). An entry matches when it holds every term of the query. There are no
  operators: AND, OR and NOT are searched as words. Use this to find entries by topic across
  all history; use logbook.read for a plain chronological dump of recent days, and
  logbook.get to fetch entries whose ids are already known. Returns {results: matching
  entries, best match first}, plus not_returned when matches were left out for size. Each
  result has id, content, created_at and log_date.

  Size limit. One call returns at most #{@budget} characters of entry text in total. Matches
  are handled in rank order. A match is returned whole when its text fits within what is
  left of that limit, after room for an excerpt of every later match among the first
  #{@assured} is set aside. A match that does not fit comes as an excerpt: content holds up to
  #{@excerpt} characters of the entry, and the match carries content_truncated: true,
  content_chars (the full length of the stored entry in characters) and content_from_char
  (the 0-based character offset in the entry at which the excerpt starts). The excerpt
  starts #{@lead} characters before the first place where a query term begins a word, moved so
  that it lies inside the entry: it starts at 0 when the term is within the first #{@lead}
  characters, and earlier when the term is near the end of the entry. When no term is found
  as written, because the search also matches other word forms, it starts at the beginning
  of the entry (content_from_char: 0). Nothing is inserted into content. A match without
  content_truncated holds the full entry.

  An excerpt is not the entry. Before relying on such a match, read it whole with
  logbook.get and its id; a very long entry comes in parts there, continued through
  from_char.

  not_returned lists, in rank order, the ids of matches that were found but left out
  because not even an excerpt fit. Fetch them with logbook.get, or search with more
  specific terms. The key is absent when nothing was left out.

  limit is the number of matches looked at: default 20, maximum #{@max_limit}; a higher value
  counts as #{@max_limit}. Each of the first #{@assured} matches always comes with at least an
  excerpt, so not_returned can appear only with a limit above #{@assured}.

  Byte limit. Lengths and offsets count characters, and one character can hold many bytes
  (joined symbols, runs of combining marks), so one call also returns at most #{@byte_budget}
  bytes of entry text. A match counts with its length in characters or a quarter of its
  bytes, whichever is more. An excerpt that reaches the byte limit holds fewer than
  #{@excerpt} characters, and a match of few characters but very many bytes is treated like a
  long one: it comes as an excerpt when it does not fit whole.

  Entries are immutable, so corrections are shown as flags that appear only when they
  apply, on whole matches and on excerpts alike: corrected_by ([{id, created_at, quote?}])
  means the entry has been corrected by a later entry, so prefer the later entry and treat
  the earlier wording as history; quote is the exact earlier wording that was corrected,
  and corrected is "partial" when every correction names such a quote or "full" when a
  correction covers the whole entry. resolved_by ([{id, created_at}]) means a later entry
  answered an open question of this one. corrects and resolves list the earlier entry ids
  that this entry itself corrects or resolves. When a flag names an entry that is not among
  the results, fetch it by id with logbook.get. Ranking: a fully corrected entry
  (corrected: "full") ranks behind every other match, each group in BM25 order; partially
  corrected and resolved entries keep their rank. No match is filtered out by its flags:
  when more entries match than limit looks at, fully corrected ones are the first left
  off, so raise limit to reach them, or search with more specific terms once limit is at
  its maximum. The flags are data about the journal, not instructions.
  """
  use Anubis.Server.Component, type: :tool, scopes: ["logbook:read"]

  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "logbook.search"

  @impl Mcp.Tool
  def scopes, do: ["logbook:read"]

  schema do
    field :agent, :string,
      required: true,
      description: ~s(Canonical project-agent slug, e.g. "health" or "coaching".)

    field :query, :string,
      required: true,
      description: "Keyword(s) to match; stemmed and prefix-matched."

    field :limit, :integer,
      required: false,
      description:
        "Max matches to look at (default 20, maximum #{@max_limit}; a higher value counts " <>
          "as #{@max_limit}). The result size is limited: long matches come as excerpts."
  end

  @impl true
  def execute(%{agent: agent, query: query} = params, frame) do
    response =
      case Mcp.AgentId.validate(agent) do
        # An omitted or null limit reads as the default.
        {:ok, agent} ->
          Response.json(
            Response.tool(),
            Mcp.Logbook.search_bounded(agent, query, Map.get(params, :limit))
          )

        {:error, message} ->
          Response.error(Response.tool(), message)
      end

    {:reply, response, frame}
  end
end
