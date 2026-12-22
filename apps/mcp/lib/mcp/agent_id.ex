defmodule Mcp.AgentId do
  @moduledoc """
  Canonical logical project-agent identifiers shared by Persona, Logbook, and
  Zettel MCP surfaces.

  Agent ids route project-local state. They are not authentication principals
  and do not grant authority.
  """

  @pattern ~r/\A[a-z][a-z0-9_-]{0,63}\z/

  @spec validate(term()) :: {:ok, String.t()} | {:error, String.t()}
  def validate(agent_id) when is_binary(agent_id) do
    cond do
      agent_id != String.trim(agent_id) ->
        {:error, "agent must not contain leading or trailing whitespace"}

      Regex.match?(@pattern, agent_id) ->
        {:ok, agent_id}

      true ->
        {:error,
         "agent must be a lowercase canonical slug: 1-64 characters, starting with a letter and containing only a-z, 0-9, _ or -"}
    end
  end

  def validate(_agent_id), do: {:error, "agent is required"}

  @spec validate_optional(term()) :: {:ok, String.t() | nil} | {:error, String.t()}
  def validate_optional(nil), do: {:ok, nil}
  def validate_optional(agent_id), do: validate(agent_id)

  @spec validate_recipient(term()) :: {:ok, String.t()} | {:error, String.t()}
  def validate_recipient("*"), do: {:ok, "*"}
  def validate_recipient(agent_id), do: validate(agent_id)

  @doc """
  Resolve an explicit logical agent, with a compatibility fallback for canonical
  named service tokens. Invalid implicit token names are ignored because they
  must not break otherwise agent-independent bootstrap sections.
  """
  @spec resolve(term(), term()) :: {:ok, String.t() | nil} | {:error, String.t()}
  def resolve(agent_id, subject \\ nil)

  def resolve(agent_id, _subject) when is_binary(agent_id), do: validate(agent_id)

  def resolve(nil, "service:" <> service_name) do
    case validate(service_name) do
      {:ok, agent_id} -> {:ok, agent_id}
      {:error, _reason} -> {:ok, nil}
    end
  end

  def resolve(nil, _subject), do: {:ok, nil}
  def resolve(_agent_id, _subject), do: {:error, "agent must be a string"}
end
