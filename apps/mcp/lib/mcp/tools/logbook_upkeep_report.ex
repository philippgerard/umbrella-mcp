defmodule Mcp.Tools.LogbookUpkeepReport do
  @moduledoc """
  Records the result of one memory upkeep run for an agent: which worklist entries were
  examined and need nothing further, and how far the agent's current-state document now
  reflects the logbook. Call it once at the end of a run that started with logbook.upkeep,
  also when there was nothing to do, because the recorded run is what the upkeep age is
  measured from. Mutates bookkeeping only: it adds review rows and one run row. It never
  edits, hides or deletes a logbook entry or a document. It does not record links (use
  logbook.link) and does not write the document (use zettel.doc_set).

  Parameters:
  - reviewed: list of at most 50 {entry_id, kind}. kind is "correction" (the entry uses
    correction wording but corrects nothing, or no earlier entry could be identified with
    confidence) or "open_question" (the question needs nothing further: a later entry
    resolved it, or it is still open and now carried in the state document). A review only
    leaves the entry out of future worklists for that kind. Repeating a review is not an
    error.
  - covered_through_entry_id: optional, an integer or digit string. The highest entry id
    from the worklist's state_entries up to which every entry was read and the state
    document reflects what they say. That includes entries that needed no change to the
    document and a zettel.doc_set answered with unchanged: true. A state entry marked
    content_truncated: true counts as read only after the rest of it was read with
    logbook.get. It becomes the state cursor, and later worklists list only entries after
    it. It must be an entry of this agent, must not be lower than the recorded cursor, and
    must not be higher than the last entry of the state_entries batch that logbook.upkeep
    currently returns (up to 40 entries after the cursor, fewer when entries are long):
    one report advances the cursor by at most one batch, and the cursor never moves back.
    Omit it only when state_entries was empty, or when a document save that was needed
    was rejected or not attempted.
  - note: optional single line about the run, at most 300 characters, without line breaks
    or other control characters.

  All-or-nothing: when any value is rejected, nothing is recorded. Returns {run_id,
  reviews_recorded, state_cursor, remaining: {corrections, open_questions,
  state_entries}}. reviews_recorded counts the reviews that were new, and remaining is
  what is still pending for the agent after this report. Not idempotent: every accepted
  call adds a run row. A rejected report is an error whose text starts with a reason code:
  unknown_agent (the agent has no logbook entries), invalid_reviewed, too_many_reviewed,
  invalid_kind, entry_not_found, invalid_cursor, cursor_not_found, cursor_regression,
  cursor_beyond_batch, invalid_note or note_too_long. An entry id that belongs to another
  agent is reported exactly like an id that does not exist.
  """
  use Anubis.Server.Component, type: :tool, scopes: ["logbook:write"]

  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "logbook.upkeep_report"

  @impl Mcp.Tool
  def scopes, do: ["logbook:write"]

  # Every accepted report adds a run row, so a repeated call is not a no-op.
  @impl Anubis.Server.Component.Tool
  def annotations,
    do: %{"readOnlyHint" => false, "destructiveHint" => false, "idempotentHint" => false}

  schema do
    field :agent, :string,
      required: true,
      description: ~s(Canonical project-agent slug the run was for, e.g. "health".)

    field :reviewed, {:list, :map},
      required: false,
      description:
        "Entries that need nothing further, at most 50. Each: {entry_id, kind}; " <>
          "kind is correction or open_question."

    # A digit string is accepted so a stringified id is not refused by the
    # transport before the tool runs.
    field :covered_through_entry_id, {:either, {:integer, :string}},
      required: false,
      description:
        "Highest id from the worklist's state_entries that was read and is reflected in " <>
          "the state document, also when no change was needed. Omit it when state_entries " <>
          "was empty or a needed save failed."

    field :note, :string,
      required: false,
      description: "Optional single line about the run, at most 300 characters, no line breaks."
  end

  @impl true
  def execute(%{agent: agent} = params, frame) do
    response =
      case Mcp.AgentId.validate(agent) do
        {:ok, agent} -> report(agent, params, frame)
        {:error, message} -> Response.error(Response.tool(), message)
      end

    {:reply, response, frame}
  end

  defp report(agent, params, frame) do
    case Mcp.Logbook.Upkeep.report(
           agent,
           Map.take(params, [:reviewed, :covered_through_entry_id, :note]),
           Mcp.Observation.caller(frame)
         ) do
      {:ok, result} ->
        Response.json(Response.tool(), result)

      {:error, reason} ->
        Response.error(
          Response.tool(),
          "#{reason}: #{Mcp.Logbook.Upkeep.rejection_hint(reason)}"
        )
    end
  end
end
