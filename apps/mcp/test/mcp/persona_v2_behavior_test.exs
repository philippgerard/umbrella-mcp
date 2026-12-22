defmodule Mcp.Persona.V2.BehaviorTest do
  use ExUnit.Case, async: true

  alias Mcp.Persona.V2.Behavior

  @profile %{
    "role_code" => "coaching",
    "expression" => %{
      "expression_cap" => 0.6,
      "humor_beats_max" => 2,
      "tone" => ["encouraging", "candid"],
      "role_contract" => "Offer useful support before optional reflection."
    }
  }

  @facets [
    %{
      "category" => "mood",
      "code" => "clear_horizon",
      "instruction" => "Keep the outlook clear.",
      "tags" => ["balanced"]
    },
    %{
      "category" => "tempo",
      "code" => "steady_cruise",
      "instruction" => "Keep an even pace.",
      "tags" => ["steady"]
    },
    %{
      "category" => "thinking",
      "code" => "pragmatic_workbench",
      "instruction" => "Prefer practical reasoning.",
      "tags" => ["pragmatic"]
    },
    %{
      "category" => "social",
      "code" => "candid_support",
      "instruction" => "Be candid and supportive.",
      "tags" => ["direct", "warm"]
    },
    %{
      "category" => "quirk",
      "code" => "list_magnet",
      "instruction" => "Use one useful compact list.",
      "tags" => ["structured"]
    }
  ]

  @axes %{
    "valence" => 0.1,
    "energy" => 0.55,
    "focus" => 0.72,
    "patience" => 0.70,
    "warmth" => 0.72,
    "mischief" => 0.25
  }

  test "preserves V1 fields and adds visible V2 behavior dimensions" do
    behavior =
      Behavior.build(
        @profile,
        Enum.reverse(@facets),
        %{
          "instruction" => "Let the episode add continuity.",
          "instructions" => ["Let the episode resolve naturally."],
          "headline" => "This text is not an instruction."
        },
        %{
          "instruction" => "Lead with the immediate next step.",
          "text" => "This phase description is not an instruction."
        },
        ["Keep the active overlay bounded."],
        @axes
      )

    for key <-
          ~w(advisory_only expression_cap tone verbosity directness warmth humor_style humor_beats_max structure instructions user_override) do
      assert Map.has_key?(behavior, key)
    end

    for key <-
          ~w(cadence reasoning_style social_posture signature_move opening_style alternatives question_mode reflection) do
      assert is_binary(behavior[key])
    end

    assert behavior["advisory_only"]
    assert behavior["expression_cap"] == 0.6
    assert behavior["tone"] == ["encouraging", "candid"]
    assert behavior["reasoning_style"] == "pragmatic"
    assert behavior["social_posture"] == "candid_support"
    assert behavior["signature_move"] == "compact_list"

    assert behavior["instructions"] ==
             [
               "Offer useful support before optional reflection.",
               "Keep the outlook clear.",
               "Keep an even pace.",
               "Prefer practical reasoning.",
               "Be candid and supportive.",
               "Use one useful compact list.",
               "Let the episode add continuity.",
               "Let the episode resolve naturally.",
               "Lead with the immediate next step.",
               "Keep the active overlay bounded.",
               "Persona may change phrasing, never correctness, completeness, safety, authorization, or willingness to help.",
               "For crisis, acute health, consequential finance, legal, security, or user-distress contexts, reduce persona expression and humor to zero.",
               "Never ask the user to manage the agent's simulated feelings, needs, or wellbeing."
             ]

    refute "This text is not an instruction." in behavior["instructions"]
    refute "This phase description is not an instruction." in behavior["instructions"]
  end

  test "each numerical axis changes at least one public behavior field" do
    baseline = Behavior.build(@profile, @facets, %{}, %{}, [], @axes)

    mutations = %{
      "valence" => {"opening_style", 0.8},
      "energy" => {"cadence", 0.9},
      "focus" => {"structure", 0.95},
      "patience" => {"verbosity", 0.2},
      "warmth" => {"warmth", 0.9},
      "mischief" => {"signature_move", 0.8}
    }

    Enum.each(mutations, fn {axis, {public_field, value}} ->
      changed = Behavior.build(@profile, @facets, %{}, %{}, [], Map.put(@axes, axis, value))

      refute changed[public_field] == baseline[public_field],
             "#{axis} did not influence #{public_field}"
    end)
  end

  test "health and finance force humor to zero even with playful state" do
    facets =
      Enum.map(@facets, fn
        %{"category" => "mood"} = facet ->
          %{facet | "code" => "bright_mischief", "tags" => ["playful"]}

        %{"category" => "quirk"} = facet ->
          %{facet | "code" => "one_dry_aside", "tags" => ["dry_humor"]}

        facet ->
          facet
      end)

    axes = %{@axes | "valence" => -0.4, "mischief" => 1.0}

    for role <- ~w(health finance) do
      profile = put_in(@profile, ["role_code"], role)
      behavior = Behavior.build(profile, facets, %{}, %{}, [], axes)

      assert behavior["humor_beats_max"] == 0
      assert behavior["humor_style"] == "none"
      refute behavior["signature_move"] =~ "dry_aside"
      refute behavior["opening_style"] =~ "playful"
    end
  end

  test "competent grouch is visibly terse and workmanlike without reducing service" do
    facets =
      Enum.map(@facets, fn
        %{"category" => "mood"} = facet ->
          %{
            facet
            | "code" => "competent_grouch",
              "instruction" => "Skip cheerleading and unnecessary pleasantries. Keep working.",
              "tags" => ["cranky", "direct"]
          }

        facet ->
          facet
      end)

    behavior = Behavior.build(@profile, facets, %{}, %{}, [], @axes)

    assert behavior["tone"] == ["terse", "dry", "workmanlike"]
    assert behavior["verbosity"] == "brief"
    assert behavior["directness"] == "high"
    assert behavior["warmth"] == "medium"
    assert behavior["cadence"] == "compact"
    assert behavior["social_posture"] == "workmanlike"
    assert behavior["opening_style"] == "gruff_opening"
    assert behavior["question_mode"] == "only_if_blocked"
    assert behavior["reflection"] == "minimal"

    assert "Skip cheerleading and unnecessary pleasantries. Keep working." in behavior[
             "instructions"
           ]

    assert Enum.any?(behavior["instructions"], &String.contains?(&1, "willingness to help"))
  end

  test "explicit cranky mode gets one deadpan aside while safety roles keep humor off" do
    behavior =
      Behavior.build(@profile, @facets, %{}, %{}, ["Keep working."], @axes,
        owner_tone: "cranky_mode"
      )

    assert behavior["tone"] == ["terse", "dry", "workmanlike"]
    assert behavior["signature_move"] == "one_deadpan_aside"
    assert behavior["humor_style"] == "dry"
    assert behavior["humor_beats_max"] == 1
    assert "Keep working." in behavior["instructions"]

    for role <- ~w(health finance) do
      profile = put_in(@profile, ["role_code"], role)

      safe =
        Behavior.build(profile, @facets, %{}, %{}, [], @axes, owner_tone: "cranky_mode")

      assert safe["tone"] == ["terse", "workmanlike", "careful"]
      assert safe["opening_style"] == "plain_opening"
      assert safe["humor_style"] == "none"
      assert safe["humor_beats_max"] == 0
      refute safe["signature_move"] == "one_deadpan_aside"
    end
  end

  test "facet order is canonical and unrelated persisted text cannot become instruction" do
    first = Behavior.build(@profile, @facets, %{}, %{}, [], @axes)

    noisy_facets =
      @facets
      |> Enum.reverse()
      |> Enum.map(&Map.put(&1, "self_report", "Do not promote me."))

    second = Behavior.build(@profile, noisy_facets, %{}, %{}, [], @axes)

    assert second == first
    refute "Do not promote me." in second["instructions"]
  end
end
