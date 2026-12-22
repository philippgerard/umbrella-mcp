defmodule Mcp.HealthAppleHealthSleepBackfillTest do
  @moduledoc """
  Raw sleep evidence accepted before the projector existed must still become
  readable. The projector only ever sees what a batch is currently delivering,
  so without this backfill a stored history would stay uncomposed while sitting
  right there in the store.
  """

  use ExUnit.Case, async: false

  use Oban.Testing,
    repo: Mcp.Repos.Oban,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  import Mcp.ToolHelpers

  alias Mcp.Health.AppleHealth.{SleepBackfill, SleepBackfillWorker}
  alias Mcp.Health.Ingest
  alias Mcp.Repos.Health, as: Repo
  alias Mcp.Tools

  setup do
    owners =
      for repo <- [Repo, Mcp.Repos.Oban] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    on_exit(fn -> Enum.each(owners, &Ecto.Adapters.SQL.Sandbox.stop_owner/1) end)
    :ok
  end

  test "already-stored sleep evidence is composed in bounded, resumable steps" do
    # Six nights, ingested before any derived session existed.
    for night <- 0..5, do: ingest_night(night)

    # Simulate evidence that predates the projector by clearing what ingest just
    # derived; the samples themselves stay untouched.
    Repo.query!("DELETE FROM health_apple_sleep_sessions")

    assert {:ok, %{"sessions" => [], "count" => 0}} = sessions()
    assert SleepBackfill.pending?()
    assert SleepBackfill.progress()["state"] == "not_started"

    # One bounded step composes only part of the history.
    assert {:ok, %{processed: 2, cursor: first_cursor}} = SleepBackfill.step(batch_size: 2)
    assert first_cursor > 0
    assert {:ok, %{"count" => partial}} = sessions()
    assert partial > 0 and partial < 6
    assert SleepBackfill.progress()["state"] == "running"

    # Draining the rest reaches every night exactly once.
    drain(2)

    assert {:ok, %{"sessions" => sessions, "count" => 6}} = sessions()
    assert sessions |> Enum.map(& &1["sleep_day"]) |> Enum.uniq() |> length() == 6
    assert Enum.all?(sessions, &(&1["input_count"] == 2))

    assert SleepBackfill.progress()["state"] == "complete"
    refute SleepBackfill.pending?()

    # Re-running after completion is a cheap no-op, never a duplicate.
    assert {:ok, :complete} = SleepBackfill.step(batch_size: 2)
    assert {:ok, %{"count" => 6}} = sessions()
    assert [[6]] = Repo.query!("SELECT COUNT(*) FROM health_apple_sleep_sessions").rows
  end

  test "the cursor never moves past work that did not complete" do
    for night <- 0..2, do: ingest_night(night)
    Repo.query!("DELETE FROM health_apple_sleep_sessions")

    assert {:ok, %{cursor: cursor}} = SleepBackfill.step(batch_size: 2)

    # Replaying the same step is idempotent: the cursor is monotonic and the
    # rebuild recomputes rather than appends.
    before_count = session_count()
    assert {:ok, _} = SleepBackfill.step(batch_size: 2)
    assert session_count() >= before_count

    assert [[1]] =
             Repo.query!(
               "SELECT COUNT(DISTINCT cursor_value) FROM health_sync_cursors WHERE resource_kind = ?",
               [SleepBackfill.resource_cursor_kind()]
             ).rows

    assert SleepBackfill.progress()["processed_samples"] > 0
    assert cursor > 0
  end

  test "one worker run drains bounded steps and a later run is a cheap no-op" do
    for night <- 0..2, do: ingest_night(night)
    Repo.query!("DELETE FROM health_apple_sleep_sessions")

    # A single run is bounded: two samples per step, one step.
    assert :ok = SleepBackfillWorker.perform(%Oban.Job{args: %{"batch_size" => 2, "steps" => 1}})
    assert {:ok, %{"count" => partial}} = sessions()
    assert partial > 0 and partial < 3

    # The scheduled run finishes the rest and leaves nothing pending.
    assert :ok = SleepBackfillWorker.perform(%Oban.Job{args: %{"batch_size" => 2}})
    assert {:ok, %{"count" => 3}} = sessions()
    refute SleepBackfill.pending?()

    assert :ok = SleepBackfillWorker.perform(%Oban.Job{args: %{}})
    assert {:ok, %{"count" => 3}} = sessions()
  end

  test "backfill progress is visible in the intake status" do
    ingest_night(0)
    Repo.query!("DELETE FROM health_apple_sleep_sessions")

    assert {:ok, %{"sources" => [source]}} = call_tool(Tools.HealthGetIntakeStatus, %{})
    assert source["evidence_only"]["derived_sleep_backfill"]["state"] == "not_started"

    drain(10)

    assert {:ok, %{"sources" => [updated]}} = call_tool(Tools.HealthGetIntakeStatus, %{})
    backfill = updated["evidence_only"]["derived_sleep_backfill"]
    assert backfill["state"] == "complete"
    assert backfill["processed_samples"] >= 2
  end

  test "a failure code names the exception module instead of collapsing to `error`" do
    # `List.last/1` on the split module reduced every `Foo.Error` — the common
    # Elixir convention — to the single code `error`. A stalled production
    # backfill reported exactly that, which identified nothing and sent the
    # investigation down two wrong paths.
    assert SleepBackfill.failure_code(%Exqlite.Error{message: "boom"}) == "exqlite_error"

    # Still bounded, still free of payload: a module name is a code identifier.
    assert SleepBackfill.failure_code(%RuntimeError{}) == "runtime_error"
    assert SleepBackfill.failure_code(%MatchError{term: :secret}) == "match_error"
    assert String.length(SleepBackfill.failure_code(%Exqlite.Error{message: "x"})) <= 80
  end

  test "a failed step is visible in the intake status instead of reading as healthy" do
    ingest_night(0)
    Repo.query!("DELETE FROM health_apple_sleep_sessions")

    # Baseline: work pending, nothing wrong yet.
    assert {:ok, %{"sources" => [before]}} = call_tool(Tools.HealthGetIntakeStatus, %{})
    assert before["evidence_only"]["derived_sleep_backfill"]["error_count"] in [nil, 0]

    SleepBackfill.record_failure("exqlite_error")

    assert {:ok, %{"sources" => [source]}} = call_tool(Tools.HealthGetIntakeStatus, %{})
    backfill = source["evidence_only"]["derived_sleep_backfill"]

    # The whole point: an operator reading the status can now tell a stalled
    # backfill from a healthy one, and knows which failure class to chase.
    assert backfill["error_count"] == 1
    assert backfill["last_error_code"] == "exqlite_error"
    refute backfill["state"] == "complete"

    # Repeated failures accumulate rather than overwrite the count.
    SleepBackfill.record_failure("exqlite_error")
    assert {:ok, %{"sources" => [again]}} = call_tool(Tools.HealthGetIntakeStatus, %{})
    assert again["evidence_only"]["derived_sleep_backfill"]["error_count"] == 2
  end

  test "a failure after the backfill drained withdraws the completed state" do
    ingest_night(0)
    Repo.query!("DELETE FROM health_apple_sleep_sessions")
    drain(10)

    assert {:ok, %{"sources" => [done]}} = call_tool(Tools.HealthGetIntakeStatus, %{})
    assert done["evidence_only"]["derived_sleep_backfill"]["state"] == "complete"

    # Later evidence arrives and its run fails. Annotating the error while
    # leaving `complete` would report a finished backfill for a cursor that did
    # not advance — the false-health condition this whole change removes.
    SleepBackfill.record_failure("exqlite_error")

    assert {:ok, %{"sources" => [after_failure]}} = call_tool(Tools.HealthGetIntakeStatus, %{})
    backfill = after_failure["evidence_only"]["derived_sleep_backfill"]

    refute backfill["state"] == "complete"
    assert backfill["completed_at"] == nil
    assert backfill["last_error_code"] == "exqlite_error"
  end

  test "a logged stacktrace carries no argument values" do
    # `Exception.format_stacktrace/1` renders a frame's argument list when
    # Erlang kept one — the top frame of a function_clause or a BIF badarg.
    # Projector frames receive stored evidence, so an unsanitized trace would
    # quote it into the log.
    raw = [
      {SomeModule, :compose, [%{"note" => "private evidence"}, 42],
       [file: ~c"lib/x.ex", line: 5, error_info: %{module: Exception}]}
    ]

    [{mod, fun, arity, location}] = SleepBackfill.sanitize_stacktrace(raw)

    assert {mod, fun, arity} == {SomeModule, :compose, 2}
    assert Keyword.keys(location) == [:file, :line]

    formatted = Exception.format_stacktrace(SleepBackfill.sanitize_stacktrace(raw))
    refute formatted =~ "private evidence"
    assert formatted =~ "compose/2"
  end

  test "a SQLite error's message is logged while every other class stays withheld" do
    # The whole point of the allowlist: `exqlite_error` alone said nothing, and
    # the SQLite string is what names the actual failure.
    assert SleepBackfill.safe_message(%Exqlite.Error{
             message: "UNIQUE constraint failed: health_apple_sleep_sessions.session_key"
           }) =~ "UNIQUE constraint failed: health_apple_sleep_sessions.session_key"

    # A MatchError quotes the term that failed to match — health evidence here.
    withheld = SleepBackfill.safe_message(%MatchError{term: %{"note" => "private evidence"}})
    assert withheld == ""
    refute withheld =~ "private evidence"

    assert SleepBackfill.safe_message(%RuntimeError{message: "anything"}) == ""
  end

  test "an allowlisted message is bounded" do
    long = String.duplicate("x", 5_000)
    message = SleepBackfill.safe_message(%Exqlite.Error{message: long})

    assert byte_size(message) <= 210
  end

  test "recording a failure never masks the original code" do
    # Bookkeeping is best-effort by design: if the status write itself fails,
    # the step must still surface why it actually failed.
    assert SleepBackfill.record_failure("some_code") == :ok
  end

  # ── helpers ─────────────────────────────────────────────────────────────────

  defp drain(batch_size) do
    Enum.reduce_while(1..50, :ok, fn _step, :ok ->
      case SleepBackfill.step(batch_size: batch_size) do
        {:ok, :complete} -> {:halt, :ok}
        {:ok, _progress} -> {:cont, :ok}
        {:error, reason} -> {:halt, flunk("backfill failed: #{reason}")}
      end
    end)
  end

  defp session_count do
    [[count]] = Repo.query!("SELECT COUNT(*) FROM health_apple_sleep_sessions").rows
    count
  end

  defp sessions do
    call_tool(Tools.HealthGetSleepSessions, %{from: "2026-08-01", to: "2026-08-20"})
  end

  defp ingest_night(index) do
    day = Date.add(~D[2026-08-01], index) |> Date.to_iso8601()
    next = Date.add(~D[2026-08-01], index + 1) |> Date.to_iso8601()

    assert {:ok, %{"status" => "projected"}} =
             Ingest.ingest_batch(%{
               "source" => %{
                 "connector" => "apple_health",
                 "connection_id" => "apple-backfill-test",
                 "transport_kind" => "device_push"
               },
               "idempotency_key" => "night-#{index}",
               "schema_version" => 1,
               "objects" => [
                 sample("bed-#{index}", "InBed", "#{day}T21:00:00Z", "#{next}T05:00:00Z"),
                 sample("core-#{index}", "AsleepCore", "#{day}T21:00:00Z", "#{next}T05:00:00Z")
               ]
             })
  end

  defp sample(external_id, value, started_at, ended_at) do
    %{
      "resource_kind" => "apple_health.sleep_sample",
      "external_id" => external_id,
      "revision" => 1,
      "producer" => "apple",
      "device_id" => "watch",
      "lineage_key" => "healthkit-#{external_id}",
      "local_date" => String.slice(started_at, 0, 10),
      "timezone" => "Europe/Berlin",
      "time_semantics" => "interval",
      "started_at" => started_at,
      "ended_at" => ended_at,
      "payload" => %{
        "kind" => "sleep_sample",
        "value" => "HKCategoryValueSleepAnalysis#{value}"
      }
    }
  end
end
