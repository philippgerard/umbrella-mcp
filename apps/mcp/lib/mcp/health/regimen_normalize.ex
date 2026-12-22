defmodule Mcp.Health.RegimenNormalize do
  @moduledoc """
  LLM name hygiene for regimen adds — the foodlog-identification pattern
  (internal `Mcp.Llm` gateway, strict json_schema, the `:llm_request` test
  seam) applied to medication/supplement names. Given a new entry and the
  names already tracked, the model returns a cleaned canonical name and, when
  the entry is the SAME product/substance-form as an existing one (brand
  alias, translation, respelling), which existing name it matches — the
  caller then adopts that exact name so the deterministic dup-guard and
  episode chaining do the rest. Strictly advisory: an unconfigured gateway,
  transport error, unparseable output, or low confidence yields `:skip` and
  the add proceeds with the given name. Never blocks a write.
  """

  @system_prompt """
  You normalize names in a personal medication/supplement registry.

  You get a NEW entry (name plus optional dose/form hints) and the list of names ALREADY tracked. Return strict JSON:

  - "canonical": the cleaned name for the new entry. Title case. Keep the SPECIFIC substance + form/salt — "Magnesium Glycinate" must NEVER become "Magnesium"; glycinate, citrate, oxide, malate are DIFFERENT items and must stay distinguishable. Strip dose/strength/package words (300mg, 60 capsules) — dose is stored in separate fields. Keep a brand name only when it IS the identity; for a well-known branded product prefer "Active Substance (Brand)". Never make the name LESS specific than the input.
  - "same_as": exactly one name copied VERBATIM from the already-tracked list if the new entry is the SAME product or substance+form under a different spelling, language, or brand alias — otherwise null. A different form/salt of the same mineral is NOT the same item. When unsure, use null.
  - "confidence": "low" | "medium" | "high". On "low" the caller ignores everything and stores the name as given.
  """

  @json_schema %{
    "type" => "object",
    "additionalProperties" => false,
    "required" => ["canonical", "same_as", "confidence"],
    "properties" => %{
      "canonical" => %{"type" => "string"},
      "same_as" => %{"type" => ["string", "null"]},
      "confidence" => %{"type" => "string", "enum" => ["low", "medium", "high"]}
    }
  }

  @doc """
  Returns `{:ok, %{canonical: String.t(), same_as: String.t() | nil}}` at
  medium/high confidence (same_as guaranteed verbatim-in-list or nil), or
  `:skip` when the gateway is unconfigured, errors, or is not confident.
  """
  def normalize(kind, name, existing_names, hints \\ %{}) do
    if configured?() and String.trim(name) != "" do
      request(kind, name, existing_names, hints)
    else
      :skip
    end
  end

  # A test stub (:llm_request) counts as configured; otherwise require the
  # provider key so an unconfigured node skips instantly (no dead HTTP call).
  defp configured? do
    Application.get_env(:mcp, :llm_request) != nil or
      Application.get_env(:mcp, :openrouter_api_key) not in [nil, ""]
  end

  defp request(kind, name, existing_names, hints) do
    tracked =
      if existing_names == [], do: "(none)", else: Enum.join(existing_names, "; ")

    user =
      "Kind: #{kind}\nNew entry: #{name}\n" <>
        hints_line(hints) <> "Already tracked: #{tracked}"

    llm_opts = [
      context: "health",
      task: "regimen_normalize",
      temperature: 0,
      effort: "low",
      response_format: %{
        "type" => "json_schema",
        "json_schema" => %{
          "name" => "RegimenNormalize",
          "strict" => true,
          "schema" => @json_schema
        }
      }
    ]

    messages = [
      %{role: "system", content: @system_prompt},
      %{role: "user", content: user}
    ]

    case Mcp.Llm.complete(messages, llm_opts) do
      {:ok, %{text: content}} -> parse(content, existing_names)
      {:error, _} -> :skip
    end
  end

  defp hints_line(hints) do
    parts =
      [{"dose", hints["dose"]}, {"unit", hints["dose_unit"]}, {"form", hints["form"]}]
      |> Enum.reject(fn {_, v} -> v in [nil, ""] end)
      |> Enum.map(fn {k, v} -> "#{k}: #{v}" end)

    if parts == [], do: "", else: "Hints: " <> Enum.join(parts, ", ") <> "\n"
  end

  defp parse(content, existing_names) do
    case Jason.decode(content) do
      {:ok, %{"canonical" => c, "same_as" => s, "confidence" => conf}}
      when conf in ["medium", "high"] and is_binary(c) ->
        same = if is_binary(s) and s in existing_names, do: s, else: nil
        {:ok, %{canonical: String.trim(c), same_as: same}}

      _ ->
        :skip
    end
  end
end
