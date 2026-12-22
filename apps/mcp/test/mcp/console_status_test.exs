defmodule Mcp.ConsoleStatusTest do
  @moduledoc """
  Mcp.Console.system_status/0 — the Console header health aggregation. Verifies the
  operational / degraded / fault mapping and that each probe is crash-safe (an
  unavailable context degrades to "no issue", never a raise that would take down the
  shell). The data-sources probe reads repos not checked out here, so its silent
  rescue is exercised implicitly on every call.
  """
  use ExUnit.Case, async: false

  alias Mcp.Repos.Triggers, as: TrigRepo

  setup do
    pids =
      for repo <- [Mcp.Repos.Documents, Mcp.Repos.Triggers, Mcp.Repos.Oban] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    on_exit(fn -> Enum.each(pids, &Ecto.Adapters.SQL.Sandbox.stop_owner/1) end)
    :ok
  end

  test "a clean system is operational with no issues" do
    assert %{state: :operational, issues: []} = Mcp.Console.system_status()
  end

  test "an enabled trigger in error degrades the badge and links to /triggers" do
    # the migration's seeded example is disabled, so a fresh DB counts zero
    assert Mcp.Triggers.failing_count() == 0

    TrigRepo.query!(
      "INSERT INTO triggers (name, kind, action, last_status) VALUES ('boom', 'event', 'prompt', 'error')",
      []
    )

    assert Mcp.Triggers.failing_count() == 1

    status = Mcp.Console.system_status()
    assert status.state == :degraded
    issue = Enum.find(status.issues, &(&1.href == "/triggers"))
    assert issue.label == "1 trigger failing"
    refute issue.fault
  end

  test "a locked secrets vault is a fault, linking to /settings" do
    prev = Application.get_env(:mcp, Mcp.Vault)
    Application.put_env(:mcp, Mcp.Vault, key: nil)
    on_exit(fn -> Application.put_env(:mcp, Mcp.Vault, prev) end)

    status = Mcp.Console.system_status()
    assert status.state == :fault
    # fault-first ordering puts the vault issue at the head
    assert %{href: "/settings", fault: true} = hd(status.issues)
  end
end
