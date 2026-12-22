defmodule Mcp.Health.WhoopAccountBindingTest do
  use ExUnit.Case, async: false

  alias Mcp.Health.{Providers, Whoop}
  alias Mcp.Health.Whoop.{Backfill, Normalizer, SourceIdentity}
  alias Mcp.Repos.Health, as: Repo

  @tz "Europe/Berlin"
  @repo_query_event [:mcp, :repo, :query]

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)

    Application.put_env(:mcp, :whoop_client_id, "wc")
    Application.put_env(:mcp, :whoop_client_secret, "ws")

    {:ok, _tokens} =
      Providers.save_tokens(:whoop, %{
        access_token: "AT",
        refresh_token: "RT",
        expires_at: System.system_time(:millisecond) + 3_600_000,
        scope: "read:recovery read:cycles read:workout read:sleep read:profile offline"
      })

    on_exit(fn ->
      Application.delete_env(:mcp, :whoop_client_id)
      Application.delete_env(:mcp, :whoop_client_secret)
      Application.delete_env(:mcp, :whoop_api_get)
      Application.delete_env(:mcp, :whoop_profile_get)
      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
    end)

    :ok
  end

  test "completed WHOOP lane rejects another account before collection fetch or write" do
    test_pid = self()
    Application.put_env(:mcp, :whoop_profile_get, fn -> {:ok, %{"user_id" => 10_129}} end)

    Application.put_env(:mcp, :whoop_api_get, fn url, _token ->
      send(test_pid, {:collection_fetch, url})
      {:ok, 200, Jason.encode!(%{"records" => [], "next_token" => nil})}
    end)

    assert {:ok, %{errors: 0}} =
             Whoop.force_sync(tz: @tz, now_ms: 1_780_000_000_000)

    fetched_urls =
      for _ <- 1..4 do
        assert_receive {:collection_fetch, url}
        url
      end

    assert Enum.any?(fetched_urls, &String.contains?(&1, "/activity/workout"))
    assert Enum.any?(fetched_urls, &String.contains?(&1, "/cycle"))
    assert Enum.any?(fetched_urls, &String.contains?(&1, "/recovery"))
    assert Enum.any?(fetched_urls, &String.contains?(&1, "/activity/sleep"))

    assert {:ok, first_connection_id} = SourceIdentity.from_profile(%{"user_id" => 10_129})

    assert [["complete", ^first_connection_id]] =
             query!(
               "SELECT status, connection_id FROM health_provider_backfills WHERE provider = 'whoop'"
             )

    Application.put_env(:mcp, :whoop_profile_get, fn -> {:ok, %{"user_id" => 20_999}} end)

    assert {:ok,
            %{
              errors: 1,
              workouts_upserted: 0,
              biometric_upserted: 0,
              retryable?: false
            }} = Whoop.force_sync(tz: @tz, now_ms: 1_780_000_100_000)

    refute_receive {:collection_fetch, _url}

    assert [["complete", ^first_connection_id]] =
             query!(
               "SELECT status, connection_id FROM health_provider_backfills WHERE provider = 'whoop'"
             )

    assert [[0]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
    assert [[0]] = query!("SELECT COUNT(*) FROM health_source_objects")
    assert [[0]] = query!("SELECT COUNT(*) FROM activity_events WHERE source = 'whoop'")
    assert [[0]] = query!("SELECT COUNT(*) FROM biometric_daily WHERE source = 'whoop'")
  end

  test "a failed first backfill remains bound and cannot be reset by another account" do
    first_connection_id = "account:first"
    second_connection_id = "account:second"
    raw = workout()

    Mcp.Health.upsert_activity(
      %{
        "source" => "whoop",
        "source_event_id" => "whoop-workout-#{raw["id"]}",
        "started_at" => raw["start"],
        "ended_at" => raw["end"],
        "local_date" => "2026-06-20",
        "activity_kind" => "cardio_intense",
        "active_kcal" => 999.0,
        "intensity" => 16.0 / 21,
        "raw_payload" => raw
      },
      provider_compatibility: true
    )

    assert {:error, %{code: "legacy_projection_drift", error_count: 1}} =
             run_backfill(first_connection_id)

    assert [["failed", ^first_connection_id, "legacy_projection_drift"]] =
             query!(
               "SELECT status, connection_id, last_error_code FROM health_provider_backfills WHERE provider = 'whoop'"
             )

    assert {:error, %{code: "provider_account_mismatch", error_count: 1}} =
             run_backfill(second_connection_id)

    assert [["failed", ^first_connection_id, "legacy_projection_drift"]] =
             query!(
               "SELECT status, connection_id, last_error_code FROM health_provider_backfills WHERE provider = 'whoop'"
             )

    assert [[1]] = query!("SELECT COUNT(*) FROM health_source_instances")
    assert [[1]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
    assert [[0]] = query!("SELECT COUNT(*) FROM health_source_objects WHERE is_current = 1")
  end

  test "existing WHOOP evidence rejects another account even when the binding ledger is absent" do
    first_connection_id = "account:existing-first"

    pending_workout =
      workout()
      |> Map.put("id", "existing-pending")
      |> Map.put("score_state", "PENDING_SCORE")
      |> Map.put("score", %{"strain" => 20.0, "kilojoule" => 9999.0})

    assert {:ok, %{"status" => "projected"}} =
             Normalizer.ingest_workout(pending_workout, @tz, connection_id: first_connection_id)

    assert [] = query!("SELECT connection_id FROM health_provider_backfills")
    assert [[1]] = query!("SELECT COUNT(*) FROM health_source_instances")
    assert [[1]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
    assert [[1]] = query!("SELECT COUNT(*) FROM health_source_objects")
    assert [[0]] = query!("SELECT COUNT(*) FROM activity_events WHERE source = 'whoop'")

    test_pid = self()
    Application.put_env(:mcp, :whoop_profile_get, fn -> {:ok, %{"user_id" => 20_999}} end)

    Application.put_env(:mcp, :whoop_api_get, fn url, _token ->
      send(test_pid, {:collection_fetch, url})
      {:ok, 200, Jason.encode!(%{"records" => [], "next_token" => nil})}
    end)

    assert {:ok,
            %{
              errors: 1,
              workouts_upserted: 0,
              biometric_upserted: 0,
              retryable?: false
            }} = Whoop.force_sync(tz: @tz, now_ms: 1_780_000_100_000)

    refute_receive {:collection_fetch, _url}
    assert [] = query!("SELECT connection_id FROM health_provider_backfills")
    assert [[1]] = query!("SELECT COUNT(*) FROM health_source_instances")
    assert [[1]] = query!("SELECT COUNT(*) FROM health_ingest_batches")
    assert [[1]] = query!("SELECT COUNT(*) FROM health_source_objects")
    assert [[0]] = query!("SELECT COUNT(*) FROM activity_events WHERE source = 'whoop'")
  end

  test "completed backfill deterministically re-audits every owned legacy target" do
    connection_id = "account:hot-path"

    for index <- 1..12 do
      raw = Map.put(workout(), "id", "hot-path-#{index}")

      Mcp.Health.upsert_activity(
        %{
          "source" => "whoop",
          "source_event_id" => "whoop-workout-#{raw["id"]}",
          "started_at" => raw["start"],
          "ended_at" => raw["end"],
          "local_date" => "2026-06-20",
          "activity_kind" => "cardio_intense",
          "active_kcal" => 500.0,
          "intensity" => 16.0 / 21,
          "raw_payload" => raw
        },
        provider_compatibility: true
      )
    end

    assert {:ok, %{operation: :backfilled, processed_count: 12}} =
             run_backfill(connection_id)

    assert [[12]] = query!("SELECT COUNT(*) FROM health_legacy_projection_ownership")

    handler_id = {__MODULE__, make_ref()}

    assert :ok =
             :telemetry.attach(
               handler_id,
               @repo_query_event,
               &__MODULE__.forward_repo_query/4,
               {self(), Repo}
             )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert {:ok, %{operation: :noop, processed_count: 12}} = run_backfill(connection_id)
    first_queries = take_repo_queries()

    assert {:ok, %{operation: :noop, processed_count: 12}} = run_backfill(connection_id)
    second_queries = take_repo_queries()

    assert first_queries == second_queries

    assert 12 ==
             Enum.count(first_queries, fn query ->
               normalized = String.downcase(query)

               String.contains?(normalized, "select source, source_event_id") and
                 String.contains?(normalized, "from activity_events") and
                 String.contains?(normalized, "where source = ? and source_event_id = ?")
             end)

    assert Enum.all?(first_queries, fn query ->
             query
             |> String.trim_leading()
             |> String.downcase()
             |> String.starts_with?("select")
           end)
  end

  @doc false
  def forward_repo_query(_event, _measurements, %{repo: repo, query: query}, {pid, repo}) do
    send(pid, {:health_repo_query, query})
  end

  def forward_repo_query(_event, _measurements, _metadata, _config), do: :ok

  defp run_backfill(connection_id) do
    Backfill.run(
      tz: @tz,
      connection_id: connection_id,
      lock_trans: fn _lock, fun -> fun.() end
    )
  end

  defp workout do
    %{
      "id" => "binding-w1",
      "sport_name" => "running",
      "start" => "2026-06-20T07:00:00Z",
      "end" => "2026-06-20T07:45:00Z",
      "score_state" => "SCORED",
      "score" => %{
        "strain" => 16.0,
        "kilojoule" => 2092.0,
        "percent_recorded" => 100
      }
    }
  end

  defp query!(sql) do
    %{rows: rows} = Repo.query!(sql, [])
    rows
  end

  defp take_repo_queries(queries \\ []) do
    receive do
      {:health_repo_query, query} -> take_repo_queries([query | queries])
    after
      0 -> Enum.reverse(queries)
    end
  end
end
