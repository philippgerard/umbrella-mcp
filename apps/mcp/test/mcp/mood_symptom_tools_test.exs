defmodule Mcp.MoodSymptomToolsTest do
  use ExUnit.Case, async: false

  use Oban.Testing, repo: Mcp.Repos.Oban, engine: Oban.Engines.Lite
  alias Mcp.Observation.EnrichmentWorker

  import Mcp.ToolHelpers

  alias Mcp.Tools

  @public_symptom_fields ~w(
    id
    client_request_id
    source
    recorded_by
    observed_at
    local_date
    evidence_kind
    basis
    review_status
    reviewed_by
    reviewed_at
    symptom
    symptom_key
    canonical_symptom
    canonical_key
    state
    severity
    body_area
    notes
    confidence
    normalization_status
    normalization_method
    normalization_confidence
    normalization_suggestion
    normalization_model
    normalization_version
    normalization_reason
    normalization_catalog_revision
    normalization_attempted_at
    normalization_retry_after
    created_at
    updated_at
  )

  setup do
    env_keys = [
      :llm_request,
      :openrouter_api_key,
      :observation_normalization_retry_seconds
    ]

    previous_env = Map.new(env_keys, &{&1, Application.fetch_env(:mcp, &1)})
    Enum.each(env_keys, &Application.delete_env(:mcp, &1))

    owners =
      for repo <- [Mcp.Repos.Health, Mcp.Repos.Mood, Mcp.Repos.Llm, Mcp.Repos.Oban] do
        Ecto.Adapters.SQL.Sandbox.start_owner!(repo, shared: true)
      end

    on_exit(fn ->
      Enum.each(Enum.reverse(owners), &Ecto.Adapters.SQL.Sandbox.stop_owner/1)

      Enum.each(previous_env, fn
        {key, {:ok, value}} -> Application.put_env(:mcp, key, value)
        {key, :error} -> Application.delete_env(:mcp, key)
      end)
    end)

    :ok
  end

  defp stub_llm(fun), do: Application.put_env(:mcp, :llm_request, fun)

  defp llm_json(map, model \\ "stub-model") do
    {:ok, %{text: Jason.encode!(map), usage: %{}, model: model}}
  end

  defp finish_terminology(receipt, kind) do
    id = receipt[kind]["id"]
    args = %{"kind" => kind, "id" => id}
    assert [job] = all_enqueued(worker: EnrichmentWorker, args: args)
    assert job.args == args
    assert :ok = EnrichmentWorker.perform(job)

    rows = if kind == "mood", do: Mcp.Mood.list(), else: Mcp.Health.Symptoms.list()
    Map.put(receipt, kind, Enum.find(rows, &(&1["id"] == id)))
  end

  defp assert_public_symptom(row) do
    assert Map.keys(row) -- @public_symptom_fields == []
    refute Map.has_key?(row, "connection_id")
    refute Map.has_key?(row, "source_event_id")
    assert is_binary(row["client_request_id"])
    row
  end

  test "reported symptoms are confirmed, idempotent, normalized, and summarized" do
    frame = frame(["health:log"], "owner-client")

    params = %{
      symptom: "Headache",
      severity: 3,
      body_area: "head",
      observed_at: "2026-07-15T12:00:00+02:00",
      client_request_id: "symptom-1"
    }

    assert {:ok, first} = call_tool(Tools.HealthReportSymptom, params, frame)
    assert first["operation"] == "inserted"
    assert first["symptom"]["review_status"] == "confirmed"
    assert first["symptom"]["evidence_kind"] == "reported"
    assert first["symptom"]["source"] == "mcp:owner-client"
    assert first["symptom"]["recorded_by"] == "owner-client"
    assert first["symptom"]["local_date"] == "2026-07-15"
    assert first["symptom"]["symptom"] == "Headache"
    assert first["symptom"]["canonical_symptom"] == "headache"
    assert first["symptom"]["normalization_status"] == "accepted"
    assert first["symptom"]["normalization_method"] == "deterministic"
    assert first["symptom"]["client_request_id"] == "symptom-1"
    assert_public_symptom(first["symptom"])

    assert %{rows: [["owner-client", "symptom-1"]]} =
             Mcp.Repos.Health.query!(
               "SELECT connection_id, source_event_id FROM symptom_observations WHERE id = ?",
               [first["symptom"]["id"]]
             )

    assert {:ok, %{"symptoms" => [listed]}} =
             call_tool(Tools.HealthGetSymptoms, %{
               from: "2026-07-15",
               to: "2026-07-15"
             })

    assert listed["client_request_id"] == "symptom-1"
    assert_public_symptom(listed)

    assert {:ok, retried} =
             call_tool(Tools.HealthReportSymptom, %{params | severity: 9}, frame)

    assert retried["operation"] == "existing"
    assert retried["symptom"]["severity"] == 3.0
    assert_public_symptom(retried["symptom"])

    assert {:ok, summary} =
             call_tool(Tools.HealthGetSymptomSummary, %{date: "2026-07-15"})

    assert summary["confirmed_observation_count"] == 1
    assert summary["unconfirmed_count"] == 0
    assert summary["normalization_review_count"] == 0
    assert summary["unmapped_symptoms"] == []

    assert [headache] = summary["symptoms"]
    assert headache["canonical_key"] == "headache"
    assert headache["symptom"] == "headache"
    assert headache["severity_avg"] == 3.0
  end

  test "observed symptoms require confidence and stay out of aggregates until confirmed" do
    frame = frame(["health:log"], "agent-client")

    assert {:error, message} =
             call_tool(
               Tools.HealthObserveSymptom,
               %{symptom: "nausea", observed_at: "2026-07-15T09:00:00Z"},
               frame
             )

    assert message =~ "confidence is required"

    assert {:ok, observed} =
             call_tool(
               Tools.HealthObserveSymptom,
               %{
                 symptom: "Nausea",
                 confidence: 0.72,
                 observed_at: "2026-07-15T09:00:00Z",
                 client_request_id: "symptom-observed-1"
               },
               frame
             )

    assert observed["symptom"]["review_status"] == "unconfirmed"
    assert observed["symptom"]["canonical_symptom"] == "nausea"
    assert_public_symptom(observed["symptom"])
    id = observed["symptom"]["id"]

    summary = Mcp.Health.symptom_summary("2026-07-15")
    assert summary["symptoms"] == []
    assert summary["unconfirmed_count"] == 1

    assert {:ok, reviewed} =
             call_tool(Tools.HealthReviewSymptom, %{id: id, status: "confirmed"}, frame)

    assert reviewed["symptom"]["review_status"] == "confirmed"
    assert reviewed["symptom"]["reviewed_by"] == "agent-client"
    assert_public_symptom(reviewed["symptom"])

    assert {:ok, unchanged} =
             call_tool(Tools.HealthReviewSymptom, %{id: id, status: "confirmed"}, frame)

    assert unchanged["operation"] == "unchanged"
    assert_public_symptom(unchanged["symptom"])

    assert [%{"canonical_key" => "nausea"}] =
             Mcp.Health.symptom_summary("2026-07-15")["symptoms"]
  end

  test "reported and observed mood share dimensions but have distinct review semantics" do
    frame = frame(["mood:write"], "mood-client")

    assert {:ok, reported} =
             call_tool(
               Tools.MoodReport,
               %{
                 valence: 3,
                 arousal: 7,
                 stress: 8,
                 labels: ["Sad", " worried "],
                 observed_at: "2026-07-15T18:00:00+02:00",
                 client_request_id: "mood-1"
               },
               frame
             )

    assert reported["mood"]["review_status"] == "confirmed"
    assert reported["mood"]["labels"] == ["Sad", "worried"]
    assert reported["mood"]["canonical_labels"] == ["sadness", "anxiety"]

    assert Enum.all?(
             reported["mood"]["label_normalizations"],
             &(&1["status"] == "accepted" and &1["method"] == "deterministic")
           )

    assert {:error, message} =
             call_tool(Tools.MoodObserve, %{labels: ["anxious"]}, frame)

    assert message =~ "confidence is required"

    assert {:ok, observed} =
             call_tool(
               Tools.MoodObserve,
               %{
                 valence: 2,
                 energy: 2,
                 labels: ["sad"],
                 confidence: 0.8,
                 observed_at: "2026-07-15T19:00:00+02:00",
                 client_request_id: "mood-2"
               },
               frame
             )

    assert observed["mood"]["review_status"] == "unconfirmed"
    assert observed["mood"]["canonical_labels"] == ["sadness"]

    summary = Mcp.Mood.daily_summary("2026-07-15")
    assert summary["confirmed_entry_count"] == 1
    assert summary["unconfirmed_count"] == 1
    assert summary["normalization_review_count"] == 0
    assert summary["valence"] == %{"avg" => 3.0, "count" => 1, "max" => 3.0, "min" => 3.0}

    assert summary["labels"] == [
             %{"count" => 1, "label" => "anxiety"},
             %{"count" => 1, "label" => "sadness"}
           ]

    assert {:ok, _} =
             call_tool(
               Tools.MoodReview,
               %{id: observed["mood"]["id"], status: "confirmed"},
               frame
             )

    reviewed_summary = Mcp.Mood.daily_summary("2026-07-15")
    assert reviewed_summary["confirmed_entry_count"] == 2
    assert reviewed_summary["unconfirmed_count"] == 0
    assert reviewed_summary["valence"]["avg"] == 2.5

    assert reviewed_summary["labels"] == [
             %{"count" => 2, "label" => "sadness"},
             %{"count" => 1, "label" => "anxiety"}
           ]

    assert {:ok, %{"count" => 2, "moods" => moods}} =
             call_tool(Tools.MoodList, %{from: "2026-07-15", to: "2026-07-15"})

    assert Enum.all?(moods, &(&1["source"] == "mcp:mood-client"))
  end

  test "taxonomy-guided caller hints preserve raw wording and skip the LLM" do
    test_pid = self()

    stub_llm(fn _provider, _model, _messages, _opts ->
      send(test_pid, :unexpected_llm_call)
      {:error, "caller hint should have resolved locally"}
    end)

    assert {:ok, symptom_taxonomy} = call_tool(Tools.HealthGetSymptomTaxonomy, %{})
    assert "nausea" in symptom_taxonomy["canonical_values"]
    assert byte_size(symptom_taxonomy["revision"]) == 64
    refute Map.has_key?(symptom_taxonomy, "aliases")

    assert {:ok, mood_taxonomy} = call_tool(Tools.MoodGetTaxonomy, %{})
    assert "sadness" in mood_taxonomy["canonical_values"]
    assert mood_taxonomy["caller_hint_policy"]["may_create_canonical_values"] == false

    health_frame = frame(["health:log"], "hinting-agent")

    assert {:ok, observed} =
             call_tool(
               Tools.HealthObserveSymptom,
               %{
                 symptom: "Sick from the ferry",
                 canonical_symptom: "nausea",
                 confidence: 0.9,
                 observed_at: "2026-07-15T09:00:00Z",
                 client_request_id: "hint-symptom-1"
               },
               health_frame
             )

    assert observed["symptom"]["symptom"] == "Sick from the ferry"
    assert observed["symptom"]["canonical_symptom"] == "nausea"
    assert observed["symptom"]["normalization_method"] == "caller_hint"
    assert observed["symptom"]["review_status"] == "unconfirmed"

    mood_frame = frame(["mood:write"], "hinting-agent")

    assert {:ok, reported} =
             call_tool(
               Tools.MoodReport,
               %{
                 labels: ["The world feels heavy"],
                 canonical_labels: %{"The world feels heavy" => "sadness"},
                 observed_at: "2026-07-15T10:00:00Z",
                 client_request_id: "hint-mood-1"
               },
               mood_frame
             )

    assert reported["mood"]["labels"] == ["The world feels heavy"]
    assert reported["mood"]["canonical_labels"] == ["sadness"]
    assert [%{"method" => "caller_hint"}] = reported["mood"]["label_normalizations"]
    refute_received :unexpected_llm_call

    assert {:ok, repeated_symptom} =
             call_tool(
               Tools.HealthReportSymptom,
               %{
                 symptom: "Sick from the ferry",
                 client_request_id: "hint-symptom-2"
               },
               health_frame
             )

    assert repeated_symptom["symptom"]["normalization_method"] == "deterministic"

    assert {:ok, repeated_mood} =
             call_tool(
               Tools.MoodReport,
               %{
                 labels: ["The world feels heavy"],
                 client_request_id: "hint-mood-2"
               },
               mood_frame
             )

    assert [%{"method" => "deterministic"}] =
             repeated_mood["mood"]["label_normalizations"]

    refute_received :unexpected_llm_call
    assert %{rows: [[0]]} = Mcp.Repos.Llm.query!("SELECT COUNT(*) FROM llm_calls")
  end

  test "caller hints cannot create types or override established mappings" do
    test_pid = self()

    stub_llm(fn _provider, _model, _messages, _opts ->
      send(test_pid, :unexpected_llm_call)
      {:error, "invalid hints must fail before the LLM"}
    end)

    mood_frame = frame(["mood:write"], "hinting-agent")

    assert {:error, message} =
             call_tool(
               Tools.MoodReport,
               %{
                 labels: ["world-weary"],
                 canonical_labels: %{"world-weary" => "melancholy"}
               },
               mood_frame
             )

    assert message =~ "not in the current mood taxonomy"
    assert message =~ "mood.get_taxonomy"

    assert {:error, message} =
             call_tool(
               Tools.MoodReport,
               %{
                 labels: ["sad"],
                 canonical_labels: %{"sad" => "anxiety"}
               },
               mood_frame
             )

    assert message =~ "conflicts with the established mood mapping"

    assert {:error, message} =
             call_tool(
               Tools.HealthReportSymptom,
               %{symptom: "headache", canonical_symptom: "nausea"},
               frame(["health:log"], "hinting-agent")
             )

    assert message =~ "conflicts with the established symptom mapping"
    refute_received :unexpected_llm_call
  end

  test "mood requires a signal and validates rating and label ranges" do
    frame = frame(["mood:write"], "mood-client")

    assert {:error, message} = call_tool(Tools.MoodReport, %{notes: "context only"}, frame)
    assert message =~ "at least one mood dimension or label"

    assert {:error, message} = call_tool(Tools.MoodReport, %{valence: 10}, frame)
    assert message =~ "valence must be between 1 and 9"

    assert {:error, message} =
             call_tool(Tools.HealthReportSymptom, %{symptom: String.duplicate("x", 101)}, frame)

    assert message =~ "symptom must be at most 100 bytes"
  end

  test "unresolved symptom normalization uses the LLM harness without notes and is ledgered once" do
    test_pid = self()

    stub_llm(fn provider, model, messages, opts ->
      send(test_pid, {:llm_call, provider, model, messages, opts})

      llm_json(%{
        "mappings" => [
          %{
            "raw" => "Sick to my stomach",
            "canonical" => "nausea",
            "same_as" => "nausea",
            "confidence" => "high"
          }
        ]
      })
    end)

    frame = frame(["health:log"], "normalizer-client")

    assert {:ok, inserted} =
             call_tool(
               Tools.HealthReportSymptom,
               %{
                 symptom: "Sick to my stomach",
                 notes: "PRIVATE-NOTES-MARKER",
                 body_area: "PRIVATE-BODY-AREA-MARKER",
                 observed_at: "2026-07-15T12:00:00Z",
                 client_request_id: "llm-symptom-1"
               },
               frame
             )

    refute_received {:llm_call, _, _, _, _}
    assert inserted["symptom"]["normalization_status"] == "pending"
    inserted = finish_terminology(inserted, "symptom")
    assert_received {:llm_call, provider, route_model, messages, opts}
    assert provider == Mcp.Llm.Providers.OpenRouter
    assert route_model == "google/gemini-3.5-flash"
    assert opts[:context] == "health"
    assert opts[:task] == "symptom_normalize"
    assert opts[:connection_id] == "normalizer-client"
    assert opts[:response_format]["type"] == "json_schema"
    assert opts[:response_format]["json_schema"]["strict"]

    prompt = Jason.encode!(messages)
    assert prompt =~ "Sick to my stomach"
    refute prompt =~ "PRIVATE-NOTES-MARKER"
    refute prompt =~ "PRIVATE-BODY-AREA-MARKER"

    symptom = inserted["symptom"]
    assert symptom["symptom"] == "Sick to my stomach"
    assert symptom["canonical_symptom"] == "nausea"
    assert symptom["normalization_status"] == "accepted"
    assert symptom["normalization_method"] == "llm"
    assert symptom["normalization_model"] == "stub-model"
    assert symptom["normalization_version"] == 1

    assert %{rows: [["health", "symptom_normalize", "normalizer-client", "ok", prompt_sha]]} =
             Mcp.Repos.Llm.query!(
               "SELECT context, task, connection_id, status, prompt_sha FROM llm_calls"
             )

    assert is_binary(prompt_sha) and byte_size(prompt_sha) == 64

    assert {:ok, retried} =
             call_tool(
               Tools.HealthReportSymptom,
               %{
                 symptom: "Different label",
                 notes: "different notes",
                 client_request_id: "llm-symptom-1"
               },
               frame
             )

    assert retried["operation"] == "existing"
    refute_received {:llm_call, _, _, _, _}

    assert %{rows: [[1]]} =
             Mcp.Repos.Llm.query!(
               "SELECT COUNT(*) FROM llm_calls WHERE context = 'health' AND task = 'symptom_normalize'"
             )
  end

  test "medium mappings stay proposed until owner review, then become deterministic aliases" do
    test_pid = self()

    stub_llm(fn _provider, _model, messages, _opts ->
      send(test_pid, {:llm_call, messages})

      llm_json(%{
        "mappings" => [
          %{
            "raw" => "world-weary",
            "canonical" => "sadness",
            "same_as" => "sadness",
            "confidence" => "medium"
          }
        ]
      })
    end)

    frame = frame(["mood:write"], "mood-owner")

    assert {:ok, inserted} =
             call_tool(
               Tools.MoodReport,
               %{
                 labels: ["world-weary"],
                 observed_at: "2026-07-15T18:00:00Z",
                 client_request_id: "mood-proposal-1"
               },
               frame
             )

    refute_received {:llm_call, _}
    assert [%{"status" => "pending"}] = inserted["mood"]["label_normalizations"]
    inserted = finish_terminology(inserted, "mood")
    assert_received {:llm_call, _messages}
    assert inserted["mood"]["labels"] == ["world-weary"]
    assert inserted["mood"]["canonical_labels"] == []
    assert inserted["mood"]["normalization_review_count"] == 1

    assert [mapping] = inserted["mood"]["label_normalizations"]
    assert mapping["status"] == "proposed"
    assert mapping["suggestion"] == "sadness"
    assert mapping["confidence"] == "medium"
    assert mapping["model"] == "stub-model"

    assert {:ok, cached} =
             call_tool(
               Tools.MoodReport,
               %{
                 labels: ["world-weary"],
                 observed_at: "2026-07-15T18:30:00Z",
                 client_request_id: "mood-proposal-cached"
               },
               frame
             )

    assert [cached_mapping] = cached["mood"]["label_normalizations"]
    assert cached_mapping["status"] == "proposed"
    assert cached_mapping["attempted_at"] == mapping["attempted_at"]
    refute_received {:llm_call, _messages}

    assert %{rows: [[1]]} =
             Mcp.Repos.Llm.query!(
               "SELECT COUNT(*) FROM llm_calls WHERE context = 'mood' AND task = 'label_normalize'"
             )

    summary = Mcp.Mood.daily_summary("2026-07-15")
    assert summary["labels"] == []
    assert summary["normalization_review_count"] == 2

    assert {:ok, %{"count" => 2}} =
             call_tool(Tools.MoodList, %{needs_normalization: true})

    assert {:ok, reviewed} =
             call_tool(
               Tools.MoodReview,
               %{
                 id: inserted["mood"]["id"],
                 status: "confirmed",
                 canonical_labels: %{"world-weary" => "sadness"}
               },
               frame
             )

    assert reviewed["operation"] == "updated"
    assert reviewed["mood"]["canonical_labels"] == ["sadness"]
    assert reviewed["mood"]["normalization_review_count"] == 0

    assert [%{"method" => "owner", "status" => "accepted"}] =
             reviewed["mood"]["label_normalizations"]

    assert Mcp.Mood.daily_summary("2026-07-15")["labels"] == [
             %{"count" => 1, "label" => "sadness"}
           ]

    assert {:ok, aliased} =
             call_tool(
               Tools.MoodReport,
               %{
                 labels: ["world-weary"],
                 observed_at: "2026-07-15T19:00:00Z",
                 client_request_id: "mood-proposal-2"
               },
               frame
             )

    assert aliased["mood"]["canonical_labels"] == ["sadness"]
    assert [%{"method" => "deterministic"}] = aliased["mood"]["label_normalizations"]
    refute_received {:llm_call, _}
  end

  test "high-confidence unknown concepts are proposed rather than silently canonicalized" do
    test_pid = self()

    stub_llm(fn _provider, _model, _messages, _opts ->
      send(test_pid, :llm_called)

      llm_json(%{
        "mappings" => [
          %{
            "raw" => "pressure behind eyes",
            "canonical" => "eye pressure",
            "same_as" => nil,
            "confidence" => "high"
          }
        ]
      })
    end)

    frame = frame(["health:log"], "owner-client")
    assert {:ok, taxonomy_before} = call_tool(Tools.HealthGetSymptomTaxonomy, %{}, frame)
    refute "eye pressure" in taxonomy_before["canonical_values"]

    assert {:ok, inserted} =
             call_tool(
               Tools.HealthReportSymptom,
               %{
                 symptom: "pressure behind eyes",
                 observed_at: "2026-07-15T10:00:00Z",
                 client_request_id: "unknown-symptom-1"
               },
               frame
             )

    inserted = finish_terminology(inserted, "symptom")
    assert_received :llm_called
    symptom = inserted["symptom"]
    assert symptom["normalization_status"] == "proposed"
    assert symptom["normalization_suggestion"] == "eye pressure"
    refute Map.has_key?(symptom, "canonical_symptom")

    summary = Mcp.Health.symptom_summary("2026-07-15")
    assert summary["symptoms"] == []
    assert summary["normalization_review_count"] == 1

    assert [%{"normalization_status" => "proposed", "symptom" => "pressure behind eyes"}] =
             summary["unmapped_symptoms"]

    assert {:ok, reviewed} =
             call_tool(
               Tools.HealthReviewSymptom,
               %{
                 id: symptom["id"],
                 status: "confirmed",
                 canonical_symptom: "eye pressure"
               },
               frame
             )

    assert reviewed["symptom"]["canonical_symptom"] == "eye pressure"
    assert reviewed["symptom"]["normalization_method"] == "owner"
    assert reviewed["symptom"]["normalization_status"] == "accepted"

    assert {:ok, taxonomy_after} = call_tool(Tools.HealthGetSymptomTaxonomy, %{}, frame)
    assert "eye pressure" in taxonomy_after["canonical_values"]
    refute taxonomy_after["revision"] == taxonomy_before["revision"]

    assert {:ok, hinted} =
             call_tool(
               Tools.HealthReportSymptom,
               %{
                 symptom: "ocular pressure",
                 canonical_symptom: "eye pressure",
                 client_request_id: "dynamic-taxonomy-hint"
               },
               frame
             )

    assert hinted["symptom"]["canonical_symptom"] == "eye pressure"
    assert hinted["symptom"]["normalization_method"] == "caller_hint"
    refute_received :llm_called
  end

  test "cached decisions are re-evaluated when the canonical taxonomy changes" do
    test_pid = self()

    stub_llm(fn _provider, _model, messages, _opts ->
      %{"raw_labels" => [raw]} =
        messages |> List.last() |> Map.fetch!(:content) |> Jason.decode!()

      send(test_pid, {:llm_call, raw})

      mapping =
        case raw do
          "hazy feeling" ->
            %{
              "raw" => raw,
              "canonical" => "unclear",
              "same_as" => nil,
              "confidence" => "low"
            }

          "new affect" ->
            %{
              "raw" => raw,
              "canonical" => "bittersweetness",
              "same_as" => nil,
              "confidence" => "high"
            }
        end

      llm_json(%{"mappings" => [mapping]})
    end)

    mood_frame = frame(["mood:write"], "mood-owner")

    assert {:ok, hazy} =
             call_tool(
               Tools.MoodReport,
               %{labels: ["hazy feeling"], client_request_id: "revision-cache-1"},
               mood_frame
             )

    finish_terminology(hazy, "mood")
    assert_received {:llm_call, "hazy feeling"}

    assert {:ok, novel} =
             call_tool(
               Tools.MoodReport,
               %{labels: ["new affect"], client_request_id: "revision-novel"},
               mood_frame
             )

    finish_terminology(novel, "mood")
    assert_received {:llm_call, "new affect"}

    assert {:ok, _} =
             call_tool(
               Tools.MoodReview,
               %{
                 id: novel["mood"]["id"],
                 status: "confirmed",
                 canonical_labels: %{"new affect" => "bittersweetness"}
               },
               mood_frame
             )

    assert {:ok, hazy} =
             call_tool(
               Tools.MoodReport,
               %{labels: ["hazy feeling"], client_request_id: "revision-cache-2"},
               mood_frame
             )

    finish_terminology(hazy, "mood")
    assert_received {:llm_call, "hazy feeling"}

    assert %{rows: [[3]]} =
             Mcp.Repos.Llm.query!(
               "SELECT COUNT(*) FROM llm_calls WHERE context = 'mood' AND task = 'label_normalize'"
             )
  end

  test "an LLM gateway error leaves the raw mood label unmapped without blocking the write" do
    test_pid = self()

    stub_llm(fn _provider, _model, _messages, _opts ->
      send(test_pid, :llm_error_call)
      {:error, "provider down"}
    end)

    mood_frame = frame(["mood:write"], "mood-client")

    assert {:ok, inserted} =
             call_tool(
               Tools.MoodReport,
               %{
                 labels: ["ambivalent-ish"],
                 observed_at: "2026-07-15T20:00:00Z",
                 client_request_id: "mood-llm-error"
               },
               mood_frame
             )

    inserted = finish_terminology(inserted, "mood")
    assert_received :llm_error_call
    assert inserted["operation"] == "inserted"
    assert inserted["mood"]["labels"] == ["ambivalent-ish"]
    assert inserted["mood"]["canonical_labels"] == []
    assert inserted["mood"]["normalization_review_count"] == 1

    assert [mapping] = inserted["mood"]["label_normalizations"]
    assert mapping["method"] == "llm"
    assert mapping["status"] == "unmapped"
    assert mapping["reason"] == "gateway_error"
    assert mapping["retry_after"] > mapping["attempted_at"]

    assert {:ok, cached} =
             call_tool(
               Tools.MoodReport,
               %{
                 labels: ["ambivalent-ish"],
                 observed_at: "2026-07-15T20:05:00Z",
                 client_request_id: "mood-llm-error-cached"
               },
               mood_frame
             )

    assert [cached_mapping] = cached["mood"]["label_normalizations"]
    assert cached_mapping["attempted_at"] == mapping["attempted_at"]
    refute_received :llm_error_call

    assert %{rows: [[1]]} =
             Mcp.Repos.Llm.query!(
               "SELECT COUNT(*) FROM llm_calls WHERE context = 'mood' AND task = 'label_normalize'"
             )

    Mcp.Repos.Mood.query!(
      "UPDATE mood_normalization_terms SET retry_after = 0 WHERE raw_key = ?",
      ["ambivalent ish"]
    )

    stub_llm(fn _provider, _model, _messages, _opts ->
      send(test_pid, :llm_retry_call)

      llm_json(%{
        "mappings" => [
          %{
            "raw" => "ambivalent-ish",
            "canonical" => "sadness",
            "same_as" => "sadness",
            "confidence" => "high"
          }
        ]
      })
    end)

    assert {:ok, retried} =
             call_tool(
               Tools.MoodReport,
               %{
                 labels: ["ambivalent-ish"],
                 observed_at: "2026-07-15T20:10:00Z",
                 client_request_id: "mood-llm-error-retried"
               },
               mood_frame
             )

    retried = finish_terminology(retried, "mood")
    assert_received :llm_retry_call
    assert retried["mood"]["canonical_labels"] == ["sadness"]

    assert [%{"method" => "llm", "status" => "accepted"}] =
             retried["mood"]["label_normalizations"]

    assert %{rows: [[2]]} =
             Mcp.Repos.Llm.query!(
               "SELECT COUNT(*) FROM llm_calls WHERE context = 'mood' AND task = 'label_normalize'"
             )
  end

  test "an unconfigured result is retried once the LLM harness becomes available" do
    mood_frame = frame(["mood:write"], "mood-client")

    assert {:ok, unconfigured} =
             call_tool(
               Tools.MoodReport,
               %{
                 labels: ["quietly centered"],
                 observed_at: "2026-07-15T19:00:00Z",
                 client_request_id: "mood-unconfigured"
               },
               mood_frame
             )

    assert [mapping] = unconfigured["mood"]["label_normalizations"]
    assert mapping["method"] == "none"
    assert mapping["reason"] == "unconfigured"
    assert %{rows: [[0]]} = Mcp.Repos.Llm.query!("SELECT COUNT(*) FROM llm_calls")

    test_pid = self()

    stub_llm(fn _provider, _model, _messages, _opts ->
      send(test_pid, :llm_became_available)

      llm_json(%{
        "mappings" => [
          %{
            "raw" => "quietly centered",
            "canonical" => "calm",
            "same_as" => "calm",
            "confidence" => "high"
          }
        ]
      })
    end)

    assert {:ok, normalized} =
             call_tool(
               Tools.MoodReport,
               %{
                 labels: ["quietly centered"],
                 observed_at: "2026-07-15T19:05:00Z",
                 client_request_id: "mood-configured"
               },
               mood_frame
             )

    normalized = finish_terminology(normalized, "mood")
    assert_received :llm_became_available
    assert normalized["mood"]["canonical_labels"] == ["calm"]

    assert [%{"method" => "llm", "status" => "accepted"}] =
             normalized["mood"]["label_normalizations"]
  end

  test "a low-confidence LLM suggestion remains unmapped" do
    test_pid = self()

    stub_llm(fn _provider, _model, _messages, _opts ->
      send(test_pid, :llm_low_call)

      llm_json(%{
        "mappings" => [
          %{
            "raw" => "ambivalent-ish",
            "canonical" => "ambivalence",
            "same_as" => nil,
            "confidence" => "low"
          }
        ]
      })
    end)

    assert {:ok, inserted} =
             call_tool(
               Tools.MoodReport,
               %{
                 labels: ["ambivalent-ish"],
                 observed_at: "2026-07-15T20:00:00Z",
                 client_request_id: "mood-llm-low"
               },
               frame(["mood:write"], "mood-client")
             )

    inserted = finish_terminology(inserted, "mood")
    assert_received :llm_low_call
    assert [mapping] = inserted["mood"]["label_normalizations"]
    assert mapping["status"] == "unmapped"
    assert mapping["method"] == "llm"
    assert mapping["confidence"] == "low"
    assert mapping["model"] == "stub-model"
    assert mapping["suggestion"] == nil

    assert {:ok, cached} =
             call_tool(
               Tools.MoodReport,
               %{
                 labels: ["ambivalent-ish"],
                 observed_at: "2026-07-15T20:05:00Z",
                 client_request_id: "mood-llm-low-cached"
               },
               frame(["mood:write"], "mood-client")
             )

    assert [cached_mapping] = cached["mood"]["label_normalizations"]
    assert cached_mapping["reason"] == "low_confidence"
    assert cached_mapping["attempted_at"] == mapping["attempted_at"]
    refute_received :llm_low_call

    assert %{rows: [[1]]} =
             Mcp.Repos.Llm.query!(
               "SELECT COUNT(*) FROM llm_calls WHERE context = 'mood' AND task = 'label_normalize'"
             )
  end

  test "sweep recovers missed jobs, deduplicates deliveries, and keeps owner review during enrichment" do
    owner = frame(["mood:write"], "mood-owner")
    test_pid = self()

    stub_llm(fn _, _, _, _ ->
      send(test_pid, :unexpected_foreground_call)
      {:error, "unexpected"}
    end)

    params = %{
      labels: ["sad", "new wording", "other wording"],
      confidence: 0.8,
      client_request_id: "pending-mixed"
    }

    assert {:ok, first} = call_tool(Tools.MoodObserve, params, owner)
    assert {:ok, retry} = call_tool(Tools.MoodObserve, params, owner)
    assert retry["operation"] == "existing"
    assert first["mood"]["id"] == retry["mood"]["id"]
    assert first["mood"]["canonical_labels"] == ["sadness"]
    assert first["mood"]["review_status"] == "unconfirmed"
    refute_received :unexpected_foreground_call

    id = first["mood"]["id"]
    Mcp.Repos.Oban.query!("DELETE FROM oban_jobs WHERE queue = 'terminology'")
    assert :ok = EnrichmentWorker.perform(%Oban.Job{args: %{}})
    assert :ok = EnrichmentWorker.perform(%Oban.Job{args: %{}})
    assert [job] = all_enqueued(worker: EnrichmentWorker)
    assert job.args == %{"kind" => "mood", "id" => id}

    stub_llm(fn _, _, messages, _ ->
      assert Jason.decode!(List.last(messages).content)["raw_labels"] == [
               "new wording",
               "other wording"
             ]

      assert {:ok, _} =
               call_tool(
                 Tools.MoodReview,
                 %{id: id, status: "confirmed", canonical_labels: %{"new wording" => "anxiety"}},
                 owner
               )

      llm_json(%{
        "mappings" =>
          Enum.map(["new wording", "other wording"], fn raw ->
            %{"raw" => raw, "canonical" => "calm", "same_as" => "calm", "confidence" => "high"}
          end)
      })
    end)

    assert :ok = EnrichmentWorker.perform(job)
    assert :ok = EnrichmentWorker.perform(job)
    assert [mood] = Mcp.Mood.list()
    assert mood["review_status"] == "confirmed"
    assert mood["canonical_labels"] == ["sadness", "anxiety", "calm"]

    assert Enum.map(mood["label_normalizations"], & &1["method"]) == [
             "deterministic",
             "owner",
             "llm"
           ]

    assert %{rows: [[1]]} = Mcp.Repos.Llm.query!("SELECT COUNT(*) FROM llm_calls")
  end

  test "reject pauses only outstanding terminology and reconfirm enqueues it again" do
    test_pid = self()

    stub_llm(fn _, _, messages, _ ->
      %{"kind" => kind, "raw_labels" => [raw]} = Jason.decode!(List.last(messages).content)
      send(test_pid, {:normalized, kind})
      canonical = if kind == "mood", do: "calm", else: "nausea"

      llm_json(%{
        "mappings" => [
          %{
            "raw" => raw,
            "canonical" => canonical,
            "same_as" => canonical,
            "confidence" => "high"
          }
        ]
      })
    end)

    owner = frame(["health:read", "health:log", "mood:read", "mood:write"], "owner")

    assert {:ok, %{"mood" => %{"id" => mid}}} =
             call_tool(Tools.MoodReport, %{labels: ["sad", "new mood wording"]}, owner)

    assert {:ok, %{"symptom" => %{"id" => sid}}} =
             call_tool(Tools.HealthReportSymptom, %{symptom: "new symptom wording"}, owner)

    assert {:ok, %{"mood" => rejected}} =
             call_tool(Tools.MoodReview, %{id: mid, status: "rejected"}, owner)

    assert Enum.map(rejected["label_normalizations"], & &1["status"]) == ["accepted", "paused"]

    assert {:ok, %{"symptom" => %{"normalization_status" => "paused"}}} =
             call_tool(Tools.HealthReviewSymptom, %{id: sid, status: "rejected"}, owner)

    assert {:ok, %{"symptoms" => [%{"id" => ^sid}]}} =
             call_tool(Tools.HealthGetSymptoms, %{normalization_status: "paused"}, owner)

    assert {:ok, %{"symptoms" => []}} =
             call_tool(Tools.HealthGetSymptoms, %{normalization_status: "pending"}, owner)

    for job <- all_enqueued(worker: EnrichmentWorker),
        do: assert(:ok == EnrichmentWorker.perform(job))

    refute_received {:normalized, _}
    Mcp.Repos.Oban.query!("DELETE FROM oban_jobs WHERE queue = 'terminology'")
    assert :ok == EnrichmentWorker.perform(%Oban.Job{args: %{}})
    assert [] == all_enqueued(worker: EnrichmentWorker)

    assert {:ok, mood} = call_tool(Tools.MoodReview, %{id: mid, status: "confirmed"}, owner)

    assert Enum.map(mood["mood"]["label_normalizations"], & &1["status"]) == [
             "accepted",
             "pending"
           ]

    assert {:ok, symptom} =
             call_tool(Tools.HealthReviewSymptom, %{id: sid, status: "confirmed"}, owner)

    assert symptom["symptom"]["normalization_status"] == "pending"
    assert finish_terminology(mood, "mood")["mood"]["canonical_labels"] == ["sadness", "calm"]
    assert finish_terminology(symptom, "symptom")["symptom"]["canonical_symptom"] == "nausea"
    assert_received {:normalized, "mood"}
    assert_received {:normalized, "symptom"}
  end

  test "queue outage preserves the symptom receipt and recovery respects changed taxonomy" do
    owner = frame(["health:log"], "symptom-owner")
    test_pid = self()

    stub_llm(fn _, _, _, _ ->
      send(test_pid, :unexpected_foreground_call)
      {:error, "unexpected"}
    end)

    Mcp.Repos.Oban.query!("""
    CREATE TEMP TRIGGER fail_terminology_enqueue BEFORE INSERT ON oban_jobs
    WHEN NEW.queue = 'terminology' BEGIN SELECT RAISE(ABORT, 'unavailable'); END
    """)

    assert {:ok, receipt} =
             call_tool(Tools.HealthReportSymptom, %{symptom: "unfamiliar sensation"}, owner)

    assert receipt["symptom"]["normalization_status"] == "pending"
    assert is_binary(receipt["client_request_id"])
    refute_received :unexpected_foreground_call
    assert [] == all_enqueued(worker: EnrichmentWorker)

    Mcp.Repos.Oban.query!("DROP TRIGGER fail_terminology_enqueue")
    assert :ok = EnrichmentWorker.perform(%Oban.Job{args: %{}})
    assert [job] = all_enqueued(worker: EnrichmentWorker)

    assert {:ok, other} = call_tool(Tools.HealthReportSymptom, %{symptom: "headache"}, owner)

    stub_llm(fn _, _, _, _ ->
      assert {:ok, _} =
               call_tool(
                 Tools.HealthReviewSymptom,
                 %{
                   id: other["symptom"]["id"],
                   status: "confirmed",
                   canonical_symptom: "new type"
                 },
                 owner
               )

      llm_json(%{
        "mappings" => [
          %{
            "raw" => "unfamiliar sensation",
            "canonical" => "nausea",
            "same_as" => "nausea",
            "confidence" => "high"
          }
        ]
      })
    end)

    assert {:snooze, 1} = EnrichmentWorker.perform(job)

    assert [%{"normalization_status" => "pending"}] =
             Mcp.Health.Symptoms.list(%{"symptom" => "unfamiliar sensation"})

    assert :ok = EnrichmentWorker.perform(job)

    assert [%{"normalization_status" => "accepted", "canonical_symptom" => "nausea"}] =
             Mcp.Health.Symptoms.list(%{"symptom" => "unfamiliar sensation"})
  end
end
