defmodule McpWeb.LocationController do
  @moduledoc """
  Provider-neutral location observation ingest.

  OwnTracks-compatible JSON is the first supported input format, but the
  surface is provider-neutral: the public route is `/location`, the token is
  `LOCATION_INGEST_TOKEN`, and the payload is normalized into location
  observations. The response is a JSON array because OwnTracks accepts an empty
  command array as a successful HTTP publish acknowledgement. Exact coordinates,
  common telemetry fields, and the complete JSON payload (bounded to 64 KiB)
  are stored for owner-controlled future use.
  """
  use McpWeb, :controller

  alias Mcp.Environment

  def create(conn, params) do
    # Prefer the generic fallback header, but still accept the historical
    # OwnTracks header for adapter compatibility.
    topic =
      params["topic"] ||
        first_header(conn, "x-location-topic") ||
        first_header(conn, "x-owntracks-topic")

    source_identity = [
      first_header(conn, "x-limit-u"),
      first_header(conn, "x-limit-d")
    ]

    case Environment.ingest_location(params,
           source_topic: topic,
           source_identity: source_identity
         ) do
      {:ok, _result} ->
        json(conn, [])

      {:error, reason} ->
        conn
        |> put_status(400)
        |> json(%{error: message(reason)})
    end
  end

  defp message(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(fn {msg, _opts} -> msg end)
    |> inspect()
  end

  defp message(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp message(reason), do: to_string(reason)

  defp first_header(conn, name), do: conn |> get_req_header(name) |> List.first()
end
