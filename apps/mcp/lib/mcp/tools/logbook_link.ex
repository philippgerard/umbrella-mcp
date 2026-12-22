defmodule Mcp.Tools.LogbookLink do
  @moduledoc """
  Links two EXISTING logbook entries of one agent after the fact: the later entry
  (from_entry_id) corrects or resolves the earlier entry (to_entry_id). Use this when an
  entry was written without the link, for example after logbook.write returned
  possible_correction; when writing a new entry, pass corrects/resolves to logbook.write
  instead. To check an entry before linking it, fetch it by id with logbook.get. relation is
  "corrects" (the later entry corrects, withdraws or supersedes a point of the earlier one)
  or "resolves" (the later entry answers an open question recorded in the earlier one). For
  corrects, quote is the exact earlier wording (a verbatim substring of the EARLIER entry, at
  most 500 characters) when only part of that entry is affected; omit it when the whole
  earlier entry is superseded. quote is not accepted for resolves. Both entries must belong
  to `agent`, and from_entry_id must be greater than to_entry_id. Mutates: adds one link row;
  entries themselves are never edited, hidden or deleted. Idempotent: repeating the same link
  succeeds. A recorded link is never changed: if the pair already has a whole-entry corrects
  link, a later quote is covered by it and the stored link is returned without quote; if it
  has a quoted link, a call with another quote or without quote is rejected as
  already_linked. Returns {from_entry_id, to_entry_id, relation, quote?}. A rejected link is
  an error whose text starts with a reason code: invalid_link, invalid_relation, self_link,
  source_not_found, target_not_found, different_agent, target_not_earlier, quote_empty,
  quote_too_long, quote_not_found, quote_not_supported or already_linked. These codes reveal
  whether an entry id exists, belongs to the agent and contains the quote. Afterwards
  logbook.read, logbook.search and logbook.get flag the earlier entry (corrected_by or
  resolved_by); knowledge.search and the timeline carry the corrected marker for corrects
  links only.
  """
  use Anubis.Server.Component, type: :tool, scopes: ["logbook:write"]

  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "logbook.link"

  @impl Mcp.Tool
  def scopes, do: ["logbook:write"]

  @impl Anubis.Server.Component.Tool
  def annotations,
    do: %{"readOnlyHint" => false, "destructiveHint" => false, "idempotentHint" => true}

  schema do
    field :agent, :string,
      required: true,
      description:
        ~s(Canonical project-agent slug that owns both entries, e.g. "health" or "coaching".)

    field :from_entry_id, :integer,
      required: true,
      description: "Id of the LATER entry, the one that corrects or resolves."

    field :to_entry_id, :integer,
      required: true,
      description: "Id of the EARLIER entry being corrected or resolved."

    field :relation, :string,
      required: true,
      description: ~s(Either "corrects" or "resolves".)

    field :quote, :string,
      required: false,
      description:
        "corrects only: the exact wording of the earlier entry that is affected (verbatim substring, max 500 characters). Omit to mark the whole earlier entry."
  end

  @impl true
  def execute(%{agent: agent} = params, frame) do
    response =
      case Mcp.AgentId.validate(agent) do
        {:ok, agent} -> link(agent, params, frame)
        {:error, message} -> Response.error(Response.tool(), message)
      end

    {:reply, response, frame}
  end

  defp link(agent, params, frame) do
    case Mcp.Logbook.link(
           agent,
           Map.get(params, :from_entry_id),
           Map.get(params, :to_entry_id),
           Map.get(params, :relation),
           quote: Map.get(params, :quote),
           caller: Mcp.Observation.caller(frame)
         ) do
      {:ok, link} ->
        Response.json(Response.tool(), link)

      {:error, reason} ->
        Response.error(Response.tool(), "#{reason}: #{Mcp.Logbook.rejection_hint(reason)}")
    end
  end
end
