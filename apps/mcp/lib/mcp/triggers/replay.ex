defmodule Mcp.Triggers.Replay do
  @moduledoc """
  Pure, effect-free trigger planning for isolated production-copy replays.

  `capture_event/2` applies the code-owned topic boundary and retains only its
  declared short scalar fields. `plan_event/3` and `plan_condition/3` consume
  explicit snapshots, evidence, metric results, and clocks. They never query a
  repository, fetch a metric, resolve the current action registry, enqueue an
  Oban job, execute an action, or mutate trigger state.

  Candidate maps intentionally omit the executable
  `"expected"`/`"fire"` envelope accepted by `Mcp.Triggers.FireJob`. They show
  that the data-dependent part of a trigger would reach the queue or action
  boundary; the live worker still owns definition drift, action-binding, lease,
  and final dedup/cooldown checks. Results are JSON-safe for deterministic
  manifest hashing.
  """

  alias Mcp.Triggers
  alias Mcp.Triggers.Topics

  @type scalar :: nil | boolean() | number() | String.t()
  @type captured_event :: %{
          required(:topic) => String.t(),
          required(:payload) => %{String.t() => scalar()},
          required(:subject) => String.t()
        }
  @type metric_result ::
          {:ok, number(), map()} | {:no_value, term()} | {:error, term()}

  @doc """
  Normalize one emitted event to its catalog-declared scalar disclosure.
  """
  @spec capture_event(String.t(), map()) ::
          {:ok, captured_event()} | {:error, :unknown_topic | :invalid_payload}
  def capture_event(topic, payload) when is_binary(topic) and is_map(payload) do
    case Topics.get(topic) do
      nil ->
        {:error, :unknown_topic}

      topic_def ->
        with {:ok, payload} <- stringify_keys(payload),
             bounded = Map.take(payload, topic_def["fields"]),
             true <- Enum.all?(bounded, fn {_field, value} -> scalar?(value) end) do
          {:ok,
           %{
             topic: topic,
             payload: bounded,
             subject: to_string(bounded[topic_def["subject"]] || "")
           }}
        else
          _ -> {:error, :invalid_payload}
        end
    end
  end

  def capture_event(_topic, _payload), do: {:error, :invalid_payload}

  @doc """
  Plan the emit-time decision for one trigger and one captured event.

  The caller supplies retained fire-history and pending Oban-uniqueness evidence
  explicitly. A `"would_enqueue"` decision means the live emit path would
  attempt the durable insert before the worker's later drift and lease checks.
  """
  @spec plan_event(map(), captured_event(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def plan_event(
        trigger,
        %{topic: topic, payload: payload, subject: subject},
        opts
      )
      when is_map(trigger) and is_binary(topic) and is_map(payload) and is_binary(subject) and
             is_list(opts) do
    now = Keyword.fetch!(opts, :now)
    subject_fired? = Keyword.fetch!(opts, :subject_fired?)
    queue_conflict? = Keyword.fetch!(opts, :queue_conflict?)

    unless match?(%DateTime{}, now) and is_boolean(subject_fired?) and is_boolean(queue_conflict?) do
      raise ArgumentError, "invalid replay evidence"
    end

    cond do
      trigger["enabled"] != true ->
        {:skip, :disabled}

      trigger["kind"] != "event" ->
        {:skip, :not_event}

      trigger["event_topic"] != topic ->
        {:skip, :topic_mismatch}

      not Triggers.filters_match?(trigger["filters"] || [], payload) ->
        {:skip, :filters}

      trigger["once_per_subject"] == true and subject != "" and subject_fired? ->
        {:skip, :already_fired}

      in_cooldown?(trigger, now) ->
        {:skip, :cooldown}

      queue_conflict? ->
        {:skip, :queue_conflict}

      true ->
        {:candidate,
         %{
           kind: :event,
           decision: :would_enqueue,
           trigger_id: trigger["id"],
           trigger_name: trigger["name"],
           topic: topic,
           subject: subject,
           action: trigger["action"],
           action_kind: trigger["action_kind"],
           action_fingerprint: trigger["action_fingerprint"],
           rendered: Triggers.render_template(trigger["payload_template"] || "", topic, payload),
           snapshot: payload
         }}
    end
    |> public_plan()
  rescue
    _ -> {:error, "invalid_input"}
  end

  def plan_event(_trigger, _event, _opts), do: {:error, "invalid_input"}

  @doc """
  Plan one condition evaluation from an already materialized metric result.

  Passing the metric result in is intentional: replay must not make implicit
  local or remote reads, and time-dependent metrics can be sampled against the
  same frozen clock in both comparison runs.
  """
  @spec plan_condition(map(), metric_result(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def plan_condition(trigger, metric_result, opts) when is_map(trigger) and is_list(opts) do
    now = Keyword.fetch!(opts, :now)

    unless match?(%DateTime{}, now), do: raise(ArgumentError, "invalid replay clock")

    cond do
      trigger["enabled"] != true -> {:skip, :disabled}
      trigger["kind"] != "condition" -> {:skip, :not_condition}
      true -> do_plan_condition(trigger, metric_result, now)
    end
    |> public_plan()
  rescue
    _ -> {:error, "invalid_input"}
  end

  def plan_condition(_trigger, _metric_result, _opts), do: {:error, "invalid_input"}

  defp do_plan_condition(trigger, {:no_value, reason}, _now) do
    {:no_value,
     %{
       kind: :condition,
       trigger_id: trigger["id"],
       reason: bounded_detail(reason),
       next_state: trigger["state"],
       would_advance_poll?: true
     }}
  end

  defp do_plan_condition(trigger, {:error, reason}, _now) do
    {:metric_error,
     %{
       kind: :condition,
       trigger_id: trigger["id"],
       reason: bounded_detail(reason),
       next_state: trigger["state"],
       would_advance_poll?: true
     }}
  end

  defp do_plan_condition(trigger, {:ok, value, extra}, now)
       when is_number(value) and is_map(extra) do
    fields = condition_payload(trigger, value, extra)
    subject = condition_subject(trigger)
    matched? = condition_matches?(value, trigger["op"], trigger["threshold"])

    base = %{
      kind: :condition,
      trigger_id: trigger["id"],
      trigger_name: trigger["name"],
      value: to_string(value),
      matched?: matched?,
      previous_state: trigger["state"],
      snapshot: fields,
      subject: subject,
      would_advance_poll?: true
    }

    cond do
      matched? and trigger["state"] == "ok" and in_cooldown?(trigger, now) ->
        {:transition,
         Map.merge(base, %{
           decision: :cooldown_suppressed_edge,
           next_state: "firing"
         })}

      matched? and trigger["state"] == "ok" ->
        {:candidate, condition_candidate(trigger, base, fields, :edge)}

      matched? and refire_due?(trigger, now) and in_cooldown?(trigger, now) ->
        {:hold,
         Map.merge(base, %{
           decision: :cooldown_suppressed_refire,
           next_state: "firing"
         })}

      matched? and refire_due?(trigger, now) ->
        {:candidate, condition_candidate(trigger, base, fields, :refire)}

      not matched? and trigger["state"] == "firing" ->
        {:transition, Map.merge(base, %{decision: :rearm, next_state: "ok"})}

      matched? ->
        {:hold, Map.merge(base, %{decision: :already_firing, next_state: trigger["state"]})}

      true ->
        {:hold, Map.merge(base, %{decision: :condition_false, next_state: trigger["state"]})}
    end
  end

  defp do_plan_condition(_trigger, _metric_result, _now), do: {:skip, :invalid_metric_result}

  defp public_plan({:skip, reason}) when reason in [:invalid_input, :invalid_metric_result],
    do: {:error, Atom.to_string(reason)}

  defp public_plan({outcome, plan}) when is_atom(outcome) and is_map(plan) do
    decision = Map.get(plan, :decision, outcome)

    plan =
      plan
      |> Map.put(:decision, decision)
      |> Map.put(:outcome, outcome)
      |> json_safe()

    {:ok, plan}
  end

  defp public_plan({:skip, reason}) when is_atom(reason) do
    {:ok, %{"decision" => Atom.to_string(reason), "outcome" => "skip"}}
  end

  defp condition_candidate(trigger, base, fields, reason) do
    Map.merge(base, %{
      decision: reason,
      next_state: "firing",
      requires_edge_claim?: reason == :edge,
      action: trigger["action"],
      action_kind: trigger["action_kind"],
      action_fingerprint: trigger["action_fingerprint"],
      rendered: render_fields(trigger["payload_template"] || "", fields)
    })
  end

  defp condition_matches?(value, op, threshold) do
    Triggers.filters_match?(
      [%{"field" => "value", "op" => op, "value" => threshold}],
      %{"value" => value}
    )
  end

  defp condition_payload(trigger, value, extra) do
    %{
      "metric" => trigger["metric"],
      "value" => to_string(value),
      "threshold" => trigger["threshold"],
      "op" => trigger["op"]
    }
    |> Map.merge(stringify_values(trigger["metric_args"] || %{}))
    |> Map.merge(stringify_values(extra))
  end

  defp condition_subject(trigger) do
    case Map.values(trigger["metric_args"] || %{}) do
      [] -> trigger["metric"]
      values -> Enum.map_join(values, ",", &to_string/1)
    end
  end

  defp render_fields(template, fields) do
    Enum.reduce(fields, template, fn {field, value}, rendered ->
      String.replace(rendered, "{{#{field}}}", to_string(value || ""))
    end)
  end

  defp in_cooldown?(
         %{"cooldown_minutes" => minutes, "last_fired_at" => last_fired_at},
         now
       )
       when is_integer(minutes) and minutes > 0 and is_binary(last_fired_at) do
    case parse_sqlite_datetime(last_fired_at) do
      nil -> false
      fired_at -> DateTime.diff(now, fired_at, :minute) < minutes
    end
  end

  defp in_cooldown?(_trigger, _now), do: false

  defp refire_due?(
         %{
           "state" => "firing",
           "refire_after_hours" => hours,
           "last_fired_at" => last_fired_at
         },
         now
       )
       when is_integer(hours) and is_binary(last_fired_at) do
    case parse_sqlite_datetime(last_fired_at) do
      nil -> false
      fired_at -> DateTime.diff(now, fired_at, :hour) >= hours
    end
  end

  defp refire_due?(_trigger, _now), do: false

  defp parse_sqlite_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(String.replace(value, " ", "T") <> "Z") do
      {:ok, datetime, _offset} -> datetime
      _ -> nil
    end
  end

  defp bounded_detail(value), do: value |> to_string() |> String.slice(0, 300)

  defp stringify_keys(payload) do
    {:ok, Map.new(payload, fn {key, value} -> {to_string(key), value} end)}
  rescue
    _ -> {:error, :invalid_payload}
  end

  defp stringify_values(map) do
    Map.new(map, fn {key, value} -> {to_string(key), value} end)
  end

  defp json_safe(value) when is_map(value) do
    Map.new(value, fn {key, item} -> {to_string(key), json_safe(item)} end)
  end

  defp json_safe(value) when is_list(value), do: Enum.map(value, &json_safe/1)
  defp json_safe(value) when is_boolean(value) or is_nil(value), do: value
  defp json_safe(value) when is_atom(value), do: Atom.to_string(value)

  defp json_safe(value)
       when is_binary(value) or is_number(value),
       do: value

  defp scalar?(value),
    do: is_nil(value) or is_boolean(value) or is_number(value) or is_binary(value)
end
