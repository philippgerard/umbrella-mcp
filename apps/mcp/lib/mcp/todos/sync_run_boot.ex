defmodule Mcp.Todos.SyncRunBoot do
  @moduledoc """
  Synchronous boot barrier for abandoned Todo sync-run diagnostics.

  An approved VTODO plan remains single-use in the Approvals repository. This
  child only marks ledger rows left running by a prior application execution as
  interrupted; it never contacts CalDAV, replays an effect, or changes approval
  authority.
  """

  use GenServer

  @doc false
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      restart: :temporary,
      type: :worker
    }
  end

  @doc false
  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @impl GenServer
  def init(_opts) do
    case Mcp.Todos.recover_abandoned_sync_runs() do
      {:ok, count} -> {:ok, %{recovered: count}}
      {:error, reason} -> {:stop, {:todo_sync_run_recovery_failed, reason}}
    end
  end
end
