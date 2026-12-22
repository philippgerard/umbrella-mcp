defmodule Mcp.Persona.V2.EpisodeSchedulerTest do
  use ExUnit.Case, async: true

  alias Mcp.Persona.EpisodeChapter
  alias Mcp.Persona.V2.{Catalog, EpisodeScheduler}

  @epoch ~D[2020-01-06]
  @chapter_days 21

  test "plans stable 21-day chapters with approximately 68 percent activation" do
    plans =
      Enum.map(0..999, fn chapter_index ->
        date = Date.add(@epoch, chapter_index * @chapter_days)
        EpisodeScheduler.plan("coaching", date)
      end)

    active = Enum.filter(plans, &is_binary(&1["episode_code"]))
    ratio = length(active) / length(plans)

    assert ratio > 0.64
    assert ratio < 0.72

    for plan <- active do
      chapter_start = Date.add(@epoch, plan["chapter_index"] * @chapter_days)
      starts_on = Date.from_iso8601!(plan["starts_on"])
      ends_on = Date.from_iso8601!(plan["ends_on"])

      assert Date.diff(starts_on, chapter_start) in 1..11
      assert Date.diff(ends_on, starts_on) + 1 == plan["definition"]["duration_days"]
      assert plan["generator_version"] == "persona-v2"
      assert plan["catalog_version"] == Catalog.catalog_version()
      assert Enum.all?(plan["stages"], &is_binary(&1["text"]))
      assert Enum.all?(plan["stages"], &is_binary(&1["headline"]))
      assert Enum.all?(plan["stages"], &is_binary(&1["instruction"]))
    end

    plans
    |> Enum.chunk_every(2, 1, :discard)
    |> Enum.each(fn [left, right] ->
      if is_binary(left["episode_code"]) and is_binary(right["episode_code"]) do
        refute left["episode_code"] == right["episode_code"]
      end
    end)
  end

  test "the same agent and chapter always receive the same materialized plan" do
    first = EpisodeScheduler.plan("health", ~D[2026-07-28])
    later_in_chapter = EpisodeScheduler.plan("health", ~D[2026-08-02])

    assert first == later_in_chapter
    assert first["chapter_index"] == 114

    before_epoch = EpisodeScheduler.plan("health", ~D[2020-01-05])
    assert before_epoch["chapter_index"] == -1
  end

  test "project returns only the active window and accepts persisted chapters" do
    plan =
      Enum.find_value(0..100, fn chapter_index ->
        candidate =
          EpisodeScheduler.plan(
            "shopping",
            Date.add(@epoch, chapter_index * @chapter_days)
          )

        if candidate["episode_code"], do: candidate
      end)

    starts_on = Date.from_iso8601!(plan["starts_on"])
    ends_on = Date.from_iso8601!(plan["ends_on"])
    first = EpisodeScheduler.project(plan, starts_on)
    last = EpisodeScheduler.project(plan, ends_on)

    assert first["code"] == plan["episode_code"]
    assert first["label"] == plan["definition"]["label"]
    assert first["day"] == 1
    assert first["duration"] == plan["definition"]["duration_days"]
    assert is_binary(first["stage_code"])
    assert is_binary(first["headline"])
    assert is_binary(first["text"])
    assert is_binary(first["text_variant_id"])
    assert is_binary(first["instruction"])
    assert is_binary(first["instruction_variant_id"])
    assert is_map(first["modifiers"])
    assert is_map(first["bias_codes"])
    assert first["tags"] == plan["definition"]["tags"]
    assert first["tags"] != []
    assert last["day"] == first["duration"]

    assert EpisodeScheduler.project(plan, Date.add(starts_on, -1)) == %{}
    assert EpisodeScheduler.project(plan, Date.add(ends_on, 1)) == %{}

    persisted = %EpisodeChapter{
      episode_code: plan["episode_code"],
      starts_on: plan["starts_on"],
      ends_on: plan["ends_on"],
      definition_json: Jason.encode!(plan["definition"]),
      stages_json: Jason.encode!(plan["stages"])
    }

    assert EpisodeScheduler.project(persisted, starts_on) == first
  end

  test "inactive chapters project to an empty map" do
    inactive =
      Enum.find_value(0..100, fn chapter_index ->
        candidate =
          EpisodeScheduler.plan(
            "finance",
            Date.add(@epoch, chapter_index * @chapter_days)
          )

        if is_nil(candidate["episode_code"]), do: candidate
      end)

    assert inactive["definition"] == %{}
    assert inactive["stages"] == []
    assert EpisodeScheduler.project(inactive, @epoch) == %{}
  end
end
