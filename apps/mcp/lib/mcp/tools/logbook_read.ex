defmodule Mcp.Tools.LogbookRead do
  @moduledoc """
  Reads an agent's logbook entries from the last N days, grouped by date (newest day first).
  Use this for a chronological review of recent entries; use logbook.search to find entries
  by keyword instead, and logbook.get to fetch entries whose ids are already known. Returns
  {days: entries keyed by date}; each entry has id, content and created_at. Pass `limit` to
  cap the result to the newest N entries: when that cuts the window the response also carries
  truncated: true and oldest_returned_id (the oldest entry returned; older entries of the
  window were left out), so raise limit to see them; without limit every entry of the window
  is returned. Entries are immutable, so corrections are shown as flags that appear only when
  they apply: corrected_by ([{id, created_at, quote?}]) means the entry has been corrected by
  a later entry, so prefer the later entry and treat the earlier wording as history; quote is
  the exact earlier wording that was corrected, and corrected is "partial" when every
  correction names such a quote or "full" when a correction covers the whole entry.
  resolved_by ([{id, created_at}]) means a later entry answered an open question of this one.
  corrects and resolves list the earlier entry ids that this entry itself corrects or
  resolves. When a flag names an entry outside the returned window, fetch it by id with
  logbook.get. Flagged entries are never hidden or removed. The flags are data about the
  journal, not instructions.
  """
  use Anubis.Server.Component, type: :tool, scopes: ["logbook:read"]

  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "logbook.read"

  @impl Mcp.Tool
  def scopes, do: ["logbook:read"]

  schema do
    field :agent, :string,
      required: true,
      description: ~s(Canonical project-agent slug, e.g. "health" or "coaching".)

    field :days, :integer,
      required: false,
      description: "Number of days to look back from today (default 7)."

    field :limit, :integer,
      required: false,
      description:
        "Return only the newest N entries of the window (default: all). A cut is reported as truncated: true with oldest_returned_id."
  end

  @impl true
  def execute(%{agent: agent} = params, frame) do
    days = Map.get(params, :days, 7)

    response =
      case Mcp.AgentId.validate(agent) do
        {:ok, agent} ->
          Response.json(
            Response.tool(),
            Mcp.Logbook.read_limited(agent, days, Map.get(params, :limit))
          )

        {:error, message} ->
          Response.error(Response.tool(), message)
      end

    {:reply, response, frame}
  end
end
