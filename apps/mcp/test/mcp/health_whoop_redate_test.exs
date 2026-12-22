defmodule Mcp.Health.Whoop.RedateTest do
  use ExUnit.Case, async: false
  import Ecto.Query

  alias Mcp.Health
  alias Mcp.Health.Whoop.Redate
  alias Mcp.Repos.Health, as: Repo

  @tz "Europe/Berlin"

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  defp seed(source, seid, local_date, raw) do
    Health.upsert_biometric_daily(
      %{
        "source" => source,
        "source_event_id" => seid,
        "local_date" => local_date,
        "raw_payload" => raw
      },
      provider_compatibility: true
    )
  end

  test "re-dates start-dated rows from raw_payload, idempotently, without touching updated_at" do
    # pre-midnight onset stored under the onset day -> moves to the wake day
    seed("whoop", "whoop-cycle-A", "2026-06-12", %{
      "cycle" => %{"start" => "2026-06-12T21:00:00Z", "end" => nil},
      "recovery" => %{},
      "sleep" => %{"end" => "2026-06-13T05:00:00Z"}
    })

    # post-midnight onset: start-date already equals the wake day -> unchanged
    seed("whoop", "whoop-cycle-B", "2026-06-11", %{
      "cycle" => %{"start" => "2026-06-10T23:30:00Z", "end" => "2026-06-11T20:00:00Z"},
      "sleep" => %{"end" => "2026-06-11T06:00:00Z"}
    })

    # sleepless row, ended cycle whose next onset is post-midnight
    # (01:30 local Jun 11): the noon rule dates the wake to Jun 10
    seed("whoop", "whoop-cycle-C", "2026-06-11", %{
      "cycle" => %{"start" => "2026-06-10T00:30:00Z", "end" => "2026-06-10T23:30:00Z"}
    })

    # no raw payload -> skipped, left as-is
    seed("whoop", "whoop-cycle-D", "2026-06-07", nil)

    # manual whoop row and a withings row sit outside the whoop-cycle-% filter
    seed("whoop", "whoop-daily-2026-06-08", "2026-06-08", %{
      "cycle" => %{"start" => "2026-06-07T20:00:00Z"}
    })

    seed("withings", "withings-sleep-1", "2026-06-12", %{
      "cycle" => %{"start" => "2026-06-11T20:00:00Z"}
    })

    before_ts =
      Repo.one(
        from(x in "biometric_daily",
          where: x.source_event_id == "whoop-cycle-A",
          select: x.updated_at
        )
      )

    assert Redate.run(Repo, @tz) == %{updated: 2, unchanged: 1, skipped: 1}

    dates =
      Repo.all(
        from(x in "biometric_daily",
          order_by: x.source_event_id,
          select: {x.source_event_id, x.local_date}
        )
      )

    assert dates == [
             {"whoop-cycle-A", "2026-06-13"},
             {"whoop-cycle-B", "2026-06-11"},
             {"whoop-cycle-C", "2026-06-10"},
             {"whoop-cycle-D", "2026-06-07"},
             {"whoop-daily-2026-06-08", "2026-06-08"},
             {"withings-sleep-1", "2026-06-12"}
           ]

    after_ts =
      Repo.one(
        from(x in "biometric_daily",
          where: x.source_event_id == "whoop-cycle-A",
          select: x.updated_at
        )
      )

    # a mass updated_at bump would let whoop rows shadow same-date withings
    # rows in daily_summary's latest-updated pick
    assert after_ts == before_ts

    # pure recompute: a second run moves nothing
    assert Redate.run(Repo, @tz) == %{updated: 0, unchanged: 3, skipped: 1}
  end

  test "two old rows converging on one wake date coexist (no unique index on local_date)" do
    # both nights wake on Jul 5: one evening onset, one post-midnight onset
    seed("whoop", "whoop-cycle-X", "2026-07-04", %{
      "cycle" => %{"start" => "2026-07-04T20:00:00Z"},
      "sleep" => %{"end" => "2026-07-05T04:00:00Z"}
    })

    seed("whoop", "whoop-cycle-Y", "2026-07-05", %{
      "cycle" => %{"start" => "2026-07-05T00:30:00Z"},
      "sleep" => %{"end" => "2026-07-05T06:00:00Z"}
    })

    assert Redate.run(Repo, @tz) == %{updated: 1, unchanged: 1, skipped: 0}

    assert Repo.aggregate(
             from(x in "biometric_daily", where: x.local_date == "2026-07-05"),
             :count
           ) == 2
  end
end
