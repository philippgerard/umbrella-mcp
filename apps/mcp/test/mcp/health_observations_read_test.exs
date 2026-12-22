defmodule Mcp.HealthObservationsReadTest do
  use ExUnit.Case, async: false

  import Mcp.ToolHelpers

  alias Mcp.Health.Ingest
  alias Mcp.Repos.Health, as: Repo
  alias Mcp.Tools

  @date "2026-08-01"

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    previous = Application.get_env(:mcp, :health_read_limits)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:mcp, :health_read_limits),
        else: Application.put_env(:mcp, :health_read_limits, previous)

      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
    end)

    :ok
  end

  test "tool is read-scoped and wired into both the registry and the advertised surface" do
    assert Tools.HealthGetObservations.scopes() == ["health:read"]
    assert Tools.HealthGetObservations.name() == "health.get_observations"

    advertised = Mcp.Server.__components__(:tool) |> Enum.map(& &1.handler) |> MapSet.new()
    assert MapSet.member?(advertised, Tools.HealthGetObservations)
    assert MapSet.member?(MapSet.new(Mcp.Registry.tools()), Tools.HealthGetObservations)

    assert Enum.any?(
             Mcp.Server.__components__(:tool),
             &(&1.handler == Tools.HealthGetObservations and &1.name == "health_get_observations")
           )
  end

  test "pages are gapless and duplicate-free across identical timestamps" do
    # Every observation shares one instant, so ordering can only be resolved by
    # the stable tiebreak. A cursor that relied on the timestamp alone would
    # either repeat or skip rows here.
    ingest_samples(250, fn _index -> "2026-08-01T05:14:00Z" end)

    {ids, pages} = drain(%{metric_id: "heart_rate.sample", from: @date, to: @date, limit: 100})

    assert length(ids) == 250
    assert length(Enum.uniq(ids)) == 250
    assert pages == 3
  end

  test "pages stay gapless when timestamps mix fractional-second precision" do
    # ISO-8601 text collation puts "…:00.500Z" before "…:00Z". Ordering on the
    # raw column would interleave pages inconsistently with the keyset.
    ingest_samples(120, fn index ->
      case rem(index, 3) do
        0 -> "2026-08-01T05:14:00Z"
        1 -> "2026-08-01T05:14:00.500Z"
        2 -> "2026-08-01T05:14:00.250Z"
      end
    end)

    {ids, _pages} = drain(%{metric_id: "heart_rate.sample", from: @date, to: @date, limit: 7})

    assert length(ids) == 120
    assert length(Enum.uniq(ids)) == 120
  end

  test "an instant window keeps sub-second samples that a text comparison would drop" do
    ingest_samples(3, fn index ->
      Enum.at(
        [
          "2026-08-01T05:13:59.900Z",
          "2026-08-01T05:14:00Z",
          "2026-08-01T05:14:00.500Z"
        ],
        index
      )
    end)

    assert {:ok, %{"observations" => observations}} =
             call_tool(Tools.HealthGetObservations, %{
               metric_id: "heart_rate.sample",
               from: @date,
               to: @date,
               from_time: "2026-08-01T05:14:00Z"
             })

    started = Enum.map(observations, & &1["started_at"]) |> Enum.sort()
    assert started == ["2026-08-01T05:14:00.500Z", "2026-08-01T05:14:00Z"]

    # Half-open upper bound: the boundary instant itself is excluded.
    assert {:ok, %{"observations" => [only]}} =
             call_tool(Tools.HealthGetObservations, %{
               metric_id: "heart_rate.sample",
               from: @date,
               to: @date,
               to_time: "2026-08-01T05:14:00Z"
             })

    assert only["started_at"] == "2026-08-01T05:13:59.900Z"
  end

  test "rows projected during a traversal never enter or shift that traversal" do
    ingest_samples(150, fn _index -> "2026-08-01T05:14:00Z" end)

    assert {:ok, %{"next_cursor" => cursor, "observations" => first}} =
             call_tool(Tools.HealthGetObservations, %{
               metric_id: "heart_rate.sample",
               from: @date,
               to: @date,
               limit: 100
             })

    assert is_binary(cursor)

    ingest_samples(40, fn _index -> "2026-08-01T05:14:00Z" end, "late")

    assert {:ok, %{"observations" => second, "next_cursor" => nil}} =
             call_tool(Tools.HealthGetObservations, %{
               metric_id: "heart_rate.sample",
               from: @date,
               to: @date,
               limit: 100,
               cursor: cursor
             })

    assert length(first) == 100
    assert length(second) == 50
  end

  test "a cursor is rejected when any filter that changes the result set changes" do
    ingest_samples(120, fn _index -> "2026-08-01T05:14:00Z" end)

    assert {:ok, %{"next_cursor" => cursor}} =
             call_tool(Tools.HealthGetObservations, %{
               metric_id: "heart_rate.sample",
               from: @date,
               to: @date,
               limit: 100
             })

    for changed <- [
          %{metric_id: "hrv.sdnn"},
          %{to: "2026-08-02"},
          %{producer: "apple"},
          %{revision_scope: "superseded"}
        ] do
      params =
        Map.merge(
          %{metric_id: "heart_rate.sample", from: @date, to: @date, limit: 100, cursor: cursor},
          changed
        )

      assert {:error, "invalid_cursor"} = call_tool(Tools.HealthGetObservations, params)
    end

    # Page size may change mid-traversal; it does not change the result set.
    assert {:ok, %{"observations" => rows}} =
             call_tool(Tools.HealthGetObservations, %{
               metric_id: "heart_rate.sample",
               from: @date,
               to: @date,
               limit: 5,
               cursor: cursor
             })

    assert length(rows) == 5
  end

  test "malformed cursors fail closed" do
    ingest_samples(1, fn _index -> "2026-08-01T05:14:00Z" end)

    base = %{metric_id: "heart_rate.sample", from: @date, to: @date}

    for cursor <- [
          "not-base64!!",
          Base.url_encode64("{}", padding: false),
          Base.url_encode64(~s({"v":2,"t":"health.get_observations"}), padding: false),
          # A well-formed cursor minted for a different tool must not be accepted.
          Base.url_encode64(
            ~s({"v":1,"t":"health.get_sleep_sessions","fp":"#{String.duplicate("a", 64)}","wm":1,"k":["2026-08-01",null,1]}),
            padding: false
          ),
          String.duplicate("a", 4_096)
        ] do
      assert {:error, "invalid_cursor"} =
               call_tool(Tools.HealthGetObservations, Map.put(base, :cursor, cursor))
    end
  end

  test "current heads exclude superseded revisions and a tombstone hides its own history" do
    assert {:ok, _} = Ingest.ingest_batch(sample_command("rev-1", 1, 61.0))
    assert {:ok, _} = Ingest.ingest_batch(sample_command("rev-2", 2, 62.0))

    assert {:ok, %{"observations" => [current]}} =
             call_tool(Tools.HealthGetObservations, base_params())

    assert current["value"] == 62.0
    assert current["revision"] == 2
    assert current["revision_status"] == "current"

    assert {:ok, %{"observations" => [historical]}} =
             call_tool(Tools.HealthGetObservations, base_params(%{revision_scope: "superseded"}))

    assert historical["value"] == 61.0
    assert historical["revision"] == 1
    assert historical["revision_status"] == "superseded"

    assert {:ok, _} = Ingest.ingest_batch(tombstone_command("rev-3"))

    # A deleted measurement must not stay reachable through either scope.
    assert {:ok, %{"observations" => [], "next_cursor" => nil}} =
             call_tool(Tools.HealthGetObservations, base_params())

    assert {:ok, %{"observations" => [], "next_cursor" => nil}} =
             call_tool(Tools.HealthGetObservations, base_params(%{revision_scope: "superseded"}))
  end

  test "a stored zero is a value and an absent day yields no row" do
    assert {:ok, _} = Ingest.ingest_batch(sample_command("zero", 1, 0.0))

    assert {:ok, %{"observations" => [observed]}} =
             call_tool(Tools.HealthGetObservations, base_params())

    assert observed["value"] == 0.0

    assert {:ok, %{"observations" => [], "count" => 0}} =
             call_tool(
               Tools.HealthGetObservations,
               base_params(%{from: "2026-08-02", to: "2026-08-02"})
             )
  end

  test "SDNN and RMSSD stay separate metrics" do
    assert {:ok, _} =
             Ingest.ingest_batch(
               hrv_command("sdnn-batch", "apple-sdnn", "apple", "hrv.sdnn", "sdnn", 44.0)
             )

    assert {:ok, _} =
             Ingest.ingest_batch(
               hrv_command("rmssd-batch", "whoop-rmssd", "whoop", "hrv.rmssd", "rmssd", 71.0)
             )

    assert {:ok, %{"observations" => [sdnn]}} =
             call_tool(
               Tools.HealthGetObservations,
               base_params(%{metric_id: "hrv.sdnn"})
             )

    assert sdnn["value"] == 44.0
    assert sdnn["method"] == "sdnn"

    assert {:ok, %{"observations" => [rmssd]}} =
             call_tool(
               Tools.HealthGetObservations,
               base_params(%{metric_id: "hrv.rmssd"})
             )

    assert rmssd["value"] == 71.0
    assert rmssd["method"] == "rmssd"

    assert {:error, "invalid_method"} =
             call_tool(
               Tools.HealthGetObservations,
               base_params(%{metric_id: "hrv.sdnn", method: "rmssd"})
             )
  end

  test "responses carry provenance but never raw evidence" do
    assert {:ok, _} = Ingest.ingest_batch(sample_command("provenance", 1, 60.0))

    assert {:ok, %{"observations" => [row]} = response} =
             call_tool(Tools.HealthGetObservations, base_params())

    assert %{
             "connector" => "apple_health",
             "producer" => "apple",
             "transport_kinds" => ["device_push"],
             "source_ref" => source_ref,
             "device_ref" => device_ref
           } = row["source"]

    assert source_ref =~ ~r/\A[0-9a-f]{32}\z/
    assert device_ref =~ ~r/\A[0-9a-f]{64}\z/
    assert row["evidence_ref"] =~ ~r/\A[0-9a-f]{64}\z/

    encoded = Jason.encode!(response)

    for leaked <- ~w(envelope_json payload external_id device_id connection_id lineage_key
                     transport_ref source_object_id) do
      refute String.contains?(encoded, leaked)
    end

    # An exact device policy still returns the row rather than an empty page.
    assert {:ok, %{"observations" => [^row]}} =
             call_tool(
               Tools.HealthGetObservations,
               base_params(%{source_ref: source_ref, device_ref: device_ref})
             )
  end

  test "an unknown device_ref returns an empty page rather than a partial one" do
    ingest_samples(120, fn _index -> "2026-08-01T05:14:00Z" end)

    assert {:ok, %{"observations" => [], "count" => 0, "next_cursor" => nil}} =
             call_tool(
               Tools.HealthGetObservations,
               base_params(%{device_ref: String.duplicate("a", 64), limit: 10})
             )
  end

  test "parameters fail closed" do
    assert {:error, "unknown_metric"} =
             call_tool(Tools.HealthGetObservations, base_params(%{metric_id: "not.a.metric"}))

    assert {:error, "date_range_too_large"} =
             call_tool(Tools.HealthGetObservations, base_params(%{from: "2025-01-01"}))

    assert {:error, "invalid_date_range"} =
             call_tool(Tools.HealthGetObservations, base_params(%{from: "2026-08-05"}))

    assert {:error, "invalid_limit: 1..200"} =
             call_tool(Tools.HealthGetObservations, base_params(%{limit: 201}))

    assert {:error, "invalid_limit: 1..200"} =
             call_tool(Tools.HealthGetObservations, base_params(%{limit: 0}))

    assert {:error, "invalid_revision_scope"} =
             call_tool(Tools.HealthGetObservations, base_params(%{revision_scope: "accepted"}))

    assert {:error, "invalid_from_time"} =
             call_tool(Tools.HealthGetObservations, base_params(%{from_time: "2026-08-01"}))

    assert {:error, "invalid_instant_window"} =
             call_tool(
               Tools.HealthGetObservations,
               base_params(%{
                 from_time: "2026-08-01T06:00:00Z",
                 to_time: "2026-08-01T05:00:00Z"
               })
             )

    assert {:error, "invalid_filter: producer"} =
             call_tool(Tools.HealthGetObservations, base_params(%{producer: "Not A Slug"}))

    assert {:error, "invalid_filter: source_ref"} =
             call_tool(Tools.HealthGetObservations, base_params(%{source_ref: "short"}))
  end

  # ── helpers ─────────────────────────────────────────────────────────────────

  defp base_params(overrides \\ %{}) do
    Map.merge(%{metric_id: "heart_rate.sample", from: @date, to: @date}, overrides)
  end

  defp drain(params) do
    Enum.reduce_while(Stream.cycle([:page]), {[], 0, nil}, fn _step, {ids, pages, cursor} ->
      params = if cursor, do: Map.put(params, :cursor, cursor), else: params
      {:ok, response} = call_tool(Tools.HealthGetObservations, params)

      ids = ids ++ Enum.map(response["observations"], & &1["observation_key"])

      case response["next_cursor"] do
        nil -> {:halt, {ids, pages + 1}}
        next -> {:cont, {ids, pages + 1, next}}
      end
    end)
  end

  defp ingest_samples(count, started_at_fun, prefix \\ "batch") do
    observations =
      Enum.map(0..(count - 1), fn index ->
        %{
          "key" => "#{prefix}-sample-#{index}",
          "metric_id" => "heart_rate.sample",
          "method" => "device_sample",
          "value" => 60.0 + index,
          "unit" => "bpm",
          "time_semantics" => "instant",
          "started_at" => started_at_fun.(index),
          "completeness" => "complete"
        }
      end)

    {:ok, _receipt} =
      Ingest.ingest_batch(%{
        "source" => source(),
        "idempotency_key" => "#{prefix}-#{count}",
        "schema_version" => 1,
        "objects" => [
          object("#{prefix}-object", 1, observations)
        ]
      })
  end

  defp sample_command(idempotency_key, revision, value) do
    %{
      "source" => source(),
      "idempotency_key" => idempotency_key,
      "schema_version" => 1,
      "objects" => [
        object("revised-sample", revision, [
          %{
            "key" => "sample",
            "metric_id" => "heart_rate.sample",
            "method" => "device_sample",
            "value" => value,
            "unit" => "bpm",
            "time_semantics" => "instant",
            "started_at" => "2026-08-01T05:14:00Z",
            "completeness" => "complete"
          }
        ])
      ]
    }
  end

  defp tombstone_command(idempotency_key) do
    %{
      "source" => source(),
      "idempotency_key" => idempotency_key,
      "schema_version" => 1,
      "objects" => [
        %{
          "resource_kind" => "apple_health.quantity_sample",
          "external_id" => "revised-sample",
          "revision" => 3,
          "operation" => "delete",
          "producer" => "apple",
          "device_id" => "watch",
          "local_date" => @date,
          "time_semantics" => "instant",
          "started_at" => "2026-08-01T05:14:00Z"
        }
      ]
    }
  end

  defp hrv_command(idempotency_key, external_id, producer, metric_id, method, value) do
    %{
      "source" => source(),
      "idempotency_key" => idempotency_key,
      "schema_version" => 1,
      "objects" => [
        %{
          "resource_kind" => "apple_health.quantity_sample",
          "external_id" => external_id,
          "revision" => 1,
          "producer" => producer,
          "device_id" => "watch",
          "local_date" => @date,
          "time_semantics" => "instant",
          "started_at" => "2026-08-01T05:14:00Z",
          "observations" => [
            %{
              "key" => metric_id,
              "metric_id" => metric_id,
              "method" => method,
              "value" => value,
              "unit" => "ms",
              "completeness" => "complete"
            }
          ]
        }
      ]
    }
  end

  defp object(external_id, revision, observations) do
    %{
      "resource_kind" => "apple_health.quantity_sample",
      "external_id" => external_id,
      "revision" => revision,
      "producer" => "apple",
      "device_id" => "watch",
      "local_date" => @date,
      "time_semantics" => "instant",
      "started_at" => "2026-08-01T05:14:00Z",
      "observations" => observations
    }
  end

  defp source do
    %{
      "connector" => "apple_health",
      "connection_id" => "apple-health-test",
      "transport_kind" => "device_push"
    }
  end
end
