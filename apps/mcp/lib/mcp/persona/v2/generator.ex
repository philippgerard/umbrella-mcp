defmodule Mcp.Persona.V2.Generator do
  @moduledoc """
  Factorized deterministic generator for new Persona V2 daily snapshots.

  The generator composes five separately stored, compatibility-checked trusted
  facets, an optional persisted multi-day episode, a small prior-day
  carry-over, a transparent local-calendar influence, and bounded
  deterministic jitter. It never reads provider data, conversation text, or an
  external model.
  """

  alias Mcp.Persona.Catalog, as: V1Catalog
  alias Mcp.Persona.Generator, as: AxisMath
  alias Mcp.Persona.V2.{Catalog, NoveltyScheduler}

  @version "persona-v2"
  @axes ~w(valence energy focus patience warmth mischief)
  @carryover_weight 0.20
  @carryover_cap 0.08
  @daily_jitter 0.02
  @phase_jitter 0.02

  def version, do: @version
  def axes, do: @axes

  @doc """
  Generate a complete V2 snapshot payload.

  `history` contains persisted V2 compositions and `episode` is the exact
  episode stage projected from a persisted chapter. `previous_axes` may be a V1
  or V2 daily axis map.
  """
  def generate(agent_id, %Date{} = date, profile, history, episode, opts \\ []) do
    seed = seed(agent_id, date, profile)
    selection = NoveltyScheduler.select(agent_id, date, profile, history, episode)
    facets = selection["facets"]
    carryover = carryover(Keyword.get(opts, :previous_axes), profile["baseline"])
    intrinsic = intrinsic_influence(date)

    facet_delta =
      facets
      |> Enum.map(& &1["modifiers"])
      |> AxisMath.sum_modifiers(0.30)

    episode_delta =
      episode
      |> Map.get("modifiers", %{})
      |> cap_modifiers(0.15)

    variation =
      @axes
      |> Map.new(fn axis ->
        value =
          number(facet_delta[axis]) +
            number(episode_delta[axis]) +
            number(carryover[axis]) +
            number(intrinsic["effect"][axis]) +
            signed(seed, "daily:#{axis}", @daily_jitter)

        {axis, Float.round(value, 4)}
      end)

    axes = apply_daily_variation(profile, variation)
    {headline, self_report} = narrative(facets, episode)

    archetype = %{
      "code" => "factorized_v2",
      "label" => headline,
      "text" => self_report,
      "instruction" =>
        "Express the persisted V2 facets as presentation style only; useful help remains primary.",
      "intrinsic_influences" => [intrinsic]
    }

    %{
      "seed" => seed,
      "generator_version" => @version,
      "catalog_version" => Catalog.catalog_version(),
      "scheduler_version" => NoveltyScheduler.version(),
      "archetype" => archetype,
      "headline" => headline,
      "self_report" => self_report,
      "facets" => facets,
      "episode" => episode,
      "fingerprint" => selection["fingerprint"],
      "selection_trace" => selection["trace"],
      "intrinsic_influences" => [intrinsic],
      "axes" => axes,
      "phases" => generated_phases(seed),
      "carryover" => carryover
    }
  end

  defp apply_daily_variation(profile, variation) do
    baseline = profile["baseline"]
    expression = profile["expression"]
    cap = expression_cap(expression)

    @axes
    |> Map.new(fn axis ->
      value = number(baseline[axis]) + number(variation[axis]) * cap
      {axis, clamp_axis(axis, value)}
    end)
    |> cap_mischief(expression)
  end

  defp carryover(nil, _baseline), do: zero_axes()

  defp carryover(previous_axes, baseline) do
    Map.new(@axes, fn axis ->
      value = (number(previous_axes[axis]) - number(baseline[axis])) * @carryover_weight
      {axis, value |> min(@carryover_cap) |> max(-@carryover_cap) |> Float.round(4)}
    end)
  end

  defp intrinsic_influence(date) do
    case Date.day_of_week(date) do
      day when day in [6, 7] ->
        %{
          "code" => "weekend",
          "source" => "local_calendar",
          "description" => "The local date falls on a weekend.",
          "effect" => zero_axes() |> Map.merge(%{"energy" => -0.03, "patience" => 0.03})
        }

      5 ->
        %{
          "code" => "friday",
          "source" => "local_calendar",
          "description" => "The local date is Friday.",
          "effect" => zero_axes() |> Map.merge(%{"valence" => 0.02, "mischief" => 0.01})
        }

      _ ->
        %{
          "code" => "weekday",
          "source" => "local_calendar",
          "description" => "The local date falls on a regular weekday.",
          "effect" => zero_axes() |> Map.put("focus", 0.02)
        }
    end
  end

  defp narrative(facets, episode) do
    headline_parts =
      Enum.map(facets, &(&1["headline"] || &1["label"])) ++
        if(map_size(episode) > 0, do: [episode["headline"]], else: [])

    texts =
      Enum.map(facets, & &1["text"]) ++
        if(map_size(episode) > 0, do: [episode["text"]], else: [])

    headline = headline_parts |> Enum.reject(&is_nil/1) |> Enum.join(" · ") |> truncate(160)

    self_report =
      texts
      |> Enum.reject(&is_nil/1)
      |> Enum.join(" ")
      |> truncate(500)

    {headline, self_report}
  end

  defp generated_phases(seed) do
    Enum.map(V1Catalog.phases(), fn phase ->
      modifiers =
        Map.new(@axes, fn axis ->
          value =
            number(phase["modifiers"][axis]) +
              signed(seed, "phase:#{phase["code"]}:#{axis}", @phase_jitter)

          {axis, value |> min(0.30) |> max(-0.30) |> Float.round(4)}
        end)

      Map.put(phase, "modifiers", modifiers)
    end)
  end

  defp cap_modifiers(modifiers, cap) do
    Map.new(@axes, fn axis ->
      {axis, number(modifiers[axis]) |> min(cap) |> max(-cap) |> Float.round(4)}
    end)
  end

  defp seed(agent_id, date, profile) do
    [
      @version,
      Catalog.catalog_version(),
      Catalog.profile_version(),
      NoveltyScheduler.version(),
      profile["profile_version"],
      agent_id,
      Date.to_iso8601(date)
    ]
    |> Enum.join("|")
    |> digest()
  end

  defp signed(seed, label, amplitude), do: (unit(seed, label) * 2.0 - 1.0) * amplitude

  defp unit(seed, label) do
    <<value::unsigned-integer-size(64), _::binary>> =
      :crypto.hash(:sha256, "#{seed}|#{label}")

    value / 18_446_744_073_709_551_615
  end

  defp digest(value),
    do: :crypto.hash(:sha256, value) |> Base.encode16(case: :lower)

  defp expression_cap(expression) do
    expression
    |> Map.get("expression_cap", 1.0)
    |> number()
    |> min(1.0)
    |> max(0.0)
  end

  defp cap_mischief(axes, expression) do
    cap = expression |> Map.get("mischief_cap", 1.0) |> number()
    Map.update!(axes, "mischief", &min(&1, cap))
  end

  defp clamp_axis("valence", value), do: rounded(value, -1.0, 1.0)
  defp clamp_axis(_axis, value), do: rounded(value, 0.0, 1.0)

  defp rounded(value, min_value, max_value),
    do: value |> min(max_value) |> max(min_value) |> Float.round(4)

  defp truncate(value, max_bytes) when byte_size(value) <= max_bytes, do: value

  defp truncate(value, max_bytes) do
    value
    |> String.slice(0, max_bytes - 1)
    |> String.trim_trailing()
    |> Kernel.<>("…")
  end

  defp zero_axes, do: Map.new(@axes, &{&1, 0.0})

  defp number(value) when is_integer(value), do: value * 1.0
  defp number(value) when is_float(value), do: value
  defp number(_value), do: 0.0
end
