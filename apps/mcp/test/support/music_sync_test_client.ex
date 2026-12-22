defmodule Mcp.Music.SyncTestClient do
  @moduledoc false

  @key {__MODULE__, :state}

  def reset(handler) when is_function(handler, 2) do
    Process.put(@key, %{handler: handler, calls: []})
    :ok
  end

  def calls do
    @key
    |> Process.get(%{calls: []})
    |> Map.fetch!(:calls)
    |> Enum.reverse()
  end

  def get_recent_tracks(user, opts \\ []) do
    state = Process.get(@key) || raise "sync test client was not initialized"
    Process.put(@key, %{state | calls: [{user, opts} | state.calls]})
    state.handler.(user, opts)
  end
end
