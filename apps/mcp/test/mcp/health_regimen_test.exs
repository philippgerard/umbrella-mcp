defmodule Mcp.HealthRegimenTest do
  @moduledoc "Regimen (medications/supplements): context CRUD + tool-wrapper coverage."
  use ExUnit.Case, async: false
  import Mcp.ToolHelpers
  alias Mcp.Tools

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Health, shared: true)
    llm_pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Llm, shared: true)

    # Hermeticity: a shell OPENROUTER_API_KEY must not switch the name
    # normalizer on — tests opt in by stubbing :llm_request.
    prev_key = Application.get_env(:mcp, :openrouter_api_key)
    Application.delete_env(:mcp, :openrouter_api_key)

    on_exit(fn ->
      if prev_key, do: Application.put_env(:mcp, :openrouter_api_key, prev_key)
      Ecto.Adapters.SQL.Sandbox.stop_owner(llm_pid)
      Ecto.Adapters.SQL.Sandbox.stop_owner(pid)
    end)

    :ok
  end

  defp stub_llm(reply) do
    Application.put_env(:mcp, :llm_request, fn _mod, _model, _messages, _opts -> reply end)
    on_exit(fn -> Application.delete_env(:mcp, :llm_request) end)
  end

  defp llm_json(map),
    do: {:ok, %{text: Jason.encode!(map), usage: %{}, model: "stub"}}

  test "add defaults started_on to today and lists active-only by default" do
    assert {:ok, %{"operation" => "inserted"} = a} =
             call_tool(Tools.HealthAddMedication, %{
               name: "Examplamine",
               dose: 500,
               dose_unit: "mg"
             })

    assert {:ok, %{"count" => 1, "items" => [row]}} = call_tool(Tools.HealthListMedications, %{})
    assert row["id"] == a["id"]
    assert row["name"] == "Examplamine"
    assert row["dose"] == 500.0
    assert row["started_on"] == Mcp.Health.today_local()
    refute Map.has_key?(row, "ended_on")
  end

  test "update is partial; ended_on stops an item, '' reactivates it" do
    assert {:ok, %{"id" => id}} =
             call_tool(Tools.HealthAddSupplement, %{
               name: "Testamin D3",
               dose: 2000,
               dose_unit: "IU",
               schedule: "mornings with fat"
             })

    # partial update: only dose changes, schedule survives
    assert {:ok, updated} = call_tool(Tools.HealthUpdateSupplement, %{id: id, dose: 4000})
    assert updated["dose"] == 4000.0
    assert updated["schedule"] == "mornings with fat"

    # stop it -> gone from the active list, present with include_ended
    assert {:ok, %{"ended_on" => "2026-07-01"}} =
             call_tool(Tools.HealthUpdateSupplement, %{id: id, ended_on: "2026-07-01"})

    assert {:ok, %{"count" => 0}} = call_tool(Tools.HealthListSupplements, %{})

    assert {:ok, %{"count" => 1, "items" => [row]}} =
             call_tool(Tools.HealthListSupplements, %{include_ended: true})

    assert row["ended_on"] == "2026-07-01"

    # reactivate with the empty-string sentinel
    assert {:ok, reactivated} = call_tool(Tools.HealthUpdateSupplement, %{id: id, ended_on: ""})
    refute reactivated["ended_on"]
    assert {:ok, %{"count" => 1}} = call_tool(Tools.HealthListSupplements, %{})
  end

  test "kinds are isolated: medication tools cannot see or touch supplements" do
    assert {:ok, %{"id" => med_id}} = call_tool(Tools.HealthAddMedication, %{name: "Examplofen"})
    assert {:ok, %{"id" => sup_id}} = call_tool(Tools.HealthAddSupplement, %{name: "Examplium"})

    assert {:ok, %{"count" => 1, "items" => [%{"name" => "Examplofen"}]}} =
             call_tool(Tools.HealthListMedications, %{})

    assert {:ok, %{"count" => 1, "items" => [%{"name" => "Examplium"}]}} =
             call_tool(Tools.HealthListSupplements, %{})

    # cross-kind update / delete -> not_found, row untouched
    assert {:error, msg} = call_tool(Tools.HealthUpdateMedication, %{id: sup_id, dose: 1})
    assert msg =~ "not_found"
    assert {:error, msg} = call_tool(Tools.HealthDeleteSupplement, %{id: med_id, confirm: true})
    assert msg =~ "not_found"
    assert {:ok, %{"count" => 1}} = call_tool(Tools.HealthListSupplements, %{})
  end

  test "update with no fields is rejected" do
    assert {:ok, %{"id" => id}} = call_tool(Tools.HealthAddMedication, %{name: "Exampirin"})
    assert {:error, msg} = call_tool(Tools.HealthUpdateMedication, %{id: id})
    assert msg =~ "no_fields"
  end

  test "delete is dry-run unless confirm:true" do
    assert {:ok, %{"id" => id}} = call_tool(Tools.HealthAddMedication, %{name: "Temp"})

    assert {:ok, %{"dry_run" => true, "row" => %{"id" => ^id}}} =
             call_tool(Tools.HealthDeleteMedication, %{id: id})

    assert {:ok, %{"count" => 1}} = call_tool(Tools.HealthListMedications, %{})

    assert {:ok, %{"deleted" => true}} =
             call_tool(Tools.HealthDeleteMedication, %{id: id, confirm: true})

    assert {:ok, %{"count" => 0}} = call_tool(Tools.HealthListMedications, %{})
    assert {:error, _} = call_tool(Tools.HealthDeleteMedication, %{id: id, confirm: true})
  end

  test "same normalized active name is rejected; allow_duplicate overrides" do
    assert {:ok, %{"id" => id}} =
             call_tool(Tools.HealthAddSupplement, %{name: "Examplium Glycinate"})

    assert {:error, msg} = call_tool(Tools.HealthAddSupplement, %{name: "examplium-glycinate"})
    assert msg =~ "duplicate_active"
    assert msg =~ "id=#{id}"

    assert {:ok, %{"operation" => "inserted"}} =
             call_tool(Tools.HealthAddSupplement, %{
               name: "examplium-glycinate",
               allow_duplicate: true
             })
  end

  test "distinct variants stay separate rows; near-matches surfaced as similar" do
    assert {:ok, _} =
             call_tool(Tools.HealthAddSupplement, %{
               name: "Examplium Citrate",
               dose: 400,
               dose_unit: "mg"
             })

    assert {:ok, %{"operation" => "inserted", "similar" => [s]}} =
             call_tool(Tools.HealthAddSupplement, %{
               name: "Exampliumglycinat",
               dose: 300,
               dose_unit: "mg"
             })

    assert s["name"] == "Examplium Citrate"
    assert s["active"] == true
    assert {:ok, %{"count" => 2}} = call_tool(Tools.HealthListSupplements, %{})
  end

  test "llm normalization cleans the stored name and echoes the given one" do
    stub_llm(
      llm_json(%{"canonical" => "Examplium Glycinate", "same_as" => nil, "confidence" => "high"})
    )

    assert {:ok, r} =
             call_tool(Tools.HealthAddSupplement, %{name: "exampliumglycinat 300mg komplex"})

    assert r["name"] == "Examplium Glycinate"
    assert r["given"] == "exampliumglycinat 300mg komplex"

    assert {:ok, %{"items" => [%{"name" => "Examplium Glycinate"}]}} =
             call_tool(Tools.HealthListSupplements, %{})
  end

  test "llm same_as an ended item chains the episode under its exact name" do
    assert {:ok, _} =
             call_tool(Tools.HealthAddSupplement, %{
               name: "Examplium Glycinate",
               started_on: "2026-01-01",
               ended_on: "2026-03-01"
             })

    stub_llm(
      llm_json(%{
        "canonical" => "Ex Glycinat",
        "same_as" => "Examplium Glycinate",
        "confidence" => "high"
      })
    )

    assert {:ok, r} = call_tool(Tools.HealthAddSupplement, %{name: "Ex Glycinat"})
    assert r["name"] == "Examplium Glycinate"

    assert {:ok, %{"count" => 2, "items" => items}} =
             call_tool(Tools.HealthListSupplements, %{include_ended: true})

    assert items |> Enum.map(& &1["name"]) |> Enum.uniq() == ["Examplium Glycinate"]
  end

  test "llm same_as an ACTIVE item is rejected as duplicate" do
    assert {:ok, %{"id" => id}} =
             call_tool(Tools.HealthAddSupplement, %{name: "Examplium Glycinate"})

    stub_llm(
      llm_json(%{
        "canonical" => "Ex Glycinat",
        "same_as" => "Examplium Glycinate",
        "confidence" => "high"
      })
    )

    assert {:error, msg} = call_tool(Tools.HealthAddSupplement, %{name: "Ex Glycinat"})
    assert msg =~ "duplicate_active"
    assert msg =~ "id=#{id}"
  end

  test "llm failure or low confidence falls back to the given name" do
    stub_llm({:error, "boom"})
    assert {:ok, r} = call_tool(Tools.HealthAddMedication, %{name: "Examplofen 400"})
    assert r["name"] == "Examplofen 400"
    refute Map.has_key?(r, "given")

    stub_llm(
      llm_json(%{"canonical" => "Something Else", "same_as" => nil, "confidence" => "low"})
    )

    assert {:ok, r2} = call_tool(Tools.HealthAddMedication, %{name: "Samploxen"})
    assert r2["name"] == "Samploxen"
  end

  test "restart after a gap is a new episode row; both episodes stay in history" do
    # episode 1: Jan-Feb, backfilled as already completed
    assert {:ok, %{"id" => ep1}} =
             call_tool(Tools.HealthAddMedication, %{
               name: "Examplisone",
               started_on: "2026-01-01",
               ended_on: "2026-02-01"
             })

    # restart in June = a NEW row (not update ended_on:'' on the old one,
    # which would erase the stop date and the gap)
    assert {:ok, %{"id" => ep2}} =
             call_tool(Tools.HealthAddMedication, %{name: "Examplisone", started_on: "2026-06-01"})

    refute ep1 == ep2

    # active view: only the current episode
    assert {:ok, %{"count" => 1, "items" => [active]}} =
             call_tool(Tools.HealthListMedications, %{})

    assert active["id"] == ep2
    assert active["started_on"] == "2026-06-01"

    # full history: both episodes; the gap is reconstructable from the intervals
    assert {:ok, %{"count" => 2, "items" => items}} =
             call_tool(Tools.HealthListMedications, %{include_ended: true})

    episodes = Enum.map(items, &{&1["started_on"], &1["ended_on"]})
    assert {"2026-01-01", "2026-02-01"} in episodes
    assert {"2026-06-01", nil} in episodes
  end

  test "list orders active first, then name; backfilled ended items allowed on add" do
    assert {:ok, _} = call_tool(Tools.HealthAddMedication, %{name: "Zetamed"})
    assert {:ok, _} = call_tool(Tools.HealthAddMedication, %{name: "alphamed"})

    assert {:ok, _} =
             call_tool(Tools.HealthAddMedication, %{
               name: "Examplisone",
               started_on: "2026-01-01",
               ended_on: "2026-02-01"
             })

    assert {:ok, %{"count" => 2, "items" => active}} = call_tool(Tools.HealthListMedications, %{})
    assert Enum.map(active, & &1["name"]) == ["alphamed", "Zetamed"]

    assert {:ok, %{"count" => 3, "items" => all}} =
             call_tool(Tools.HealthListMedications, %{include_ended: true})

    assert Enum.map(all, & &1["name"]) == ["alphamed", "Zetamed", "Examplisone"]
  end
end
