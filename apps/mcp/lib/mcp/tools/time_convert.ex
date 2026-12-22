defmodule Mcp.Tools.TimeConvert do
  @moduledoc "Converts a wall-clock \"HH:MM\" time, interpreted as today in the source IANA zone, into the target IANA zone (offset + DST aware). Use time.get_current_time to read the current time in a single zone; use this only to translate a specific time across zones."
  use Anubis.Server.Component, type: :tool, scopes: ["time:read"]

  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "time.convert_time"

  @impl Mcp.Tool
  def scopes, do: ["time:read"]

  schema do
    field :source_timezone, :string,
      required: true,
      description: ~s(Source IANA timezone the time is given in, e.g. "Europe/Berlin".)

    field :time, :string,
      required: true,
      description:
        ~s|The time to convert, 24-hour "HH:MM" (e.g. "14:30"), interpreted as today in the source zone.|

    field :target_timezone, :string,
      required: true,
      description: ~s(Target IANA timezone to convert into, e.g. "America/New_York".)
  end

  @impl true
  def execute(params, frame) do
    case Mcp.Time.convert(params.source_timezone, params.time, params.target_timezone) do
      {:ok, result} -> {:reply, Response.json(Response.tool(), result), frame}
      {:error, msg} -> {:reply, Response.error(Response.tool(), msg), frame}
    end
  end
end
