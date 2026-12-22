defmodule Mcp.RequestLogPruneTest do
  @moduledoc "The count-based half of prune/0 — keep only the newest @max_rows."
  use ExUnit.Case, async: false
  import Ecto.Query
  alias Mcp.Repos.Audit, as: Repo
  alias Mcp.RequestLog
  alias Mcp.RequestLog.Entry

  @max 2_000

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: false)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  test "prune caps the table at the newest @max_rows and keeps the newest" do
    now = System.system_time(:second)
    extra = 25

    rows =
      for i <- 1..(@max + extra), do: %{at: now - (@max + extra) + i, tool: "t", status: "ok"}

    {_, _} = Repo.insert_all(Entry, rows)
    assert RequestLog.count() == @max + extra

    assert :ok = RequestLog.prune()

    assert RequestLog.count() == @max
    # the newest rows (highest `at`) survived; the oldest `extra` were dropped
    survivors = Repo.all(from(e in Entry, order_by: [asc: e.at], select: e.at))
    assert List.first(survivors) == now - @max + 1
    assert List.last(survivors) == now
  end
end
