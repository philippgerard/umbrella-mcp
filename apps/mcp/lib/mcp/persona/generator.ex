defmodule Mcp.Persona.Generator do
  @moduledoc """
  Deterministic local generator for immutable daily persona snapshots.

  The seed depends only on the canonical project-agent id, local date, and
  generator version. Persisted prior-day state contributes a deliberately small
  carry-over; no external provider or conversation content is consulted.
  """

  alias Mcp.Persona.Catalog

  @version "persona-v1"
  @axes ~w(valence energy focus patience warmth mischief)
  @hangover_cooldown_days 7
  @carryover_weight 0.25
  @daily_jitter 0.05
  @phase_jitter 0.02

  def version, do: @version
  def axes, do: @axes

  def generate(agent_id, %Date{} = date, profile, opts \\ []) do
    seed = seed(agent_id, date)
    baseline = profile["baseline"]
    recent_codes = Keyword.get(opts, :recent_codes, [])
    previous_axes = Keyword.get(opts, :previous_axes)
    archetype = choose_archetype(seed, recent_codes)
    carryover = carryover(previous_axes, baseline)
    expression = profile["expression"]
    expression_cap = expression_cap(expression)

    axes =
      Map.new(@axes, fn axis ->
        variation =
          number(archetype["modifiers"][axis]) +
            number(carryover[axis]) +
            signed(seed, "daily:#{axis}", @daily_jitter)

        value = number(baseline[axis]) + variation * expression_cap

        {axis, clamp_axis(axis, value)}
      end)
      |> cap_mischief(expression)

    %{
      "seed" => seed,
      "generator_version" => @version,
      "archetype" => archetype,
      "axes" => axes,
      "phases" => generated_phases(seed),
      "carryover" => carryover
    }
  end

  def apply_modifiers(axes, modifiers, expression \\ %{}) do
    expression_cap = expression_cap(expression)

    Map.new(@axes, fn axis ->
      value = number(axes[axis]) + number(modifiers[axis]) * expression_cap
      {axis, clamp_axis(axis, value)}
    end)
    |> cap_mischief(expression)
  end

  def sum_modifiers(modifier_maps, cap \\ 0.25) when is_list(modifier_maps) do
    Map.new(@axes, fn axis ->
      sum = Enum.reduce(modifier_maps, 0.0, &(number(&1[axis]) + &2))
      {axis, min(max(sum, -cap), cap)}
    end)
  end

  defp seed(agent_id, date) do
    :crypto.hash(:sha256, "#{@version}|#{agent_id}|#{Date.to_iso8601(date)}")
    |> Base.encode16(case: :lower)
  end

  defp choose_archetype(seed, recent_codes) do
    archetypes = Catalog.archetypes()
    start = index(seed, "archetype", length(archetypes))

    0..(length(archetypes) - 1)
    |> Enum.map(&Enum.at(archetypes, rem(start + &1, length(archetypes))))
    |> Enum.find(List.first(archetypes), &allowed_archetype?(&1, recent_codes))
  end

  defp allowed_archetype?(archetype, recent_codes) do
    code = archetype["code"]
    last_two = Enum.take(recent_codes, 2)
    recent_hangover = Enum.take(recent_codes, @hangover_cooldown_days)

    not (length(last_two) == 2 and Enum.all?(last_two, &(&1 == code))) and
      not (code == "fictional_hangover" and code in recent_hangover)
  end

  defp carryover(nil, _baseline), do: zero_axes()

  defp carryover(previous_axes, baseline) do
    Map.new(@axes, fn axis ->
      delta = (number(previous_axes[axis]) - number(baseline[axis])) * @carryover_weight
      {axis, Float.round(delta, 4)}
    end)
  end

  defp generated_phases(seed) do
    Enum.map(Catalog.phases(), fn phase ->
      modifiers =
        Map.new(@axes, fn axis ->
          value =
            number(phase["modifiers"][axis]) +
              signed(seed, "phase:#{phase["code"]}:#{axis}", @phase_jitter)

          {axis, Float.round(min(max(value, -0.30), 0.30), 4)}
        end)

      Map.put(phase, "modifiers", modifiers)
    end)
  end

  defp index(seed, label, count) do
    floor(unit(seed, label) * count)
    |> min(count - 1)
  end

  defp signed(seed, label, amplitude), do: (unit(seed, label) * 2.0 - 1.0) * amplitude

  defp unit(seed, label) do
    <<value::unsigned-integer-size(32), _::binary>> =
      :crypto.hash(:sha256, "#{seed}|#{label}")

    value / 4_294_967_295
  end

  defp cap_mischief(axes, expression) do
    cap = expression |> Map.get("mischief_cap", 1.0) |> number()
    Map.update!(axes, "mischief", &min(&1, cap))
  end

  defp expression_cap(expression) do
    expression
    |> Map.get("expression_cap", 1.0)
    |> number()
    |> min(1.0)
    |> max(0.0)
  end

  defp clamp_axis("valence", value), do: rounded(value, -1.0, 1.0)
  defp clamp_axis(_axis, value), do: rounded(value, 0.0, 1.0)

  defp rounded(value, min_value, max_value),
    do: value |> min(max_value) |> max(min_value) |> Float.round(4)

  defp zero_axes, do: Map.new(@axes, &{&1, 0.0})

  defp number(value) when is_integer(value), do: value * 1.0
  defp number(value) when is_float(value), do: value
  defp number(_value), do: 0.0
end
