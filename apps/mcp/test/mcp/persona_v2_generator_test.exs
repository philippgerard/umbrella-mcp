defmodule Mcp.Persona.V2.GeneratorTest do
  use ExUnit.Case, async: true

  alias Mcp.Persona.Catalog, as: V1Catalog
  alias Mcp.Persona.V2.{Behavior, Catalog, Generator}

  @start_date ~D[2026-01-01]
  @agents ~w(health coaching finance shopping general_v2)
  @behavior_fields ~w(
    verbosity
    directness
    warmth
    humor_style
    humor_beats_max
    structure
    cadence
    reasoning_style
    social_posture
    signature_move
    opening_style
    alternatives
    question_mode
    reflection
  )

  setup_all do
    sequences =
      Map.new(@agents, fn agent ->
        {agent, generate_sequence(agent, 365)}
      end)

    {:ok, sequences: sequences}
  end

  test "the complete V2 catalog validates" do
    assert Catalog.validate!() == :ok
  end

  test "competent grouch is rare, dry-compatible, and excluded from safety profiles" do
    grouch = Catalog.facet("mood", "competent_grouch")
    dry_aside = Catalog.facet("quirk", "one_dry_aside")
    challenge = Catalog.facet("social", "respectful_challenge")

    assert length(Catalog.facets("mood")) == 8
    assert grouch["weight"] == 0.65
    assert Catalog.compatible?([grouch, dry_aside])
    refute Catalog.compatible?([grouch, challenge])
    assert Catalog.allowed_for_profile?(grouch, "general")
    refute Catalog.allowed_for_profile?(grouch, "health")
    refute Catalog.allowed_for_profile?(grouch, "finance")
  end

  test "generation is deterministic when persisted history order is reversed", %{
    sequences: sequences
  } do
    Enum.each(@agents, fn agent ->
      %{entries: entries, profile: profile} = sequences[agent]
      history = Enum.map(entries, &history_record/1)
      previous_axes = entries |> List.last() |> generated() |> Map.fetch!("axes")
      date = Date.add(@start_date, 365)

      forward =
        Generator.generate(agent, date, profile, history, %{}, previous_axes: previous_axes)

      reversed =
        Generator.generate(agent, date, profile, Enum.reverse(history), %{},
          previous_axes: previous_axes
        )

      assert reversed == forward
    end)
  end

  test "five facet codes have neither direct nor A-B-A repeats over a year", %{
    sequences: sequences
  } do
    Enum.each(sequences, fn {agent, %{entries: entries}} ->
      entries
      |> Enum.chunk_every(3, 1, :discard)
      |> Enum.each(fn [first, second, third] ->
        first_codes = facet_codes(first)
        second_codes = facet_codes(second)
        third_codes = facet_codes(third)

        Enum.each(Catalog.categories(), fn category ->
          refute second_codes[category] == first_codes[category],
                 "#{agent} repeated #{category} directly on #{second.date}"

          refute third_codes[category] == second_codes[category],
                 "#{agent} repeated #{category} directly on #{third.date}"

          refute third_codes[category] == first_codes[category],
                 "#{agent} repeated #{category} as A-B-A on #{third.date}"
        end)
      end)
    end)
  end

  test "a composition fingerprint does not repeat inside thirty calendar days", %{
    sequences: sequences
  } do
    Enum.each(sequences, fn {agent, %{entries: entries}} ->
      Enum.reduce(entries, [], fn entry, prior ->
        fingerprint = entry |> generated() |> Map.fetch!("fingerprint")

        recent =
          Enum.filter(prior, fn {date, _fingerprint} ->
            Date.diff(entry.date, date) <= 30
          end)

        refute Enum.any?(recent, fn {_date, prior_fingerprint} ->
                 prior_fingerprint == fingerprint
               end),
               "#{agent} repeated a composition fingerprint within 30 days on #{entry.date}"

        [{entry.date, fingerprint} | recent]
      end)
    end)
  end

  test "the visible narrative uses all five selected text variants", %{sequences: sequences} do
    Enum.each(sequences, fn {agent, %{entries: entries}} ->
      Enum.each(entries, fn entry ->
        output = generated(entry)
        facets = output["facets"]

        assert length(facets) == 5

        Enum.each(facets, fn facet ->
          assert String.contains?(output["headline"], facet["headline"]),
                 "#{agent} omitted #{facet["category"]} from its headline on #{entry.date}"

          assert String.contains?(output["self_report"], facet["text"]),
                 "#{agent} omitted #{facet["category"]} from its self-report on #{entry.date}"
        end)
      end)
    end)
  end

  test "visible headline and self-report do not repeat inside thirty calendar days", %{
    sequences: sequences
  } do
    Enum.each(sequences, fn {agent, %{entries: entries}} ->
      Enum.each(~w(headline self_report), fn field ->
        Enum.reduce(entries, [], fn entry, prior ->
          value = entry |> generated() |> Map.fetch!(field)

          recent =
            Enum.filter(prior, fn {date, _value} ->
              Date.diff(entry.date, date) <= 30
            end)

          refute Enum.any?(recent, fn {_date, prior_value} -> prior_value == value end),
                 "#{agent} repeated #{field} within 30 days on #{entry.date}"

          [{entry.date, value} | recent]
        end)
      end)
    end)
  end

  test "declared facet weights materially influence long-run selection", %{
    sequences: sequences
  } do
    entries = sequences["general_v2"].entries
    low_weight_code = "one_dry_aside"
    full_weight_codes = ~w(list_magnet question_polisher tidy_labels)

    assert Catalog.facet("quirk", low_weight_code)["weight"] == 0.7
    assert Enum.all?(full_weight_codes, &(Catalog.facet("quirk", &1)["weight"] == 1.0))

    low_weight_count = count_code(entries, "quirk", low_weight_code)
    full_weight_counts = Enum.map(full_weight_codes, &count_code(entries, "quirk", &1))
    full_weight_mean = Enum.sum(full_weight_counts) / length(full_weight_counts)

    assert low_weight_count < full_weight_mean * 0.85,
           "weight 0.7 selected #{low_weight_count} times versus #{full_weight_mean} for weight 1.0"
  end

  test "positive and negative soft compatibility scores alter pair frequency", %{
    sequences: sequences
  } do
    rows = code_rows(sequences["general_v2"].entries)

    {reflective, non_reflective} =
      Enum.split_with(rows, &(&1["mood"] in ~w(rain_on_glass wistful_margin)))

    reflective_story_rate = code_rate(reflective, "thinking", "story_thread")
    baseline_story_rate = code_rate(non_reflective, "thinking", "story_thread")

    assert reflective_story_rate > baseline_story_rate * 2.0,
           "positive reflective+narrative score produced no material pairing lift: #{reflective_story_rate} versus #{baseline_story_rate}"

    {formal, non_formal} =
      Enum.split_with(rows, &(&1["social"] == "formal_colleague"))

    formal_metaphor_rate = code_rate(formal, "quirk", "metaphor_in_pocket")
    baseline_metaphor_rate = code_rate(non_formal, "quirk", "metaphor_in_pocket")

    assert formal_metaphor_rate < baseline_metaphor_rate * 0.75,
           "negative formal+whimsical score did not materially suppress the pairing"
  end

  test "numeric episode bias strength changes deterministic selection" do
    stage = Catalog.episode("curiosity_trail")["stages"] |> List.first()
    declared_biases = stage["bias_codes"]
    zero_biases = Map.new(declared_biases, fn {code, _value} -> {code, 0.0} end)

    episode = %{
      "code" => "curiosity_trail",
      "stage_code" => stage["code"]
    }

    neutral =
      generate_sequence("bias_contract", 365, Map.put(episode, "bias_codes", zero_biases)).entries

    biased =
      generate_sequence("bias_contract", 365, Map.put(episode, "bias_codes", declared_biases)).entries

    neutral_count = count_code(neutral, "thinking", "exploratory_map")
    biased_count = count_code(biased, "thinking", "exploratory_map")

    assert declared_biases["exploratory_map"] == 0.20

    assert biased_count >= neutral_count + 5,
           "numeric bias selected exploratory_map #{neutral_count} -> #{biased_count} times"
  end

  test "every generated composition is compatible and allowed for its profile", %{
    sequences: sequences
  } do
    Enum.each(sequences, fn {agent, %{entries: entries, profile: profile}} ->
      Enum.each(entries, fn entry ->
        facets = entry |> generated() |> Map.fetch!("facets")

        assert Enum.map(facets, & &1["category"]) == Catalog.categories()
        assert Catalog.compatible?(facets), "#{agent} generated an incompatible composition"

        assert Enum.all?(facets, &Catalog.allowed_for_profile?(&1, profile)),
               "#{agent} generated a facet outside its profile"
      end)
    end)
  end

  test "all categories, facets, text variants, and instruction variants materialize", %{
    sequences: sequences
  } do
    selected =
      sequences["general_v2"].entries
      |> Enum.flat_map(&generated(&1)["facets"])

    assert selected |> Enum.map(& &1["category"]) |> MapSet.new() ==
             MapSet.new(Catalog.categories())

    Catalog.facets()
    |> Map.values()
    |> List.flatten()
    |> Enum.each(fn catalog_facet ->
      materialized =
        Enum.filter(selected, fn selected_facet ->
          selected_facet["category"] == catalog_facet["category"] and
            selected_facet["code"] == catalog_facet["code"]
        end)

      assert materialized != [],
             "facet #{catalog_facet["category"]}/#{catalog_facet["code"]} was never selected"

      expected_texts =
        catalog_facet["texts"]
        |> Enum.map(&{&1["headline"], &1["self_report"]})
        |> MapSet.new()

      actual_texts =
        materialized
        |> Enum.map(&{&1["headline"], &1["text"]})
        |> MapSet.new()

      assert actual_texts == expected_texts,
             "not every text variant materialized for #{catalog_facet["code"]}"

      expected_instructions = MapSet.new(catalog_facet["instructions"])

      actual_instructions =
        materialized
        |> Enum.map(& &1["instruction"])
        |> MapSet.new()

      assert actual_instructions == expected_instructions,
             "not every instruction variant materialized for #{catalog_facet["code"]}"
    end)
  end

  test "health and finance retain their mischief and zero-humor bounds", %{
    sequences: sequences
  } do
    Enum.each(~w(health finance), fn agent ->
      %{entries: entries, profile: profile} = sequences[agent]
      mischief_cap = profile["expression"]["mischief_cap"]

      assert profile["expression"]["humor_beats_max"] == 0

      Enum.each(entries, fn entry ->
        output = generated(entry)
        facets = output["facets"]
        behavior = Behavior.build(profile, facets, %{}, %{}, [], output["axes"])

        assert output["axes"]["mischief"] <= mischief_cap
        assert behavior["humor_beats_max"] == 0
        assert behavior["humor_style"] == "none"

        refute Enum.any?(facets, fn facet ->
                 facet["code"] == "bright_mischief" or
                   Enum.any?(facet["tags"] || [], &(&1 in ~w(cranky dry_humor)))
               end)
      end)
    end)
  end

  test "every profile has substantial visible behavior diversity", %{sequences: sequences} do
    minimum_distinct = %{
      "health" => 40,
      "finance" => 40,
      "coaching" => 60,
      "shopping" => 60,
      "general_v2" => 60
    }

    Enum.each(sequences, fn {agent, %{entries: entries, profile: profile}} ->
      distinct =
        entries
        |> Enum.map(fn entry ->
          output = generated(entry)

          profile
          |> Behavior.build(output["facets"], %{}, %{}, [], output["axes"])
          |> Map.take(@behavior_fields)
        end)
        |> MapSet.new()
        |> MapSet.size()

      assert distinct >= minimum_distinct[agent],
             "#{agent} produced only #{distinct} distinct behavior signatures"
    end)
  end

  defp generate_sequence(agent, day_count, episode \\ %{}) do
    profile = V1Catalog.profile(agent)

    {entries, _state} =
      Enum.map_reduce(0..(day_count - 1), {[], nil}, fn offset, {history, previous_axes} ->
        date = Date.add(@start_date, offset)

        output =
          Generator.generate(agent, date, profile, history, episode, previous_axes: previous_axes)

        entry = %{date: date, output: output}
        {entry, {[history_record(entry) | history], output["axes"]}}
      end)

    %{profile: profile, entries: entries}
  end

  defp history_record(entry) do
    output = generated(entry)

    %{
      "local_date" => Date.to_iso8601(entry.date),
      "facets" => output["facets"],
      "fingerprint" => output["fingerprint"]
    }
  end

  defp facet_codes(entry) do
    entry
    |> generated()
    |> Map.fetch!("facets")
    |> Map.new(&{&1["category"], &1["code"]})
  end

  defp code_rows(entries), do: Enum.map(entries, &facet_codes/1)

  defp code_rate(rows, category, code) do
    Enum.count(rows, &(&1[category] == code)) / length(rows)
  end

  defp count_code(entries, category, code) do
    Enum.count(entries, &(facet_codes(&1)[category] == code))
  end

  defp generated(%{output: output}), do: output
end
