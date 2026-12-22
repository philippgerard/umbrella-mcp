defmodule Mcp.ToolHelpers do
  @moduledoc """
  Helpers for unit-testing a tool's `execute/2` directly, without standing up the
  full MCP server. anubis dispatches schema params as an **atom-keyed** map and a
  tool replies `{:reply, %Anubis.Server.Response{}, frame}`; these helpers build a
  throwaway frame and decode the JSON/text/error reply so tests can assert on it.

  Use for the tool-wrapper layer (arg coercion, branching, error envelopes,
  domain-result shaping). The `use Mcp.Tool` request-log wrapper around `execute/2`
  is best-effort (a GenServer cast that never raises), so a throwaway frame is fine.
  """
  alias Anubis.Server.Context
  alias Anubis.Server.Frame
  alias Anubis.Server.Response

  @doc "A throwaway frame; tools under test don't read it."
  def frame, do: Frame.new()

  @doc """
  A frame carrying auth claims like a real `/mcp` connection: `sub` + granted
  `scopes` land on `frame.context.auth`, so `Frame.scopes/1`-driven behavior
  (e.g. `mcp.get_context` section filtering) is testable without the web stack.
  """
  def frame(scopes, sub \\ "test") when is_list(scopes) do
    auth = %{
      sub: sub,
      aud: nil,
      scope: Enum.join(scopes, " "),
      scopes: scopes,
      exp: nil,
      iat: nil,
      client_id: sub,
      raw_claims: %{}
    }

    %{Frame.new() | context: %Context{auth: auth}}
  end

  @doc """
  Call `mod.execute/2` with atom-keyed `params` (and optionally an auth-bearing
  frame from `frame/2`). Returns:

    * `{:ok, decoded}` — a normal reply whose text content is JSON
    * `{:text, string}` — a normal reply whose text content isn't JSON
    * `{:error, message}` — an `isError` reply (the tool's `err/1` envelope)
  """
  def call_tool(mod, params \\ %{}, frame \\ nil) do
    {:reply, %Response{} = r, _frame} = mod.execute(params, frame || frame())
    text = text_content(r)

    cond do
      r.isError -> {:error, text || ""}
      is_binary(text) -> decode_or_text(text)
      true -> {:ok, nil}
    end
  end

  @doc "First text content item of a tool Response, or nil."
  def text_content(%Response{content: content}) do
    Enum.find_value(content, fn
      %{"type" => "text", "text" => t} -> t
      _ -> nil
    end)
  end

  defp decode_or_text(text) do
    case Jason.decode(text) do
      {:ok, json} -> {:ok, json}
      _ -> {:text, text}
    end
  end
end
