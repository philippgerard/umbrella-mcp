defmodule Mcp.Secrets.Boot do
  @moduledoc """
  Synchronous supervision-tree barrier for encrypted Settings overrides.

  Its `init/1` does not return until every stored override has been decrypted and
  applied. Because supervisors start children in order, later outbound,
  automation, and MCP-serving processes cannot observe the environment-derived
  fallback first. Loading failure stops this child and therefore fails
  application startup.
  """
  use GenServer

  @doc false
  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @impl GenServer
  def init(_opts) do
    case load() do
      :ok -> {:ok, :loaded}
      {:error, reason} -> {:stop, {:secrets_override_load_failed, reason}}
    end
  end

  defp load do
    Mcp.Secrets.load_into_env()
  rescue
    exception -> {:error, {:exception, exception}}
  catch
    kind, reason -> {:error, {kind, reason}}
  end
end
