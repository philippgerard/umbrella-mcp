defmodule Mcp.MusicPersistenceTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Mcp.Music
  alias Mcp.Music.{Scrobble, SyncState}
  alias Mcp.Repos.Music, as: Repo

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)

    Repo.delete_all(Scrobble)
    Repo.delete_all(SyncState)
    :ok
  end

  test "complete-window reconciliation preserves same-second multiplicity and stable local IDs" do
    timestamp = uts("2026-07-15T08:00:00Z")

    scrobble =
      track(timestamp, "Nils Frahm", "Says", %{
        album_name: "Spaces",
        raw_payload: %{"provider" => "lastfm", "token" => "original"}
      })

    assert {:ok, %{inserted: 2, updated: 0, deleted: 0, stored: 2}} =
             Music.reconcile_window([scrobble, scrobble], timestamp, timestamp + 1)

    rows = Repo.all(from(s in Scrobble, order_by: s.occurrence))
    assert Enum.map(rows, & &1.occurrence) == [1, 2]
    assert Enum.map(rows, & &1.id) |> Enum.uniq() |> length() == 2
    assert Enum.all?(rows, &is_nil(&1.track_mbid))
    assert Jason.decode!(hd(rows).raw_payload)["token"] == "original"

    original_ids = Enum.map(rows, & &1.id)
    updated = Map.merge(scrobble, %{loved: "1", raw_payload: %{"token" => "updated"}})

    assert {:ok, %{inserted: 0, updated: 2, deleted: 0}} =
             Music.reconcile_window([updated, updated], timestamp, timestamp + 1)

    rows = Repo.all(from(s in Scrobble, order_by: s.occurrence))
    assert Enum.map(rows, & &1.id) == original_ids
    assert Enum.all?(rows, & &1.loved)

    assert {:ok, %{inserted: 0, updated: 1, deleted: 1, stored: 1}} =
             Music.reconcile_window([updated], timestamp, timestamp + 1)

    assert [%Scrobble{id: retained_id, occurrence: 1}] = Repo.all(Scrobble)
    assert retained_id == hd(original_ids)
  end

  test "a row outside the declared reconciliation window fails without mutating storage" do
    timestamp = uts("2026-07-15T08:00:00Z")

    assert {:error, {:track_outside_window, ^timestamp}} =
             Music.reconcile_window([track(timestamp, "A", "B")], timestamp + 1, timestamp + 2)

    assert Repo.aggregate(Scrobble, :count) == 0
  end

  test "scrobble reads use a duplicate-safe keyset cursor and honor UTC and local-date bounds" do
    timestamps = [
      uts("2026-07-14T21:30:00Z"),
      uts("2026-07-14T22:30:00Z"),
      uts("2026-07-15T08:00:00Z"),
      uts("2026-07-15T09:00:00Z")
    ]

    tracks =
      Enum.with_index(timestamps, 1)
      |> Enum.map(fn {timestamp, index} -> track(timestamp, "Artist", "Track #{index}") end)

    assert {:ok, _} =
             Music.reconcile_window(tracks, Enum.min(timestamps), Enum.max(timestamps) + 1)

    assert {:ok, %{scrobbles: first, next_cursor: cursor}} =
             Music.list_scrobbles(%{limit: 2})

    assert Enum.map(first, & &1.track_name) == ["Track 4", "Track 3"]
    assert is_binary(cursor)

    assert {:ok, %{scrobbles: second, next_cursor: nil}} =
             Music.list_scrobbles(%{limit: 2, cursor: cursor})

    assert Enum.map(second, & &1.track_name) == ["Track 2", "Track 1"]
    assert MapSet.disjoint?(ids(first), ids(second))

    assert {:ok, %{scrobbles: local_day}} =
             Music.list_scrobbles(%{from_date: "2026-07-14", to_date: "2026-07-14"})

    assert Enum.map(local_day, & &1.track_name) == ["Track 1"]

    from_s = uts("2026-07-14T22:00:00Z")
    to_s = uts("2026-07-15T09:00:00Z")

    assert {:ok, %{scrobbles: bounded}} =
             Music.list_scrobbles(%{from_s: from_s, to_s: to_s})

    assert Enum.map(bounded, & &1.track_name) == ["Track 3", "Track 2"]
    assert {:error, :invalid_cursor} = Music.list_scrobbles(%{cursor: "not-a-cursor"})
  end

  test "daily summaries, top items, and coverage expose analysis-ready aggregates" do
    day_one = uts("2026-07-15T10:00:00Z")
    day_two = uts("2026-07-16T10:00:00Z")

    tracks = [
      track(day_one, "Artist A", "Track X", %{album_name: "Album A"}),
      track(day_one + 1, "Artist A", "Track X", %{album_name: "Album A"}),
      track(day_one + 2, "Artist A", "Track Y", %{album_name: "Album A"}),
      track(day_one + 3, "Artist B", "Track Z", %{album_name: "Album B"}),
      track(day_two, "Artist B", "Track Z", %{album_name: "Album B"})
    ]

    assert {:ok, _} = Music.reconcile_window(tracks, day_one, day_two + 1)

    assert {:ok, [first_day, second_day]} =
             Music.daily_summaries("2026-07-15", "2026-07-16")

    assert first_day == %{
             date: "2026-07-15",
             scrobbles: 4,
             unique_artists: 2,
             unique_tracks: 3,
             first_scrobble_uts: day_one,
             last_scrobble_uts: day_one + 3
           }

    assert second_day.scrobbles == 1

    assert {:ok, [top_artist | _]} =
             Music.top_items(:artist, "2026-07-15", "2026-07-16")

    assert top_artist.artist_name == "Artist A"
    assert top_artist.scrobbles == 3

    assert {:ok, [top_track | _]} =
             Music.top_items(:track, "2026-07-15", "2026-07-16")

    assert top_track.track_name == "Track Z"
    assert top_track.scrobbles == 2

    assert {:ok, [top_album | _]} =
             Music.top_items(:album, "2026-07-15", "2026-07-16")

    assert top_album.album_name == "Album A"
    assert top_album.scrobbles == 3

    assert %{
             scrobble_count: 5,
             earliest_scrobbled_at_uts: ^day_one,
             latest_scrobbled_at_uts: ^day_two,
             earliest_scrobbled_at: "2026-07-15T10:00:00Z",
             latest_scrobbled_at: "2026-07-16T10:00:00Z"
           } = Music.library_stats()
  end

  test "backfill pages and their checkpoint commit atomically and replay idempotently" do
    cutoff = uts("2026-07-15T10:00:00Z")
    timestamp = cutoff - 60
    duplicate = track(timestamp, "Max Richter", "On the Nature of Daylight")

    assert {:ok, %SyncState{status: "running", cutoff_s: ^cutoff, next_page: 1}} =
             Music.begin_backfill(cutoff)

    assert {:error, :track_after_backfill_cutoff} =
             Music.commit_backfill_page(
               [track(cutoff, "Boundary", "Must stay incremental")],
               %{cutoff_s: cutoff, page: 1}
             )

    assert Music.backfill_state().next_page == 1
    assert Repo.aggregate(Scrobble, :count) == 0

    page_one_meta = %{cutoff_s: cutoff, page: 1, next_page: 2, total_pages: 2, total: 2}

    assert {:ok, %{status: :committed, page: 1, stored: 1}} =
             Music.commit_backfill_page([duplicate], page_one_meta)

    assert {:ok, %{status: :already_committed, stored: 0}} =
             Music.commit_backfill_page([duplicate], page_one_meta)

    assert {:error, {:unexpected_page, 2, 3}} =
             Music.commit_backfill_page([duplicate], %{cutoff_s: cutoff, page: 3})

    assert {:ok,
            %{
              status: :committed,
              page: 2,
              stored: 1,
              state: %SyncState{status: "complete", completed_at: completed_at}
            }} =
             Music.commit_backfill_page([duplicate], %{
               cutoff_s: cutoff,
               page: 2,
               next_page: 3,
               total_pages: 2,
               total: 2,
               complete: true,
               metadata: %{reason: "all_pages_fetched"}
             })

    assert is_integer(completed_at)

    assert Enum.map(Repo.all(from(s in Scrobble, order_by: s.occurrence)), & &1.occurrence) == [
             1,
             2
           ]

    assert %SyncState{
             status: "complete",
             cursor_s: ^timestamp,
             next_page: 3,
             rows_imported: 2,
             last_row_count: 1
           } = Music.backfill_state()

    assert Jason.decode!(Music.backfill_state().metadata) == %{"reason" => "all_pages_fetched"}

    assert {:ok, %SyncState{cursor_s: 42, target_s: 84, status: "running"}} =
             Music.record_sync("incremental", %{
               from_s: 40,
               to_s: 85,
               cursor_s: 42,
               target_s: 84,
               status: "running",
               pages_processed: 3,
               metadata: %{window: "bounded"}
             })

    incremental = Music.get_sync_state("incremental")
    assert incremental.from_s == 40
    assert incremental.to_s == 85
    assert incremental.pages_processed == 3
    assert is_integer(incremental.last_run_at)
  end

  defp track(timestamp, artist, name, extra \\ %{}) do
    Map.merge(
      %{
        uts: timestamp,
        artist_name: artist,
        track_name: name,
        artist_mbid: nil,
        track_mbid: nil,
        album_mbid: nil,
        track_url: "https://www.last.fm/music/#{URI.encode(artist)}/_/#{URI.encode(name)}"
      },
      extra
    )
  end

  defp uts(iso8601) do
    {:ok, datetime, 0} = DateTime.from_iso8601(iso8601)
    DateTime.to_unix(datetime)
  end

  defp ids(scrobbles), do: scrobbles |> Enum.map(& &1.id) |> MapSet.new()
end
