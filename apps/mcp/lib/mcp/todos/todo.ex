defmodule Mcp.Todos.Todo do
  @moduledoc false

  @statuses ~w(proposed open in_progress completed cancelled)
  @sync_states ~w(local_only clean dirty deleted conflict sync_error)

  def statuses, do: @statuses
  def sync_states, do: @sync_states

  def valid_status?(status), do: status in @statuses
  def valid_sync_state?(state), do: state in @sync_states
end
