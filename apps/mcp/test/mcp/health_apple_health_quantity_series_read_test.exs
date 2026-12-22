defmodule Mcp.HealthAppleHealthQuantitySeriesReadTest do
  use ExUnit.Case, async: false

  use Oban.Testing,
    repo: Mcp.Repos.Oban,
    engine: Oban.Engines.Lite,
    notifier: Oban.Notifiers.PG

  import Mcp.ToolHelpers

  alias Mcp.Health.AppleHealth.Adapter
  alias Mcp.Health.ProjectionWorker
  alias Mcp.Repos.Health, as: Repo
  alias Mcp.Tools

  @installation_id "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
  @series_uuid "11111111-1111-4111-8111-111111111111"
  @base_time ~U[2026-08-02 08:00:00Z]
  @from "2026-08-01"
  @to "2026-08-03"

  setup do
    owners =
      for repo <- [Repo, Mcp.Repos.Oban] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    previous_enqueue = Application.get_env(:mcp, :apple_health_projection_enqueue)

    on_exit(fn ->
      if is_nil(previous_enqueue),
        do: Application.delete_env(:mcp, :apple_health_projection_enqueue),
        else: Application.put_env(:mcp, :apple_health_projection_enqueue, previous_enqueue)

      Enum.each(owners, &Ecto.Adapters.SQL.Sandbox.stop_owner/1)
    end)

    :ok
  end

  test "both tools are read-scoped and wired" do
    for tool <- [Tools.HealthListQuantitySeries, Tools.HealthGetQuantitySeriesPoints] do
      assert tool.scopes() == ["health:read"]
      assert MapSet.member?(MapSet.new(Mcp.Registry.tools()), tool)

      assert Enum.any?(Mcp.Server.__components__(:tool), &(&1.handler == tool))
    end
  end

  test "a complete series is listed with catalog labels and paged without exposing raw evidence" do
    points = ingest_series(2_500)

    assert {:ok, %{"series" => [header], "count" => 1, "next_cursor" => nil} = listing} =
             call_tool(Tools.HealthListQuantitySeries, %{from: @from, to: @to})

    assert header["series_status"] == "complete"
    assert header["metric_id"] == "heart_rate.sample"
    assert header["unit"] == "bpm"
    assert header["mapped"] == true
    assert header["provider_type"] == "HKQuantityTypeIdentifierHeartRate"
    assert header["expected_point_count"] == 2_500
    assert header["chunk_count"] == 2
    assert header["points_available"] == true
    assert header["series_hash"] =~ ~r/\A[0-9a-f]{64}\z/
    assert header["evidence_ref"] =~ ~r/\A[0-9a-f]{64}\z/
    assert header["source"]["connector"] == "apple_health"
    assert header["source"]["producer"] == "apple"

    assert listing["unbound_summary"] == %{
             "staging" => 0,
             "validated" => 0,
             "complete" => 0,
             "tombstoned" => 0
           }

    encoded = Jason.encode!(listing)
    refute String.contains?(encoded, @series_uuid)
    refute String.contains?(encoded, "installation:")
    refute String.contains?(encoded, "envelope_json")
    refute String.contains?(encoded, "points_json")

    # Every point is reachable, in order, without gaps or duplicates.
    {values, pages} = drain_points(header["series_ref"], 700)

    assert length(values) == 2_500
    assert values == Enum.map(points, & &1["value"])
    assert pages == 4
  end

  test "chunk digests and count invariants are verified at read time" do
    ingest_series(30)

    assert {:ok, %{"series" => [header]}} =
             call_tool(Tools.HealthListQuantitySeries, %{from: @from, to: @to})

    ref = header["series_ref"]

    assert {:ok, %{"count" => 30, "points" => points}} =
             call_tool(Tools.HealthGetQuantitySeriesPoints, %{series_ref: ref})

    assert Enum.all?(points, &match?(%{"value" => _, "start_at" => _, "end_at" => _}, &1))

    # Corrupting the stored bytes must fail closed rather than serve them.
    Repo.query!(
      "UPDATE health_apple_quantity_series_chunks SET points_json = ? WHERE chunk_index = 0",
      [~s([{"end_at":"2026-08-02T08:00:00Z","start_at":"2026-08-02T08:00:00Z","value":999}])]
    )

    assert {:error, "series_integrity_failed"} =
             call_tool(Tools.HealthGetQuantitySeriesPoints, %{series_ref: ref})
  end

  test "a series whose stored points no longer match its expected count fails closed" do
    ingest_series(30)

    assert {:ok, %{"series" => [header]}} =
             call_tool(Tools.HealthListQuantitySeries, %{from: @from, to: @to})

    Repo.query!("UPDATE health_apple_quantity_series SET expected_point_count = 31")

    assert {:error, "series_incomplete"} =
             call_tool(Tools.HealthGetQuantitySeriesPoints, %{series_ref: header["series_ref"]})
  end

  test "a tombstoned series keeps its header, yields no points, and stays idempotent" do
    ingest_series(20)

    assert {:ok, %{"series" => [header]}} =
             call_tool(Tools.HealthListQuantitySeries, %{from: @from, to: @to})

    ref = header["series_ref"]

    assert {:ok, %{"count" => 20}} =
             call_tool(Tools.HealthGetQuantitySeriesPoints, %{series_ref: ref})

    assert {:ok, receipt} =
             Adapter.submit_batch(
               @installation_id,
               %{
                 "schema_version" => 3,
                 "batch_id" => "delete-series",
                 "records" => [
                   %{"kind" => "deleted", "uuid" => @series_uuid, "object_kind" => "quantity"}
                 ]
               }
             )

    assert :ok = ProjectionWorker.perform(%Oban.Job{args: %{"batch_id" => receipt["id"]}})

    assert {:ok, %{"series" => [tombstoned]}} =
             call_tool(Tools.HealthListQuantitySeries, %{from: @from, to: @to})

    assert tombstoned["series_status"] == "tombstoned"
    assert tombstoned["points_available"] == false

    for _repeat <- 1..2 do
      assert {:ok,
              %{"count" => 0, "points" => [], "next_cursor" => nil, "points_available" => false}} =
               call_tool(Tools.HealthGetQuantitySeriesPoints, %{series_ref: ref})
    end
  end

  test "an unbound staging series is visible only as a count and is not addressable" do
    parent = parent(@series_uuid, 40)
    points = series_points(40)

    assert {:ok, _} = put_chunk(parent, 0, 0, Enum.take(points, 20))

    assert {:ok, %{"series" => [], "unbound_summary" => summary}} =
             call_tool(Tools.HealthListQuantitySeries, %{from: @from, to: @to})

    assert summary["staging"] == 1
    assert summary["complete"] == 0
  end

  test "a points cursor is invalidated when the series content changes" do
    ingest_series(1_200)

    assert {:ok, %{"series" => [header]}} =
             call_tool(Tools.HealthListQuantitySeries, %{from: @from, to: @to})

    ref = header["series_ref"]

    assert {:ok, %{"next_cursor" => cursor}} =
             call_tool(Tools.HealthGetQuantitySeriesPoints, %{series_ref: ref, limit: 500})

    assert is_binary(cursor)

    Repo.query!("UPDATE health_apple_quantity_series SET series_hash = ?", [
      String.duplicate("f", 64)
    ])

    assert {:error, "invalid_cursor"} =
             call_tool(Tools.HealthGetQuantitySeriesPoints, %{
               series_ref: ref,
               limit: 500,
               cursor: cursor
             })
  end

  test "a tampered cursor keyset fails closed instead of raising" do
    ingest_series(1_200)

    assert {:ok, %{"series" => [header]}} =
             call_tool(Tools.HealthListQuantitySeries, %{from: @from, to: @to})

    ref = header["series_ref"]

    assert {:ok, %{"next_cursor" => cursor}} =
             call_tool(Tools.HealthGetQuantitySeriesPoints, %{series_ref: ref, limit: 500})

    %{"fp" => fingerprint} =
      cursor |> Base.url_decode64!(padding: false) |> Jason.decode!()

    # A cursor is unsigned by design, so the keyset must be re-typed and
    # re-bounded on decode rather than trusted into slicing arithmetic.
    for tampered <- ["x", 1.5, -5, 999_999_999, nil, %{}] do
      forged =
        %{
          "v" => 1,
          "t" => "health.get_quantity_series_points",
          "fp" => fingerprint,
          "wm" => nil,
          "k" => [tampered]
        }
        |> Jason.encode!()
        |> Base.url_encode64(padding: false)

      assert {:error, "invalid_cursor"} =
               call_tool(Tools.HealthGetQuantitySeriesPoints, %{
                 series_ref: ref,
                 limit: 500,
                 cursor: forged
               })
    end
  end

  test "series parameters fail closed" do
    assert {:error, "invalid_series_ref"} =
             call_tool(Tools.HealthGetQuantitySeriesPoints, %{series_ref: "not-a-ref"})

    assert {:error, "unknown_series"} =
             call_tool(Tools.HealthGetQuantitySeriesPoints, %{
               series_ref:
                 Base.url_encode64(~s({"v":1,"t":"health.quantity_series","id":99}),
                   padding: false
                 )
             })

    assert {:error, "invalid_limit: 1..2000"} =
             call_tool(Tools.HealthGetQuantitySeriesPoints, %{
               series_ref:
                 Base.url_encode64(~s({"v":1,"t":"health.quantity_series","id":99}),
                   padding: false
                 ),
               limit: 2_001
             })

    assert {:error, "date_range_too_large"} =
             call_tool(Tools.HealthListQuantitySeries, %{from: "2025-01-01", to: @to})

    assert {:error, "invalid_series_status"} =
             call_tool(Tools.HealthListQuantitySeries, %{from: @from, to: @to, status: "staging"})

    assert {:error, "invalid_limit: 1..200"} =
             call_tool(Tools.HealthListQuantitySeries, %{from: @from, to: @to, limit: 201})
  end

  test "series evidence never becomes a typed observation" do
    ingest_series(500)

    assert [[0]] = Repo.query!("SELECT COUNT(*) FROM health_observations").rows

    assert {:ok, %{"observations" => [], "count" => 0}} =
             call_tool(Tools.HealthGetObservations, %{
               metric_id: "heart_rate.sample",
               from: @from,
               to: @to
             })
  end

  # ── helpers ─────────────────────────────────────────────────────────────────

  defp drain_points(series_ref, limit) do
    Enum.reduce_while(Stream.cycle([:page]), {[], 0, nil}, fn _step, {values, pages, cursor} ->
      params = %{series_ref: series_ref, limit: limit}
      params = if cursor, do: Map.put(params, :cursor, cursor), else: params
      {:ok, response} = call_tool(Tools.HealthGetQuantitySeriesPoints, params)

      values = values ++ Enum.map(response["points"], & &1["value"])

      case response["next_cursor"] do
        nil -> {:halt, {values, pages + 1}}
        next -> {:cont, {values, pages + 1, next}}
      end
    end)
  end

  defp ingest_series(count) do
    points = series_points(count)
    parent = parent(@series_uuid, count)

    points
    |> Enum.chunk_every(2_000)
    |> Enum.with_index()
    |> Enum.reduce(0, fn {chunk, chunk_index}, offset ->
      assert {:ok, _} = put_chunk(parent, chunk_index, offset, chunk)
      offset + length(chunk)
    end)

    assert {:ok, receipt} =
             Adapter.submit_batch(@installation_id, %{
               "schema_version" => 3,
               "batch_id" => "series-#{count}",
               "records" => [parent]
             })

    assert :ok = ProjectionWorker.perform(%Oban.Job{args: %{"batch_id" => receipt["id"]}})

    points
  end

  defp put_chunk(parent, chunk_index, point_offset, points) do
    Adapter.put_quantity_series_chunk(@installation_id, %{
      "schema_version" => 3,
      "chunk_index" => chunk_index,
      "point_offset" => point_offset,
      "parent" => parent,
      "points" => points
    })
  end

  defp parent(uuid, count) do
    %{
      "kind" => "quantity",
      "uuid" => uuid,
      "type" => "HKQuantityTypeIdentifierHeartRate",
      "value" => 72,
      "unit" => "count/min",
      "count" => count,
      "start_at" => "2026-08-02T10:00:00+02:00",
      "end_at" => "2026-08-02T12:00:00+02:00",
      "source" => %{
        "bundle_id" => "com.apple.health",
        "version" => "26.0",
        "product_type" => "Watch9,1",
        "os_version" => "26.0"
      },
      "device" => %{"manufacturer" => "Apple Inc.", "model" => "Apple Watch"},
      "metadata" => %{"time_zone" => "Europe/Berlin"},
      "series_ref" => %{"protocol" => "chunked-v1"}
    }
  end

  defp series_points(count) do
    Enum.map(0..(count - 1), fn index ->
      sampled_at = @base_time |> DateTime.add(index, :second) |> DateTime.to_iso8601()
      %{"value" => 70 + rem(index, 5), "start_at" => sampled_at, "end_at" => sampled_at}
    end)
  end
end
