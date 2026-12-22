defmodule Mcp.Tools.PersonaRecordSignal do
  @moduledoc """
  Record one explicit, typed Persona V2 context signal for a logical project
  agent and return the updated current Persona.

  Choose `signal` and `bucket` from `persona.list_signals`. This tool accepts no
  narrative, prompt, provider payload, or arbitrary instruction. A marker is
  local to the explicit agent, expires according to its trusted catalog
  definition, and affects presentation only. It never changes correctness,
  safety, scopes, approvals, respect, or willingness to help. A stable
  `client_request_id` makes transport retries idempotent for the authenticated
  connection.
  """

  use Anubis.Server.Component, type: :tool, scopes: ["persona:write"]
  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "persona.record_signal"

  @impl Mcp.Tool
  def scopes, do: ["persona:write"]

  @impl Anubis.Server.Component.Tool
  def annotations,
    do: %{"readOnlyHint" => false, "destructiveHint" => false, "idempotentHint" => false}

  schema do
    field :agent, :string,
      required: true,
      description:
        "Canonical lowercase project-agent slug shared with Persona, Logbook, and Zettel."

    field :signal, :string,
      required: true,
      description:
        "Typed signal family returned by persona.list_signals, for example todo_pressure."

    field :bucket, :string,
      required: true,
      description:
        "Allowed typed bucket for the selected signal family; no free-form value is accepted."

    field :client_request_id, :string,
      required: false,
      description:
        "Stable caller-generated id (max 200 bytes) that makes retries idempotent for this connection."
  end

  @impl true
  def execute(%{agent: agent, signal: signal, bucket: bucket} = params, frame) do
    caller = Mcp.Observation.caller(frame)

    response =
      case Mcp.Persona.record_signal(
             agent,
             signal,
             bucket,
             caller,
             Map.get(params, :client_request_id)
           ) do
        {:ok, result} -> Response.json(Response.tool(), result)
        {:error, message} -> Response.error(Response.tool(), message)
      end

    {:reply, response, frame}
  end
end
