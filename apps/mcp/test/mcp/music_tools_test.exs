defmodule Mcp.MusicToolsTest do
  use ExUnit.Case, async: false

  import Mcp.ToolHelpers

  alias Mcp.Repos.Music, as: Repo
  alias Mcp.Tools

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)

    Repo.delete_all(Mcp.Music.Scrobble)
    Repo.delete_all(Mcp.Music.SyncState)

    timestamp = DateTime.from_iso8601("2026-07-15T10:00:00Z") |> elem(1) |> DateTime.to_unix()

    {:ok, _} =
      Mcp.Music.reconcile_window(
        [
          %{played_at: timestamp, artist: "Brian Eno", track: "An Ending", album: "Apollo"},
          %{played_at: timestamp + 60, artist: "Brian Eno", track: "An Ending", album: "Apollo"},
          %{played_at: timestamp + 120, artist: "Arvo Pärt", track: "Spiegel im Spiegel"}
        ],
        timestamp,
        timestamp + 121
      )

    {:ok, timestamp: timestamp}
  end

  test "all music tools are strictly read-only" do
    for module <- [
          Tools.MusicGetScrobbles,
          Tools.MusicGetDailySummary,
          Tools.MusicGetTopItems,
          Tools.MusicGetSyncStatus
        ] do
      assert module.scopes() == ["music:read"]
      assert module.annotations()["readOnlyHint"]
      refute module.annotations()["destructiveHint"]
    end

    refute "music:write" in Mcp.Auth.Config.scopes_supported()
  end

  test "get_scrobbles returns completed rows with keyset pagination", %{timestamp: timestamp} do
    assert {:ok, %{"scrobbles" => first, "next_cursor" => cursor}} =
             call_tool(Tools.MusicGetScrobbles, %{from_uts: timestamp, limit: 2})

    assert length(first) == 2
    assert is_binary(cursor)
    refute Enum.any?(first, &Map.has_key?(&1, "raw_payload"))

    assert {:ok, %{"scrobbles" => [_last], "next_cursor" => nil}} =
             call_tool(Tools.MusicGetScrobbles, %{from_uts: timestamp, limit: 2, cursor: cursor})
  end

  test "daily summary and top items expose local archive aggregates" do
    assert {:ok, %{"rows" => [%{"scrobbles" => 3, "unique_artists" => 2}]}} =
             call_tool(Tools.MusicGetDailySummary, %{from: "2026-07-15", to: "2026-07-15"})

    assert {:ok, %{"rows" => [%{"artist_name" => "Brian Eno", "scrobbles" => 2} | _]}} =
             call_tool(Tools.MusicGetTopItems, %{
               kind: "artist",
               from: "2026-07-15",
               to: "2026-07-15"
             })
  end

  test "sync status exposes progress but never the API key" do
    Application.put_env(:mcp, :lastfm_api_key, "must-not-leak")
    on_exit(fn -> Application.delete_env(:mcp, :lastfm_api_key) end)

    assert {:ok, status} = call_tool(Tools.MusicGetSyncStatus, %{})
    assert status["username"] == nil
    assert status["library"]["scrobble_count"] == 3
    refute inspect(status) =~ "must-not-leak"
  end
end
