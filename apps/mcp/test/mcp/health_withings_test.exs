defmodule Mcp.Health.WithingsTest do
  use ExUnit.Case, async: false
  import Ecto.Query

  alias Mcp.Health.{Providers, Withings}
  alias Mcp.Health.Withings.{Client, SourceIdentity}
  alias Mcp.Repos.Health, as: Repo

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    Application.put_env(:mcp, :withings_client_id, "vc")
    Application.put_env(:mcp, :withings_client_secret, "vs")

    on_exit(fn ->
      Application.delete_env(:mcp, :withings_client_id)
      Application.delete_env(:mcp, :withings_client_secret)
      Application.delete_env(:mcp, :withings_api_post)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
    end)

    :ok
  end

  defp connect do
    {:ok, connection_id} = SourceIdentity.from_oauth(%{"userid" => 10_129})

    {:ok, _} =
      Providers.save_authorization_tokens(:withings, %{
        access_token: "AT",
        refresh_token: "RT",
        expires_at: System.system_time(:millisecond) + 3_600_000,
        scope: "user.metrics,user.activity",
        connection_id: connection_id
      })
  end

  defp stub(measures_body, sleep_body) do
    Application.put_env(:mcp, :withings_api_post, fn url, _form, _token ->
      body =
        cond do
          String.contains?(url, "/v2/sleep") -> %{"status" => 0, "body" => sleep_body}
          String.contains?(url, "/measure") -> %{"status" => 0, "body" => measures_body}
          true -> %{"status" => 0, "body" => %{}}
        end

      {:ok, 200, Jason.encode!(body)}
    end)
  end

  test "routes scale -> body_composition, BP -> vitals, unknown -> other, sleep -> biometric" do
    connect()

    stub(
      %{
        "measuregrps" => [
          # scale: weight 72.5kg (72500 * 10^-3), fat_ratio 18.0% (180 * 10^-1)
          %{
            "grpid" => 1,
            "date" => 1_780_000_000,
            "modified" => 101,
            "measures" => [
              %{"type" => 1, "value" => 72_500, "unit" => -3},
              %{"type" => 6, "value" => 180, "unit" => -1}
            ]
          },
          # BPM: systolic 120 / diastolic 80 / pulse 60
          %{
            "grpid" => 2,
            "date" => 1_780_000_100,
            "modified" => 102,
            "measures" => [
              %{"type" => 10, "value" => 120, "unit" => 0},
              %{"type" => 9, "value" => 80, "unit" => 0},
              %{"type" => 11, "value" => 60, "unit" => 0}
            ]
          },
          # an unknown meastype 999
          %{
            "grpid" => 3,
            "date" => 1_780_000_200,
            "modified" => 103,
            "measures" => [
              %{"type" => 999, "value" => 42, "unit" => 0}
            ]
          }
        ],
        "more" => 0
      },
      %{
        "series" => [
          %{
            "id" => 555,
            "date" => "2026-06-20",
            "modified" => 201,
            "data" => %{
              "total_sleep_time" => 27_000,
              "sleep_efficiency" => 92,
              "sleep_score" => 70
            }
          }
        ],
        "more" => 0
      }
    )

    assert {:ok, counts} = Withings.force_sync(lookback_days: 30)
    assert counts.body_composition_upserted == 1
    assert counts.vitals_upserted == 2
    assert counts.sleep_upserted == 1
    assert counts.unknown_meastypes_bucketed == 1
    assert counts.errors == 0

    bc =
      Repo.one(
        from(b in "body_composition",
          where: b.source == "withings",
          select: %{w: b.weight_kg, f: b.body_fat_pct, seid: b.source_event_id}
        )
      )

    assert_in_delta bc.w, 72.5, 0.001
    assert_in_delta bc.f, 18.0, 0.001
    assert bc.seid == "withings-grp-1"

    bp =
      Repo.one(
        from(v in "vital_measurements",
          where: v.source == "withings" and v.kind == "blood_pressure",
          select: %{s: v.systolic_mmhg, d: v.diastolic_mmhg, p: v.pulse_rate_bpm}
        )
      )

    assert bp.s == 120 and bp.d == 80 and bp.p == 60

    other =
      Repo.one(
        from(v in "vital_measurements",
          where: v.source == "withings" and v.kind == "other",
          select: %{val: v.value, notes: v.notes}
        )
      )

    assert_in_delta other.val, 42.0, 0.001
    assert other.notes =~ "meastype 999"

    sleep =
      Repo.one(
        from(x in "biometric_daily",
          where: x.source == "withings",
          select: %{
            ld: x.local_date,
            smin: x.sleep_minutes,
            eff: x.sleep_efficiency,
            rec: x.recovery_score
          }
        )
      )

    assert sleep.ld == "2026-06-20"
    assert sleep.smin == 450
    assert_in_delta sleep.eff, 0.92, 0.001
    assert sleep.rec == 70

    assert [st] = Providers.sync_states("withings")
    refute is_nil(st.last_success_at)
  end

  test "a generic temperature with no body_temperature partner maps to body_temperature" do
    connect()

    stub(
      %{
        "measuregrps" => [
          %{
            "grpid" => 9,
            "date" => 1_780_000_300,
            "modified" => 109,
            "measures" => [%{"type" => 12, "value" => 366, "unit" => -1}]
          }
        ],
        "more" => 0
      },
      %{"series" => [], "more" => 0}
    )

    assert {:ok, counts} = Withings.force_sync()
    assert counts.vitals_upserted == 1

    v =
      Repo.one(
        from(v in "vital_measurements",
          where: v.source == "withings",
          select: %{kind: v.kind, t: v.temperature_c}
        )
      )

    assert v.kind == "body_temperature"
    assert_in_delta v.t, 36.6, 0.001
  end

  test "force_sync fails clearly when not connected" do
    assert {:error, msg} = Withings.force_sync()
    assert msg =~ "not connected"
  end

  test "pagination fails closed on malformed and repeated offsets" do
    connect()
    caller = self()

    Application.put_env(:mcp, :withings_api_post, fn _url, form, _token ->
      send(caller, {:page_form, form})
      body = %{"measuregrps" => [], "more" => 1, "offset" => 10}
      {:ok, 200, Jason.encode!(%{"status" => 0, "body" => body})}
    end)

    assert {:error, message} = Client.get_measures(0, 1)
    assert message =~ "pagination failed: repeated offset"
    assert_receive {:page_form, %{"offset" => "10"}}

    Application.put_env(:mcp, :withings_api_post, fn _url, _form, _token ->
      body = %{"measuregrps" => [], "more" => 1, "offset" => "10"}
      {:ok, 200, Jason.encode!(%{"status" => 0, "body" => body})}
    end)

    assert {:error, message} = Client.get_measures(0, 1)
    assert message =~ "pagination failed: missing or invalid offset"
  end
end
