defmodule Mcp.HealthWhoopRefreshDispositionTest do
  @moduledoc """
  What a failed WHOOP token refresh costs.

  WHOOP issues one-use refresh tokens, so a refresh whose outcome is unknown
  cannot simply be replayed — that is what the quarantine in
  `Providers.require_reauthorization/4` protects. But quarantining is expensive:
  `SyncWorker.perform/1` self-gates on `Providers.refresh_blocked?/1`, so a
  quarantined provider stops syncing entirely and stays down until a human
  re-links it on Data Sources.

  These tests pin the availability policy: HTTP 408/429 and status-only 5xx
  responses other than 500 release the attempt for bounded retry, while a bare
  500 is quarantined. Gateway failures remain ambiguous—a response can be lost
  after WHOOP rotates. A retry recovers only when the request was not applied;
  otherwise the provider rejects the burned token and reauthorization follows.

  A production incident is the reason this file exists: a single upstream 502
  quarantined WHOOP and the scheduled sync stayed silently gated for hours.
  """

  use ExUnit.Case, async: false

  alias Mcp.Health.Providers
  alias Mcp.Health.Whoop.Client
  alias Mcp.Repos.Health, as: Repo

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)

    previous_poster = Application.get_env(:mcp, :health_oauth_poster)
    previous_id = Application.get_env(:mcp, :whoop_client_id)
    previous_secret = Application.get_env(:mcp, :whoop_client_secret)

    Application.put_env(:mcp, :whoop_client_id, "test-client")
    Application.put_env(:mcp, :whoop_client_secret, "test-secret")

    on_exit(fn ->
      restore(:health_oauth_poster, previous_poster)
      restore(:whoop_client_id, previous_id)
      restore(:whoop_client_secret, previous_secret)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
    end)

    # An already-expired token set, so prepare_access_token/0 must refresh.
    {:ok, _} =
      Providers.save_tokens(:whoop, %{
        access_token: "expired-access",
        refresh_token: "one-use-refresh",
        expires_at: Providers.now_ms() - 60_000,
        scope: "read:recovery"
      })

    :ok
  end

  defp restore(key, nil), do: Application.delete_env(:mcp, key)
  defp restore(key, value), do: Application.put_env(:mcp, key, value)

  defp respond_with(status, body) do
    Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
      {:ok, status, body}
    end)
  end

  describe "failures released for bounded retry" do
    for status <- [408, 429] do
      test "HTTP #{status} retries instead of quarantining the connection" do
        respond_with(unquote(status), "rate limited")

        assert {:error, error} = Client.prepare_access_token()
        assert error.retryable, "expected a retryable error, got: #{inspect(error)}"

        refute Providers.refresh_blocked?(:whoop),
               "HTTP #{unquote(status)} is retryable by policy, so it must not gate the worker"

        assert Providers.refresh_state(:whoop) == nil,
               "the in-flight attempt should be cleared so the next run may retry"
      end
    end

    # Every status-only 5xx except 500 is released for the bounded availability
    # retry even though an intermediary may have lost a post-rotation response.
    for status <- [501, 502, 503, 504, 505, 511] do
      test "HTTP #{status} retries instead of quarantining the connection" do
        respond_with(unquote(status), "<html>#{unquote(status)} upstream</html>")

        assert {:error, error} = Client.prepare_access_token()
        assert error.retryable, "expected a retryable error, got: #{inspect(error)}"

        refute Providers.refresh_blocked?(:whoop),
               "the availability policy must leave the bounded retry available"

        assert Providers.refresh_state(:whoop) == nil
      end
    end
  end

  describe "failures that may have consumed the one-use token" do
    test "HTTP 500 from the token endpoint still quarantines" do
      respond_with(500, "internal error")

      assert {:error, error} = Client.prepare_access_token()
      refute error.retryable
      assert error.code == "rotation_outcome_unknown"

      assert Providers.refresh_blocked?(:whoop),
             "the endpoint received the request and may have rotated before failing"
    end

    test "a rotation that cannot be committed quarantines, and says so in the log" do
      # complete_refresh/4 failing after WHOOP has already rotated is the one
      # case where the new token is genuinely lost. It quarantines through
      # terminal_storage_error/2, a third path that must not be the silent one.
      Application.put_env(:mcp, :whoop_token_rotator, fn _p, _rt, _id, _new ->
        {:error, :database_unavailable}
      end)

      on_exit(fn -> Application.delete_env(:mcp, :whoop_token_rotator) end)

      respond_with(
        200,
        ~s({"access_token":"a2","refresh_token":"r2","expires_in":3600,"scope":"read:recovery"})
      )

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, error} = Client.prepare_access_token()
          refute error.retryable
          assert error.code == "rotation_persistence_failed"
        end)

      assert log =~ "Whoop refresh quarantined"
      assert log =~ "rotation_persistence_failed"
      assert Providers.refresh_blocked?(:whoop)
    end

    test "invalid_grant quarantines, which is what catches a rotation we missed" do
      respond_with(400, ~s({"error":"invalid_grant"}))

      assert {:error, error} = Client.prepare_access_token()
      refute error.retryable
      assert Providers.refresh_blocked?(:whoop)

      assert %{state: "reauthorization_required", reason: "refresh_rejected"} =
               Providers.refresh_state(:whoop)
    end
  end

  test "a retried gateway failure that reveals a real rotation ends up quarantined" do
    # Retry cannot recover a token whose rotated replacement was lost. Exercise
    # the resulting path: the next attempt presents WHOOP's burned token and the
    # provider's rejection moves the connection into reauthorization.
    respond_with(502, "<html>502 Bad Gateway</html>")
    assert {:error, first} = Client.prepare_access_token()
    assert first.retryable
    refute Providers.refresh_blocked?(:whoop)

    respond_with(400, ~s({"error":"invalid_grant"}))
    assert {:error, second} = Client.prepare_access_token()
    refute second.retryable
    assert Providers.refresh_blocked?(:whoop)
  end

  test "an abandoned attempt quarantined by its expired lease is also logged" do
    # This quarantine is established inside begin_refresh_attempt/2 rather than
    # by a failed refresh call, so it returns out of perform_refresh/1 without
    # passing through finish_refresh_failure/3. It is the crash-or-deploy-overlap
    # case, and it gates the worker exactly like any other quarantine, so it must
    # not be the one that stays silent.
    {:ok, _attempt_id} = Providers.begin_refresh_attempt(:whoop, "one-use-refresh")

    Repo.update_all(Mcp.Health.ProviderRefreshState,
      set: [started_at: Providers.now_ms() - 3 * 60_000]
    )

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, error} = Client.prepare_access_token()
        refute error.retryable
      end)

    assert log =~ "Whoop refresh quarantined"
    assert log =~ "rotation_outcome_unknown"
    assert Providers.refresh_blocked?(:whoop)
  end

  test "a gateway failure that resolves on retry recovers without a re-link" do
    respond_with(502, "<html>502 Bad Gateway</html>")
    assert {:error, _} = Client.prepare_access_token()
    refute Providers.refresh_blocked?(:whoop)

    Application.put_env(:mcp, :health_oauth_poster, fn _url, _params ->
      {:ok, 200,
       ~s({"access_token":"fresh-access","refresh_token":"fresh-refresh",) <>
         ~s("expires_in":3600,"scope":"read:recovery"})}
    end)

    assert {:ok, "fresh-access"} = Client.prepare_access_token()
    assert Providers.load_tokens(:whoop).refresh_token == "fresh-refresh"
    assert Providers.refresh_state(:whoop) == nil
  end
end
