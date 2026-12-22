defmodule Mcp.Health.SyncTest do
  use ExUnit.Case, async: false
  import Ecto.Query

  alias Mcp.Health.{ProviderRefreshState, Providers, Whoop, Withings}
  alias Mcp.Health.Whoop.Client, as: WhoopClient
  alias Mcp.Health.Whoop.SyncWorker, as: WhoopSyncWorker
  alias Mcp.Health.Withings.SourceIdentity, as: WithingsSourceIdentity
  alias Mcp.Health.Withings.SyncWorker, as: WithingsSyncWorker
  alias Mcp.Repos.Health, as: Repo

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    Application.put_env(:mcp, :whoop_client_id, "wc")
    Application.put_env(:mcp, :whoop_client_secret, "ws")
    Application.put_env(:mcp, :withings_client_id, "vc")
    Application.put_env(:mcp, :withings_client_secret, "vs")
    Application.put_env(:mcp, :whoop_profile_get, fn -> {:ok, %{"user_id" => 10_129}} end)

    on_exit(fn ->
      for k <- [
            :whoop_client_id,
            :whoop_client_secret,
            :withings_client_id,
            :withings_client_secret,
            :whoop_api_get,
            :whoop_profile_get,
            :whoop_adapter_enabled,
            :whoop_refresh_lock_trans,
            :whoop_token_rotator,
            :whoop_sync_runner,
            :withings_api_post,
            :withings_adapter_enabled,
            :withings_refresh_lock_trans,
            :withings_sync_runner,
            :health_oauth_poster,
            :sync_failures_record
          ],
          do: Application.delete_env(:mcp, k)

      Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
    end)

    :ok
  end

  defp connect_whoop(expires_in_ms \\ 3_600_000) do
    {:ok, _} =
      Providers.save_tokens(:whoop, %{
        access_token: "AT",
        refresh_token: "RT",
        expires_at: Providers.now_ms() + expires_in_ms,
        scope: "read:recovery"
      })
  end

  defp connect_withings do
    {:ok, _} =
      Providers.save_authorization_tokens(:withings, %{
        access_token: "AT",
        refresh_token: "RT",
        expires_at: Providers.now_ms() + 3_600_000,
        scope: "user.metrics",
        connection_id: withings_connection_id()
      })
  end

  defp withings_connection_id do
    {:ok, connection_id} = WithingsSourceIdentity.from_oauth(%{"userid" => 10_129})
    connection_id
  end

  defp ok(map), do: {:ok, 200, Jason.encode!(map)}

  defp capture_sync_failures do
    pid = start_supervised!({Agent, fn -> [] end})

    Application.put_env(:mcp, :sync_failures_record, fn attrs ->
      Agent.update(pid, &[attrs | &1])
      :ok
    end)

    pid
  end

  defp captured_sync_failures(pid), do: Agent.get(pid, &Enum.reverse/1)

  test "Whoop's cron stays off the shared quarter-hour boundaries" do
    whoop_schedules =
      :mcp
      |> Application.fetch_env!(Oban)
      |> Keyword.fetch!(:plugins)
      |> Enum.find_value(fn
        {Oban.Plugins.Cron, opts} -> Keyword.fetch!(opts, :crontab)
        _plugin -> nil
      end)
      |> Enum.filter(fn entry -> elem(entry, 1) == WhoopSyncWorker end)

    assert whoop_schedules == [{"8,23,38,53 * * * *", WhoopSyncWorker}]
  end

  defp workout(id, sport, strain) do
    %{
      "id" => id,
      "sport_name" => sport,
      "start" => "2026-06-20T07:00:00Z",
      "end" => "2026-06-20T07:40:00Z",
      "score_state" => "SCORED",
      "score" => %{"strain" => strain, "kilojoule" => 2092.0}
    }
  end

  describe "whoop sync" do
    test "reads the v2 basic profile as the source-identity anchor" do
      connect_whoop()
      Application.delete_env(:mcp, :whoop_profile_get)

      Application.put_env(:mcp, :whoop_api_get, fn url, token ->
        assert String.ends_with?(url, "/developer/v2/user/profile/basic")
        assert token == "AT"
        ok(%{"user_id" => 10_129})
      end)

      assert {:ok, %{"user_id" => 10_129}} = WhoopClient.get_basic_profile()
    end

    test "follows next_token then stops on the empty page" do
      connect_whoop()
      ctr = :counters.new(1, [])

      Application.put_env(:mcp, :whoop_api_get, fn url, _t ->
        cond do
          String.contains?(url, "/activity/workout") ->
            :counters.add(ctr, 1, 1)

            if String.contains?(url, "nextToken"),
              do: ok(%{"records" => []}),
              else: ok(%{"records" => [workout("w1", "running", 6.0)], "next_token" => "t2"})

          true ->
            ok(%{"records" => []})
        end
      end)

      assert {:ok, counts} = Whoop.force_sync()
      assert counts.workouts_upserted == 1
      assert counts.errors == 0
      # page 1 (no token) + page 2 (nextToken=t2, empty) = 2 fetches
      assert :counters.get(ctr, 1) == 2
      assert Repo.aggregate(from(a in "activity_events", where: a.source == "whoop"), :count) == 1
    end

    test "maps known sport_name and buckets unknown sports to 'other'" do
      connect_whoop()

      Application.put_env(:mcp, :whoop_api_get, fn url, _t ->
        if String.contains?(url, "/activity/workout") do
          ok(%{
            "records" => [
              workout("w-known", "cycling", 8.0),
              workout("w-unknown", "kitesurfing", 9.0)
            ],
            "next_token" => nil
          })
        else
          ok(%{"records" => []})
        end
      end)

      assert {:ok, counts} = Whoop.force_sync()
      assert counts.workouts_upserted == 2

      kinds =
        Repo.all(
          from(a in "activity_events",
            where: a.source == "whoop",
            select: {a.source_event_id, a.activity_kind}
          )
        )
        |> Map.new()

      assert kinds["whoop-workout-w-known"] == "cardio_steady"
      assert kinds["whoop-workout-w-unknown"] == "other"
    end

    test "uses a still-valid token inside the former proactive-refresh window" do
      connect_whoop(10 * 60_000)

      Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
        flunk("a locally unexpired access token must not be refreshed")
      end)

      Application.put_env(:mcp, :whoop_api_get, fn _url, token ->
        assert token == "AT"
        ok(%{"records" => []})
      end)

      assert {:ok, counts} = Whoop.force_sync()
      assert counts.errors == 0
      refute counts.retryable?
      assert Providers.load_tokens(:whoop).access_token == "AT"
    end

    test "refreshes after the stored access token expires" do
      connect_whoop(-1_000)
      ctr = :counters.new(1, [])

      Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
        :counters.add(ctr, 1, 1)
        ok(%{access_token: "AT2", refresh_token: "RT2", expires_in: 3600, scope: "read:recovery"})
      end)

      Application.put_env(:mcp, :whoop_api_get, fn _url, token ->
        assert token == "AT2"
        ok(%{"records" => []})
      end)

      assert {:ok, %{errors: 0, retryable?: false}} = Whoop.force_sync()
      assert :counters.get(ctr, 1) == 1
      assert Providers.load_tokens(:whoop).access_token == "AT2"
      assert Providers.refresh_state(:whoop) == nil
    end

    test "concurrent token preparation serializes a rotating refresh token" do
      connect_whoop(-1_000)
      owner = self()
      counter = start_supervised!({Agent, fn -> 0 end})
      supervisor = start_supervised!({Task.Supervisor, []})

      Application.put_env(:mcp, :health_oauth_poster, fn _url, params ->
        attempt = Agent.get_and_update(counter, fn count -> {count + 1, count + 1} end)
        send(owner, {:refresh_started, self(), attempt, params["refresh_token"]})

        receive do
          :continue ->
            ok(%{
              access_token: "AT2",
              refresh_token: "RT2",
              expires_in: 3600,
              scope: "read:recovery"
            })
        end
      end)

      first = Task.Supervisor.async_nolink(supervisor, &WhoopClient.prepare_access_token/0)
      assert_receive {:refresh_started, refresh_pid, 1, "RT"}

      second = Task.Supervisor.async_nolink(supervisor, &WhoopClient.prepare_access_token/0)
      refute_receive {:refresh_started, _pid, _attempt, _token}, 100

      send(refresh_pid, :continue)
      assert {:ok, "AT2"} = Task.await(first)
      assert {:ok, "AT2"} = Task.await(second)
      assert Agent.get(counter, & &1) == 1
      assert Providers.load_tokens(:whoop).refresh_token == "RT2"
    end

    test "a bare OAuth 503 retries rather than costing a re-link" do
      connect_whoop(-1_000)
      failures = capture_sync_failures()
      private_body = ~s({"error":"temporary","refresh_token":"private"})

      Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
        {:ok, 503, private_body}
      end)

      Application.put_env(:mcp, :whoop_api_get, fn _url, _token ->
        flunk("provider resources must not run after OAuth preflight fails")
      end)

      assert {:ok, counts} = Whoop.force_sync()
      assert counts.errors == 1
      assert counts.retryable?

      # A gateway that could not deliver a response cannot prove WHOOP consumed
      # the one-use token, and a rotation that did happen is still caught: the
      # next attempt presents a burned token and is answered with invalid_grant.
      # Quarantining here gates the scheduled worker until a human re-links.
      refute Providers.refresh_blocked?(:whoop)

      assert [failure] = captured_sync_failures(failures)
      assert failure.outcome == "failed"
      assert failure.row_count == 0
      assert [error] = failure.errors
      assert error.phase == "oauth_refresh"
      assert error.resource == "token"
      assert error.kind == "oauth_http"
      assert error.http_status == 503
      assert error.retryable
      refute inspect(failure) =~ private_body
      refute inspect(failure) =~ "private"
    end

    test "a bare OAuth 500 is quarantined because rotation outcome is ambiguous" do
      connect_whoop(-1_000)
      failures = capture_sync_failures()
      private_body = ~s({"error":"temporary","refresh_token":"private"})

      Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
        {:ok, 500, private_body}
      end)

      Application.put_env(:mcp, :whoop_api_get, fn _url, _token ->
        flunk("provider resources must not run after OAuth preflight fails")
      end)

      assert {:ok, counts} = Whoop.force_sync()
      assert counts.errors == 1
      refute counts.retryable?

      # The token endpoint itself answered, so it may have rotated before
      # failing. That is the ambiguity the quarantine exists for.
      assert Providers.refresh_blocked?(:whoop)
      assert Providers.status(:whoop).token_expired

      assert [failure] = captured_sync_failures(failures)
      assert failure.outcome == "failed"
      assert failure.row_count == 0
      assert [error] = failure.errors
      assert error.phase == "oauth_refresh"
      assert error.resource == "token"
      assert error.kind == "oauth_http"
      assert error.http_status == 500
      refute error.retryable
      assert error.code == "rotation_outcome_unknown"
      assert error.message =~ "Re-link Whoop"
      refute inspect(failure) =~ private_body
      refute inspect(failure) =~ "private"
    end

    test "a lost refresh response is quarantined and the one-use token is never reposted" do
      connect_whoop(-1_000)
      counter = :counters.new(1, [])

      Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
        :counters.add(counter, 1, 1)
        {:error, "socket closed after request"}
      end)

      assert {:error,
              %{
                kind: :oauth_transport,
                retryable: false,
                code: "rotation_outcome_unknown"
              }} = WhoopClient.prepare_access_token()

      assert Providers.refresh_blocked?(:whoop)

      assert {:error, %{kind: :authentication, retryable: false}} =
               WhoopClient.prepare_access_token()

      assert :counters.get(counter, 1) == 1
    end

    test "an incomplete successful refresh response is quarantined without replay" do
      connect_whoop(-1_000)
      counter = :counters.new(1, [])

      Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
        :counters.add(counter, 1, 1)
        {:ok, 200, Jason.encode!(%{access_token: "possibly-rotated"})}
      end)

      assert {:error,
              %{
                kind: :oauth_response,
                retryable: false,
                code: "rotation_outcome_unknown"
              }} = WhoopClient.prepare_access_token()

      assert {:error, %{kind: :authentication}} = WhoopClient.prepare_access_token()
      assert Providers.refresh_blocked?(:whoop)
      assert :counters.get(counter, 1) == 1
    end

    test "unexpected successful refresh statuses are quarantined without replay" do
      for status <- [201, 204] do
        connect_whoop(-1_000)
        counter = :counters.new(1, [])

        Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
          :counters.add(counter, 1, 1)
          {:ok, status, ""}
        end)

        assert {:error,
                %{
                  kind: :oauth_response,
                  status: ^status,
                  retryable: false,
                  code: "rotation_outcome_unknown"
                }} = WhoopClient.prepare_access_token()

        assert Providers.refresh_blocked?(:whoop)
        assert {:error, %{kind: :authentication}} = WhoopClient.prepare_access_token()
        assert :counters.get(counter, 1) == 1
        assert :ok = Providers.clear_tokens(:whoop)
      end
    end

    test "a successful response that repeats the consumed refresh token is quarantined" do
      connect_whoop(-1_000)
      counter = :counters.new(1, [])

      Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
        :counters.add(counter, 1, 1)

        ok(%{
          access_token: "AT2",
          refresh_token: "RT",
          expires_in: 3600,
          scope: "offline read:recovery"
        })
      end)

      assert {:error,
              %{
                kind: :oauth_response,
                retryable: false,
                code: "rotation_outcome_unknown"
              }} = WhoopClient.prepare_access_token()

      assert Providers.load_tokens(:whoop).refresh_token == "RT"
      assert Providers.refresh_blocked?(:whoop)
      assert {:error, %{kind: :authentication}} = WhoopClient.prepare_access_token()
      assert :counters.get(counter, 1) == 1
    end

    test "process death after a provider success cannot replay the old refresh token" do
      connect_whoop(-1_000)
      owner = self()
      counter = :counters.new(1, [])
      supervisor = start_supervised!({Task.Supervisor, []})

      Application.put_env(:mcp, :health_oauth_poster, fn _url, params ->
        :counters.add(counter, 1, 1)
        assert params["refresh_token"] == "RT"

        ok(%{
          access_token: "AT2",
          refresh_token: "RT2",
          expires_in: 3600,
          scope: "offline read:recovery"
        })
      end)

      Application.put_env(:mcp, :whoop_token_rotator, fn :whoop, "RT", _attempt_id, _newset ->
        send(owner, {:rotation_commit_started, self()})

        receive do
          :never -> flunk("the test must terminate this process")
        end
      end)

      _task =
        Task.Supervisor.async_nolink(supervisor, &WhoopClient.prepare_access_token/0)

      assert_receive {:rotation_commit_started, refresh_pid}
      monitor = Process.monitor(refresh_pid)
      Process.exit(refresh_pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^refresh_pid, :killed}

      assert {:error, %{kind: :refresh_lock, retryable: true}} =
               WhoopClient.prepare_access_token()

      Repo.update_all(ProviderRefreshState,
        set: [started_at: Providers.now_ms() - 3 * 60_000]
      )

      assert {:error, %{kind: :authentication, retryable: false}} =
               WhoopClient.prepare_access_token()

      assert Providers.refresh_blocked?(:whoop)
      assert Providers.load_tokens(:whoop).refresh_token == "RT"
      assert :counters.get(counter, 1) == 1
    end

    test "successive expiries use each newly rotated refresh token exactly once" do
      connect_whoop(-1_000)
      owner = self()
      counter = :counters.new(1, [])

      Application.put_env(:mcp, :health_oauth_poster, fn _url, params ->
        :counters.add(counter, 1, 1)
        attempt = :counters.get(counter, 1)
        send(owner, {:refresh_token_used, attempt, params["refresh_token"]})

        ok(%{
          access_token: "AT#{attempt + 1}",
          refresh_token: "RT#{attempt + 1}",
          expires_in: 3600,
          scope: "offline read:recovery"
        })
      end)

      assert {:ok, "AT2"} = WhoopClient.prepare_access_token()
      assert_receive {:refresh_token_used, 1, "RT"}

      current = Providers.load_tokens(:whoop)

      assert {:ok, _} =
               Providers.save_tokens(:whoop, %{
                 access_token: current.access_token,
                 refresh_token: current.refresh_token,
                 expires_at: Providers.now_ms() - 1_000,
                 scope: current.scope
               })

      assert {:ok, "AT3"} = WhoopClient.prepare_access_token()
      assert_receive {:refresh_token_used, 2, "RT2"}
      assert Providers.load_tokens(:whoop).refresh_token == "RT3"
      assert :counters.get(counter, 1) == 2
    end

    test "invalid_request requires reconnect and later cron ticks do not repost it" do
      connect_whoop(-1_000)
      failures = capture_sync_failures()
      counter = :counters.new(1, [])

      Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
        :counters.add(counter, 1, 1)
        {:ok, 400, ~s({"error":"invalid_request","error_description":"private"})}
      end)

      assert {:ok, %{errors: 1, retryable?: false}} = Whoop.force_sync()
      assert Providers.refresh_blocked?(:whoop)
      assert Providers.status(:whoop).token_expired

      Application.put_env(:mcp, :whoop_adapter_enabled, true)

      Application.put_env(:mcp, :whoop_sync_runner, fn _opts ->
        flunk("a quarantined token must self-gate before the sync runner")
      end)

      assert :ok =
               WhoopSyncWorker.perform(%Oban.Job{attempt: 1, max_attempts: 3, args: %{}})

      assert :counters.get(counter, 1) == 1
      assert [_failure] = captured_sync_failures(failures)
    end

    test "an invalid grant asks for re-link without retaining provider payload detail" do
      connect_whoop(-1_000)
      failures = capture_sync_failures()

      Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
        {:ok, 400, ~s({"error":"invalid_grant","refresh_token":"private"})}
      end)

      assert {:ok, counts} = Whoop.force_sync()
      assert counts.errors == 1
      refute counts.retryable?

      assert [failure] = captured_sync_failures(failures)
      assert [error] = failure.errors
      assert error.phase == "oauth_refresh"
      assert error.http_status == 400
      refute error.retryable
      assert error.message =~ "Re-link Whoop"
      assert error.code == "invalid_grant"
      refute inspect(failure) =~ "private"
    end

    test "an invalid refresh scope is reported as an adapter request error" do
      connect_whoop(-1_000)
      failures = capture_sync_failures()

      Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
        {:ok, 400, ~s({"error":"invalid_scope","error_description":"private detail"})}
      end)

      assert {:ok, %{errors: 1, retryable?: false}} = Whoop.force_sync()

      assert [failure] = captured_sync_failures(failures)
      assert [error] = failure.errors
      assert error.code == "invalid_scope"
      assert error.message == "Whoop rejected the OAuth refresh request"
      refute inspect(failure) =~ "private detail"
      refute error.message =~ "Re-link"
    end

    test "a temporary OAuth error code remains retryable even with HTTP 400" do
      connect_whoop(-1_000)

      Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
        {:ok, 400, ~s({"error":"temporarily_unavailable"})}
      end)

      assert {:ok, %{errors: 1, retryable?: true}} = Whoop.force_sync()
    end

    test "a storage failure after provider rotation is terminal because the old token is spent" do
      connect_whoop(-1_000)
      failures = capture_sync_failures()
      counter = :counters.new(1, [])

      Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
        :counters.add(counter, 1, 1)

        ok(%{
          access_token: "AT-ROTATED",
          refresh_token: "RT-ROTATED",
          expires_in: 3600,
          scope: "offline read:recovery"
        })
      end)

      Application.put_env(:mcp, :whoop_token_rotator, fn :whoop, "RT", _attempt_id, _newset ->
        {:error, :unavailable}
      end)

      assert {:ok, %{errors: 1, retryable?: false}} = Whoop.force_sync()

      assert [failure] = captured_sync_failures(failures)
      assert [error] = failure.errors
      assert error.kind == "storage"
      assert error.phase == "persistence"
      assert error.resource == "token"
      refute error.retryable
      assert error.message =~ "Re-link Whoop"
      assert Providers.refresh_blocked?(:whoop)

      assert {:error, %{retryable: false}} = WhoopClient.prepare_access_token()
      assert :counters.get(counter, 1) == 1
    end

    test "a reconnect that wins during refresh cannot be overwritten by stale tokens" do
      connect_whoop(-1_000)

      Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
        assert {:ok, _} =
                 Providers.save_tokens(:whoop, %{
                   access_token: "AT-CALLBACK",
                   refresh_token: "RT-CALLBACK",
                   expires_at: Providers.now_ms() + 3_600_000,
                   scope: "offline read:recovery"
                 })

        ok(%{
          access_token: "AT-STALE",
          refresh_token: "RT-STALE",
          expires_in: 3600,
          scope: "offline read:recovery"
        })
      end)

      Application.put_env(:mcp, :whoop_api_get, fn _url, token ->
        assert token == "AT-CALLBACK"
        ok(%{"records" => []})
      end)

      assert {:ok, %{errors: 0}} = Whoop.force_sync()
      assert Providers.load_tokens(:whoop).refresh_token == "RT-CALLBACK"
    end

    test "invalid_grant from a superseded refresh uses the newer connection" do
      connect_whoop(-1_000)

      Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
        assert {:ok, _} =
                 Providers.save_tokens(:whoop, %{
                   access_token: "AT-CALLBACK",
                   refresh_token: "RT-CALLBACK",
                   expires_at: Providers.now_ms() + 3_600_000,
                   scope: "offline read:recovery"
                 })

        {:ok, 400, ~s({"error":"invalid_grant"})}
      end)

      Application.put_env(:mcp, :whoop_api_get, fn _url, token ->
        assert token == "AT-CALLBACK"
        ok(%{"records" => []})
      end)

      assert {:ok, %{errors: 0}} = Whoop.force_sync()
      assert Providers.load_tokens(:whoop).refresh_token == "RT-CALLBACK"
    end

    test "disconnect during refresh cannot be resurrected by the rotated response" do
      connect_whoop(-1_000)

      Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
        :ok = Providers.clear_tokens(:whoop)

        ok(%{
          access_token: "AT-STALE",
          refresh_token: "RT-STALE",
          expires_in: 3600,
          scope: "offline read:recovery"
        })
      end)

      assert {:ok, %{errors: 1, retryable?: false}} = Whoop.force_sync()
      refute Providers.connected?(:whoop)
    end

    test "retries once after a 401 and upserts data from the retry" do
      connect_whoop()
      ctr = :counters.new(1, [])

      Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
        ok(%{access_token: "AT2", refresh_token: "RT2", expires_in: 3600, scope: "read:recovery"})
      end)

      Application.put_env(:mcp, :whoop_api_get, fn _url, _t ->
        :counters.add(ctr, 1, 1)

        case :counters.get(ctr, 1) do
          1 -> {:ok, 401, "expired"}
          2 -> ok(%{"records" => [workout("w1", "running", 5.0)], "next_token" => nil})
          _ -> ok(%{"records" => []})
        end
      end)

      assert {:ok, counts} = Whoop.force_sync()
      assert counts.workouts_upserted == 1
      assert counts.errors == 0
      assert Providers.load_tokens(:whoop).access_token == "AT2"
    end

    test "a failed refresh on 401 is counted as an error and recorded" do
      connect_whoop()

      Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
        ok(%{"nope" => true})
      end)

      Application.put_env(:mcp, :whoop_api_get, fn _url, _t -> {:ok, 401, "expired"} end)

      assert {:ok, counts} = Whoop.force_sync()
      assert counts.errors > 0
      assert [st] = Providers.sync_states("whoop")
      refute is_nil(st.last_error)
    end

    test "records structured failure history for a fully failed run" do
      connect_whoop()
      failures = capture_sync_failures()
      prior_success = Providers.now_ms() - 60_000

      {:ok, _} =
        Providers.record_sync("whoop", "cycles_workouts", %{
          last_run_at: prior_success,
          last_success_at: prior_success,
          last_error: nil,
          last_row_count: 2
        })

      Application.put_env(:mcp, :whoop_api_get, fn _url, _t ->
        {:ok, 500, "upstream boom"}
      end)

      assert {:ok, counts} = Whoop.force_sync()
      assert counts.errors == 4

      assert [failure] = captured_sync_failures(failures)
      assert failure.mcp == "health"
      assert failure.source_id == "whoop"
      assert failure.resource == "cycles_workouts"
      assert failure.outcome == "failed"
      assert failure.row_count == 0
      assert String.contains?(failure.summary, "nothing synced")

      resources = Enum.map(failure.errors, & &1.resource)
      assert resources == ["/activity/workout", "/cycle", "/recovery", "/activity/sleep"]
      assert Enum.all?(failure.errors, &(&1.phase == "fetch"))
      assert Enum.all?(failure.errors, &(&1.kind == "http"))
      assert Enum.all?(failure.errors, &(&1.http_status == 500))
      assert Enum.all?(failure.errors, & &1.retryable)
      assert Enum.all?(failure.errors, &(not String.contains?(&1.message, "?")))

      assert [state] = Providers.sync_states("whoop")
      assert state.last_success_at == prior_success
    end

    test "records partial failure history and preserves the partial current outcome" do
      connect_whoop()
      failures = capture_sync_failures()

      Application.put_env(:mcp, :whoop_api_get, fn url, _t ->
        cond do
          String.contains?(url, "/activity/workout") ->
            ok(%{"records" => [workout("w1", "running", 6.0)], "next_token" => nil})

          String.contains?(url, "/recovery") ->
            {:ok, 429, "rate limited"}

          true ->
            ok(%{"records" => []})
        end
      end)

      assert {:ok, counts} = Whoop.force_sync()
      assert counts.workouts_upserted == 1
      assert counts.errors == 1

      assert [failure] = captured_sync_failures(failures)
      assert failure.source_id == "whoop"
      assert failure.outcome == "partial"
      assert failure.row_count == 1
      assert [error] = failure.errors
      assert error.resource == "/recovery"
      assert error.http_status == 429
      assert error.retryable

      assert [st] = Providers.sync_states("whoop")
      assert st.last_error =~ "after syncing 1 row"
    end

    test "records a bounded failure when the injected API getter raises" do
      connect_whoop()
      failures = capture_sync_failures()
      raw_exception_text = "raw whoop crash owner@example.com token=SECRET"

      Application.put_env(:mcp, :whoop_api_get, fn _url, _t ->
        raise raw_exception_text
      end)

      assert_raise RuntimeError, raw_exception_text, fn ->
        Whoop.force_sync()
      end

      assert [failure] = captured_sync_failures(failures)
      assert failure.mcp == "health"
      assert failure.source_id == "whoop"
      assert failure.resource == "cycles_workouts"
      assert failure.outcome == "failed"
      assert failure.row_count == nil
      assert failure.summary == "WHOOP sync crashed before completing"

      assert [error] = failure.errors
      assert error.phase == "run"
      assert error.resource == "cycles_workouts"
      assert error.kind == "unexpected_exception"
      assert error.code == "RuntimeError"
      assert error.message == "Unexpected WHOOP sync crash"
      assert error.retryable == true
      refute inspect(failure) =~ raw_exception_text
      refute inspect(failure) =~ "owner@example.com"
      refute inspect(failure) =~ "SECRET"

      assert [st] = Providers.sync_states("whoop")
      assert st.last_error == "WHOOP sync crashed before completing"
      assert st.last_success_at == nil
      assert st.last_row_count == nil
    end

    test "records and re-raises an exception from the sync-lock seam" do
      assert {:ok, authorization} =
               Providers.save_authorization_tokens(:whoop, %{
                 access_token: "A1",
                 refresh_token: "R1",
                 expires_at: Providers.now_ms() + 3_600_000,
                 scope: "offline read:recovery"
               })

      failures = capture_sync_failures()
      raw_exception_text = "raw whoop lock crash owner@example.com token=SECRET"

      assert_raise RuntimeError, raw_exception_text, fn ->
        Mcp.Health.Whoop.Sync.run(
          authorization_version: authorization.authorization_version,
          lock_trans: fn _lock_id, _fun -> raise raw_exception_text end
        )
      end

      assert [failure] = captured_sync_failures(failures)
      assert failure.summary == "WHOOP sync crashed before completing"
      assert [error] = failure.errors
      assert error.kind == "unexpected_exception"
      assert error.code == "RuntimeError"
      refute inspect(failure) =~ raw_exception_text
      assert Providers.authorization_pending?(:whoop)
    end

    test "an aborted sync lock stays retryable without completing authorization" do
      assert {:ok, authorization} =
               Providers.save_authorization_tokens(:whoop, %{
                 access_token: "A1",
                 refresh_token: "R1",
                 expires_at: Providers.now_ms() + 3_600_000,
                 scope: "offline read:recovery"
               })

      assert {:ok, %{errors: 1, retryable?: true}} =
               Mcp.Health.Whoop.Sync.run(
                 authorization_version: authorization.authorization_version,
                 lock_trans: fn _lock_id, _fun -> :aborted end
               )

      assert Providers.authorization_pending?(:whoop)
      assert [state] = Providers.sync_states("whoop")
      assert state.last_error == "WHOOP sync had 1 error(s), nothing synced"
    end

    test "a stale authorization generation exits inside the sync lock without provider I/O" do
      assert {:ok, first} =
               Providers.save_authorization_tokens(:whoop, %{
                 access_token: "A1",
                 refresh_token: "R1",
                 expires_at: Providers.now_ms() + 3_600_000,
                 scope: "offline read:recovery"
               })

      assert {:ok, _second} =
               Providers.save_authorization_tokens(:whoop, %{
                 access_token: "A2",
                 refresh_token: "R2",
                 expires_at: Providers.now_ms() + 3_600_000,
                 scope: "offline read:recovery"
               })

      Application.put_env(:mcp, :whoop_api_get, fn _url, _token ->
        flunk("a stale generation must not call WHOOP")
      end)

      assert {:ok, %{errors: 0, workouts_upserted: 0}} =
               Mcp.Health.Whoop.Sync.run(authorization_version: first.authorization_version)

      assert Providers.authorization_pending?(:whoop)
      assert Providers.sync_states("whoop") == []
    end
  end

  describe "whoop sync worker" do
    test "uses bounded retry for retryable sync outcomes" do
      connect_whoop()
      Application.put_env(:mcp, :whoop_adapter_enabled, true)
      owner = self()

      Application.put_env(:mcp, :whoop_sync_runner, fn opts ->
        send(owner, {:sync_opts, opts})
        {:ok, %{errors: 1, retryable?: true}}
      end)

      assert {:error, "Whoop sync completed with retryable provider or OAuth errors"} =
               WhoopSyncWorker.perform(%Oban.Job{attempt: 1, max_attempts: 3, args: %{}})

      assert_receive {:sync_opts, opts}
      assert opts[:lookback_days] == 60
      assert opts[:suppress_events]

      job = WhoopSyncWorker.new(%{})
      assert Ecto.Changeset.get_field(job, :max_attempts) == 3
      assert WhoopSyncWorker.backoff(%Oban.Job{attempt: 1}) == 30
      assert WhoopSyncWorker.backoff(%Oban.Job{attempt: 2}) == 120
    end

    test "does not retry a permanent partial outcome" do
      connect_whoop()
      Application.put_env(:mcp, :whoop_adapter_enabled, true)

      Application.put_env(:mcp, :whoop_sync_runner, fn _opts ->
        {:ok, %{errors: 1, retryable?: false}}
      end)

      assert :ok =
               WhoopSyncWorker.perform(%Oban.Job{attempt: 1, max_attempts: 3, args: %{}})
    end

    test "a post-connect generation runs the recovery backfill even after prior success" do
      connect_whoop()
      prior = Providers.now_ms() - 86_400_000

      assert {:ok, _} =
               Providers.record_sync("whoop", "cycles_workouts", %{
                 last_run_at: prior,
                 last_success_at: prior,
                 last_row_count: 1
               })

      assert {:ok, authorization} =
               Providers.save_authorization_tokens(:whoop, %{
                 access_token: "fresh-a",
                 refresh_token: "fresh-r",
                 expires_at: Providers.now_ms() + 3_600_000,
                 scope: "offline read:recovery"
               })

      Application.put_env(:mcp, :whoop_adapter_enabled, true)
      owner = self()

      Application.put_env(:mcp, :whoop_sync_runner, fn opts ->
        send(owner, {:recovery_opts, opts})
        {:ok, %{errors: 0, retryable?: false}}
      end)

      assert :ok =
               WhoopSyncWorker.perform(%Oban.Job{
                 args: %{"authorization_version" => authorization.authorization_version}
               })

      assert_receive {:recovery_opts, opts}
      assert opts[:lookback_days] == 60
      assert opts[:suppress_events]
      assert opts[:authorization_version] == authorization.authorization_version
    end
  end

  describe "withings sync" do
    test "follows offset pagination across both measures and sleep" do
      connect_withings()

      grp = fn id, date ->
        %{
          "grpid" => id,
          "date" => date,
          "modified" => id,
          "measures" => [
            %{"type" => 1, "value" => 72_500, "unit" => -3},
            %{"type" => 6, "value" => 180, "unit" => -1}
          ]
        }
      end

      sleep = fn id, date ->
        %{
          "id" => id,
          "date" => date,
          "modified" => id,
          "data" => %{"total_sleep_time" => 27_000, "sleep_efficiency" => 92, "sleep_score" => 70}
        }
      end

      Application.put_env(:mcp, :withings_api_post, fn url, form, _t ->
        cond do
          String.contains?(url, "/v2/sleep") ->
            if Map.has_key?(form, "offset"),
              do:
                ok(%{
                  "status" => 0,
                  "body" => %{"series" => [sleep.(2, "2026-06-21")], "more" => 0}
                }),
              else:
                ok(%{
                  "status" => 0,
                  "body" => %{"series" => [sleep.(1, "2026-06-20")], "more" => 1, "offset" => 1}
                })

          Map.has_key?(form, "offset") ->
            ok(%{
              "status" => 0,
              "body" => %{"measuregrps" => [grp.(2, 1_780_000_100)], "more" => 0}
            })

          true ->
            ok(%{
              "status" => 0,
              "body" => %{"measuregrps" => [grp.(1, 1_780_000_000)], "more" => 1, "offset" => 2}
            })
        end
      end)

      assert {:ok, counts} = Withings.force_sync()
      assert counts.body_composition_upserted == 2
      assert counts.sleep_upserted == 2
      assert counts.errors == 0

      assert Repo.aggregate(from(b in "body_composition", where: b.source == "withings"), :count) ==
               2

      assert Repo.aggregate(from(x in "biometric_daily", where: x.source == "withings"), :count) ==
               2
    end

    test "refreshes and retries once on a 401 status envelope" do
      connect_withings()
      ctr = :counters.new(1, [])

      body = %{
        "measuregrps" => [
          %{
            "grpid" => 7,
            "date" => 1_780_000_000,
            "modified" => 7,
            "measures" => [%{"type" => 1, "value" => 70_000, "unit" => -3}]
          }
        ],
        "more" => 0
      }

      Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
        ok(%{
          status: 0,
          body: %{userid: 10_129, access_token: "A2", refresh_token: "R2", expires_in: 10_800}
        })
      end)

      Application.put_env(:mcp, :withings_api_post, fn url, _form, _t ->
        cond do
          String.contains?(url, "/v2/sleep") ->
            ok(%{"status" => 0, "body" => %{"series" => [], "more" => 0}})

          true ->
            :counters.add(ctr, 1, 1)

            if :counters.get(ctr, 1) == 1,
              do: ok(%{"status" => 401}),
              else: ok(%{"status" => 0, "body" => body})
        end
      end)

      assert {:ok, counts} = Withings.force_sync()
      assert counts.body_composition_upserted == 1
      assert counts.errors == 0
      assert Providers.load_tokens(:withings).access_token == "A2"
    end

    test "a stale Withings refresh cannot overwrite a newer authorization" do
      assert {:ok, first} =
               Providers.save_authorization_tokens(:withings, %{
                 access_token: "OLD-A",
                 refresh_token: "OLD-R",
                 expires_at: Providers.now_ms() - 1_000,
                 scope: "user.metrics",
                 connection_id: withings_connection_id()
               })

      Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
        assert {:ok, newer} =
                 Providers.save_authorization_tokens(:withings, %{
                   access_token: "NEW-A",
                   refresh_token: "NEW-R",
                   expires_at: Providers.now_ms() + 3_600_000,
                   scope: "user.metrics",
                   connection_id: withings_connection_id()
                 })

        assert newer.authorization_version > first.authorization_version

        ok(%{
          status: 0,
          body: %{
            userid: 10_129,
            access_token: "STALE-A",
            refresh_token: "STALE-R",
            expires_in: 10_800
          }
        })
      end)

      Application.put_env(:mcp, :withings_api_post, fn _url, _form, token ->
        assert token == "NEW-A"
        ok(%{"status" => 0, "body" => %{"measuregrps" => [], "series" => [], "more" => 0}})
      end)

      assert {:ok, %{errors: 0}} = Withings.force_sync()
      assert Providers.load_tokens(:withings).access_token == "NEW-A"
      assert Providers.load_tokens(:withings).refresh_token == "NEW-R"
      assert Providers.authorization_version(:withings) == 2
    end

    test "a stale Withings post-connect worker does not invoke the runner" do
      assert {:ok, first} =
               Providers.save_authorization_tokens(:withings, %{
                 access_token: "A1",
                 refresh_token: "R1",
                 expires_at: Providers.now_ms() + 3_600_000,
                 scope: "user.metrics",
                 connection_id: withings_connection_id()
               })

      assert {:ok, _second} =
               Providers.save_authorization_tokens(:withings, %{
                 access_token: "A2",
                 refresh_token: "R2",
                 expires_at: Providers.now_ms() + 3_600_000,
                 scope: "user.metrics",
                 connection_id: withings_connection_id()
               })

      Application.put_env(:mcp, :withings_adapter_enabled, true)

      Application.put_env(:mcp, :withings_sync_runner, fn _opts ->
        flunk("a stale generation must not invoke the Withings runner")
      end)

      assert :ok =
               WithingsSyncWorker.perform(%Oban.Job{
                 args: %{"authorization_version" => first.authorization_version}
               })
    end

    test "an HTTP error is counted, not raised, and records a failure" do
      connect_withings()
      failures = capture_sync_failures()

      Application.put_env(:mcp, :withings_api_post, fn _url, _form, _t ->
        ok(%{"status" => 503, "error" => "temporary unavailable"})
      end)

      assert {:ok, counts} = Withings.force_sync()
      assert counts.errors > 0
      assert counts.retryable?
      assert [st] = Providers.sync_states("withings")
      refute is_nil(st.last_error)

      assert [failure] = captured_sync_failures(failures)
      assert failure.mcp == "health"
      assert failure.source_id == "withings"
      assert failure.resource == "measures_and_sleep"
      assert failure.outcome == "failed"
      assert failure.row_count == 0
      assert Enum.map(failure.errors, & &1.resource) == ["measures", "sleep"]
      assert Enum.all?(failure.errors, &(&1.phase == "fetch"))
      assert Enum.all?(failure.errors, &(&1.kind == "provider_error"))
      assert Enum.all?(failure.errors, &(&1.provider_code == 503))
      assert Enum.all?(failure.errors, & &1.retryable)
      assert Enum.all?(failure.errors, &(not String.contains?(&1.message, "?")))
    end

    test "a permanent HTTP failure is not classified as retryable" do
      connect_withings()
      failures = capture_sync_failures()

      Application.put_env(:mcp, :withings_api_post, fn _url, _form, _token ->
        {:ok, 400, "private provider response"}
      end)

      assert {:ok, %{errors: 2, retryable?: false}} = Withings.force_sync()

      assert [failure] = captured_sync_failures(failures)
      assert Enum.all?(failure.errors, &(&1.http_status == 400))
      assert Enum.all?(failure.errors, &(not &1.retryable))
      refute inspect(failure) =~ "private provider response"
    end

    test "records a bounded failure when the injected API poster raises" do
      connect_withings()
      failures = capture_sync_failures()
      raw_exception_text = "raw withings crash owner@example.com token=SECRET"

      Application.put_env(:mcp, :withings_api_post, fn _url, _form, _t ->
        raise raw_exception_text
      end)

      assert_raise RuntimeError, raw_exception_text, fn ->
        Withings.force_sync()
      end

      assert [failure] = captured_sync_failures(failures)
      assert failure.mcp == "health"
      assert failure.source_id == "withings"
      assert failure.resource == "measures_and_sleep"
      assert failure.outcome == "failed"
      assert failure.row_count == nil
      assert failure.summary == "Withings sync crashed before completing"

      assert [error] = failure.errors
      assert error.phase == "run"
      assert error.resource == "measures_and_sleep"
      assert error.kind == "unexpected_exception"
      assert error.code == "RuntimeError"
      assert error.message == "Unexpected Withings sync crash"
      assert error.retryable == true
      refute inspect(failure) =~ raw_exception_text
      refute inspect(failure) =~ "owner@example.com"
      refute inspect(failure) =~ "SECRET"

      assert [st] = Providers.sync_states("withings")
      assert st.last_error == "Withings sync crashed before completing"
      assert st.last_success_at == nil
      assert st.last_row_count == nil
    end

    test "records and re-raises an exit from the sync-lock seam" do
      assert {:ok, authorization} =
               Providers.save_authorization_tokens(:withings, %{
                 access_token: "A1",
                 refresh_token: "R1",
                 expires_at: Providers.now_ms() + 3_600_000,
                 scope: "user.metrics",
                 connection_id: withings_connection_id()
               })

      failures = capture_sync_failures()

      assert catch_exit(
               Mcp.Health.Withings.Sync.run(
                 authorization_version: authorization.authorization_version,
                 lock_trans: fn _lock_id, _fun -> exit(:sync_lock_crashed) end
               )
             ) == :sync_lock_crashed

      assert [failure] = captured_sync_failures(failures)
      assert failure.summary == "Withings sync crashed before completing"
      assert [error] = failure.errors
      assert error.kind == "unexpected_exit"
      assert error.code == "exit"
      assert Providers.authorization_pending?(:withings)
    end

    test "an aborted Withings sync lock stays retryable without completing authorization" do
      assert {:ok, authorization} =
               Providers.save_authorization_tokens(:withings, %{
                 access_token: "A1",
                 refresh_token: "R1",
                 expires_at: Providers.now_ms() + 3_600_000,
                 scope: "user.metrics",
                 connection_id: withings_connection_id()
               })

      assert {:ok, %{errors: 1, retryable?: true}} =
               Mcp.Health.Withings.Sync.run(
                 authorization_version: authorization.authorization_version,
                 lock_trans: fn _lock_id, _fun -> :aborted end
               )

      assert Providers.authorization_pending?(:withings)
      assert [state] = Providers.sync_states("withings")
      assert state.last_error == "Withings sync had 1 error(s), nothing synced"
    end
  end

  describe "withings sync worker" do
    test "uses bounded retry for retryable sync outcomes" do
      connect_withings()
      Application.put_env(:mcp, :withings_adapter_enabled, true)
      owner = self()

      Application.put_env(:mcp, :withings_sync_runner, fn opts ->
        send(owner, {:withings_sync_opts, opts})
        {:ok, %{errors: 1, retryable?: true}}
      end)

      assert {:error, "Withings sync completed with retryable provider or OAuth errors"} =
               WithingsSyncWorker.perform(%Oban.Job{
                 attempt: 1,
                 max_attempts: 3,
                 args: %{}
               })

      assert_receive {:withings_sync_opts, opts}
      assert opts[:lookback_days] == 365
      assert opts[:suppress_events]

      job = WithingsSyncWorker.new(%{})
      assert Ecto.Changeset.get_field(job, :max_attempts) == 3
      assert WithingsSyncWorker.backoff(%Oban.Job{attempt: 1}) == 30
      assert WithingsSyncWorker.backoff(%Oban.Job{attempt: 2}) == 120
    end

    test "does not retry a permanent partial outcome" do
      connect_withings()
      Application.put_env(:mcp, :withings_adapter_enabled, true)

      Application.put_env(:mcp, :withings_sync_runner, fn _opts ->
        {:ok, %{errors: 1, retryable?: false}}
      end)

      assert :ok =
               WithingsSyncWorker.perform(%Oban.Job{
                 attempt: 1,
                 max_attempts: 3,
                 args: %{}
               })
    end

    test "retries a runner failure without retaining its reason" do
      connect_withings()
      Application.put_env(:mcp, :withings_adapter_enabled, true)

      Application.put_env(:mcp, :withings_sync_runner, fn _opts ->
        {:error, "private owner@example.com token=SECRET"}
      end)

      assert {:error, "Withings sync failed before completing"} =
               WithingsSyncWorker.perform(%Oban.Job{
                 attempt: 1,
                 max_attempts: 3,
                 args: %{}
               })
    end
  end
end
