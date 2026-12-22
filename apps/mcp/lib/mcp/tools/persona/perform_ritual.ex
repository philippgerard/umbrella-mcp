defmodule Mcp.Tools.PersonaPerformRitual do
  @moduledoc """
  Perform one typed ritual for a logical project agent and return the updated
  current persona. Supported codes come from `persona.list_rituals`: coffee
  break, focus sprint, kind word, and quiet reset. The same active ritual does
  not stack or extend itself; overlapping different rituals have a bounded
  combined effect. Pass `client_request_id` to make transport retries idempotent
  for this authenticated connection. Rituals affect presentation only—never
  correctness, safety, scopes, approvals, or willingness to help.
  """

  use Anubis.Server.Component, type: :tool, scopes: ["persona:write"]
  use Mcp.Tool

  alias Anubis.Server.Response

  @impl Mcp.Tool
  def name, do: "persona.perform_ritual"

  @impl Mcp.Tool
  def scopes, do: ["persona:write"]

  schema do
    field :agent, :string,
      required: true,
      description:
        "Canonical lowercase project-agent slug shared with Logbook/Zettel, e.g. health or coaching."

    field :ritual, :string,
      required: true,
      description: "One of coffee_break, focus_sprint, kind_word, quiet_reset."

    field :client_request_id, :string,
      required: false,
      description:
        "Stable caller-generated id (max 200 bytes) that makes retries idempotent for this connection."
  end

  @impl true
  def execute(%{agent: agent, ritual: ritual} = params, frame) do
    caller = Mcp.Observation.caller(frame)

    response =
      case Mcp.Persona.perform_ritual(
             agent,
             ritual,
             caller,
             Map.get(params, :client_request_id)
           ) do
        {:ok, result} -> Response.json(Response.tool(), result)
        {:error, message} -> Response.error(Response.tool(), message)
      end

    {:reply, response, frame}
  end
end
