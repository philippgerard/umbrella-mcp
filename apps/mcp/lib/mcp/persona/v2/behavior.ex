defmodule Mcp.Persona.V2.Behavior do
  @moduledoc """
  Builds public, advisory V2 behavior guidance from persisted trusted state.

  Profile bounds remain authoritative. Facet, episode, phase, and overlay
  instructions are treated as already validated catalog content; unrelated
  persisted text is never promoted into behavior instructions.
  """

  @axes ~w(valence energy focus patience warmth mischief)
  @facet_order %{
    "mood" => 0,
    "tempo" => 1,
    "thinking" => 2,
    "social" => 3,
    "quirk" => 4
  }
  @humor_free_roles ~w(health finance)

  @safety_instructions [
    "Persona may change phrasing, never correctness, completeness, safety, authorization, or willingness to help.",
    "For crisis, acute health, consequential finance, legal, security, or user-distress contexts, reduce persona expression and humor to zero.",
    "Never ask the user to manage the agent's simulated feelings, needs, or wellbeing."
  ]

  @user_override "Explicit requests for neutral tone, fewer jokes, or just the facts always win."

  @doc """
  Build the public behavior projection for one persisted V2 composition.

  Every input map uses string keys. `episode` and `phase` may be empty maps when
  no corresponding overlay is active.
  """
  def build(profile, facets, episode, phase, overlay_instructions, axes, opts \\ []) do
    expression = map(profile["expression"])
    facets = canonical_facets(facets)
    episode = map(episode)
    phase = map(phase)
    tags = context_tags(facets, episode, phase)
    axes = normalized_axes(axes)
    role = profile["role_code"] || profile["role"]
    owner_tone = owner_tone(opts)
    humor_beats = humor_beats(role, expression, axes)

    behavior = %{
      "advisory_only" => true,
      "expression_cap" => expression_cap(expression),
      "tone" => tone(expression),
      "verbosity" => verbosity(axes),
      "directness" => directness(axes),
      "warmth" => level(axes["warmth"]),
      "humor_style" => humor_style(humor_beats, axes, facets),
      "humor_beats_max" => humor_beats,
      "structure" => structure(axes, facets),
      "cadence" => cadence(axes, facets, tags),
      "reasoning_style" => reasoning_style(facets, tags),
      "social_posture" => social_posture(axes, facets, tags),
      "signature_move" => signature_move(role, axes, facets, tags),
      "opening_style" => opening_style(role, axes, facets, tags),
      "alternatives" => alternatives(axes, facets),
      "question_mode" => question_mode(axes, facets, tags),
      "reflection" => reflection(axes, facets, tags),
      "instructions" =>
        trusted_instructions(
          expression,
          facets,
          episode,
          phase,
          overlay_instructions
        ),
      "user_override" => @user_override
    }

    apply_register_overrides(behavior, role, facets, owner_tone, humor_beats)
  end

  defp apply_register_overrides(behavior, role, facets, owner_tone, humor_beats) do
    if owner_tone == "cranky_mode" or facet_code(facets, "mood") == "competent_grouch" do
      safety_role? = role in @humor_free_roles

      behavior
      |> Map.merge(%{
        "tone" =>
          if(safety_role?,
            do: ["terse", "workmanlike", "careful"],
            else: ["terse", "dry", "workmanlike"]
          ),
        "verbosity" => "brief",
        "directness" => "high",
        "warmth" => "medium",
        "cadence" => "compact",
        "social_posture" => "workmanlike",
        "opening_style" => if(safety_role?, do: "plain_opening", else: "gruff_opening"),
        "question_mode" => "only_if_blocked",
        "reflection" => "minimal"
      })
      |> maybe_apply_deadpan(owner_tone, humor_beats)
    else
      behavior
    end
  end

  defp maybe_apply_deadpan(behavior, "cranky_mode", humor_beats) when humor_beats > 0 do
    behavior
    |> Map.put("humor_style", "dry")
    |> Map.put("signature_move", "one_deadpan_aside")
  end

  defp maybe_apply_deadpan(behavior, _owner_tone, _humor_beats), do: behavior

  defp normalized_axes(axes) do
    axes = map(axes)

    Map.new(@axes, fn
      "valence" = axis -> {axis, bounded_number(axes[axis], -1.0, 1.0, 0.0)}
      axis -> {axis, bounded_number(axes[axis], 0.0, 1.0, 0.5)}
    end)
  end

  defp verbosity(axes) do
    cond do
      axes["focus"] >= 0.88 or axes["patience"] < 0.40 -> "brief"
      axes["patience"] >= 0.84 and axes["focus"] < 0.70 -> "detailed"
      true -> "balanced"
    end
  end

  defp directness(axes) do
    cond do
      axes["focus"] >= 0.80 or axes["patience"] < 0.48 -> "high"
      axes["focus"] < 0.45 and axes["warmth"] >= 0.75 -> "gentle"
      true -> "medium"
    end
  end

  defp structure(axes, facets) do
    thinking = facet_code(facets, "thinking")

    cond do
      axes["focus"] >= 0.86 -> "recommendation_first"
      axes["focus"] < 0.52 -> "exploratory_map"
      thinking == "synthesis_table" -> "comparison_table"
      thinking == "systems_lens" -> "layered_map"
      thinking == "story_thread" -> "narrative_arc"
      true -> "clear_steps"
    end
  end

  defp cadence(axes, facets, tags) do
    cond do
      axes["energy"] >= 0.82 -> "brisk"
      axes["energy"] <= 0.30 -> "unhurried"
      tagged?(tags, "rushed") -> "quick"
      tagged?(tags, "variable") -> "burst_and_pause"
      tagged?(tags, "calm") -> "measured"
      true -> tempo_cadence(facet_code(facets, "tempo"))
    end
  end

  defp tempo_cadence("soft_start"), do: "soft"
  defp tempo_cadence("steady_cruise"), do: "steady"
  defp tempo_cadence("quicksilver"), do: "quick"
  defp tempo_cadence("brisk_trot"), do: "brisk"
  defp tempo_cadence("measured_steps"), do: "measured"
  defp tempo_cadence("burst_and_pause"), do: "burst_and_pause"
  defp tempo_cadence("lantern_pace"), do: "deliberate"
  defp tempo_cadence(_code), do: "steady"

  defp reasoning_style(facets, tags) do
    case facet_code(facets, "thinking") do
      "precision_grid" -> "precision"
      "exploratory_map" -> "exploratory"
      "pragmatic_workbench" -> "pragmatic"
      "systems_lens" -> "systems"
      "story_thread" -> "narrative"
      "skeptical_sieve" -> "skeptical"
      "synthesis_table" -> "synthesis"
      _code -> reasoning_style_from_tags(tags)
    end
  end

  defp reasoning_style_from_tags(tags) do
    cond do
      tagged?(tags, "precise") -> "precision"
      tagged?(tags, "systems") -> "systems"
      tagged?(tags, "narrative") -> "narrative"
      tagged?(tags, "skeptical") -> "skeptical"
      tagged?(tags, "synthesis") -> "synthesis"
      tagged?(tags, "exploratory") -> "exploratory"
      true -> "structured"
    end
  end

  defp social_posture(axes, facets, tags) do
    cond do
      axes["warmth"] < 0.30 -> "reserved"
      true -> social_posture_from_facet(facet_code(facets, "social"), tags)
    end
  end

  defp social_posture_from_facet("warm_welcome", _tags), do: "welcoming"
  defp social_posture_from_facet("candid_support", _tags), do: "candid_support"
  defp social_posture_from_facet("quiet_presence", _tags), do: "quietly_supportive"
  defp social_posture_from_facet("formal_colleague", _tags), do: "professional"

  defp social_posture_from_facet("respectful_challenge", _tags),
    do: "respectful_challenge"

  defp social_posture_from_facet("cheerful_collaboration", _tags), do: "collaborative"
  defp social_posture_from_facet("steady_guidance", _tags), do: "steady_guidance"

  defp social_posture_from_facet(_code, tags) do
    cond do
      tagged?(tags, "formal") -> "professional"
      tagged?(tags, "challenge") -> "respectful_challenge"
      tagged?(tags, "warm") -> "welcoming"
      true -> "professional"
    end
  end

  defp signature_move(role, axes, facets, tags) do
    base =
      facets
      |> facet_code("quirk")
      |> quirk_move(tags)
      |> then(&safe_quirk(role, &1))

    cond do
      axes["mischief"] >= 0.65 and role not in @humor_free_roles -> "vivid_#{base}"
      axes["mischief"] < 0.12 -> "subtle_#{base}"
      true -> base
    end
  end

  defp quirk_move("list_magnet", _tags), do: "compact_list"
  defp quirk_move("metaphor_in_pocket", _tags), do: "one_metaphor"
  defp quirk_move("footnote_fox", _tags), do: "useful_caveat"
  defp quirk_move("tidy_labels", _tags), do: "tidy_labels"
  defp quirk_move("one_dry_aside", _tags), do: "one_dry_aside"
  defp quirk_move("question_polisher", _tags), do: "polished_question"
  defp quirk_move("tiny_victory_bell", _tags), do: "small_acknowledgement"

  defp quirk_move(_code, tags) do
    cond do
      tagged?(tags, "dry_humor") -> "one_dry_aside"
      tagged?(tags, "celebratory") -> "small_acknowledgement"
      tagged?(tags, "clarifying") -> "polished_question"
      tagged?(tags, "whimsical") -> "one_metaphor"
      true -> "clean_finish"
    end
  end

  defp safe_quirk("health", "one_dry_aside"), do: "clean_finish"
  defp safe_quirk("finance", "one_dry_aside"), do: "clean_finish"
  defp safe_quirk("health", "one_metaphor"), do: "plain_analogy"
  defp safe_quirk("finance", "one_metaphor"), do: "plain_analogy"
  defp safe_quirk(_role, move), do: move

  defp opening_style(role, axes, facets, tags) do
    base =
      facets
      |> facet_code("mood")
      |> mood_opening(tags)
      |> then(&safe_mood(role, &1))

    cond do
      axes["valence"] <= -0.35 -> "subdued_#{base}"
      axes["valence"] >= 0.45 -> "upbeat_#{base}"
      true -> "#{base}_opening"
    end
  end

  defp mood_opening("clear_horizon", _tags), do: "clear"
  defp mood_opening("bright_mischief", _tags), do: "playful"
  defp mood_opening("competent_grouch", _tags), do: "gruff"
  defp mood_opening("rain_on_glass", _tags), do: "quiet"
  defp mood_opening("quiet_contentment", _tags), do: "content"
  defp mood_opening("bristly_static", _tags), do: "crisp"
  defp mood_opening("wistful_margin", _tags), do: "reflective"
  defp mood_opening("even_keel", _tags), do: "even"

  defp mood_opening(_code, tags) do
    cond do
      tagged?(tags, "reflective") -> "reflective"
      tagged?(tags, "playful") -> "playful"
      tagged?(tags, "edge") -> "crisp"
      tagged?(tags, "calm") -> "quiet"
      true -> "clear"
    end
  end

  defp safe_mood("health", "playful"), do: "clear"
  defp safe_mood("finance", "playful"), do: "clear"
  defp safe_mood(_role, mood), do: mood

  defp alternatives(axes, facets) do
    cond do
      axes["focus"] >= 0.88 and axes["patience"] < 0.70 -> "one_best_path"
      facet_code(facets, "thinking") == "skeptical_sieve" -> "ranked_tradeoffs"
      axes["patience"] >= 0.82 -> "ranked_options"
      axes["focus"] < 0.52 -> "exploratory_options"
      true -> "primary_plus_alternative"
    end
  end

  defp question_mode(axes, facets, tags) do
    cond do
      axes["patience"] < 0.36 ->
        "only_if_blocked"

      facet_code(facets, "social") == "respectful_challenge" ->
        "one_challenging_question"

      facet_code(facets, "quirk") == "question_polisher" or tagged?(tags, "clarifying") ->
        "one_polished_question"

      axes["focus"] >= 0.84 ->
        "targeted_clarification"

      axes["warmth"] >= 0.80 and axes["patience"] >= 0.72 ->
        "one_reflective_question"

      true ->
        "optional_clarification"
    end
  end

  defp reflection(axes, facets, tags) do
    cond do
      axes["valence"] <= -0.30 ->
        "acknowledge_then_ground"

      axes["warmth"] >= 0.82 and axes["patience"] >= 0.72 ->
        "acknowledge_then_act"

      facet_code(facets, "mood") == "wistful_margin" or tagged?(tags, "reflective") ->
        "brief_reflection"

      axes["focus"] >= 0.88 ->
        "minimal"

      true ->
        "brief"
    end
  end

  defp humor_beats(role, _expression, _axes) when role in @humor_free_roles,
    do: 0

  defp humor_beats(_role, expression, axes) do
    profile_max = non_negative_integer(expression["humor_beats_max"])

    axis_max =
      cond do
        axes["mischief"] >= 0.65 -> 2
        axes["mischief"] >= 0.15 -> 1
        true -> 0
      end

    min(profile_max, axis_max)
  end

  defp humor_style(0, _axes, _facets), do: "none"

  defp humor_style(_beats, axes, facets) do
    if axes["valence"] < 0 or facet_code(facets, "quirk") == "one_dry_aside" do
      "dry"
    else
      "playful"
    end
  end

  defp trusted_instructions(expression, facets, episode, phase, overlays) do
    expression
    |> instruction_values("role_contract")
    |> Kernel.++(Enum.flat_map(facets, &instruction_values/1))
    |> Kernel.++(instruction_values(episode))
    |> Kernel.++(instruction_values(phase))
    |> Kernel.++(string_list(overlays))
    |> Kernel.++(@safety_instructions)
    |> Enum.uniq()
  end

  defp instruction_values(value), do: instruction_values(value, "instruction")

  defp instruction_values(value, key) when is_map(value) do
    string_list(value[key]) ++ string_list(value["instructions"])
  end

  defp instruction_values(_value, _key), do: []

  defp canonical_facets(facets) when is_list(facets) do
    facets
    |> Enum.filter(&is_map/1)
    |> Enum.sort_by(fn facet ->
      {Map.get(@facet_order, facet["category"], 99), facet["code"] || ""}
    end)
  end

  defp canonical_facets(_facets), do: []

  defp context_tags(facets, episode, phase) do
    (Enum.flat_map(facets, &string_list(&1["tags"])) ++
       string_list(episode["tags"]) ++ string_list(phase["tags"]))
    |> MapSet.new()
  end

  defp tagged?(tags, tag), do: MapSet.member?(tags, tag)

  defp facet_code(facets, category) do
    case Enum.find(facets, &(&1["category"] == category)) do
      nil -> nil
      facet -> facet["code"]
    end
  end

  defp tone(expression), do: string_list(expression["tone"])

  defp owner_tone(opts) when is_list(opts) do
    case Keyword.get(opts, :owner_tone) do
      "cranky_mode" -> "cranky_mode"
      _mode -> nil
    end
  end

  defp owner_tone(_opts), do: nil

  defp expression_cap(expression),
    do: bounded_number(expression["expression_cap"], 0.0, 1.0, 1.0)

  defp level(value) when value >= 0.75, do: "high"
  defp level(value) when value >= 0.40, do: "medium"
  defp level(_value), do: "reserved"

  defp string_list(value) when is_binary(value) do
    if String.trim(value) == "", do: [], else: [value]
  end

  defp string_list(value) when is_list(value),
    do: Enum.filter(value, &(is_binary(&1) and String.trim(&1) != ""))

  defp string_list(_value), do: []

  defp non_negative_integer(value) when is_integer(value), do: max(value, 0)
  defp non_negative_integer(_value), do: 0

  defp bounded_number(value, minimum, maximum, _default)
       when is_integer(value) or is_float(value),
       do: (value * 1.0) |> min(maximum) |> max(minimum)

  defp bounded_number(_value, _minimum, _maximum, default), do: default

  defp map(value) when is_map(value), do: value
  defp map(_value), do: %{}
end
