defmodule Mcp.AgentIdToolsTest do
  use ExUnit.Case, async: false

  import Mcp.ToolHelpers

  alias Mcp.Tools.{
    LogbookWrite,
    ZettelDocSet,
    ZettelGetInbox,
    ZettelPostNote,
    ZettelSearchNotes
  }

  setup do
    owners =
      for repo <- [Mcp.Repos.Logbook, Mcp.Repos.Zettel] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    on_exit(fn -> Enum.each(owners, &Ecto.Adapters.SQL.Sandbox.stop_owner/1) end)
    :ok
  end

  test "Logbook and Zettel MCP surfaces enforce the shared canonical agent namespace" do
    assert {:error, message} =
             call_tool(
               LogbookWrite,
               %{agent: "Health Project", content: "not written"},
               frame(["logbook:write"])
             )

    assert message =~ "lowercase canonical slug"

    for {tool, params} <- [
          {ZettelPostNote, %{from: "Health Project", to: "coaching", content: "no"}},
          {ZettelPostNote, %{from: "health", to: "Coaching", content: "no"}},
          {ZettelGetInbox, %{agent: "Coaching"}},
          {ZettelSearchNotes, %{query: "anything", from_agent: "Health Project"}},
          {ZettelDocSet,
           %{key: "plan", content: "body", changed_by: "Health Project", change_note: "no"}}
        ] do
      assert {:error, error} = call_tool(tool, params)
      assert error =~ "lowercase canonical slug"
    end

    assert %{rows: [[0]]} = Mcp.Repos.Logbook.query!("SELECT COUNT(*) FROM log_entries")
    assert %{rows: [[0]]} = Mcp.Repos.Zettel.query!("SELECT COUNT(*) FROM notes")
  end

  test "valid slugs and the Zettel broadcast recipient remain accepted" do
    assert {:ok, %{"id" => _id}} =
             call_tool(
               ZettelPostNote,
               %{from: "health", to: "*", content: "shared update"},
               frame(["zettel:write"])
             )
  end
end
