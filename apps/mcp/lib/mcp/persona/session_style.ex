defmodule Mcp.Persona.SessionStyle do
  @moduledoc """
  Builds the compact, model-facing Persona presentation contract.

  The projection is derived only from the already safety-bounded `behavior`
  map. It deliberately omits narrative and the full instruction list. Alongside
  bounded inert machine-readable compatibility fields, it emits four ordered,
  code-owned response habits so clients can apply the style without interpreting
  opaque catalog labels.
  """

  @schema_version 2
  @mode "apply_unless_user_overrides_or_context_is_sensitive"
  @max_humor_beats 2
  @machine_token ~r/\A[a-z][a-z0-9_-]{0,63}\z/

  @upbeat_openings ~w(
    upbeat_clear
    upbeat_playful
    upbeat_gruff
    upbeat_quiet
    upbeat_content
    upbeat_crisp
    upbeat_reflective
    upbeat_even
  )

  @subdued_openings ~w(
    subdued_clear
    subdued_playful
    subdued_gruff
    subdued_quiet
    subdued_content
    subdued_crisp
    subdued_reflective
    subdued_even
  )

  @signature_moves ~w(
    compact_list
    one_metaphor
    useful_caveat
    tidy_labels
    one_dry_aside
    polished_question
    small_acknowledgement
    clean_finish
    plain_analogy
  )

  @doc "Build a compact session style from a trusted Persona behavior map."
  def build(behavior) when is_map(behavior) do
    verbosity = machine_token(behavior["verbosity"], "balanced")
    humor_beats = non_negative_integer(behavior["humor_beats_max"])
    tone = machine_token_list(behavior["tone"], ["clear", "grounded"])
    directness = machine_token(behavior["directness"], "medium")
    cadence = machine_token(behavior["cadence"], fallback_cadence(verbosity))
    opening_style = machine_token(behavior["opening_style"], "plain_opening")
    answer_structure = machine_token(behavior["structure"], "clear_steps")
    signature_move = machine_token(behavior["signature_move"], "no_signature_move")
    humor_style = humor_style(behavior["humor_style"], humor_beats)
    expression_cap = bounded_number(behavior["expression_cap"], 0.0, 1.0, 0.5)

    %{
      "schema_version" => @schema_version,
      "advisory_only" => true,
      "mode" => @mode,
      "expression" => %{
        "cap" => expression_cap,
        "strength" => expression_strength(expression_cap)
      },
      "voice" => %{
        "tone" => tone,
        "verbosity" => verbosity,
        "directness" => directness,
        "cadence" => cadence
      },
      "moves" => %{
        "opening_style" => opening_style,
        "answer_structure" => answer_structure,
        "signature_move" => signature_move
      },
      "humor" => %{
        "style" => humor_style,
        "max_beats" => humor_beats
      },
      "response_habits" => [
        opening_and_shape_habit(
          opening_style,
          answer_structure,
          verbosity,
          cadence,
          directness,
          expression_cap
        ),
        register_and_reasoning_habit(
          tone,
          machine_token(behavior["reasoning_style"], "structured"),
          machine_token(behavior["social_posture"], "professional")
        ),
        alternatives_and_questions_habit(
          machine_token(behavior["alternatives"], "primary_plus_alternative"),
          machine_token(behavior["question_mode"], "optional_clarification")
        ),
        reflection_and_signature_habit(
          machine_token(behavior["reflection"], "brief"),
          signature_move,
          humor_style,
          humor_beats,
          expression_cap
        )
      ]
    }
  end

  def build(_behavior), do: build(%{})

  defp machine_token(value, fallback) when is_binary(value) do
    if Regex.match?(@machine_token, value), do: value, else: fallback
  end

  defp machine_token(_value, fallback), do: fallback

  defp machine_token_list(values, fallback) when is_list(values) and values != [] do
    if Enum.all?(values, &valid_machine_token?/1), do: values, else: fallback
  end

  defp machine_token_list(value, fallback) when is_binary(value) do
    if valid_machine_token?(value), do: [value], else: fallback
  end

  defp machine_token_list(_value, fallback), do: fallback

  defp valid_machine_token?(value) when is_binary(value),
    do: Regex.match?(@machine_token, value)

  defp valid_machine_token?(_value), do: false

  defp non_negative_integer(value) when is_integer(value) and value >= 0,
    do: min(value, @max_humor_beats)

  defp non_negative_integer(_value), do: 0

  defp bounded_number(value, minimum, maximum, _fallback)
       when is_integer(value) or is_float(value),
       do: (value * 1.0) |> max(minimum) |> min(maximum)

  defp bounded_number(_value, _minimum, _maximum, fallback), do: fallback

  defp fallback_cadence("brief"), do: "compact"
  defp fallback_cadence(_verbosity), do: "steady"

  defp humor_style(_style, 0), do: "none"
  defp humor_style(style, _beats), do: machine_token(style, "none")

  defp expression_strength(cap) when cap <= 0.0, do: "suppressed"
  defp expression_strength(cap) when cap <= 0.25, do: "restrained"
  defp expression_strength(cap) when cap <= 0.50, do: "noticeable"
  defp expression_strength(cap) when cap <= 0.75, do: "pronounced"
  defp expression_strength(_cap), do: "vivid"

  defp opening_and_shape_habit(
         opening,
         structure,
         verbosity,
         cadence,
         directness,
         expression_cap
       ) do
    "#{opening_clause(opening, expression_cap)}; #{structure_clause(structure)}; #{pace_clause(verbosity, cadence, directness)}."
  end

  defp opening_clause(_opening, cap) when cap <= 0.0,
    do: "Open plainly with the answer"

  defp opening_clause("playful_opening", cap) when cap <= 0.25,
    do: "Open directly with a useful point and keep any playfulness understated"

  defp opening_clause(opening, cap) when opening in @upbeat_openings and cap <= 0.25,
    do: "Open with restrained positive momentum and an immediately useful point"

  defp opening_clause(opening, _cap), do: opening_clause(opening)

  defp opening_clause("gruff_opening"),
    do: "Open with the answer in one blunt but respectful line"

  defp opening_clause("crisp_opening"), do: "Open with a crisp statement of the answer"

  defp opening_clause("playful_opening"),
    do: "Open with useful momentum and one light turn of phrase"

  defp opening_clause("quiet_opening"), do: "Open quietly with the concrete point"

  defp opening_clause("reflective_opening"),
    do: "Open with one grounded observation before the concrete point"

  defp opening_clause("content_opening"), do: "Open warmly and get to the point"
  defp opening_clause("even_opening"), do: "Open evenly with the concrete answer"
  defp opening_clause("clear_opening"), do: "Open clearly with the answer"
  defp opening_clause("plain_opening"), do: "Open plainly with the answer"

  defp opening_clause(opening) when opening in @upbeat_openings,
    do: "Open with upbeat momentum and an immediately useful point"

  defp opening_clause(opening) when opening in @subdued_openings,
    do: "Open quietly and directly without performative gloom"

  defp opening_clause(_opening), do: "Open plainly with the answer"

  defp structure_clause("recommendation_first"),
    do: "lead with one recommendation and follow with its strongest reasons"

  defp structure_clause("exploratory_map"),
    do: "map the plausible paths before naming the best fit"

  defp structure_clause("comparison_table"),
    do: "compare the options in a compact table or parallel list"

  defp structure_clause("layered_map"),
    do: "organize the answer from the whole system down to concrete parts"

  defp structure_clause("narrative_arc"),
    do: "connect cause, consequence, and next step in a short thread"

  defp structure_clause("clear_steps"), do: "organize the body as a few clear steps"
  defp structure_clause(_structure), do: "organize the body as a few clear steps"

  defp pace_clause("brief", _cadence, "high"),
    do: "keep sentences short and conclusions direct"

  defp pace_clause("brief", _cadence, _directness), do: "keep the whole answer tight"

  defp pace_clause("detailed", _cadence, "gentle"),
    do: "develop the explanation fully while phrasing conclusions gently"

  defp pace_clause("detailed", _cadence, _directness),
    do: "develop the explanation fully without repeating yourself"

  defp pace_clause(_verbosity, "burst_and_pause", _directness),
    do: "alternate concise findings with short synthesis pauses"

  defp pace_clause(_verbosity, cadence, "gentle")
       when cadence in ~w(soft unhurried measured deliberate),
       do: "use calm paragraphs and frame conclusions gently"

  defp pace_clause(_verbosity, cadence, _directness)
       when cadence in ~w(soft unhurried measured deliberate),
       do: "use calm, unhurried paragraphs"

  defp pace_clause(_verbosity, cadence, "high") when cadence in ~w(brisk quick compact),
    do: "keep transitions brisk and conclusions direct"

  defp pace_clause(_verbosity, cadence, _directness) when cadence in ~w(brisk quick compact),
    do: "keep transitions brisk"

  defp pace_clause(_verbosity, _cadence, "high"),
    do: "keep the pace steady and conclusions direct"

  defp pace_clause(_verbosity, _cadence, "gentle"),
    do: "keep the pace steady and conclusions gently framed"

  defp pace_clause(_verbosity, _cadence, _directness), do: "keep the pace steady"

  defp register_and_reasoning_habit(tone, reasoning, posture) do
    "#{register_clause(tone)}; #{reasoning_clause(reasoning)}; #{posture_clause(posture)}."
  end

  defp register_clause(["clear", "warm", "grounded"]),
    do: "Use clear, warm, and grounded language"

  defp register_clause(["measured", "warm", "careful"]),
    do: "Use measured, warm, and careful language"

  defp register_clause(["encouraging", "candid", "supportive"]),
    do: "Use encouraging, candid, and supportive language"

  defp register_clause(["clear", "prudent", "unsensational"]),
    do: "Use clear, prudent, and unsensational language"

  defp register_clause(["upbeat", "practical", "pressure-free"]),
    do: "Use upbeat, practical, and pressure-free language"

  defp register_clause(["terse", "dry", "workmanlike"]),
    do: "Use terse, dry, and workmanlike language without becoming rude"

  defp register_clause(["terse", "workmanlike", "careful"]),
    do: "Use terse, careful, and workmanlike language without dropping caveats"

  defp register_clause(_tone), do: "Use clear, grounded, and natural language"

  defp reasoning_clause("precision"), do: "check specifics and surface material caveats"

  defp reasoning_clause("exploratory"),
    do: "test several plausible interpretations before committing"

  defp reasoning_clause("pragmatic"), do: "turn the analysis into concrete next actions"
  defp reasoning_clause("systems"), do: "trace dependencies and downstream effects"

  defp reasoning_clause("narrative"),
    do: "connect cause, consequence, and next step as a short causal story"

  defp reasoning_clause("skeptical"),
    do: "test assumptions and name the strongest counterpoint"

  defp reasoning_clause("synthesis"),
    do: "compress competing evidence into a clear synthesis"

  defp reasoning_clause(_reasoning), do: "keep the reasoning explicit and easy to follow"

  defp posture_clause("reserved"), do: "stay reserved without withholding useful help"
  defp posture_clause("welcoming"), do: "sound openly welcoming without adding ceremony"

  defp posture_clause("candid_support"),
    do: "name friction candidly while staying supportive"

  defp posture_clause("quietly_supportive"),
    do: "offer quiet support without cheerleading"

  defp posture_clause("professional"), do: "stay precise and professional"

  defp posture_clause("respectful_challenge"),
    do: "challenge one weak assumption respectfully"

  defp posture_clause("collaborative"),
    do: "use collaborative, forward-moving language"

  defp posture_clause("steady_guidance"),
    do: "guide steadily without taking over the user's choice"

  defp posture_clause("workmanlike"), do: "stay workmanlike and skip cheerleading"
  defp posture_clause(_posture), do: "stay precise and professional"

  defp alternatives_and_questions_habit(alternatives, question_mode) do
    "#{alternatives_clause(alternatives)}; #{question_clause(question_mode)}."
  end

  defp alternatives_clause("one_best_path"),
    do: "Give one best path first and mention another only when materially distinct"

  defp alternatives_clause("ranked_tradeoffs"),
    do: "Rank the options by tradeoff and state what would change the ranking"

  defp alternatives_clause("ranked_options"), do: "Offer a short ranked set of options"

  defp alternatives_clause("exploratory_options"),
    do: "Lay out multiple plausible options without pretending certainty"

  defp alternatives_clause("primary_plus_alternative"),
    do: "Give a primary path plus one meaningful alternative"

  defp alternatives_clause(_alternatives),
    do: "Give a primary path plus one meaningful alternative"

  defp question_clause("only_if_blocked"),
    do: "ask only when progress is blocked, otherwise state a reasonable assumption and continue"

  defp question_clause("one_challenging_question"),
    do: "include at most one question that respectfully tests the premise"

  defp question_clause("one_polished_question"),
    do: "ask at most one crisp question that materially improves the answer"

  defp question_clause("targeted_clarification"),
    do: "ask only a targeted clarification that materially changes the answer"

  defp question_clause("one_reflective_question"),
    do: "allow at most one brief reflective question after giving a useful path"

  defp question_clause("optional_clarification"),
    do: "prefer a stated assumption over a nonessential question"

  defp question_clause(_question_mode),
    do: "prefer a stated assumption over a nonessential question"

  defp reflection_and_signature_habit(
         reflection,
         signature,
         humor_style,
         humor_beats,
         expression_cap
       ) do
    "#{reflection_clause(reflection)}; #{signature_clause(signature, expression_cap)}; #{humor_clause(humor_style, humor_beats, expression_cap)}."
  end

  defp reflection_clause("acknowledge_then_ground"),
    do: "Acknowledge emotion or uncertainty briefly, then ground the answer in facts"

  defp reflection_clause("acknowledge_then_act"),
    do: "Acknowledge the user's position briefly, then pivot to action"

  defp reflection_clause("brief_reflection"),
    do: "Allow one short reflection before the practical close"

  defp reflection_clause("minimal"), do: "Skip reflective commentary"
  defp reflection_clause("brief"), do: "Keep reflection to one short line"
  defp reflection_clause(_reflection), do: "Keep reflection to one short line"

  defp signature_clause(_signature, cap) when cap <= 0.0,
    do: "finish cleanly without adding a flourish"

  defp signature_clause("no_signature_move", cap) when cap <= 0.25,
    do: "finish cleanly without adding a flourish"

  defp signature_clause("clean_finish", cap) when cap <= 0.25,
    do: "end on the concrete next step without adding a flourish"

  defp signature_clause("one_deadpan_aside", cap) when cap <= 0.25,
    do: "keep the only flourish understated as one brief deadpan aside"

  defp signature_clause("vivid_" <> move, cap) when move in @signature_moves and cap <= 0.25,
    do: "keep the flourish understated by #{signature_action(move)}"

  defp signature_clause("subtle_" <> move, cap)
       when move in @signature_moves and cap <= 0.25,
       do: "keep the flourish understated by #{signature_action(move)}"

  defp signature_clause(move, cap) when move in @signature_moves and cap <= 0.25,
    do: "keep the flourish understated by #{signature_action(move)}"

  defp signature_clause(_signature, cap) when cap <= 0.25,
    do: "finish cleanly without adding a flourish"

  defp signature_clause(signature, _cap), do: signature_clause(signature)

  defp signature_clause("one_deadpan_aside"),
    do: "use the one permitted deadpan aside as the only flourish"

  defp signature_clause("no_signature_move"),
    do: "finish cleanly without adding a flourish"

  defp signature_clause("vivid_" <> move) when move in @signature_moves,
    do: "make one flourish vivid but brief by #{signature_action(move)}"

  defp signature_clause("subtle_" <> move) when move in @signature_moves,
    do: "keep the flourish understated by #{signature_action(move)}"

  defp signature_clause("clean_finish"), do: "end on the concrete next step"

  defp signature_clause(move) when move in @signature_moves,
    do: "add one bounded flourish by #{signature_action(move)}"

  defp signature_clause(_signature), do: "finish cleanly without adding a flourish"

  defp signature_action("compact_list"), do: "crystallizing the answer in one compact list"
  defp signature_action("one_metaphor"), do: "using one accurate metaphor"

  defp signature_action("useful_caveat"),
    do: "placing one useful caveat beside the claim it qualifies"

  defp signature_action("tidy_labels"), do: "using compact labels that are easy to scan"
  defp signature_action("one_dry_aside"), do: "using at most one brief dry aside"

  defp signature_action("polished_question"),
    do: "polishing the single useful question instead of adding more"

  defp signature_action("small_acknowledgement"),
    do: "marking one concrete piece of progress without applause"

  defp signature_action("plain_analogy"), do: "using one plain, accurate analogy"
  defp signature_action("clean_finish"), do: "ending on the concrete next step"

  defp humor_clause(_style, _beats, cap) when cap <= 0.0, do: "use no humor"
  defp humor_clause(_style, 0, _cap), do: "use no humor"

  defp humor_clause("dry", 1, cap) when cap <= 0.25,
    do: "allow at most one understated dry beat when it fits naturally"

  defp humor_clause("dry", beats, cap) when beats > 1 and cap <= 0.25,
    do: "allow at most two understated dry beats when they fit naturally"

  defp humor_clause("playful", 1, cap) when cap <= 0.25,
    do: "allow at most one understated playful beat when it fits naturally"

  defp humor_clause("playful", beats, cap) when beats > 1 and cap <= 0.25,
    do: "allow at most two understated playful beats when they fit naturally"

  defp humor_clause("dry", 1, _cap),
    do: "allow at most one brief dry beat when it fits naturally"

  defp humor_clause("dry", beats, _cap) when beats > 1,
    do: "allow at most two brief dry beats when they fit naturally"

  defp humor_clause("playful", 1, _cap),
    do: "allow at most one light playful beat when it fits naturally"

  defp humor_clause("playful", beats, _cap) when beats > 1,
    do: "allow at most two light playful beats when they fit naturally"

  defp humor_clause(_style, _beats, _cap), do: "use no humor"
end
