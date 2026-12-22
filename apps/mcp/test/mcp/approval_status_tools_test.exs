defmodule Mcp.ApprovalStatusToolsTest do
  use ExUnit.Case, async: false

  import Mcp.ToolHelpers

  alias Ecto.Adapters.SQL.Sandbox
  alias Mcp.Approvals

  @pollers [
    {Mcp.Tools.TodoCheckApprovalStatus, ["todo.sync"], "email.send"},
    {Mcp.Tools.CronCheckApprovalStatus,
     [
       "cron.schedule_create",
       "cron.schedule_update",
       "cron.schedule_delete",
       "cron.schedule_run_now"
     ], "email.send"},
    {Mcp.Tools.CaldavCheckApprovalStatus, ["cal.delete_event", "cal.update_event"], "email.send"},
    {Mcp.Tools.ContactsCheckApprovalStatus,
     ["contacts.update_contact", "contacts.delete_contact"], "email.send"},
    {Mcp.Tools.AlpacaCheckApprovalStatus,
     ["alpaca.place_stock_order", "alpaca.cancel_order", "alpaca.close_position"], "email.send"},
    {Mcp.Tools.EmailCheckApprovalStatus, ["email.send"], "cal.delete_event"},
    {Mcp.Tools.TriggerCheckApprovalStatus,
     ["trigger.create", "trigger.update", "trigger.delete", "trigger.fire_now"], "email.send"}
  ]

  setup do
    owner = Sandbox.start_owner!(Mcp.Repos.Approvals, shared: true)
    on_exit(fn -> Sandbox.stop_owner(owner) end)
    :ok
  end

  test "every agent approval-status tool returns its connection's own context" do
    Enum.each(@pollers, fn {poller, own_tools, _other_tool} ->
      Enum.each(own_tools, fn own_tool ->
        {:ok, row} =
          Approvals.stage(own_tool, %{"probe" => own_tool}, connection_id: "conn-owner")

        assert {:ok, %{"request_id" => request_id, "tool" => ^own_tool}} =
                 call_tool(
                   poller,
                   %{request_id: row.id},
                   frame([], "conn-owner")
                 )

        assert request_id == row.id
      end)
    end)
  end

  test "every agent approval-status tool fails closed across connections and without identity" do
    Enum.each(@pollers, fn {poller, [own_tool | _], _other_tool} ->
      {:ok, row} =
        Approvals.stage(own_tool, %{"probe" => own_tool}, connection_id: "conn-owner")

      assert {:error, _message} =
               call_tool(poller, %{request_id: row.id}, frame([], "conn-other"))

      assert {:error, _message} = call_tool(poller, %{request_id: row.id})
    end)
  end

  test "every agent approval-status tool rejects another sensitive context" do
    Enum.each(@pollers, fn {poller, _own_tools, other_tool} ->
      {:ok, row} =
        Approvals.stage(other_tool, %{"probe" => other_tool}, connection_id: "conn-owner")

      assert {:error, _message} =
               call_tool(poller, %{request_id: row.id}, frame([], "conn-owner"))
    end)
  end
end
