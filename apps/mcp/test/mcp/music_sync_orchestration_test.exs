defmodule Mcp.Music.SyncOrchestrationTest do
  use ExUnit.Case, async: false

  use Oban.Testing,
    repo: Mcp.Repos.Oban,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  alias Mcp.Music.Sync
  alias Mcp.Music.{BackfillWorker, Scrobble, SyncState, SyncTestClient, SyncTestStore, SyncWorker}
  alias Mcp.Repos.Music, as: MusicRepo
  alias Mcp.SyncFailures

  @username "example_listener"

  @env_keys [
    :lastfm_adapter_enabled,
    :lastfm_api_key,
    :lastfm_username,
    :lastfm_client_module,
    :lastfm_music_module,
    :lastfm_sync_overlap_hours,
    :lastfm_sync_max_pages,
    :lastfm_backfill_pages_per_job,
    :lastfm_request_delay_ms,
    :lastfm_page_limit,
    :sync_failures_record
  ]

  setup do
    previous = Map.new(@env_keys, &{&1, Application.get_env(:mcp, &1, :missing)})
    oban_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Oban, shared: true)
    music_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(MusicRepo, shared: true)
    SyncTestStore.reset()
    MusicRepo.delete_all(Scrobble)
    MusicRepo.delete_all(SyncState)

    on_exit(fn ->
      Enum.each(previous, fn
        {key, :missing} -> Application.delete_env(:mcp, key)
        {key, value} -> Application.put_env(:mcp, key, value)
      end)

      Ecto.Adapters.SQL.Sandbox.stop_owner(music_owner)
      Ecto.Adapters.SQL.Sandbox.stop_owner(oban_owner)
    end)

    :ok
  end

  test "incremental sync fetches a complete bounded window and preserves same-second plays" do
    duplicate = track("Repeat", 150)

    SyncTestClient.reset(fn _user, opts ->
      case opts[:page] do
        1 ->
          page(
            [
              Map.put(track("Playing", nil), :now_playing, true),
              duplicate,
              duplicate
            ],
            1,
            2,
            5
          )

        2 ->
          page(
            [track("At lower bound", 100), track("Inside", 199), track("Too new", 200)],
            2,
            2,
            5
          )
      end
    end)

    assert {:ok, result} =
             Sync.run_incremental(
               user: @username,
               client: SyncTestClient,
               music: SyncTestStore,
               from_s: 100,
               to_s: 200,
               delay_ms: 7,
               sleep: fn milliseconds -> send(self(), {:slept, milliseconds}) end
             )

    assert result.pages_processed == 2
    assert result.tracks_fetched == 4
    assert_received {:slept, 7}

    assert [%{from_s: 100, to_s: 200, tracks: tracks}] =
             SyncTestStore.snapshot().reconciliations

    assert Enum.count(tracks, &(&1.track_name == "Repeat" and &1.scrobbled_at_uts == 150)) == 2
    assert Enum.map(tracks, & &1.scrobbled_at_uts) == [150, 150, 100, 199]
    refute Enum.any?(tracks, &Map.has_key?(&1, :now_playing))

    assert Enum.all?(SyncTestClient.calls(), fn {_user, opts} ->
             opts[:from] == 100 and opts[:to] == 199 and opts[:extended] == true
           end)

    assert SyncTestStore.backfill_state().cutoff_s == 100
  end

  test "application config does not select a Last.fm account" do
    assert Application.get_env(:mcp, :lastfm_username) == nil
  end

  test "incremental orchestration persists the normalized client shape through the real Music repo" do
    SyncTestClient.reset(fn _user, opts ->
      page([track("Stored end to end", opts[:from] + 10)], 1, 1, 1)
    end)

    assert {:ok, %{tracks_fetched: 1}} =
             Sync.run_incremental(
               user: @username,
               client: SyncTestClient,
               music: Mcp.Music,
               from_s: 100,
               to_s: 200,
               delay_ms: 0
             )

    assert [%Scrobble{track_name: "Stored end to end", scrobbled_at_uts: 110}] =
             MusicRepo.all(Scrobble)

    assert %SyncState{username: @username, cutoff_s: 100} = Mcp.Music.backfill_state()
  end

  test "backfill fixes its cutoff, commits bounded pages, and resumes from the checkpoint" do
    SyncTestClient.reset(fn _user, opts ->
      case opts[:page] do
        1 ->
          page([track("Same second", 6_000), track("Same second", 6_000)], 1, 3, 4)

        2 ->
          page([track("Older", 5_000)], 2, 3, 4)

        3 ->
          page(
            [track("Oldest", 4_000), Map.put(track("Playing", nil), :now_playing, true)],
            3,
            3,
            4
          )
      end
    end)

    base_opts = [
      user: @username,
      client: SyncTestClient,
      music: SyncTestStore,
      now_s: 10_000,
      cutoff_s: 6_400,
      overlap_hours: 1,
      pages_per_job: 2,
      delay_ms: 5,
      sleep: fn milliseconds -> send(self(), {:slept, milliseconds}) end
    ]

    assert {:ok, first} = Sync.run_backfill_chunk(base_opts)
    refute first.complete?
    assert first.cutoff_s == 6_400
    assert first.next_page == 3
    assert first.pages_processed == 2
    assert first.tracks_processed == 3
    assert_received {:slept, 5}

    assert {:ok, second} = Sync.run_backfill_chunk(base_opts)
    assert second.complete?
    assert second.pages_processed == 1
    assert second.tracks_processed == 1

    calls = SyncTestClient.calls()
    assert Enum.map(calls, fn {_user, opts} -> opts[:page] end) == [1, 2, 3]
    assert Enum.all?(calls, fn {_user, opts} -> opts[:to] == 6_399 end)
    assert Enum.all?(calls, fn {_user, opts} -> opts[:extended] == true end)

    commits = SyncTestStore.snapshot().commits |> Enum.reverse()
    assert Enum.map(commits, fn {_tracks, metadata} -> metadata.page end) == [1, 2, 3]
    assert commits |> Enum.at(0) |> elem(0) |> length() == 2
    assert SyncTestStore.backfill_state().status == "complete"
  end

  test "retryable upstream errors retain the durable page and are recorded" do
    test_pid = self()

    Application.put_env(:mcp, :sync_failures_record, fn attrs ->
      send(test_pid, {:sync_failure, attrs})
      :ok
    end)

    {:ok, _state} = SyncTestStore.begin_backfill(5_000, username: @username)

    {:ok, _state} =
      SyncTestStore.commit_backfill_page([track("First", 4_500)], %{
        cutoff_s: 5_000,
        page: 1,
        next_page: 2,
        total_pages: 10,
        total: 2_000
      })

    error = %{
      kind: :api,
      retryable: true,
      code: 29,
      status: nil,
      retry_after: 120,
      message: "rate limit exceeded"
    }

    SyncTestClient.reset(fn _user, _opts -> {:error, error} end)

    assert {:error, returned_error} =
             Sync.run_backfill_chunk(
               user: @username,
               client: SyncTestClient,
               music: SyncTestStore,
               pages_per_job: 5,
               delay_ms: 0
             )

    assert Map.drop(returned_error, [:failure_count]) == error
    assert returned_error.failure_count == 1
    assert SyncTestStore.backfill_state().next_page == 2
    assert SyncTestStore.get_sync_state("backfill").last_error == "rate limit exceeded"
    assert Sync.retry_delay_seconds(error, 1) == 120

    assert_receive {:sync_failure, failure}
    assert failure.mcp == "music"
    assert failure.source_id == "lastfm"
    assert failure.resource == "backfill"
    assert failure.outcome == "failed"
    assert failure.row_count == 0
    assert [%{kind: "api", provider_code: 29, retryable: true}] = failure.errors
  end

  test "status reports coverage and progress without exposing credentials" do
    Application.put_env(:mcp, :lastfm_adapter_enabled, true)
    Application.put_env(:mcp, :lastfm_api_key, "must-not-leak")
    Application.put_env(:mcp, :lastfm_username, @username)

    SyncTestStore.put_library_stats(%{
      scrobble_count: 1_000,
      earliest_scrobbled_at: 1_200_000_000,
      latest_scrobbled_at: 1_700_000_000
    })

    {:ok, _state} =
      SyncTestStore.begin_backfill(1_600_000_000, username: @username)

    {:ok, _state} =
      SyncTestStore.commit_backfill_page([], %{
        cutoff_s: 1_600_000_000,
        page: 4,
        next_page: 5,
        total_pages: 20,
        total: 4_000
      })

    SyncTestStore.record_sync("incremental", %{
      status: "complete",
      last_run_at: 10,
      last_success_at: 10,
      last_error: nil,
      last_row_count: 30
    })

    status = Sync.status(music: SyncTestStore)

    assert status.configured
    assert status.enabled
    assert status.username == @username
    assert status.library.scrobble_count == 1_000
    assert status.backfill.next_page == 5
    assert_in_delta status.backfill.progress, 0.2, 0.001
    refute inspect(status) =~ "must-not-leak"
  end

  test "hourly worker uses the serial music queue and bootstraps the unique backfill" do
    configure_scheduled_sync()

    SyncTestClient.reset(fn _user, opts ->
      page([track("Recent", opts[:to])], 1, 1, 1)
    end)

    assert Ecto.Changeset.get_change(SyncWorker.new(%{}), :queue) == "music"
    assert Ecto.Changeset.get_change(BackfillWorker.new(%{}), :queue) == "music"
    assert :ok = SyncWorker.perform(%Oban.Job{attempt: 1, args: %{}})
    assert_enqueued(worker: BackfillWorker, queue: :music)

    assert [%{tracks: [%{track_name: "Recent"}]}] =
             SyncTestStore.snapshot().reconciliations
  end

  test "hourly worker does not start historical pages until the recent boundary is covered" do
    configure_scheduled_sync()

    SyncTestClient.reset(fn _user, _opts ->
      {:error, %{kind: :transport, retryable: true, message: "offline"}}
    end)

    assert {:snooze, 30} = SyncWorker.perform(%Oban.Job{attempt: 1, args: %{}})
    refute_enqueued(worker: BackfillWorker, queue: :music)
    assert SyncTestStore.backfill_state().cutoff_s
  end

  test "hourly worker retry failures share one history row after recovery" do
    diagnostics_owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.SyncDiagnostics)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(diagnostics_owner) end)
    configure_scheduled_sync()

    assert {:ok, job} = %{} |> SyncWorker.new() |> Oban.insert()

    SyncTestClient.reset(fn _user, _opts ->
      {:error,
       %{kind: :api, code: 8, status: 500, retryable: true, message: "backend service failed"}}
    end)

    assert {:snooze, 30} = SyncWorker.perform(job)
    assert [%{id: failure_id}] = SyncFailures.recent("music", "lastfm")
    assert {:snooze, 60} = SyncWorker.perform(job)

    SyncTestClient.reset(fn _user, opts -> page([], opts[:page], 0, 0) end)
    assert :ok = SyncWorker.perform(job)

    assert %{status: "complete", consecutive_errors: 0} =
             SyncTestStore.get_sync_state("incremental")

    assert [failure] = SyncFailures.recent("music", "lastfm")
    assert failure.id == failure_id
    assert failure.error_count == 2
    assert failure.resource == "incremental"
    assert length(failure.errors) == 2

    assert Enum.all?(failure.errors, fn error ->
             match?(%{"http_status" => 500, "provider_code" => "8", "retryable" => true}, error)
           end)
  end

  test "hourly worker probes a Pro-required failure once a day with a readable message" do
    configure_scheduled_sync()
    test_pid = self()

    SyncTestClient.reset(fn _user, _opts ->
      send(test_pid, :lastfm_called)

      {:error,
       %{
         kind: :pro_required,
         code: 33,
         status: 403,
         retryable: false,
         message: "Pro Required - The owner of this API key must have an active Pro subscription"
       }}
    end)

    assert {:discard, _reason} = SyncWorker.perform(%Oban.Job{attempt: 1, args: %{}})
    assert_received :lastfm_called

    assert %{status: "error", last_error: message, last_run_at: last_run_at} =
             Sync.status(include_library: false).incremental

    assert message =~ "Pro subscription"
    refute message =~ "[redacted]"

    assert :ok = SyncWorker.perform(%Oban.Job{attempt: 1, args: %{}})
    refute_received :lastfm_called

    assert Sync.pro_required_pause?(last_run_at + 23 * 3_600_000)
    refute Sync.pro_required_pause?(last_run_at + 24 * 3_600_000)
  end

  test "incremental recovery extends to the last successful window instead of leaving a gap" do
    {:ok, _state} = SyncTestStore.begin_backfill(6_400, username: @username)

    {:ok, _state} =
      SyncTestStore.record_sync("incremental", %{
        status: "complete",
        from_s: 6_400,
        to_s: 10_000,
        last_success_at: 10_000_000
      })

    SyncTestClient.reset(fn _user, opts -> page([], opts[:page], 0, 0) end)

    assert {:ok, result} =
             Sync.run_incremental(
               user: @username,
               client: SyncTestClient,
               music: SyncTestStore,
               now_s: 20_000,
               overlap_hours: 1,
               delay_ms: 0
             )

    assert result.from_s == 6_400
    assert [{_user, opts}] = SyncTestClient.calls()
    assert opts[:from] == 6_400
    assert opts[:to] == 19_999
  end

  test "oversized catch-up windows split into complete contiguous segments automatically" do
    SyncTestClient.reset(fn _user, opts ->
      bounds = {opts[:from], opts[:to] + 1}

      case bounds do
        {0, 100} -> page([track("Probe", 99)], 1, 3, 3)
        {0, 50} -> page([track("Older", 10)], 1, 1, 1)
        {50, 100} -> page([track("Newer", 90)], 1, 1, 1)
      end
    end)

    assert {:ok, result} =
             Sync.run_incremental(
               user: @username,
               client: SyncTestClient,
               music: SyncTestStore,
               from_s: 0,
               to_s: 100,
               max_pages: 2,
               delay_ms: 7,
               sleep: fn milliseconds -> send(self(), {:split_slept, milliseconds}) end
             )

    assert result.segments_processed == 2
    assert result.pages_processed == 2
    assert result.tracks_fetched == 2
    assert_received {:split_slept, 7}
    assert_received {:split_slept, 7}

    assert SyncTestClient.calls()
           |> Enum.map(fn {_user, opts} -> {opts[:from], opts[:to] + 1} end) ==
             [{0, 100}, {0, 50}, {50, 100}]

    assert SyncTestStore.snapshot().reconciliations
           |> Enum.reverse()
           |> Enum.map(&{&1.from_s, &1.to_s}) == [{0, 50}, {50, 100}]
  end

  test "sync fails closed when configuration points at a different Last.fm account" do
    {:ok, _state} = SyncTestStore.begin_backfill(100, username: "another-user")
    SyncTestClient.reset(fn _user, _opts -> flunk("mismatched archive must not be fetched") end)

    assert {:error,
            %{
              kind: :configuration,
              retryable: false,
              message: message
            }} =
             Sync.run_incremental(
               user: @username,
               client: SyncTestClient,
               music: SyncTestStore,
               from_s: 100,
               to_s: 200,
               delay_ms: 0
             )

    assert message =~ "bound to Last.fm user another-user"
    assert SyncTestClient.calls() == []
  end

  test "backfill worker snoozes after one bounded durable chunk" do
    configure_scheduled_sync()
    Application.put_env(:mcp, :lastfm_backfill_pages_per_job, 1)
    Application.put_env(:mcp, :lastfm_request_delay_ms, 1_000)
    {:ok, _state} = SyncTestStore.begin_backfill(1_000, username: @username)

    SyncTestClient.reset(fn _user, opts ->
      page([track("Historical", opts[:to])], opts[:page], 2, 2)
    end)

    assert {:snooze, 1} = BackfillWorker.perform(%Oban.Job{attempt: 1, args: %{}})
    assert SyncTestStore.backfill_state().next_page == 2
    assert length(SyncTestStore.snapshot().commits) == 1
  end

  test "successful chunk snoozes do not inflate transient-error backoff" do
    configure_scheduled_sync()
    {:ok, _state} = SyncTestStore.begin_backfill(1_000, username: @username)

    SyncTestClient.reset(fn _user, _opts ->
      {:error, %{kind: :transport, retryable: true, message: "offline"}}
    end)

    snoozed_job = %Oban.Job{attempt: 8, max_attempts: 27, args: %{}}
    assert {:snooze, 30} = BackfillWorker.perform(snoozed_job)
    assert {:snooze, 60} = BackfillWorker.perform(snoozed_job)
  end

  test "a successful backfill chunk resets the consecutive error streak" do
    configure_scheduled_sync()
    Application.put_env(:mcp, :lastfm_backfill_pages_per_job, 1)
    Application.put_env(:mcp, :lastfm_request_delay_ms, 1_000)
    {:ok, _state} = SyncTestStore.begin_backfill(1_000, username: @username)

    offline = fn _user, _opts ->
      {:error, %{kind: :transport, retryable: true, message: "offline"}}
    end

    job = %Oban.Job{attempt: 1, args: %{}}
    SyncTestClient.reset(offline)
    assert {:snooze, 30} = BackfillWorker.perform(job)
    assert SyncTestStore.get_sync_state("backfill").consecutive_errors == 1

    SyncTestClient.reset(fn _user, opts ->
      page([track("Recovered", opts[:to])], opts[:page], 2, 2)
    end)

    assert {:snooze, 1} = BackfillWorker.perform(job)
    assert SyncTestStore.get_sync_state("backfill").consecutive_errors == 0

    SyncTestClient.reset(offline)
    assert {:snooze, 30} = BackfillWorker.perform(job)
  end

  defp page(tracks, page, total_pages, total) do
    {:ok, %{tracks: tracks, page: page, per_page: 200, total_pages: total_pages, total: total}}
  end

  defp track(name, played_at) do
    %{
      track: name,
      track_mbid: nil,
      artist: "Artist",
      artist_mbid: nil,
      album: "Album",
      album_mbid: nil,
      url: "https://last.fm/track/#{name}",
      loved: false,
      now_playing: false,
      played_at: played_at
    }
  end

  defp configure_scheduled_sync do
    Application.put_env(:mcp, :lastfm_adapter_enabled, true)
    Application.put_env(:mcp, :lastfm_api_key, "test-key")
    Application.put_env(:mcp, :lastfm_username, @username)
    Application.put_env(:mcp, :lastfm_client_module, SyncTestClient)
    Application.put_env(:mcp, :lastfm_music_module, SyncTestStore)
    Application.put_env(:mcp, :lastfm_request_delay_ms, 0)
  end
end
