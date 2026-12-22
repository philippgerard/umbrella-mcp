defmodule Mcp.HealthSleepProjectorIndexTest do
  @moduledoc """
  The sleep projector's group-window read must stay sargable.

  `SleepProjector.load_samples!/3` filters and orders by
  `unixepoch(started_at, 'subsec')`, a function call on an ISO-8601 TEXT column.
  No plain column index can serve that, so before the expression index SQLite
  narrowed only to the device group, evaluated the expression per row, and
  sorted every survivor in a temp B-tree. On a producer with a large history
  that exceeded the connection's deadline and the derived-sleep backfill stalled
  with `Exqlite.Error: interrupted` at the same object on every run.

  This asserts the query plan rather than the index's existence: an index that
  exists but is not chosen fixes nothing, and the failure mode was a plan, not a
  missing object.

  The SQL under test is captured from a real ingest over the repo's
  `[:mcp, :repo, :query]` telemetry rather than copied into this file. A copied
  literal is a regression test for a string: it keeps passing when the
  production query drifts away from it. Widening `projection_state` to an `OR`,
  changing `device_id = ?` to a multi-value `IN`, or dropping the
  `resource_kind` equality each restores the pre-index plan while leaving a copy
  green. (A single-value `IN (?)` is folded back to an equality by SQLite and is
  genuinely not a regression.)
  """

  use ExUnit.Case, async: false

  alias Mcp.Health.Ingest
  alias Mcp.Repos.Health, as: Repo

  @repo_query_event [:mcp, :repo, :query]
  @index "idx_health_source_objects_group_instant"
  @tz "Europe/Berlin"

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)
    :ok
  end

  test "the real group-window read seeks on the instant expression and never sorts" do
    handler_id = "sleep-projector-plan-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        @repo_query_event,
        &__MODULE__.forward_health_query/4,
        {self(), Repo}
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    ingest_night()

    # The window read is the only statement that selects envelope_json out of
    # health_source_objects while ordering by the start-instant expression.
    captured =
      take_health_queries()
      |> Enum.find(fn {sql, _params} ->
        String.contains?(sql, "FROM health_source_objects so") and
          String.contains?(sql, "so.envelope_json") and
          String.contains?(sql, "ORDER BY unixepoch(so.started_at, 'subsec'), so.id")
      end)

    # Checked before the destructure: a bare `assert {a, b} = find(...), "msg"`
    # matches first and raises MatchError, so the explanation never renders.
    assert captured,
           "no load_samples!/3 query was observed; the projector's read moved or changed shape"

    {sql, params} = captured

    plan =
      Repo.query!("EXPLAIN QUERY PLAN " <> sql, params).rows
      |> Enum.map(&List.last/1)
      |> Enum.join("\n")

    assert plan =~ @index

    # The sort is the half this index removes outright. A plan that still
    # materialises one has regressed even if it uses the index for the range.
    refute plan =~ "TEMP B-TREE"

    # A full scan means the equality prefix stopped matching.
    refute plan =~ "SCAN so"
  end

  test "the index carries both window edges so the read never leaves it to filter" do
    # The plan text above proves the seek and the ordering, but not this: the
    # window's lower edge is `unixepoch(ended_at, 'subsec') >= ?`, and whether
    # SQLite evaluates it from the index entry or by fetching the row is not
    # visible in EXPLAIN QUERY PLAN. Dropping that expression from the key is a
    # silent regression — measured at 6x on a 500k-sample group — which is
    # exactly what this file exists to catch.
    assert [[definition]] =
             Repo.query!(
               "SELECT sql FROM sqlite_master WHERE type = 'index' AND name = ?",
               [@index]
             ).rows

    assert definition =~ "unixepoch(started_at, 'subsec')"
    assert definition =~ "unixepoch(ended_at, 'subsec')"

    # `id` must stay between them: the read's last ORDER BY term is `so.id`, and
    # an expression sitting in front of it costs the ordering and reintroduces
    # `USE TEMP B-TREE FOR LAST TERM OF ORDER BY`.
    started_at = index_of(definition, ["unixepoch(started_at, 'subsec')"])
    id = index_of(definition, [" id,", " id)"])
    ended_at = index_of(definition, ["unixepoch(ended_at, 'subsec')"])

    assert started_at < id and id < ended_at,
           "expected key order (started expression, id, ended expression), got: #{definition}"
  end

  @doc false
  def forward_health_query(_event, _measurements, %{repo: repo} = metadata, {pid, repo}) do
    send(pid, {:health_repo_query, metadata.query, Map.get(metadata, :params, [])})
  end

  def forward_health_query(_event, _measurements, _metadata, _config), do: :ok

  defp take_health_queries(queries \\ []) do
    receive do
      {:health_repo_query, query, params} -> take_health_queries([{query, params} | queries])
    after
      0 -> Enum.reverse(queries)
    end
  end

  defp index_of(haystack, needles) do
    case :binary.match(haystack, needles) do
      {position, _length} -> position
      :nomatch -> flunk("none of #{inspect(needles)} found in #{haystack}")
    end
  end

  defp ingest_night do
    assert {:ok, %{"status" => "projected"}} =
             Ingest.ingest_batch(%{
               "source" => %{
                 "connector" => "apple_health",
                 "connection_id" => "apple-health-test",
                 "transport_kind" => "device_push"
               },
               "idempotency_key" => "plan-probe",
               "schema_version" => 1,
               "objects" => [
                 sample("plan-a", "2026-08-01T21:00:00Z", "2026-08-01T23:00:00Z"),
                 sample("plan-b", "2026-08-01T23:00:00Z", "2026-08-02T05:00:00Z")
               ]
             })
  end

  defp sample(external_id, started_at, ended_at) do
    %{
      "resource_kind" => "apple_health.sleep_sample",
      "external_id" => external_id,
      "revision" => 1,
      "producer" => "apple",
      "device_id" => "watch",
      "lineage_key" => "healthkit-#{external_id}",
      "local_date" => String.slice(started_at, 0, 10),
      "timezone" => @tz,
      "time_semantics" => "interval",
      "started_at" => started_at,
      "ended_at" => ended_at,
      "payload" => %{
        "kind" => "sleep_sample",
        "value" => "HKCategoryValueSleepAnalysisAsleepCore"
      }
    }
  end
end
