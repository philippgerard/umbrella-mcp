defmodule Mcp.Tools.Time do
  @moduledoc "Current wall-clock time in any IANA timezone (offset + DST aware)."
  # `scopes:` is the anubis gate (filters tools/list + denies tools/call).
  use Anubis.Server.Component, type: :tool, scopes: ["time:read"]

  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "time.get_current_time"

  @impl Mcp.Tool
  def scopes, do: ["time:read"]

  schema do
    field :timezone, :string,
      required: false,
      description:
        ~s|IANA timezone name, e.g. "Europe/Berlin", "America/New_York", "Asia/Tokyo". Omit to use the server's local zone. Returns {timezone, datetime (ISO 8601 with UTC offset), is_dst}.|
  end

  @impl true
  def execute(params, frame) do
    case Mcp.Time.current_time(Map.get(params, :timezone)) do
      {:ok, info} -> {:reply, Response.json(Response.tool(), info), frame}
      {:error, msg} -> {:reply, Response.error(Response.tool(), msg), frame}
    end
  end
end
