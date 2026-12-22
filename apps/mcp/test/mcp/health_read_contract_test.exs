defmodule Mcp.HealthReadContractTest do
  use ExUnit.Case, async: false

  import Mcp.ToolHelpers

  alias Mcp.Tools

  @repo_query_event [:mcp, :repo, :query]

  @dated_tools [
    {Tools.HealthGetActivityEvents, :from},
    {Tools.HealthGetBiometricDaily, :from},
    {Tools.HealthGetBodyComposition, :from},
    {Tools.HealthGetVitalMeasurements, :from},
    {Tools.HealthGetBloodPanels, :from},
    {Tools.HealthGetBloodMarkers, :from},
    {Tools.HealthGetDailySummary, :date},
    {Tools.HealthWeightSeries, :from},
    {Tools.HealthGetSymptoms, :from},
    {Tools.HealthGetSymptomSummary, :date}
  ]

  @range_tools [
    Tools.HealthGetActivityEvents,
    Tools.HealthGetBiometricDaily,
    Tools.HealthGetBodyComposition,
    Tools.HealthGetVitalMeasurements,
    Tools.HealthGetBloodPanels,
    Tools.HealthGetBloodMarkers,
    Tools.HealthWeightSeries,
    Tools.HealthGetSymptoms
  ]

  @limited_tools [
    {Tools.HealthGetActivityEvents, 1000},
    {Tools.HealthGetBiometricDaily, 1000},
    {Tools.HealthGetBodyComposition, 1000},
    {Tools.HealthGetVitalMeasurements, 1000},
    {Tools.HealthGetBloodPanels, 500},
    {Tools.HealthGetBloodMarkers, 1000},
    {Tools.HealthWeightSeries, 366},
    {Tools.HealthGetSymptoms, 500},
    {Tools.HealthListMedications, 1000},
    {Tools.HealthListSupplements, 1000}
  ]

  setup do
    owners =
      for repo <- [Mcp.Repos.Health, Mcp.Repos.Food] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    on_exit(fn ->
      Enum.each(Enum.reverse(owners), &Ecto.Adapters.SQL.Sandbox.stop_owner/1)
    end)

    :ok
  end

  test "public read tools reject impossible and blank dates instead of returning empty data" do
    for {tool, field} <- @dated_tools do
      assert {:error, impossible} = call_tool(tool, %{field => "2026-02-30"})
      assert impossible =~ Atom.to_string(field)
      assert impossible =~ "valid"

      assert {:error, blank} = call_tool(tool, %{field => ""})
      assert blank =~ Atom.to_string(field)
      assert blank =~ "valid"
    end

    assert {:ok, %{"tables" => _}} = call_tool(Tools.HealthHealthCheck, %{})
  end

  test "public range tools reject reversed bounds" do
    for tool <- @range_tools do
      assert {:error, "from must be <= to"} =
               call_tool(tool, %{from: "2026-06-02", to: "2026-06-01"})
    end
  end

  test "public list tools reject zero and oversized limits" do
    for {tool, max} <- @limited_tools do
      assert {:error, zero_message} = call_tool(tool, %{limit: 0})
      assert zero_message == "limit must be an integer between 1 and #{max}"

      assert {:error, negative_message} = call_tool(tool, %{limit: -1})
      assert negative_message == "limit must be an integer between 1 and #{max}"

      assert {:error, oversized_message} = call_tool(tool, %{limit: max + 1})
      assert oversized_message == "limit must be an integer between 1 and #{max}"

      assert {:ok, _response} = call_tool(tool, %{limit: max})
    end
  end

  test "latest body composition ignores valid bounds but still rejects invalid ones" do
    assert {:ok, %{"id" => id}} =
             call_tool(Tools.HealthUpsertBodyComposition, %{
               source: "manual",
               source_event_id: "latest-validation-body",
               measured_at: "2026-06-15T07:00:00Z",
               weight_kg: 80
             })

    assert {:ok, %{"rows" => [%{"id" => ^id}]}} =
             call_tool(Tools.HealthGetBodyComposition, %{
               latest: true,
               from: "2026-07-01",
               to: "2026-07-02",
               limit: 1
             })

    assert {:error, message} =
             call_tool(Tools.HealthGetBodyComposition, %{latest: true, from: "not-a-date"})

    assert message == "from must be a valid YYYY-MM-DD date"
  end

  test "date-only blood bounds include the whole day and exclude neighboring days" do
    assert {:ok, %{"panel_id" => panel_id}} =
             call_tool(Tools.HealthUpsertBloodPanel, %{
               source: "manual",
               source_event_id: "date-boundary-panel",
               sampled_at: "2026-06-01T23:59:59Z",
               markers: [%{"marker" => "ferritin", "value" => 42, "unit" => "ng/mL"}]
             })

    assert {:ok, %{"panel_id" => next_day_panel_id}} =
             call_tool(Tools.HealthUpsertBloodPanel, %{
               source: "manual",
               source_event_id: "next-date-boundary-panel",
               sampled_at: "2026-06-02T00:00:00Z",
               markers: [%{"marker" => "ferritin", "value" => 43, "unit" => "ng/mL"}]
             })

    assert {:ok, %{"panel_id" => offset_panel_id}} =
             call_tool(Tools.HealthUpsertBloodPanel, %{
               source: "manual",
               source_event_id: "offset-date-boundary-panel",
               sampled_at: "2026-06-02T01:00:00+02:00",
               markers: [%{"marker" => "ferritin", "value" => 41, "unit" => "ng/mL"}]
             })

    assert {:ok, %{"panels" => panels}} =
             call_tool(Tools.HealthGetBloodPanels, %{
               from: "2026-06-01",
               to: "2026-06-01"
             })

    assert Enum.map(panels, & &1["id"]) == [panel_id, offset_panel_id]

    assert {:ok, %{"rows" => marker_rows}} =
             call_tool(Tools.HealthGetBloodMarkers, %{
               marker: "ferritin",
               from: "2026-06-01",
               to: "2026-06-01"
             })

    assert Enum.map(marker_rows, & &1["panel_id"]) == [offset_panel_id, panel_id]

    assert {:ok, %{"panels" => [%{"id" => ^next_day_panel_id}]}} =
             call_tool(Tools.HealthGetBloodPanels, %{
               from: "2026-06-02",
               to: "2026-06-02"
             })
  end

  test "blood instant range queries use the matching expression index" do
    handler_id = "health-blood-query-plan-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        @repo_query_event,
        &__MODULE__.forward_health_query/4,
        {self(), Mcp.Repos.Health}
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    assert {:ok, %{"panels" => []}} =
             call_tool(Tools.HealthGetBloodPanels, %{
               from: "2026-06-01",
               to: "2026-06-01"
             })

    assert {panel_sql, panel_params} =
             take_health_queries()
             |> Enum.find(fn {sql, _params} ->
               String.contains?(sql, "FROM blood_panels") and
                 String.contains?(sql, "julianday(sampled_at)")
             end)

    assert_index_plan(panel_sql, panel_params, "idx_blood_panels_sampled_at_instant")

    assert {:ok, %{"rows" => []}} =
             call_tool(Tools.HealthGetBloodMarkers, %{
               from: "2026-06-01",
               to: "2026-06-01"
             })

    assert {marker_sql, marker_params} =
             take_health_queries()
             |> Enum.find(fn {sql, _params} ->
               String.contains?(sql, "JOIN blood_panels") and
                 String.contains?(sql, "julianday(bp.sampled_at)")
             end)

    assert_index_plan(marker_sql, marker_params, "idx_blood_panels_sampled_at_instant")
    assert_index_plan(marker_sql, marker_params, "idx_blood_markers_panel_id")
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

  defp assert_index_plan(sql, params, index_name) do
    plans =
      Mcp.Repos.Health.query!("EXPLAIN QUERY PLAN " <> sql, params).rows
      |> Enum.map(&List.last/1)

    assert Enum.any?(plans, &String.contains?(&1, index_name)),
           "expected #{index_name} in query plan, got: #{inspect(plans)}"
  end
end
