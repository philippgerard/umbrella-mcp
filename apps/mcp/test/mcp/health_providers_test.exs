defmodule Mcp.Health.ProvidersTest do
  use ExUnit.Case, async: false
  import Ecto.Query

  alias Mcp.Health.{ProviderRefreshState, Providers, ProviderToken}
  alias Mcp.Health.Withings.SourceIdentity, as: WithingsSourceIdentity
  alias Mcp.Repos.Health, as: Repo

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  defp tok(over \\ %{}) do
    Map.merge(
      %{
        access_token: "a",
        refresh_token: "r",
        expires_at: Providers.now_ms() + 3_600_000,
        scope: "s"
      },
      over
    )
  end

  defp withings_connection_id do
    {:ok, connection_id} = WithingsSourceIdentity.from_oauth(%{"userid" => 10_129})
    connection_id
  end

  test "tokens: save (single-row upsert), load, connected?, clear" do
    refute Providers.connected?(:whoop)

    assert {:ok, _} =
             Providers.save_tokens(:whoop, tok(%{access_token: "a1", scope: "read:recovery"}))

    assert Providers.connected?(:whoop)
    t = Providers.load_tokens(:whoop)
    assert t.id == 1 and t.access_token == "a1" and t.scope == "read:recovery"

    # a second save replaces in place (still exactly one row, id=1)
    assert {:ok, _} = Providers.save_tokens(:whoop, tok(%{access_token: "a2"}))
    assert Providers.load_tokens(:whoop).access_token == "a2"
    assert length(Repo.all(from(x in {"whoop_tokens", ProviderToken}))) == 1

    Providers.clear_tokens(:whoop)
    refute Providers.connected?(:whoop)
  end

  test "fresh authorization increments its generation while routine refresh preserves it" do
    assert {:ok, first} = Providers.save_authorization_tokens(:whoop, tok())
    assert first.authorization_version == 1
    assert Providers.authorization_pending?(:whoop)

    assert {:ok, _} = Providers.save_tokens(:whoop, tok(%{access_token: "refreshed"}))
    assert Providers.authorization_version(:whoop) == 1

    assert {:ok, second} =
             Providers.save_authorization_tokens(:whoop, tok(%{access_token: "reauthorized"}))

    assert second.authorization_version == 2
    assert Providers.authorization_pending?(:whoop)
  end

  test "whoop and withings token stores are independent" do
    assert {:ok, _} = Providers.save_tokens(:whoop, tok())
    refute Providers.connected?(:withings)
    assert {:ok, _} = Providers.save_tokens(:withings, tok())
    assert Providers.connected?(:whoop) and Providers.connected?(:withings)
  end

  test "rotate_tokens replaces the token set when the expected refresh token matches" do
    assert {:ok, original} =
             Providers.save_tokens(
               :whoop,
               tok(%{
                 access_token: "access-1",
                 refresh_token: "refresh-1",
                 expires_at: 1_000,
                 scope: "scope-1"
               })
             )

    assert {:ok, rotated} =
             Providers.rotate_tokens(
               :whoop,
               "refresh-1",
               tok(%{
                 access_token: "access-2",
                 refresh_token: "refresh-2",
                 expires_at: 2_000,
                 scope: "scope-2"
               })
             )

    assert %{
             id: 1,
             access_token: "access-2",
             refresh_token: "refresh-2",
             expires_at: 2_000,
             scope: "scope-2"
           } = rotated

    assert rotated.updated_at >= original.updated_at
    assert Providers.load_tokens(:whoop) == rotated
  end

  test "rotate_tokens rejects stale refresh results without changing stored tokens" do
    assert {:ok, original} =
             Providers.save_tokens(
               :whoop,
               tok(%{access_token: "current-access", refresh_token: "current-refresh"})
             )

    assert {:error, :stale} =
             Providers.rotate_tokens(
               :whoop,
               "superseded-refresh",
               tok(%{access_token: "stale-access", refresh_token: "stale-refresh"})
             )

    assert Providers.load_tokens(:whoop) == original
  end

  test "rotate_tokens reports a missing token row as stale" do
    assert {:error, :stale} =
             Providers.rotate_tokens(
               :whoop,
               "missing-refresh",
               tok(%{access_token: "new-access", refresh_token: "new-refresh"})
             )
  end

  test "a durable refresh attempt clears only with its matching token rotation" do
    assert {:ok, _} =
             Providers.save_tokens(
               :whoop,
               tok(%{access_token: "access-1", refresh_token: "refresh-1"})
             )

    assert {:ok, attempt_id} = Providers.begin_refresh_attempt(:whoop, "refresh-1")
    assert %{state: "in_flight", attempt_id: ^attempt_id} = Providers.refresh_state(:whoop)

    assert {:ok, rotated} =
             Providers.complete_refresh(
               :whoop,
               "refresh-1",
               attempt_id,
               tok(%{access_token: "access-2", refresh_token: "refresh-2"})
             )

    assert rotated.refresh_token == "refresh-2"
    assert Providers.refresh_state(:whoop) == nil
  end

  test "a recent same-token attempt is treated as active across runtime instances" do
    assert {:ok, _} = Providers.save_tokens(:whoop, tok(%{refresh_token: "refresh-1"}))
    assert {:ok, attempt_id} = Providers.begin_refresh_attempt(:whoop, "refresh-1")

    assert {:error, :in_progress} =
             Providers.begin_refresh_attempt(:whoop, "refresh-1")

    assert %{state: "in_flight", attempt_id: ^attempt_id} = Providers.refresh_state(:whoop)
    refute Providers.refresh_blocked?(:whoop)
  end

  test "an expired attempt lease quarantines the same token instead of replaying it" do
    assert {:ok, _} = Providers.save_tokens(:whoop, tok(%{refresh_token: "refresh-1"}))
    assert {:ok, _attempt_id} = Providers.begin_refresh_attempt(:whoop, "refresh-1")

    Repo.update_all(ProviderRefreshState,
      set: [started_at: Providers.now_ms() - 3 * 60_000]
    )

    assert {:error, {:reauthorization_required, :rotation_outcome_unknown}} =
             Providers.begin_refresh_attempt(:whoop, "refresh-1")

    assert %{
             state: "reauthorization_required",
             reason: "rotation_outcome_unknown"
           } = Providers.refresh_state(:whoop)

    assert Providers.refresh_blocked?(:whoop)
    assert Providers.status(:whoop).token_expired
  end

  test "a stale completion cannot erase a newer authorization's refresh attempt" do
    assert {:ok, _} =
             Providers.save_authorization_tokens(
               :whoop,
               tok(%{access_token: "old-access", refresh_token: "old-refresh"})
             )

    assert {:ok, old_attempt} = Providers.begin_refresh_attempt(:whoop, "old-refresh")

    assert {:ok, _} =
             Providers.save_authorization_tokens(
               :whoop,
               tok(%{access_token: "new-access", refresh_token: "new-refresh"})
             )

    assert {:ok, new_attempt} = Providers.begin_refresh_attempt(:whoop, "new-refresh")

    assert {:error, :stale} =
             Providers.complete_refresh(
               :whoop,
               "old-refresh",
               old_attempt,
               tok(%{access_token: "stale-access", refresh_token: "stale-refresh"})
             )

    assert Providers.load_tokens(:whoop).refresh_token == "new-refresh"
    assert %{attempt_id: ^new_attempt, state: "in_flight"} = Providers.refresh_state(:whoop)
  end

  test "fresh authorization clears a terminal refresh quarantine" do
    assert {:ok, _} = Providers.save_tokens(:whoop, tok(%{refresh_token: "old-refresh"}))
    assert {:ok, attempt_id} = Providers.begin_refresh_attempt(:whoop, "old-refresh")

    assert :ok =
             Providers.require_reauthorization(
               :whoop,
               "old-refresh",
               attempt_id,
               :refresh_rejected
             )

    assert Providers.refresh_blocked?(:whoop)

    assert {:ok, _} =
             Providers.save_authorization_tokens(
               :whoop,
               tok(%{access_token: "new-access", refresh_token: "new-refresh"})
             )

    refute Providers.refresh_blocked?(:whoop)
    assert Providers.refresh_state(:whoop) == nil
    assert Providers.load_tokens(:whoop).refresh_token == "new-refresh"
  end

  test "oauth state is single-use and unexpired-checked" do
    superseded_state = Providers.create_state(:whoop)
    state = Providers.create_state(:whoop)

    assert is_binary(state)
    refute Providers.consume_state(:whoop, superseded_state)
    assert Providers.consume_state(:whoop, state) == true
    # single-use: a second consume of the same state fails
    assert Providers.consume_state(:whoop, state) == false
    assert Providers.consume_state(:whoop, "never-existed") == false
  end

  test "disconnect invalidates a pending OAuth callback" do
    assert {:ok, _} = Providers.save_tokens(:whoop, tok())
    state = Providers.create_state(:whoop)

    assert :ok = Providers.clear_tokens(:whoop)
    refute Providers.connected?(:whoop)
    refute Providers.consume_state(:whoop, state)
  end

  test "record_sync upserts per (source, resource_type) and status/1 summarizes" do
    Providers.record_sync("whoop", "cycles_workouts", %{
      last_success_at: Providers.now_ms(),
      last_row_count: 5
    })

    Providers.record_sync("whoop", "cycles_workouts", %{last_row_count: 7})
    assert [row] = Providers.sync_states("whoop")
    assert row.last_row_count == 7

    assert {:ok, _} = Providers.save_tokens(:whoop, tok())
    st = Providers.status(:whoop)
    assert st.connected
    refute st.token_expired
    assert is_integer(st.last_run_at)
    assert [%{resource_type: "cycles_workouts"}] = st.resources
  end

  test "a fresh authorization masks the old current failure until its exact generation runs" do
    assert {:ok, _} = Providers.save_tokens(:whoop, tok())

    assert {:ok, _} =
             Providers.record_sync("whoop", "cycles_workouts", %{
               last_run_at: Providers.now_ms() - 1_000,
               last_error: "old refresh token failed",
               last_row_count: 0
             })

    assert {:ok, authorization} = Providers.save_authorization_tokens(:whoop, tok())
    version = authorization.authorization_version

    pending = Providers.status(:whoop)
    assert pending.sync_pending
    assert pending.last_error == nil
    assert pending.last_outcome == :unknown
    assert [%{current: false, last_error: nil}] = pending.resources

    assert {:ok, _} =
             Providers.record_sync("whoop", "cycles_workouts", %{
               authorization_version: version - 1,
               last_error: "stale run failed",
               last_row_count: 0
             })

    assert Providers.status(:whoop).sync_pending

    now = Providers.now_ms()

    assert {:ok, _} =
             Providers.record_sync("whoop", "cycles_workouts", %{
               authorization_version: version,
               last_run_at: now,
               last_success_at: now,
               last_error: nil,
               last_row_count: 4
             })

    current = Providers.status(:whoop)
    refute current.sync_pending
    assert current.last_outcome == :ok
    assert [%{current: true, last_row_count: 4}] = current.resources
  end

  test "the current authorization generation exposes a genuine failed result" do
    assert {:ok, authorization} =
             Providers.save_authorization_tokens(
               :withings,
               tok(%{connection_id: withings_connection_id()})
             )

    assert {:ok, _} =
             Providers.record_sync("withings", "measures_and_sleep", %{
               authorization_version: authorization.authorization_version,
               last_error: "provider unavailable",
               last_row_count: 0
             })

    status = Providers.status(:withings)
    refute status.sync_pending
    assert status.last_outcome == :failed
    assert status.last_error == "provider unavailable"
  end

  test "token_expired means needs reauth, not merely a past access-token expiry" do
    # expired access token but a live refresh token -> the client auto-refreshes
    {:ok, _} =
      Providers.save_tokens(
        :whoop,
        tok(%{expires_at: Providers.now_ms() - 1000, refresh_token: "r"})
      )

    refute Providers.status(:whoop).token_expired

    # expired access token with no refresh token -> genuinely needs re-auth
    {:ok, _} =
      Providers.save_tokens(
        :whoop,
        tok(%{expires_at: Providers.now_ms() - 1000, refresh_token: ""})
      )

    assert Providers.status(:whoop).token_expired
  end
end
