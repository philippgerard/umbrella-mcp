defmodule Mcp.HealthMirrorOriginTest do
  @moduledoc """
  A provider that syncs directly and also writes into Apple Health.

  The measurement then arrives twice: once under its own connector, once as an
  opaque `healthkit.<digest>` producer. Without a declared mapping the server
  cannot know they are related, so it reports two candidates. With one, it can
  name the mirror as a mirror and, under an explicit owner policy, defer to the
  authority. An Apple Watch measurement has no counterpart and must never lose.
  """

  use ExUnit.Case, async: false

  import Mcp.ToolHelpers

  alias Mcp.Health.AppleHealth.{Normalizer, OriginMap}
  alias Mcp.Health.Ingest
  alias Mcp.Repos.Health, as: Repo
  alias Mcp.Tools

  @date "2026-08-02"
  @withings_bundle "com.withings.wiScaleNG"

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    previous = Application.get_env(:mcp, :health_prefer_direct_origin)

    on_exit(fn ->
      if is_nil(previous),
        do: Application.delete_env(:mcp, :health_prefer_direct_origin),
        else: Application.put_env(:mcp, :health_prefer_direct_origin, previous)

      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
    end)

    :ok
  end

  test "a declared bundle id attributes to its connector and Apple's own never does" do
    {:ok, producer} = Normalizer.producer_for(@withings_bundle)

    assert producer =~ ~r/\Ahealthkit\.[0-9a-f]{32}\z/
    assert OriginMap.attributed_connector(producer) == {:ok, "withings"}

    # Apple's own producer is not a mirror, and an undeclared app stays opaque.
    assert OriginMap.attributed_connector("apple") == :error
    {:ok, unknown} = Normalizer.producer_for("com.example.unknownapp")
    assert OriginMap.attributed_connector(unknown) == :error
  end

  test "every declared bundle id still hashes to the digest it was verified against" do
    # A declaration is only trustworthy because the digest was matched against a
    # producer observed in real evidence. Pinning the verified pairs here means a
    # change to the hashing scheme fails loudly instead of silently
    # de-attributing a mirror back to an opaque third producer.
    verified = %{
      "com.withings.wiScaleNG" => {"healthkit.dd755d24dd0f4683a10ab06f43affc20", "withings"},
      "com.whoop.iphone" => {"healthkit.af850d072f54dc8defc2646b7351417f", "whoop"}
    }

    for {bundle_id, {expected_producer, connector}} <- verified do
      assert Normalizer.producer_for(bundle_id) == {:ok, expected_producer}
      assert OriginMap.attributed_connector(expected_producer) == {:ok, connector}
    end

    # The map is exactly the verified set — an entry added without a recorded
    # digest would be an inference wearing a declaration's clothes.
    assert OriginMap.producer_map() ==
             Map.new(verified, fn {_bundle, {producer, connector}} -> {producer, connector} end)
  end

  test "a declared mirror pair is named as such and is never summed" do
    ingest_direct()
    ingest_mirror()

    assert {:ok, %{"days" => [day]}} = series()

    assert day["status"] == "conflict"
    assert day["conflict_reason"] == "mirrored_origin"
    refute Map.has_key?(day, "selected")
    assert Enum.map(day["candidates"], & &1["value"]) == [92.0, 92.0]
    refute Enum.any?(day["candidates"], &(&1["value"] == 184.0))
  end

  test "the owner policy defers to the authority and keeps the mirror visible" do
    ingest_direct()
    ingest_mirror()

    assert {:ok, %{"days" => [day]}} = series(%{prefer_direct_origin: true})

    assert day["status"] == "selected"
    assert day["selected"]["value"] == 92.0
    assert day["selected"]["source"]["connector"] == "withings"
    assert day["selected"]["source"]["producer"] == "withings"

    # Suppressed, never silently discarded.
    assert [suppressed] = day["suppressed_candidates"]
    assert suppressed["suppressed_reason"] == "mirrored_origin"
    assert suppressed["mirrors_connector"] == "withings"
    assert suppressed["source"]["connector"] == "apple_health"

    # The same policy can be made the default without a code change.
    Application.put_env(:mcp, :health_prefer_direct_origin, true)
    assert {:ok, %{"days" => [defaulted]}} = series()
    assert defaulted["status"] == "selected"
    assert defaulted["selected"]["source"]["connector"] == "withings"
  end

  test "an Apple Watch measurement is never suppressed by the policy" do
    ingest_direct()
    ingest_mirror()

    # Apple's own producer has no direct counterpart to defer to.
    assert {:ok, _} =
             Ingest.ingest_batch(apple_batch("watch", "apple", "apple-watch-hr", 61.0, "watch"))

    assert {:ok, %{"days" => [day]}} = series(%{prefer_direct_origin: true})

    # The mirror is gone, but Withings and the Watch remain a genuine conflict.
    assert day["status"] == "conflict"

    assert day["candidates"]
           |> Enum.map(&get_in(&1, ["source", "producer"]))
           |> Enum.sort() == ["apple", "withings"]

    assert [%{"mirrors_connector" => "withings"}] = day["suppressed_candidates"]
    refute Enum.any?(day["suppressed_candidates"], &(&1["source"]["producer"] == "apple"))
  end

  test "an undeclared HealthKit app is never treated as a mirror" do
    ingest_direct()

    assert {:ok, _} =
             Ingest.ingest_batch(
               apple_batch("other", "com.example.unknownapp", "unknown-hr", 92.0, "")
             )

    assert {:ok, %{"days" => [day]}} = series(%{prefer_direct_origin: true})

    # No declaration, so no inference: both stay as independent candidates.
    assert day["status"] == "conflict"
    assert day["conflict_reason"] == "multiple_candidates"
    refute Map.has_key?(day, "suppressed_candidates")
  end

  test "the status names every HealthKit app so an undeclared mirror can be declared" do
    ingest_mirror()

    assert {:ok, _} =
             Ingest.ingest_batch(
               apple_batch("unknown", "com.example.trackerapp", "unknown-hr", 55.0, "")
             )

    assert {:ok, %{"sources" => [source]}} = call_tool(Tools.HealthGetIntakeStatus, %{})

    by_bundle = Map.new(source["healthkit_producers"], &{&1["bundle_id"], &1})

    # A declared mirror is visibly attributed...
    declared = by_bundle[@withings_bundle]
    assert declared["declared_mirror_of"] == "withings"
    assert declared["object_count"] == 1
    assert declared["earliest_local_date"] == @date

    # ...and an undeclared app is named rather than left as an opaque digest, so
    # it can be declared in configuration without guesswork.
    unknown = by_bundle["com.example.trackerapp"]
    assert unknown["declared_mirror_of"] == nil
    assert unknown["producer"] =~ ~r/\Ahealthkit\.[0-9a-f]{32}\z/

    # Declaring it takes effect without a deploy.
    Application.put_env(:mcp, :apple_health_mirror_origins, %{
      "com.example.trackerapp" => "withings"
    })

    on_exit(fn -> Application.delete_env(:mcp, :apple_health_mirror_origins) end)

    assert {:ok, %{"sources" => [updated]}} = call_tool(Tools.HealthGetIntakeStatus, %{})

    assert updated["healthkit_producers"]
           |> Enum.find(&(&1["bundle_id"] == "com.example.trackerapp"))
           |> Map.fetch!("declared_mirror_of") == "withings"
  end

  test "the policy parameter fails closed on a non-boolean" do
    assert {:error, "invalid_prefer_direct_origin"} =
             call_tool(Tools.HealthGetMetricSeries, %{
               metric_id: "heart_rate.sample",
               from: @date,
               to: @date,
               prefer_direct_origin: "yes"
             })
  end

  # ── fixtures ────────────────────────────────────────────────────────────────

  defp series(extra \\ %{}) do
    call_tool(
      Tools.HealthGetMetricSeries,
      Map.merge(%{metric_id: "heart_rate.sample", from: @date, to: @date}, extra)
    )
  end

  defp ingest_direct do
    assert {:ok, %{"status" => "projected"}} =
             Ingest.ingest_batch(%{
               "source" => %{
                 "connector" => "withings",
                 "connection_id" => "withings-mirror-test",
                 "transport_kind" => "cloud_pull"
               },
               "idempotency_key" => "withings-direct",
               "schema_version" => 1,
               "objects" => [
                 object("withings.measure_group", "withings-hr", "withings", "scale", 92.0)
               ]
             })
  end

  defp ingest_mirror do
    {:ok, producer} = Normalizer.producer_for(@withings_bundle)
    assert {:ok, _} = Ingest.ingest_batch(apple_batch("mirror", producer, "hk-hr", 92.0, ""))
  end

  # `producer` is either an already-hashed producer slug or a raw bundle id; the
  # raw bundle id is also written into the envelope exactly as the Apple
  # normalizer does, so producer discovery has the same evidence to read.
  defp apple_batch(key, producer_or_bundle, external_id, value, device_id) do
    {producer, bundle_id} =
      case producer_or_bundle do
        "healthkit." <> _digest = producer -> {producer, @withings_bundle}
        "apple" -> {"apple", "com.apple.health"}
        bundle -> {elem(Normalizer.producer_for(bundle), 1), bundle}
      end

    %{
      "source" => %{
        "connector" => "apple_health",
        "connection_id" => "apple-mirror-test",
        "transport_kind" => "device_push"
      },
      "idempotency_key" => "apple-#{key}",
      "schema_version" => 1,
      "objects" => [
        "apple_health.quantity_sample"
        |> object(external_id, producer, device_id, value)
        |> Map.put("payload", %{"source" => %{"bundle_id" => bundle_id}})
      ]
    }
  end

  defp object(resource_kind, external_id, producer, device_id, value) do
    %{
      "resource_kind" => resource_kind,
      "external_id" => external_id,
      "revision" => 1,
      "producer" => producer,
      "device_id" => device_id,
      "local_date" => @date,
      "timezone" => "Europe/Berlin",
      "time_semantics" => "instant",
      "started_at" => "#{@date}T06:00:00Z",
      "observations" => [
        %{
          "key" => "hr",
          "metric_id" => "heart_rate.sample",
          "method" => "device_sample",
          "value" => value,
          "unit" => "bpm",
          "completeness" => "complete"
        }
      ]
    }
  end
end
