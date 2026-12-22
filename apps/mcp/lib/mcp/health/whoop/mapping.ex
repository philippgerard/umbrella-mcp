defmodule Mcp.Health.Whoop.Mapping do
  @moduledoc """
  Whoop `sport_name` → canonical `activity_kind` (ported from the earlier TypeScript server). Keyed on
  sport_name (always present + stable) rather than sport_id (nullable / version-
  variant). New sports surface via `whoop.unmapped_sports` → add them here.
  """

  # sport_name => activity_kind
  @sport_name_to_kind %{
    # strength
    "bodybuilding" => "strength",
    "weightlifting" => "strength",
    "functional_fitness" => "strength",
    # Pilates is classed as resistance training rather than mobility:
    # reformer and mat work carry real strain, so it earns the food
    # context's eat-back like other strength work.
    "pilates" => "strength",
    # cardio (steady)
    "running" => "cardio_steady",
    "cycling" => "cardio_steady",
    "rowing" => "cardio_steady",
    "swimming" => "cardio_steady",
    "dance" => "cardio_steady",
    "elliptical" => "cardio_steady",
    # cardio (intense by default)
    "spin" => "cardio_intense",
    "hiit" => "hiit",
    "crossfit" => "hiit",
    # mobility / low-intensity
    "yoga" => "mobility",
    "restorative-yoga" => "mobility",
    "stretching" => "mobility",
    # walking-class
    "walking" => "walking",
    "hiking" => "walking",
    "yard-work" => "walking",
    # recovery / passive
    "meditation" => "other",
    "sauna" => "other",
    "red_light_therapy" => "other",
    "massage-therapy" => "other",
    "other" => "other"
  }

  # Upgrade cardio_steady → cardio_intense above this strain (hard runs / long spins).
  @intense_strain_threshold 14

  def table, do: @sport_name_to_kind

  @doc "Whoop sport_name → activity_kind ('other' when unknown/blank)."
  def map_sport_name(name) when is_binary(name), do: Map.get(@sport_name_to_kind, name, "other")
  def map_sport_name(_), do: "other"

  @doc "Is this sport_name explicitly in the dictionary (vs. defaulted to 'other')?"
  def mapped?(name) when is_binary(name), do: Map.has_key?(@sport_name_to_kind, name)
  def mapped?(_), do: false

  @doc "Refine cardio_steady → cardio_intense once strain crosses the threshold."
  def refine_kind_by_strain("cardio_steady", strain)
      when is_number(strain) and strain >= @intense_strain_threshold,
      do: "cardio_intense"

  def refine_kind_by_strain(kind, _strain), do: kind
end
