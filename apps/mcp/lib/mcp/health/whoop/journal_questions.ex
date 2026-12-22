defmodule Mcp.Health.Whoop.JournalQuestions do
  @moduledoc """
  WHOOP Journal prompt canonicalization.

  The import preserves the raw localized question text but stores a stable
  language-neutral behavior key for known prompts. Unknown prompts still import
  under a deterministic key derived from the normalized raw question.
  """

  @known %{
    "alkohol konsumiert" => "alcohol_consumed",
    "cardio in zone 2 gemacht" => "zone_2_cardio",
    "das gefuhl gehabt ein erfulltes sozialleben zu haben" => "fulfilled_social_life",
    "eine kalte dusche genommen" => "cold_shower",
    "eiweiss eingenommen" => "protein_intake",
    "genug wasser getrunken" => "enough_water",
    "hast du müdigkeit erlebt" => "fatigue",
    "hast du mudigkeit erlebt" => "fatigue",
    "hast du stress in einer beziehung erlebt" => "relationship_stress",
    "hast du eine sauna benutzt" => "sauna",
    "koffein konsumiert" => "caffeine_consumed",
    "kurz vor dem schlafengehen noch etwas gegessen" => "late_meal",
    "meditiert" => "meditation",
    "rotlichttherapie erhalten" => "red_light_therapy",
    "zeit im freien verbracht" => "outdoor_time"
  }

  @doc "Return `{behavior_key, mapped?}` for a raw WHOOP Journal question."
  def key(raw_question) when is_binary(raw_question) do
    normalized = normalize(raw_question)

    case Map.fetch(@known, normalized) do
      {:ok, key} -> {key, true}
      :error -> {"unmapped:" <> sha256(normalized), false}
    end
  end

  def known, do: @known

  defp normalize(text) do
    text
    |> String.trim()
    |> String.downcase()
    |> String.replace(~r/[?!.:;]+/u, "")
    |> String.normalize(:nfd)
    |> String.replace(~r/[\p{Mn}]/u, "")
    |> String.replace(~r/[^a-z0-9äöüß]+/u, " ")
    |> String.replace("ß", "ss")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
  end

  defp sha256(value) do
    :crypto.hash(:sha256, value)
    |> Base.encode16(case: :lower)
    |> binary_part(0, 16)
  end
end
