defmodule Mcp.Observation.Normalize do
  @moduledoc """
  Advisory normalization for short mood and symptom labels through `Mcp.Llm`.

  Raw wording is never replaced. Exact canonical values, deterministic aliases,
  catalog-validated caller hints, and current cached decisions resolve locally.
  The LLM receives only genuinely unresolved short labels plus the canonical
  catalog, through the gateway's strict JSON-schema path. A model mapping is
  accepted automatically only when confidence is high and `same_as` exactly
  names an existing canonical type. Everything else is proposed or unmapped;
  gateway failure never blocks the underlying observation write.
  """

  alias Mcp.Observation
  alias Mcp.Observation.Terms

  @version 1
  @default_retry_seconds 3_600

  @symptom_types ~w(
    abdominal_pain back_pain bloating brain_fog chills constipation cough diarrhea
    dizziness fatigue fever headache insomnia itching joint_pain muscle_soreness
    nasal_congestion nausea palpitations rash restless_sleep runny_nose shortness_of_breath
    sleepiness sore_throat
  )
                 |> Enum.map(&String.replace(&1, "_", " "))

  @mood_types ~w(
    anger anxiety boredom calm confidence contentment excitement fear frustration gratitude
    grief guilt hope irritability joy loneliness numbness overwhelm sadness shame tenderness
  )

  @symptom_aliases %{
    "backache" => "back pain",
    "bloated" => "bloating",
    "brainfog" => "brain fog",
    "cannot sleep" => "insomnia",
    "constipated" => "constipation",
    "drowsy" => "sleepiness",
    "exhaustion" => "fatigue",
    "head ache" => "headache",
    "head pain" => "headache",
    "heart racing" => "palpitations",
    "itchy" => "itching",
    "muscle ache" => "muscle soreness",
    "muscle aches" => "muscle soreness",
    "queasy" => "nausea",
    "stomach ache" => "abdominal pain",
    "stuffy nose" => "nasal congestion",
    "throat pain" => "sore throat",
    "tiredness" => "fatigue",
    "trouble sleeping" => "insomnia"
  }

  @mood_aliases %{
    "afraid" => "fear",
    "angry" => "anger",
    "anxious" => "anxiety",
    "ashamed" => "shame",
    "blue" => "sadness",
    "bored" => "boredom",
    "confident" => "confidence",
    "content" => "contentment",
    "down" => "sadness",
    "excited" => "excitement",
    "grateful" => "gratitude",
    "grieving" => "grief",
    "guilty" => "guilt",
    "happy" => "joy",
    "hopeful" => "hope",
    "irritable" => "irritability",
    "joyful" => "joy",
    "lonely" => "loneliness",
    "mad" => "anger",
    "nervous" => "anxiety",
    "numb" => "numbness",
    "overwhelmed" => "overwhelm",
    "peaceful" => "calm",
    "relaxed" => "calm",
    "sad" => "sadness",
    "scared" => "fear",
    "thankful" => "gratitude",
    "worried" => "anxiety",
    "worry" => "anxiety"
  }

  @json_schema %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => ["mappings"],
    "properties" => %{
      "mappings" => %{
        "type" => "array",
        "items" => %{
          "type" => "object",
          "additionalProperties" => false,
          "required" => ["raw", "canonical", "same_as", "confidence"],
          "properties" => %{
            "raw" => %{"type" => "string"},
            "canonical" => %{"type" => ["string", "null"]},
            "same_as" => %{"type" => ["string", "null"]},
            "confidence" => %{"type" => "string", "enum" => ["low", "medium", "high"]}
          }
        }
      }
    }
  }

  @system_prompt """
  You normalize SHORT user-provided labels for longitudinal personal analytics. You receive either mood labels or symptom labels and an existing canonical catalog.

  Return exactly one mapping for every raw label:
  - raw: copy the input label exactly.
  - canonical: a concise, lower-case canonical suggestion, or null when unclear.
  - same_as: copy one existing canonical type VERBATIM when the raw label is semantically the same; otherwise null. Never invent a same_as value.
  - confidence: low, medium, or high. Use high only when the equivalence is clear.

  Preserve meaningful distinctions. For mood, do not collapse sadness, anxiety, anger, calm, and contentment into broad positive/negative buckets. For symptoms, normalize the experienced phenomenon and NEVER infer a diagnosis or disease. Do not add facts, severity, body area, causes, or context that were not present in the short label.
  """

  def version, do: @version

  def builtins("symptom"), do: @symptom_types
  def builtins("mood"), do: @mood_types

  def canonical(value) when is_binary(value), do: canonicalize(value)

  def catalog_values(kind, dynamic_catalog) when kind in ["symptom", "mood"] do
    (builtins(kind) ++ List.wrap(dynamic_catalog))
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&canonicalize/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.sort()
  end

  def catalog_revision(values) when is_list(values) do
    values
    |> Enum.filter(&is_binary/1)
    |> Enum.map(&canonicalize/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.join("\0")
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  def taxonomy(kind, dynamic_catalog) when kind in ["symptom", "mood"] do
    values = catalog_values(kind, dynamic_catalog)

    %{
      "kind" => kind,
      "revision" => catalog_revision(values),
      "normalizer_version" => @version,
      "canonical_values" => values,
      "caller_hint_policy" => %{
        "must_match_current_catalog" => true,
        "may_create_canonical_values" => false
      }
    }
  end

  def normalize(kind, raw_values, dynamic_catalog, dynamic_aliases, opts \\ [])
      when kind in ["symptom", "mood"] and is_list(raw_values) do
    catalog = catalog_values(kind, dynamic_catalog)
    revision = catalog_revision(catalog)
    aliases = Map.merge(base_aliases(kind), normalize_aliases(dynamic_aliases))
    catalog_by_key = Map.new(catalog, &{Observation.normalize_key(&1), &1})
    cache = opts[:cache] || %{}
    now = opts[:now] || System.system_time(:second)
    configured = configured?()

    with {:ok, hints} <- canonical_hints(kind, raw_values, opts[:canonical_hints], catalog),
         :ok <- validate_hint_conflicts(kind, hints, aliases, catalog_by_key) do
      {resolved, unresolved} =
        Enum.reduce(raw_values, {%{}, []}, fn raw, {done, pending} ->
          key = Observation.normalize_key(raw)
          deterministic = aliases[key] || catalog_by_key[key]

          cond do
            is_binary(deterministic) ->
              entry = accepted(raw, deterministic, "deterministic", revision)
              {Map.put(done, key, entry), pending}

            is_binary(hints[key]) ->
              entry = accepted(raw, hints[key], "caller_hint", revision)
              {Map.put(done, key, entry), pending}

            reusable_cache?(cache[key], revision, now, configured) ->
              entry = Terms.entry_from_row(cache[key], raw)
              {Map.put(done, key, entry), pending}

            true ->
              {done, [raw | pending]}
          end
        end)

      llm_entries =
        cond do
          unresolved == [] ->
            []

          not configured ->
            Enum.map(unresolved, &fallback(&1, revision))

          opts[:defer_llm] ->
            Enum.map(
              unresolved,
              &entry(&1, "pending", method: "none", catalog_revision: revision)
            )

          true ->
            request(kind, Enum.reverse(unresolved), catalog, revision, now, opts)
        end

      by_key = Map.merge(resolved, Map.new(llm_entries, &{&1["raw_key"], &1}))

      {:ok,
       Enum.map(raw_values, fn raw ->
         Map.get(by_key, Observation.normalize_key(raw), fallback(raw, revision))
       end)}
    end
  end

  # Pending work stays recoverable in the owning store while evidence is rejected.
  def visible_status("pending", "rejected"), do: "paused"
  def visible_status(status, _review_status), do: status

  def owner(raw, canonical, revision \\ nil) do
    accepted(raw, canonicalize(canonical), "owner", revision)
  end

  def fallback(raw, revision \\ nil) do
    unmapped(raw, method: "none", reason: "unconfigured", catalog_revision: revision)
  end

  def canonical_values(entries) do
    entries
    |> Enum.filter(&(&1["status"] == "accepted" and is_binary(&1["canonical"])))
    |> Enum.map(& &1["canonical"])
    |> Enum.uniq()
  end

  def review_count(entries), do: Enum.count(entries, &(&1["status"] != "accepted"))

  defp canonical_hints(_kind, _raw_values, nil, _catalog), do: {:ok, %{}}

  defp canonical_hints(kind, raw_values, hints, catalog) when is_map(hints) do
    raw_by_key = Map.new(raw_values, &{Observation.normalize_key(&1), &1})

    Enum.reduce_while(hints, {:ok, %{}}, fn {raw, value}, {:ok, acc} ->
      raw_key = Observation.normalize_key(to_string(raw))

      cond do
        not Map.has_key?(raw_by_key, raw_key) ->
          {:halt, {:error, "canonical hint contains unknown raw label: #{raw}"}}

        not is_binary(value) or String.trim(value) == "" ->
          {:halt, {:error, "canonical hint for #{raw} must be a non-blank string"}}

        byte_size(String.trim(value)) > 100 ->
          {:halt, {:error, "canonical hint for #{raw} must be at most 100 bytes"}}

        canonicalize(value) not in catalog ->
          {:halt,
           {:error,
            "canonical hint #{inspect(value)} is not in the current #{kind} taxonomy; call #{taxonomy_tool(kind)}"}}

        Map.has_key?(acc, raw_key) ->
          {:halt, {:error, "canonical hint contains the same raw label more than once"}}

        true ->
          {:cont, {:ok, Map.put(acc, raw_key, canonicalize(value))}}
      end
    end)
  end

  defp canonical_hints(kind, _raw_values, _hints, _catalog) do
    {:error,
     "canonical hints for #{kind} must be an object mapping raw labels to canonical values"}
  end

  defp validate_hint_conflicts(kind, hints, aliases, catalog_by_key) do
    case Enum.find(hints, fn {raw_key, hinted} ->
           deterministic = aliases[raw_key] || catalog_by_key[raw_key]
           is_binary(deterministic) and deterministic != hinted
         end) do
      nil ->
        :ok

      {raw_key, hinted} ->
        deterministic = aliases[raw_key] || catalog_by_key[raw_key]

        {:error,
         "canonical hint #{inspect(hinted)} conflicts with the established #{kind} mapping #{inspect(raw_key)} -> #{inspect(deterministic)}"}
    end
  end

  defp reusable_cache?(nil, _revision, _now, _configured), do: false

  defp reusable_cache?(row, revision, now, configured) do
    current? =
      (row["normalizer_version"] || row["version"]) == @version and
        row["catalog_revision"] == revision

    current? and
      case {row["status"], row["reason"]} do
        {"accepted", _} ->
          true

        {"proposed", _} ->
          true

        {"unmapped", "low_confidence"} ->
          true

        {"unmapped", "unconfigured"} ->
          not configured

        {"unmapped", reason} when reason in ["gateway_error", "invalid_response"] ->
          is_integer(row["retry_after"]) and row["retry_after"] > now

        _ ->
          false
      end
  end

  defp request(kind, raw_values, catalog, revision, now, opts) do
    llm_opts = [
      context: context(kind),
      task: task(kind),
      connection_id: opts[:connection_id],
      temperature: 0,
      effort: "low",
      response_format: %{
        "type" => "json_schema",
        "json_schema" => %{
          "name" => "ObservationNormalize",
          "strict" => true,
          "schema" => @json_schema
        }
      }
    ]

    user =
      Jason.encode!(%{"kind" => kind, "raw_labels" => raw_values, "canonical_types" => catalog})

    case Mcp.Llm.complete(
           [%{role: "system", content: @system_prompt}, %{role: "user", content: user}],
           llm_opts
         ) do
      {:ok, %{text: content} = response} when is_binary(content) ->
        parse(content, raw_values, catalog, response[:model], revision, now)

      {:ok, response} ->
        invalid_entries(raw_values, response[:model], revision, now)

      {:error, _reason} ->
        gateway_error_entries(raw_values, revision, now)
    end
  rescue
    _ -> gateway_error_entries(raw_values, revision, now)
  catch
    _, _ -> gateway_error_entries(raw_values, revision, now)
  end

  defp parse(content, raw_values, catalog, model, revision, now) do
    expected = Map.new(raw_values, &{Observation.normalize_key(&1), &1})

    returned =
      case Jason.decode(content) do
        {:ok, %{"mappings" => mappings}} when is_list(mappings) ->
          Enum.reduce(mappings, %{}, fn mapping, acc ->
            with %{
                   "raw" => raw,
                   "canonical" => canonical,
                   "same_as" => same_as,
                   "confidence" => confidence
                 } <- mapping,
                 true <- is_binary(raw),
                 key <- Observation.normalize_key(raw),
                 true <- Map.has_key?(expected, key),
                 true <- confidence in ["low", "medium", "high"] do
              Map.put_new(acc, key, {canonical, same_as, confidence})
            else
              _ -> acc
            end
          end)

        _ ->
          %{}
      end

    Enum.map(raw_values, fn raw ->
      case returned[Observation.normalize_key(raw)] do
        {canonical, same_as, confidence} ->
          parsed_entry(raw, canonical, same_as, confidence, catalog, model, revision, now)

        nil ->
          invalid_entry(raw, model, revision, now)
      end
    end)
  end

  defp parsed_entry(raw, canonical, same_as, confidence, catalog, model, revision, now) do
    cond do
      confidence == "high" and is_binary(same_as) and same_as in catalog ->
        accepted(raw, same_as, "llm", revision,
          confidence: "high",
          model: model,
          attempted_at: now
        )

      confidence in ["high", "medium"] ->
        suggestion = valid_suggestion(same_as, canonical, catalog)

        if suggestion do
          proposed(raw, suggestion, confidence, model, revision, now)
        else
          unmapped(raw,
            method: "llm",
            confidence: confidence,
            model: model,
            reason: "invalid_response",
            catalog_revision: revision,
            attempted_at: now,
            retry_after: now + retry_seconds()
          )
        end

      true ->
        unmapped(raw,
          method: "llm",
          confidence: confidence,
          model: model,
          reason: "low_confidence",
          catalog_revision: revision,
          attempted_at: now
        )
    end
  end

  defp valid_suggestion(same_as, canonical, catalog) do
    cond do
      is_binary(same_as) and same_as in catalog -> same_as
      is_binary(canonical) -> bounded_canonical(canonical)
      true -> nil
    end
  end

  defp bounded_canonical(value) do
    case canonicalize(value) do
      "" -> nil
      value when byte_size(value) <= 100 -> value
      _ -> nil
    end
  end

  defp accepted(raw, canonical, method, revision, opts \\ []) do
    entry(raw, "accepted",
      canonical: canonicalize(canonical),
      method: method,
      confidence: opts[:confidence],
      model: opts[:model],
      catalog_revision: revision,
      attempted_at: opts[:attempted_at]
    )
  end

  defp proposed(raw, suggestion, confidence, model, revision, now) do
    entry(raw, "proposed",
      suggestion: canonicalize(suggestion),
      method: "llm",
      confidence: confidence,
      model: model,
      catalog_revision: revision,
      attempted_at: now
    )
  end

  defp unmapped(raw, opts) do
    entry(raw, "unmapped", opts)
  end

  defp entry(raw, status, opts) do
    %{
      "raw" => raw,
      "raw_key" => Observation.normalize_key(raw),
      "status" => status,
      "canonical" => opts[:canonical],
      "suggestion" => opts[:suggestion],
      "method" => opts[:method],
      "confidence" => opts[:confidence],
      "model" => opts[:model],
      "reason" => opts[:reason],
      "version" => @version,
      "catalog_revision" => opts[:catalog_revision],
      "attempted_at" => opts[:attempted_at],
      "retry_after" => opts[:retry_after]
    }
  end

  defp invalid_entries(raw_values, model, revision, now) do
    Enum.map(raw_values, &invalid_entry(&1, model, revision, now))
  end

  defp invalid_entry(raw, model, revision, now) do
    unmapped(raw,
      method: "llm",
      model: model,
      reason: "invalid_response",
      catalog_revision: revision,
      attempted_at: now,
      retry_after: now + retry_seconds()
    )
  end

  defp gateway_error_entries(raw_values, revision, now) do
    Enum.map(raw_values, fn raw ->
      unmapped(raw,
        method: "llm",
        reason: "gateway_error",
        catalog_revision: revision,
        attempted_at: now,
        retry_after: now + retry_seconds()
      )
    end)
  end

  defp normalize_aliases(aliases) when is_map(aliases) do
    Map.new(aliases, fn {raw, canonical} ->
      {Observation.normalize_key(to_string(raw)), canonicalize(to_string(canonical))}
    end)
  end

  defp normalize_aliases(_), do: %{}

  defp base_aliases("symptom"), do: @symptom_aliases
  defp base_aliases("mood"), do: @mood_aliases

  defp canonicalize(value) do
    value
    |> String.trim()
    |> Observation.normalize_key()
  end

  defp context("symptom"), do: "health"
  defp context("mood"), do: "mood"
  defp task("symptom"), do: "symptom_normalize"
  defp task("mood"), do: "label_normalize"
  defp taxonomy_tool("symptom"), do: "health.get_symptom_taxonomy"
  defp taxonomy_tool("mood"), do: "mood.get_taxonomy"

  defp configured? do
    Application.get_env(:mcp, :llm_request) != nil or
      Application.get_env(:mcp, :openrouter_api_key) not in [nil, ""]
  end

  defp retry_seconds do
    case Application.get_env(
           :mcp,
           :observation_normalization_retry_seconds,
           @default_retry_seconds
         ) do
      value when is_integer(value) and value >= 0 -> value
      _ -> @default_retry_seconds
    end
  end
end
