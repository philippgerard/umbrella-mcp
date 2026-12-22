defmodule Mcp.Persona.V2.EpisodeScheduler do
  @moduledoc """
  Pure deterministic planner and projector for Persona V2 multi-day episodes.

  Time is divided into fixed 21-day chapters. Each chapter independently
  decides whether its one catalog episode is active, while a hash-ranked
  shuffle bag distributes episode codes evenly and avoids a duplicate at bag
  boundaries. The resulting plan snapshots its exact stage variants before it
  is persisted by the Persona context.
  """

  alias Mcp.Persona.EpisodeChapter
  alias Mcp.Persona.V2.Catalog

  @epoch ~D[2020-01-06]
  @chapter_days 21
  @activation_basis_points 6_800
  @activation_scale 10_000
  @generator_version "persona-v2"
  @atom_keys %{
    "bias_codes" => :bias_codes,
    "code" => :code,
    "definition" => :definition,
    "ends_on" => :ends_on,
    "episode_code" => :episode_code,
    "headline" => :headline,
    "instruction" => :instruction,
    "instruction_variant_id" => :instruction_variant_id,
    "label" => :label,
    "modifiers" => :modifiers,
    "offset" => :offset,
    "stages" => :stages,
    "starts_on" => :starts_on,
    "tags" => :tags,
    "text" => :text,
    "text_variant_id" => :text_variant_id
  }

  @doc """
  Return the persistable logical episode plan for the chapter containing `date`.

  An inactive chapter has `nil` episode and date fields, an empty definition,
  and no stages. Active plans contain fully materialized text and instruction
  variants so later catalog changes cannot rewrite the episode.
  """
  def plan(agent_id, %Date{} = date) when is_binary(agent_id) and byte_size(agent_id) > 0 do
    episodes = Catalog.episodes()
    validate_catalog!(episodes)

    chapter_index = chapter_index(date)
    chapter_start = Date.add(@epoch, chapter_index * @chapter_days)
    catalog_version = Catalog.catalog_version()

    seed =
      digest(
        Enum.join(
          [
            @generator_version,
            "episode-chapter-v2",
            catalog_version,
            agent_id,
            Integer.to_string(chapter_index)
          ],
          "|"
        )
      )

    base = %{
      "chapter_index" => chapter_index,
      "episode_code" => nil,
      "starts_on" => nil,
      "ends_on" => nil,
      "seed" => seed,
      "generator_version" => @generator_version,
      "catalog_version" => catalog_version,
      "definition" => %{},
      "stages" => []
    }

    if index(seed, "activation", @activation_scale) < @activation_basis_points do
      episode = episode_for_chapter(agent_id, chapter_index, episodes, catalog_version)
      start_day = 2 + index(seed, "start-day", 11)
      starts_on = Date.add(chapter_start, start_day - 1)
      duration = Map.fetch!(episode, "duration_days")
      ends_on = Date.add(starts_on, duration - 1)

      Map.merge(base, %{
        "episode_code" => episode["code"],
        "starts_on" => Date.to_iso8601(starts_on),
        "ends_on" => Date.to_iso8601(ends_on),
        "definition" => Map.drop(episode, ["stages"]),
        "stages" => materialize_stages(episode, seed)
      })
    else
      base
    end
  end

  def plan(_agent_id, %Date{}), do: raise(ArgumentError, "agent_id must be a non-empty string")

  @doc """
  Project an active plan or persisted `EpisodeChapter` for `date`.

  Returns an empty map when the chapter has no episode or the date lies outside
  its episode window.
  """
  def project(%EpisodeChapter{} = chapter, %Date{} = date) do
    project(
      %{
        "episode_code" => chapter.episode_code,
        "starts_on" => chapter.starts_on,
        "ends_on" => chapter.ends_on,
        "definition" => Jason.decode!(chapter.definition_json),
        "stages" => Jason.decode!(chapter.stages_json)
      },
      date
    )
  end

  def project(plan, %Date{} = date) when is_map(plan) do
    episode_code = value(plan, "episode_code")
    starts_on = value(plan, "starts_on")
    ends_on = value(plan, "ends_on")

    if is_binary(episode_code) and not is_nil(starts_on) and not is_nil(ends_on) do
      start_date = parse_date!(starts_on)
      end_date = parse_date!(ends_on)

      if Date.compare(date, start_date) in [:eq, :gt] and
           Date.compare(date, end_date) in [:eq, :lt] do
        definition = value(plan, "definition") || %{}
        stages = value(plan, "stages") || []
        day = Date.diff(date, start_date) + 1
        duration = Date.diff(end_date, start_date) + 1
        stage = stage_for_day!(stages, day)

        %{
          "code" => episode_code,
          "label" => value(definition, "label"),
          "headline" => value(stage, "headline"),
          "stage_code" => value(stage, "code"),
          "day" => day,
          "duration" => duration,
          "text" => value(stage, "text"),
          "text_variant_id" => value(stage, "text_variant_id"),
          "instruction" => value(stage, "instruction"),
          "instruction_variant_id" => value(stage, "instruction_variant_id"),
          "modifiers" => value(stage, "modifiers") || %{},
          "bias_codes" => value(stage, "bias_codes") || %{},
          "tags" => value(definition, "tags") || []
        }
      else
        %{}
      end
    else
      %{}
    end
  end

  defp episode_for_chapter(agent_id, chapter_index, episodes, catalog_version) do
    count = length(episodes)
    bag_index = floor_div(chapter_index, count)
    slot = positive_mod(chapter_index, count)

    agent_id
    |> episode_bag(bag_index, episodes, catalog_version)
    |> Enum.at(slot)
  end

  defp episode_bag(agent_id, bag_index, episodes, catalog_version) do
    namespace =
      Enum.join(
        [
          @generator_version,
          "episode-bag-v2",
          catalog_version,
          agent_id,
          Integer.to_string(bag_index)
        ],
        "|"
      )

    previous_namespace =
      Enum.join(
        [
          @generator_version,
          "episode-bag-v2",
          catalog_version,
          agent_id,
          Integer.to_string(bag_index - 1)
        ],
        "|"
      )

    last = Enum.min_by(episodes, &rank(namespace, "last", &1["code"]))
    previous_last = Enum.min_by(episodes, &rank(previous_namespace, "last", &1["code"]))

    first =
      episodes
      |> Enum.reject(&(&1["code"] in [last["code"], previous_last["code"]]))
      |> Enum.min_by(&rank(namespace, "first", &1["code"]))

    middle =
      episodes
      |> Enum.reject(&(&1["code"] in [first["code"], last["code"]]))
      |> Enum.sort_by(&rank(namespace, "middle", &1["code"]))

    [first | middle] ++ [last]
  end

  defp materialize_stages(episode, seed) do
    episode["stages"]
    |> Enum.sort_by(& &1["offset"])
    |> Enum.map(fn stage ->
      text =
        Enum.min_by(stage["texts"], fn text ->
          rank(seed, "stage:#{stage["code"]}:text", text["code"])
        end)

      instruction =
        Enum.min_by(stage["instructions"], fn instruction ->
          rank(seed, "stage:#{stage["code"]}:instruction", instruction)
        end)

      stage
      |> Map.drop(["texts", "instructions"])
      |> Map.put("text_variant_id", text["code"])
      |> Map.put("headline", text["headline"])
      |> Map.put("text", text["self_report"])
      |> Map.put("instruction_variant_id", digest(instruction) |> binary_part(0, 12))
      |> Map.put("instruction", instruction)
    end)
  end

  defp stage_for_day!(stages, day) do
    offset = day - 1

    stages
    |> Enum.filter(&(value(&1, "offset") <= offset))
    |> Enum.max_by(&value(&1, "offset"), fn ->
      raise ArgumentError, "episode has no stage for day #{day}"
    end)
  end

  defp chapter_index(date), do: date |> Date.diff(@epoch) |> floor_div(@chapter_days)

  defp floor_div(value, divisor) do
    quotient = div(value, divisor)

    if rem(value, divisor) < 0 do
      quotient - 1
    else
      quotient
    end
  end

  defp positive_mod(value, divisor) do
    remainder = rem(value, divisor)
    if remainder < 0, do: remainder + divisor, else: remainder
  end

  defp validate_catalog!(episodes) when length(episodes) < 3 do
    raise ArgumentError, "Persona V2 episode shuffle bag requires at least three episodes"
  end

  defp validate_catalog!(episodes) do
    codes = Enum.map(episodes, & &1["code"])

    if length(codes) != length(Enum.uniq(codes)) do
      raise ArgumentError, "Persona V2 episode codes must be unique"
    end

    Enum.each(episodes, fn episode ->
      duration = episode["duration_days"]
      stages = episode["stages"]

      unless is_integer(duration) and duration > 0 and is_list(stages) and stages != [] do
        raise ArgumentError, "Persona V2 episodes require a positive duration and stages"
      end

      unless Enum.all?(stages, &valid_stage?(&1, duration)) do
        raise ArgumentError, "Persona V2 episode stages must fit their episode duration"
      end
    end)
  end

  defp valid_stage?(stage, duration) do
    is_integer(stage["offset"]) and stage["offset"] >= 0 and stage["offset"] < duration and
      is_list(stage["texts"]) and stage["texts"] != [] and
      is_list(stage["instructions"]) and stage["instructions"] != []
  end

  defp parse_date!(%Date{} = date), do: date
  defp parse_date!(date) when is_binary(date), do: Date.from_iso8601!(date)

  defp value(map, key), do: Map.get(map, key) || Map.get(map, Map.fetch!(@atom_keys, key))

  defp index(seed, label, count) do
    <<value::unsigned-integer-size(64), _::binary>> =
      :crypto.hash(:sha256, "#{seed}|#{label}")

    rem(value, count)
  end

  defp rank(seed, namespace, value), do: digest("#{seed}|#{namespace}|#{value}")

  defp digest(value),
    do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)
end
