defmodule Mcp.Triggers do
  @moduledoc """
  Cross-context trigger rules: IF a domain event (or, later, a polled
  condition) matches THEN fire one allowlisted action — the event-driven
  sibling of the cron context ("a trigger is a cron job whose schedule is an
  event"). The umbrella detects and audits; the intelligence lives in whatever
  the action wakes (the built-in `prompt` action = one external-agent turn).

  IF side: `emit/2` is called by contexts at meaningful moments with a topic
  from the code-owned catalog (`Mcp.Triggers.Topics`) and a payload of short
  scalars. Enabled triggers on that topic evaluate their flat AND filter list;
  matches enqueue a durable Oban `FireJob` (deploys are routine — an in-memory
  dispatch would drop events). `once_per_subject` dedups by the topic's
  subject field (a reprocessed document re-emits but does not re-fire);
  `cooldown_minutes` floors consecutive fires.

  THEN side: the cron action registry (built-in `prompt` → agent /wake, plus
  any operator `ACTIONS`) extended with a triggers-local built-in `notify`
  (owner push via the approvals Notifier). `{{field}}` template interpolation
  is limited to the topic's declared whitelist — never document body text; the
  woken agent fetches content itself (the prompt-injection boundary).

  Outcomes land in `trigger_fires` (pruned per trigger) + last_* columns on
  the trigger; the owner is notified on error transitions and recovery only
  (cron's anti-flood pattern). Fires broadcast on PubSub "triggers:updates".
  """
  require Logger

  alias Mcp.Approvals.Target
  alias Mcp.Repos.Triggers, as: Repo
  alias Mcp.Triggers.{Replay, Topics}

  @kinds ~w(event condition)
  @filter_ops ~w(eq neq contains gt gte lt lte)
  @condition_ops ~w(eq neq gt gte lt lte)
  @fire_history_limit 100
  @default_poll_minutes 15
  @max_poll_minutes 1440
  # Action execution is bounded at 300s. A longer durable lease keeps an
  # abruptly terminated worker from immediately overlapping a replacement,
  # while still allowing a snoozed job to recover an orphaned claim.
  @fire_claim_lease_seconds 660
  @fire_claim_retry_seconds 5
  @notify_action %{
    "name" => "notify",
    "type" => "notify",
    "description" =>
      "Push the rendered payload to the owner notification webhook (NOTIFY_WEBHOOK_URL)."
  }

  def filter_ops, do: @filter_ops
  def condition_ops, do: @condition_ops

  # ── actions (THEN side) ─────────────────────────────────────────────────────

  @doc "Actions a trigger may fire: the cron registry plus the built-in notify."
  @spec available_actions() :: [map()]
  def available_actions do
    actions = Mcp.Cron.Actions.list()

    if Enum.any?(actions, &(&1["name"] == "notify")),
      do: actions,
      else: actions ++ [@notify_action]
  end

  defp action_available?(name), do: Enum.any?(available_actions(), &(&1["name"] == name))

  defp run_action("notify", payload) do
    Mcp.Approvals.Notifier.notify(payload)
    {"ok", "notified"}
  end

  defp run_action(name, payload), do: Mcp.Cron.Actions.run(name, payload)

  @doc false
  def action_binding("notify") do
    material = %{
      "name" => "notify",
      "kind" => "notify",
      "endpoint" => Application.get_env(:mcp, :notify_webhook_url)
    }

    {:ok,
     %{
       "name" => "notify",
       "kind" => "notify",
       "fingerprint" => fingerprint(material)
     }}
  end

  def action_binding(name), do: Mcp.Cron.Actions.action_binding(name)

  @doc false
  def action_binding_matches?(trigger) do
    case action_binding(trigger["action"]) do
      {:ok,
       %{
         "kind" => kind,
         "fingerprint" => fingerprint
       }} ->
        kind == trigger["action_kind"] and fingerprint == trigger["action_fingerprint"]

      _ ->
        false
    end
  end

  defp run_bound_action(trigger, payload) do
    if action_binding_matches?(trigger) do
      run_action(trigger["action"], payload)
    else
      detail =
        "Action binding changed for \"#{trigger["action"]}\"; disabled until the trigger is updated and approved again."

      Repo.query!(
        "UPDATE triggers SET enabled = 0, last_status = 'error', last_detail = ?, updated_at = datetime('now') WHERE id = ?",
        [detail, trigger["id"]]
      )

      {"error", detail}
    end
  end

  # ── CRUD ────────────────────────────────────────────────────────────────────

  @doc """
  Create a trigger. `params`: `name` (unique), `kind` (\"event\" — condition
  triggers land with the metric engine), `event_topic` (from the catalog),
  `filters` (list of `\"field op value\"` strings or `%{field, op, value}`
  maps; AND-ed), `once_per_subject`, `action` (an available action name),
  `payload_template` ({{field}} over the topic's declared fields),
  `cooldown_minutes`, `enabled` (default true).
  """
  @spec create(map()) :: {:ok, map()} | {:error, String.t()}
  def create(params) do
    case params[:kind] || "event" do
      "event" -> create_event(params)
      "condition" -> create_condition(params)
      kind -> {:error, "unknown kind \"#{kind}\" (one of: #{Enum.join(@kinds, ", ")})"}
    end
  end

  @doc """
  Validate and fully normalize a create request without mutating the trigger
  registry. The returned approval effect binds the rule and its unique name.
  """
  def prepare_create_effect(params) when is_map(params) do
    case params[:kind] || "event" do
      "event" -> prepare_event_create(params)
      "condition" -> prepare_condition_create(params)
      kind -> {:error, "unknown kind \"#{kind}\" (one of: #{Enum.join(@kinds, ", ")})"}
    end
  end

  @doc false
  def execute_create_effect(%{"trigger" => trigger}) when is_map(trigger) do
    case Repo.transaction(
           fn ->
             cond do
               name_taken?(trigger["name"]) ->
                 Repo.rollback(:drift)

               not action_binding_matches?(trigger) ->
                 Repo.rollback(:drift)

               true ->
                 case insert_prepared_trigger(trigger) do
                   {:ok, result} -> result
                   {:error, _} -> Repo.rollback(:drift)
                 end
             end
           end,
           mode: :immediate
         ) do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> {:error, reason}
    end
  end

  def execute_create_effect(_), do: {:error, :invalid_effect}

  defp prepare_event_create(params) do
    with {:ok, name} <- require_text(trimmed(params[:name]), "name"),
         :ok <- name_free(name, nil),
         {:ok, topic} <- validate_topic("event", trimmed(params[:event_topic])),
         {:ok, filters} <- normalize_filters(params[:filters] || [], topic),
         {:ok, action} <- validate_action(trimmed(params[:action])),
         {:ok, binding} <- action_binding(action),
         {:ok, template} <- validate_template(params[:payload_template] || "", topic["fields"]),
         {:ok, cooldown} <- non_neg_int(params[:cooldown_minutes] || 0, "cooldown_minutes") do
      trigger = %{
        "name" => name,
        "kind" => "event",
        "event_topic" => topic["topic"],
        "filters" => filters,
        "once_per_subject" => params[:once_per_subject] == true,
        "metric" => nil,
        "metric_args" => nil,
        "op" => nil,
        "threshold" => nil,
        "poll_interval_minutes" => nil,
        "refire_after_hours" => nil,
        "action" => action,
        "action_kind" => binding["kind"],
        "action_fingerprint" => binding["fingerprint"],
        "payload_template" => template,
        "cooldown_minutes" => cooldown,
        "enabled" => params[:enabled] != false
      }

      {:ok, %{"targets" => policy_targets(trigger, {:name, name}), "trigger" => trigger}}
    end
  end

  defp prepare_condition_create(params) do
    with {:ok, name} <- require_text(trimmed(params[:name]), "name"),
         :ok <- name_free(name, nil),
         {:ok, metric} <- validate_metric(trimmed(params[:metric])),
         {:ok, args} <- validate_metric_args(metric, params[:metric_args] || %{}),
         {:ok, op} <- validate_condition_op(trimmed(params[:op])),
         {:ok, threshold} <- require_text(trimmed(params[:threshold]), "threshold"),
         {:ok, poll} <- validate_poll(params[:poll_interval_minutes], metric),
         {:ok, refire} <- optional_pos_int(params[:refire_after_hours], "refire_after_hours"),
         {:ok, action} <- validate_action(trimmed(params[:action])),
         {:ok, binding} <- action_binding(action),
         {:ok, template} <-
           validate_template(params[:payload_template] || "", condition_fields(metric, args)),
         {:ok, cooldown} <- non_neg_int(params[:cooldown_minutes] || 0, "cooldown_minutes") do
      trigger = %{
        "name" => name,
        "kind" => "condition",
        "event_topic" => nil,
        "filters" => [],
        "once_per_subject" => false,
        "metric" => metric["metric"],
        "metric_args" => args,
        "op" => op,
        "threshold" => threshold,
        "poll_interval_minutes" => poll,
        "refire_after_hours" => refire,
        "action" => action,
        "action_kind" => binding["kind"],
        "action_fingerprint" => binding["fingerprint"],
        "payload_template" => template,
        "cooldown_minutes" => cooldown,
        "enabled" => params[:enabled] != false
      }

      {:ok, %{"targets" => policy_targets(trigger, {:name, name}), "trigger" => trigger}}
    end
  end

  defp create_event(params) do
    with {:ok, name} <- require_text(trimmed(params[:name]), "name"),
         :ok <- name_free(name, nil),
         {:ok, topic} <- validate_topic("event", trimmed(params[:event_topic])),
         {:ok, filters} <- normalize_filters(params[:filters] || [], topic),
         {:ok, action} <- validate_action(trimmed(params[:action])),
         {:ok, binding} <- action_binding(action),
         {:ok, template} <- validate_template(params[:payload_template] || "", topic["fields"]),
         {:ok, cooldown} <- non_neg_int(params[:cooldown_minutes] || 0, "cooldown_minutes") do
      enabled = params[:enabled] != false

      %{rows: [[id]]} =
        Repo.query!(
          """
          INSERT INTO triggers
            (name, enabled, kind, event_topic, filters, once_per_subject, action,
             action_kind, action_fingerprint, payload_template, cooldown_minutes)
          VALUES (?, ?, 'event', ?, ?, ?, ?, ?, ?, ?, ?) RETURNING id
          """,
          [
            name,
            bool_to_int(enabled),
            topic["topic"],
            Jason.encode!(filters),
            bool_to_int(params[:once_per_subject] == true),
            action,
            binding["kind"],
            binding["fingerprint"],
            template,
            cooldown
          ]
        )

      get(id)
    end
  end

  defp create_condition(params) do
    with {:ok, name} <- require_text(trimmed(params[:name]), "name"),
         :ok <- name_free(name, nil),
         {:ok, metric} <- validate_metric(trimmed(params[:metric])),
         {:ok, args} <- validate_metric_args(metric, params[:metric_args] || %{}),
         {:ok, op} <- validate_condition_op(trimmed(params[:op])),
         {:ok, threshold} <- require_text(trimmed(params[:threshold]), "threshold"),
         {:ok, poll} <- validate_poll(params[:poll_interval_minutes], metric),
         {:ok, refire} <- optional_pos_int(params[:refire_after_hours], "refire_after_hours"),
         {:ok, action} <- validate_action(trimmed(params[:action])),
         {:ok, binding} <- action_binding(action),
         {:ok, template} <-
           validate_template(params[:payload_template] || "", condition_fields(metric, args)),
         {:ok, cooldown} <- non_neg_int(params[:cooldown_minutes] || 0, "cooldown_minutes") do
      enabled = params[:enabled] != false

      %{rows: [[id]]} =
        Repo.query!(
          """
          INSERT INTO triggers
            (name, enabled, kind, metric, metric_args, op, threshold,
             poll_interval_minutes, refire_after_hours, action, action_kind,
             action_fingerprint, payload_template, cooldown_minutes, state)
          VALUES (?, ?, 'condition', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'ok') RETURNING id
          """,
          [
            name,
            bool_to_int(enabled),
            metric["metric"],
            Jason.encode!(args),
            op,
            threshold,
            poll,
            refire,
            action,
            binding["kind"],
            binding["fingerprint"],
            template,
            cooldown
          ]
        )

      get(id)
    end
  end

  defp insert_prepared_trigger(%{"kind" => "event"} = trigger) do
    %{rows: [[id]]} =
      Repo.query!(
        """
        INSERT INTO triggers
          (name, enabled, kind, event_topic, filters, once_per_subject, action,
           action_kind, action_fingerprint, payload_template, cooldown_minutes)
        VALUES (?, ?, 'event', ?, ?, ?, ?, ?, ?, ?, ?) RETURNING id
        """,
        [
          trigger["name"],
          bool_to_int(trigger["enabled"]),
          trigger["event_topic"],
          Jason.encode!(trigger["filters"]),
          bool_to_int(trigger["once_per_subject"]),
          trigger["action"],
          trigger["action_kind"],
          trigger["action_fingerprint"],
          trigger["payload_template"],
          trigger["cooldown_minutes"]
        ]
      )

    get(id)
  end

  defp insert_prepared_trigger(%{"kind" => "condition"} = trigger) do
    %{rows: [[id]]} =
      Repo.query!(
        """
        INSERT INTO triggers
          (name, enabled, kind, metric, metric_args, op, threshold,
           poll_interval_minutes, refire_after_hours, action, action_kind,
           action_fingerprint, payload_template, cooldown_minutes, state)
        VALUES (?, ?, 'condition', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, 'ok') RETURNING id
        """,
        [
          trigger["name"],
          bool_to_int(trigger["enabled"]),
          trigger["metric"],
          Jason.encode!(trigger["metric_args"]),
          trigger["op"],
          trigger["threshold"],
          trigger["poll_interval_minutes"],
          trigger["refire_after_hours"],
          trigger["action"],
          trigger["action_kind"],
          trigger["action_fingerprint"],
          trigger["payload_template"],
          trigger["cooldown_minutes"]
        ]
      )

    get(id)
  end

  defp insert_prepared_trigger(_), do: {:error, :invalid_effect}

  # The placeholders a condition template may interpolate: the evaluation
  # context plus the metric's own args (e.g. symbol).
  defp condition_fields(metric, args),
    do: ~w(metric value threshold op unit) ++ Map.keys(args) ++ (metric["fields"] || [])

  @doc """
  Update a trigger. Same validations as create; nil/absent keeps a field.
  `enabled` toggles here (no separate enable call).
  """
  @spec update(integer(), map()) :: {:ok, map()} | {:error, String.t()}
  def update(id, changes) when is_integer(id) do
    with {:ok, current} <- get(id),
         {:ok, desired} <- resolve_update_definition(current, changes) do
      apply_trigger_definition(current, desired)
    end
  end

  def update(_, _), do: {:error, "id must be an integer"}

  @doc """
  Resolve an update without applying it and bind the complete before/after
  definitions. Execution fails closed on rule or action-registry drift.
  """
  def prepare_update_effect(id, changes) when is_integer(id) and is_map(changes) do
    with {:ok, current} <- get(id),
         {:ok, desired} <- resolve_update_definition(current, changes) do
      {:ok,
       existing_effect(current, %{
         "desired" => desired,
         "targets" => policy_targets(desired, {:id, id})
       })}
    end
  end

  def prepare_update_effect(_, _), do: {:error, "id must be an integer"}

  @doc false
  def execute_update_effect(%{"desired" => desired} = effect) when is_map(desired) do
    with_current_definition(effect, fn current ->
      if desired["id"] == current["id"] and approved_update_binding?(current, desired) do
        apply_trigger_definition(current, desired)
      else
        {:error, :drift}
      end
    end)
  end

  def execute_update_effect(_), do: {:error, :invalid_effect}

  defp resolve_update_definition(%{"kind" => "condition"} = current, changes),
    do: resolve_condition_update(current, changes)

  defp resolve_update_definition(current, changes), do: resolve_event_update(current, changes)

  defp resolve_event_update(current, changes) do
    enabled = boolean_change(changes, :enabled, current["enabled"])

    with {:ok, name} <- updated_name(current, changes),
         {:ok, topic} <- updated_topic(current, changes),
         {:ok, filters} <- updated_filters(current, changes, topic),
         {:ok, action} <- updated_action(current, changes),
         {:ok, binding} <- updated_action_binding(current, action, changes, enabled),
         {:ok, template} <- updated_template(current, changes, topic["fields"]),
         {:ok, cooldown} <- updated_cooldown(current, changes) do
      {:ok,
       %{
         "id" => current["id"],
         "name" => name,
         "enabled" => enabled,
         "kind" => "event",
         "event_topic" => topic["topic"],
         "filters" => filters,
         "once_per_subject" =>
           boolean_change(changes, :once_per_subject, current["once_per_subject"]),
         "metric" => nil,
         "metric_args" => nil,
         "op" => nil,
         "threshold" => nil,
         "poll_interval_minutes" => nil,
         "refire_after_hours" => nil,
         "action" => action,
         "action_kind" => binding["kind"],
         "action_fingerprint" => binding["fingerprint"],
         "payload_template" => template,
         "cooldown_minutes" => cooldown
       }}
    end
  end

  defp resolve_condition_update(current, changes) do
    metric_name = trimmed(changes[:metric]) || current["metric"]
    metric_changed = metric_name != current["metric"]
    enabled = boolean_change(changes, :enabled, current["enabled"])

    with {:ok, name} <- updated_name(current, changes),
         {:ok, metric} <- validate_metric(metric_name),
         {:ok, args} <-
           validate_metric_args(metric, changes[:metric_args] || current["metric_args"] || %{}),
         {:ok, op} <- validate_condition_op(trimmed(changes[:op]) || current["op"]),
         {:ok, threshold} <-
           require_text(trimmed(changes[:threshold]) || current["threshold"], "threshold"),
         {:ok, poll} <- updated_poll(current, changes, metric, metric_changed),
         {:ok, refire} <-
           optional_pos_int(
             changes[:refire_after_hours] || current["refire_after_hours"],
             "refire_after_hours"
           ),
         {:ok, action} <- updated_action(current, changes),
         {:ok, binding} <- updated_action_binding(current, action, changes, enabled),
         {:ok, template} <-
           updated_template(current, changes, condition_fields(metric, args)),
         {:ok, cooldown} <- updated_cooldown(current, changes) do
      {:ok,
       %{
         "id" => current["id"],
         "name" => name,
         "enabled" => enabled,
         "kind" => "condition",
         "event_topic" => nil,
         "filters" => [],
         "once_per_subject" => false,
         "metric" => metric["metric"],
         "metric_args" => args,
         "op" => op,
         "threshold" => threshold,
         "poll_interval_minutes" => poll,
         "refire_after_hours" => refire,
         "action" => action,
         "action_kind" => binding["kind"],
         "action_fingerprint" => binding["fingerprint"],
         "payload_template" => template,
         "cooldown_minutes" => cooldown
       }}
    end
  end

  defp apply_trigger_definition(current, %{"kind" => "event"} = desired) do
    Repo.query!(
      """
      UPDATE triggers SET name = ?, enabled = ?, event_topic = ?, filters = ?,
        once_per_subject = ?, action = ?, action_kind = ?, action_fingerprint = ?,
        payload_template = ?, cooldown_minutes = ?, updated_at = datetime('now')
      WHERE id = ?
      """,
      [
        desired["name"],
        bool_to_int(desired["enabled"]),
        desired["event_topic"],
        Jason.encode!(desired["filters"]),
        bool_to_int(desired["once_per_subject"]),
        desired["action"],
        desired["action_kind"],
        desired["action_fingerprint"],
        desired["payload_template"],
        desired["cooldown_minutes"],
        current["id"]
      ]
    )

    get(current["id"])
  end

  defp apply_trigger_definition(current, %{"kind" => "condition"} = desired) do
    metric_changed =
      desired["metric"] != current["metric"] or desired["metric_args"] != current["metric_args"]

    # A changed metric binding re-arms: state/last_value/next_poll reset so the
    # new condition evaluates fresh at the next tick.
    Repo.query!(
      """
      UPDATE triggers SET name = ?, enabled = ?, metric = ?, metric_args = ?,
        op = ?, threshold = ?, poll_interval_minutes = ?, refire_after_hours = ?,
        action = ?, action_kind = ?, action_fingerprint = ?, payload_template = ?,
        cooldown_minutes = ?, state = CASE WHEN ? THEN 'ok' ELSE state END,
        last_value = CASE WHEN ? THEN NULL ELSE last_value END,
        next_poll_at = NULL, updated_at = datetime('now')
      WHERE id = ?
      """,
      [
        desired["name"],
        bool_to_int(desired["enabled"]),
        desired["metric"],
        Jason.encode!(desired["metric_args"]),
        desired["op"],
        desired["threshold"],
        desired["poll_interval_minutes"],
        desired["refire_after_hours"],
        desired["action"],
        desired["action_kind"],
        desired["action_fingerprint"],
        desired["payload_template"],
        desired["cooldown_minutes"],
        bool_to_int(metric_changed),
        bool_to_int(metric_changed),
        current["id"]
      ]
    )

    get(current["id"])
  end

  defp boolean_change(changes, field, current) do
    if is_boolean(changes[field]), do: changes[field], else: current
  end

  defp updated_name(current, changes) do
    case trimmed(changes[:name]) do
      nil ->
        {:ok, current["name"]}

      name ->
        with :ok <- name_free(name, current["id"]), do: {:ok, name}
    end
  end

  defp updated_topic(current, changes) do
    topic = trimmed(changes[:event_topic]) || current["event_topic"]
    validate_topic(current["kind"], topic)
  end

  defp updated_filters(current, changes, topic) do
    case changes[:filters] do
      nil -> normalize_filters(current["filters"], topic)
      filters -> normalize_filters(filters, topic)
    end
  end

  # Only a CHANGED action re-validates against the registry: an existing
  # "prompt" trigger must stay editable (other fields) even while the agent wake
  # endpoint is deconfigured — the fire path reports the missing action anyway.
  defp updated_action(current, changes) do
    case trimmed(changes[:action]) do
      nil -> {:ok, current["action"]}
      name -> if name == current["action"], do: {:ok, name}, else: validate_action(name)
    end
  end

  defp updated_action_binding(current, action, changes, false) do
    if action == current["action"] and not Map.has_key?(changes, :action),
      do: {:ok, binding_for_effect(current)},
      else: updated_action_binding(current, action, changes, true)
  end

  defp updated_action_binding(current, action, _changes, _enabled) do
    current_action = current["action"]

    case action_binding(action) do
      {:ok, binding} ->
        {:ok, binding}

      {:error, _} when action == current_action ->
        if present?(current["action_kind"]) and present?(current["action_fingerprint"]) do
          {:ok,
           %{
             "name" => action,
             "kind" => current["action_kind"],
             "fingerprint" => current["action_fingerprint"]
           }}
        else
          {:ok,
           %{
             "name" => action,
             "kind" => "unavailable",
             "fingerprint" => fingerprint(%{"name" => action, "kind" => "unavailable"})
           }}
        end

      {:error, _} = error ->
        error
    end
  end

  defp approved_update_binding?(current, desired) do
    action_binding_matches?(desired) or
      (desired["enabled"] == false and desired["action"] == current["action"])
  end

  defp updated_template(current, changes, fields) do
    case changes[:payload_template] do
      nil -> validate_template(current["payload_template"], fields)
      t -> validate_template(t, fields)
    end
  end

  defp updated_cooldown(current, changes) do
    case changes[:cooldown_minutes] do
      nil -> {:ok, current["cooldown_minutes"]}
      n -> non_neg_int(n, "cooldown_minutes")
    end
  end

  defp name_free(name, id) do
    case Repo.query!("SELECT id FROM triggers WHERE name = ?", [name]) do
      %{rows: [[^id]]} -> :ok
      %{rows: [[_other]]} -> {:error, "a trigger named \"#{name}\" already exists"}
      _ -> :ok
    end
  end

  @spec delete(integer()) :: {:ok, map()} | {:error, String.t()}
  def delete(id) when is_integer(id) do
    case Repo.query!("DELETE FROM triggers WHERE id = ? RETURNING name", [id]) do
      %{rows: [[name]]} ->
        Repo.query!("DELETE FROM trigger_fires WHERE trigger_id = ?", [id])
        {:ok, %{"deleted" => true, "id" => id, "name" => name}}

      _ ->
        {:error, "trigger #{id} not found"}
    end
  end

  def delete(_), do: {:error, "id must be an integer"}

  @doc "Resolve an existing trigger into a content-bound approval effect."
  def prepare_existing_effect(id) when is_integer(id) do
    with {:ok, trigger} <- get(id), do: {:ok, existing_effect(trigger)}
  end

  def prepare_existing_effect(_), do: {:error, "id must be an integer"}

  @doc """
  Resolve a test fire at staging time so the approved effect contains the exact
  action payload. Condition metrics are sampled now rather than after approval.
  """
  def prepare_fire_now_effect(id) when is_integer(id) do
    with {:ok, trigger} <- get(id),
         :ok <- require_bound_action(trigger),
         {:ok, fire} <- prepare_test_fire(trigger) do
      {:ok, existing_effect(trigger, %{"fire" => fire})}
    end
  end

  def prepare_fire_now_effect(_), do: {:error, "id must be an integer"}

  @doc false
  def execute_delete_effect(effect) when is_map(effect) do
    with_current_definition(effect, fn current -> delete(current["id"]) end)
  end

  def execute_delete_effect(_), do: {:error, :invalid_effect}

  @trigger_select """
  SELECT id, name, enabled, kind, event_topic, filters, once_per_subject,
         metric, metric_args, op, threshold, poll_interval_minutes,
         next_poll_at, state, last_value, refire_after_hours, action, action_kind,
         action_fingerprint, payload_template, cooldown_minutes, last_fired_at,
         last_status, last_detail, fire_count, inserted_at, updated_at
  FROM triggers
  """

  @spec get(integer()) :: {:ok, map()} | {:error, String.t()}
  def get(id) when is_integer(id) do
    case Repo.query!(@trigger_select <> "WHERE id = ?", [id]) do
      %{rows: [row]} -> {:ok, trigger_row(row)}
      _ -> {:error, "trigger #{id} not found"}
    end
  end

  def get(_), do: {:error, "id must be an integer"}

  @spec list() :: [map()]
  def list do
    %{rows: rows} = Repo.query!(@trigger_select <> "ORDER BY name ASC", [])
    Enum.map(rows, &trigger_row/1)
  end

  @doc "Count of enabled triggers whose last evaluation errored — for the Console health badge."
  def failing_count do
    %{rows: [[n]]} =
      Repo.query!("SELECT COUNT(*) FROM triggers WHERE enabled = 1 AND last_status = 'error'", [])

    n
  end

  @doc "Recent fires for a trigger, newest first."
  @spec history(integer(), integer() | nil) :: [map()]
  def history(id, limit \\ 20) when is_integer(id) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT id, subject, snapshot, action_status, detail, duration_ms, test, fired_at
        FROM trigger_fires WHERE trigger_id = ?
        ORDER BY id DESC LIMIT ?
        """,
        [id, clamp(limit, 20, 100)]
      )

    Enum.map(rows, fn [fid, subject, snapshot, status, detail, ms, test, at] ->
      %{
        "id" => fid,
        "subject" => subject,
        "snapshot" => decode_json(snapshot, %{}),
        "status" => status,
        "detail" => detail,
        "duration_ms" => ms,
        "test" => test == 1,
        "fired_at" => at
      }
    end)
  end

  # ── emit (the IF side) ──────────────────────────────────────────────────────

  @doc """
  Emit a domain event. Called by contexts in-process; NEVER raises into the
  caller (a broken trigger must not break an ingest). Enabled event-triggers
  on `topic` whose filters all match enqueue a durable FireJob. Returns the
  number of fires enqueued.

  `:trigger_emits` is the test seam: config/test.exs sets `:disabled` so the
  many context tests that write through emitting chokepoints don't each need
  Triggers-repo sandbox ownership; the trigger/emit test files re-enable it.
  An isolated replay process may temporarily set `{:capture, pid, reference}`
  to receive catalog-bounded event snapshots without touching the Triggers or
  Oban repositories. Capture mode is deliberately global and therefore only
  safe in a dedicated replay VM, never in a running application node.
  """
  @spec emit(String.t(), map()) :: non_neg_integer()
  def emit(topic, payload) when is_binary(topic) and is_map(payload) do
    case Application.get_env(:mcp, :trigger_emits, :enabled) do
      :enabled ->
        do_emit(topic, payload)

      :disabled ->
        0

      {:capture, pid, reference} when is_pid(pid) and is_reference(reference) ->
        capture_emit(pid, reference, topic, payload)

      _invalid ->
        Logger.error("Mcp.Triggers.emit: invalid trigger_emits mode")
        0
    end
  end

  defp capture_emit(pid, reference, topic, payload) do
    case Replay.capture_event(topic, payload) do
      {:ok, event} ->
        send(pid, {:mcp_trigger_event, reference, event})
        0

      {:error, :unknown_topic} ->
        Logger.warning("Mcp.Triggers.emit: unknown capture topic")
        0

      {:error, _reason} ->
        Logger.error("Mcp.Triggers.emit: invalid capture event")
        0
    end
  rescue
    _error ->
      Logger.error("Mcp.Triggers.emit: capture failed")
      0
  end

  defp do_emit(topic, payload) do
    case Topics.get(topic) do
      nil ->
        Logger.warning("Mcp.Triggers.emit: unknown topic #{topic}")
        0

      topic_def ->
        payload = stringify(payload)
        subject = subject_of(topic_def, payload)

        enabled_for_topic(topic)
        |> Enum.filter(&filters_match?(&1["filters"], payload))
        |> Enum.count(fn trigger -> enqueue_fire(trigger, payload, subject) end)
    end
  rescue
    e ->
      Logger.error("Mcp.Triggers.emit(#{topic}) failed: #{Exception.message(e)}")
      0
  end

  defp enabled_for_topic(topic) do
    %{rows: rows} =
      Repo.query!(
        @trigger_select <> "WHERE enabled = 1 AND kind = 'event' AND event_topic = ?",
        [topic]
      )

    Enum.map(rows, &trigger_row/1)
  end

  defp subject_of(topic_def, payload), do: to_string(payload[topic_def["subject"]] || "")

  defp enqueue_fire(trigger, payload, subject) do
    cond do
      trigger["once_per_subject"] and subject != "" and fired_for_subject?(trigger["id"], subject) ->
        false

      in_cooldown?(trigger) ->
        false

      true ->
        trigger
        |> queued_fire_effect(payload, subject)
        |> Mcp.Triggers.FireJob.new()
        |> Oban.insert()
        |> case do
          {:ok, %Oban.Job{conflict?: true}} -> false
          {:ok, _} -> true
          {:error, _} -> false
        end
    end
  end

  # Bind durable work to the rule that actually matched and render its exact
  # action payload before queueing. A later approved update must not turn an old
  # event into an immediate fire of the new rule (whose filters it may not match).
  defp queued_fire_effect(trigger, payload, subject) do
    %{
      "trigger_id" => trigger["id"],
      "expected" => trigger_definition(trigger),
      # Retain the event snapshot at the top level for queue observability and
      # existing operational tooling; `fire` is the executable, rendered effect.
      "payload" => payload,
      "subject" => subject,
      "fire" => %{
        "action" => trigger["action"],
        "rendered" =>
          render_template(trigger["payload_template"], trigger["event_topic"], payload),
        "snapshot" => payload,
        "subject" => subject,
        "value" => nil
      }
    }
  end

  defp fired_for_subject?(trigger_id, subject) do
    %{rows: rows} =
      Repo.query!(
        "SELECT 1 FROM trigger_fires WHERE trigger_id = ? AND subject = ? AND test = 0 LIMIT 1",
        [trigger_id, subject]
      )

    rows != []
  end

  defp in_cooldown?(%{"cooldown_minutes" => cd, "last_fired_at" => last})
       when is_integer(cd) and cd > 0 and is_binary(last) do
    case parse_sqlite_dt(last) do
      nil -> false
      dt -> DateTime.diff(DateTime.utc_now(), dt, :minute) < cd
    end
  end

  defp in_cooldown?(_), do: false

  # ── condition evaluation (the polled half) ──────────────────────────────────

  @doc "Ids of enabled condition triggers whose next poll is due (the Tick sweep)."
  def due_condition_ids do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT id FROM triggers
        WHERE enabled = 1 AND kind = 'condition'
          AND (next_poll_at IS NULL OR next_poll_at <= datetime('now'))
        """,
        []
      )

    Enum.map(rows, fn [id] -> id end)
  end

  @doc """
  Evaluate one condition trigger (EvalJob): fetch the metric, compare, and
  drive the EDGE-TRIGGERED state machine — `ok → firing` fires the action
  once; the trigger re-arms only when the condition goes false again;
  `refire_after_hours` optionally re-nags while it stays true. A metric fetch
  error is recorded on the trigger (owner notified on the error transition)
  WITHOUT touching the armed state.
  """
  def evaluate_condition(id) when is_integer(id) do
    case get(id) do
      {:ok, %{"kind" => "condition", "enabled" => true} = t} -> do_evaluate(t)
      _ -> :ok
    end
  end

  defp do_evaluate(t) do
    bump_next_poll(t)

    case Mcp.Triggers.Metrics.fetch(t["metric"], t["metric_args"] || %{}) do
      {:ok, value, extra} -> transition(t, value, extra)
      {:no_value, reason} -> record_no_value(t, reason)
      {:error, msg} -> record_eval_error(t, msg)
    end
  end

  defp transition(t, value, extra) do
    matched = match_one?(value, t["op"], t["threshold"])

    Repo.query!(
      "UPDATE triggers SET last_value = ?, updated_at = datetime('now') WHERE id = ?",
      [to_string(value), t["id"]]
    )

    cond do
      matched and t["state"] == "ok" ->
        case claim_condition_edge(t) do
          :claimed -> condition_fire(t, value, extra)
          :stale -> :ok
        end

      matched and refire_due?(t) ->
        condition_fire(t, value, extra)

      not matched and t["state"] == "firing" ->
        set_state(t["id"], "ok")

      true ->
        :ok
    end

    broadcast(t["id"])
    :ok
  end

  # Claim the false->true edge under an IMMEDIATE transaction before invoking a
  # potentially multi-minute action. The definition comparison prevents an
  # evaluation that began under an older approved rule from claiming the updated
  # rule; the conditional UPDATE lets only one overlapping evaluator win.
  defp claim_condition_edge(trigger) do
    effect = %{
      "trigger_id" => trigger["id"],
      "expected" => trigger_definition(trigger)
    }

    case Repo.transaction(
           fn ->
             case current_definition(effect) do
               {:ok, %{"enabled" => true, "state" => "ok"} = current} ->
                 %{num_rows: claimed} =
                   Repo.query!(
                     """
                     UPDATE triggers SET state = 'firing', updated_at = datetime('now')
                     WHERE id = ? AND enabled = 1 AND state = 'ok'
                     """,
                     [current["id"]]
                   )

                 if claimed == 1, do: :claimed, else: Repo.rollback(:stale)

               _ ->
                 Repo.rollback(:stale)
             end
           end,
           mode: :immediate
         ) do
      {:ok, :claimed} -> :claimed
      {:error, _} -> :stale
    end
  end

  defp refire_due?(%{"state" => "firing", "refire_after_hours" => h, "last_fired_at" => last})
       when is_integer(h) and is_binary(last) do
    case parse_sqlite_dt(last) do
      nil -> false
      dt -> DateTime.diff(DateTime.utc_now(), dt, :hour) >= h
    end
  end

  defp refire_due?(_), do: false

  defp condition_fire(t, value, extra) do
    unless in_cooldown?(t) do
      fields = condition_payload(t, value, extra)
      rendered = render_fields(t["payload_template"], fields)
      started = System.monotonic_time(:millisecond)
      {status, detail} = run_bound_action(t, rendered)
      duration = System.monotonic_time(:millisecond) - started
      record_fire(t, fields, condition_subject(t), status, detail, duration, false)
    end

    set_state(t["id"], "firing")
  end

  defp condition_payload(t, value, extra) do
    %{
      "metric" => t["metric"],
      "value" => to_string(value),
      "threshold" => t["threshold"],
      "op" => t["op"]
    }
    |> Map.merge(stringify(t["metric_args"] || %{}))
    |> Map.merge(stringify(extra || %{}))
  end

  defp condition_subject(t) do
    case Map.values(t["metric_args"] || %{}) do
      [] -> t["metric"]
      values -> Enum.map_join(values, ",", &to_string/1)
    end
  end

  # A metric with nothing to measure (flat position, no snapshot in that
  # currency, never-synced provider) is recorded but is NOT an error: no owner
  # notification, and the armed state stays untouched.
  defp record_no_value(t, reason) do
    reason = to_string(reason) |> String.slice(0, 300)

    Repo.query!(
      """
      UPDATE triggers SET last_status = 'no_value', last_detail = ?,
        updated_at = datetime('now') WHERE id = ?
      """,
      [reason, t["id"]]
    )

    broadcast(t["id"])
    :ok
  end

  defp record_eval_error(t, msg) do
    msg = to_string(msg) |> String.slice(0, 300)

    Repo.query!(
      """
      UPDATE triggers SET last_status = 'error', last_detail = ?,
        updated_at = datetime('now') WHERE id = ?
      """,
      [msg, t["id"]]
    )

    maybe_notify(t, "error", msg)
    broadcast(t["id"])
    :ok
  end

  defp set_state(id, state) do
    Repo.query!(
      "UPDATE triggers SET state = ?, updated_at = datetime('now') WHERE id = ?",
      [state, id]
    )
  end

  defp bump_next_poll(t) do
    minutes = t["poll_interval_minutes"] || @default_poll_minutes

    Repo.query!(
      "UPDATE triggers SET next_poll_at = datetime('now', '+' || ? || ' minutes') WHERE id = ?",
      [minutes, t["id"]]
    )
  end

  # ── firing (called by FireJob and fire_now) ─────────────────────────────────

  @doc false
  def execute_fire(trigger_id, payload, subject, test? \\ false) do
    with {:ok, trigger} <- get(trigger_id),
         do: execute_fire_trigger(trigger, payload, subject, test?)
  end

  @doc false
  def execute_queued_fire_effect(%{"fire" => fire} = effect) when is_map(fire) do
    case acquire_queued_fire_claim(effect, fire) do
      {:ok, trigger, token} ->
        try do
          execute_prepared_fire(trigger, fire, false)
        after
          release_fire_claim(trigger["id"], token)
        end

      {:skip, reason} ->
        {:ok, %{"status" => "skipped", "detail" => queued_skip_detail(reason)}}

      {:retry, seconds} ->
        {:retry, seconds}

      {:error, _} = error ->
        error
    end
  end

  def execute_queued_fire_effect(_), do: {:error, :invalid_effect}

  # Definition, once-per-subject, cooldown, and lease checks share one IMMEDIATE
  # transaction. Distinct subjects therefore cannot both observe an open
  # cooldown window and start the same trigger concurrently.
  defp acquire_queued_fire_claim(effect, fire) do
    case Repo.transaction(
           fn ->
             with {:ok, %{"enabled" => true} = trigger} <- current_definition(effect),
                  :ok <- validate_queued_fire(trigger, fire),
                  :ok <- ensure_subject_available(trigger, fire["subject"]),
                  :ok <- ensure_cooldown_available(trigger) do
               case reserve_fire_claim(trigger["id"]) do
                 {:ok, token} -> {:ok, trigger, token}
                 :busy -> {:retry, @fire_claim_retry_seconds}
               end
             else
               {:ok, _disabled} -> Repo.rollback(:drift)
               {:error, reason} -> Repo.rollback(reason)
               {:skip, _reason} = skipped -> skipped
             end
           end,
           mode: :immediate
         ) do
      {:ok, result} -> result
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_queued_fire(
         trigger,
         %{
           "action" => action,
           "rendered" => rendered,
           "snapshot" => snapshot,
           "subject" => subject
         }
       )
       when is_binary(action) and is_binary(rendered) and is_map(snapshot) and
              (is_binary(subject) or is_nil(subject)) do
    if action == trigger["action"] and action_binding_matches?(trigger),
      do: :ok,
      else: {:error, :drift}
  end

  defp validate_queued_fire(_trigger, _fire), do: {:error, :invalid_effect}

  defp ensure_subject_available(
         %{"once_per_subject" => true, "id" => trigger_id},
         subject
       )
       when is_binary(subject) and subject != "" do
    if fired_for_subject?(trigger_id, subject),
      do: {:skip, :already_fired},
      else: :ok
  end

  defp ensure_subject_available(_trigger, _subject), do: :ok

  defp ensure_cooldown_available(trigger) do
    if in_cooldown?(trigger), do: {:skip, :cooldown}, else: :ok
  end

  defp reserve_fire_claim(trigger_id) do
    token =
      18
      |> :crypto.strong_rand_bytes()
      |> Base.url_encode64(padding: false)

    %{num_rows: claimed} =
      Repo.query!(
        """
        UPDATE triggers
        SET fire_claim_token = ?,
            fire_claim_until = datetime('now', '+' || ? || ' seconds'),
            updated_at = datetime('now')
        WHERE id = ?
          AND (
            fire_claim_token IS NULL
            OR fire_claim_until IS NULL
            OR fire_claim_until <= datetime('now')
          )
        """,
        [token, @fire_claim_lease_seconds, trigger_id]
      )

    if claimed == 1, do: {:ok, token}, else: :busy
  end

  defp release_fire_claim(trigger_id, token) do
    Repo.query!(
      """
      UPDATE triggers
      SET fire_claim_token = NULL, fire_claim_until = NULL, updated_at = datetime('now')
      WHERE id = ? AND fire_claim_token = ?
      """,
      [trigger_id, token]
    )

    :ok
  rescue
    _ -> :ok
  end

  defp queued_skip_detail(:already_fired), do: "subject was already handled"
  defp queued_skip_detail(:cooldown), do: "trigger is inside its cooldown window"

  defp execute_fire_trigger(trigger, payload, subject, test?) do
    if trigger["enabled"] or test? do
      started = System.monotonic_time(:millisecond)
      rendered = render_template(trigger["payload_template"], trigger["event_topic"], payload)
      {status, detail} = run_bound_action(trigger, rendered)
      duration = System.monotonic_time(:millisecond) - started

      record_fire(trigger, payload, subject, status, detail, duration, test?)
      {:ok, %{"status" => status, "detail" => detail}}
    else
      {:ok, %{"status" => "skipped", "detail" => "trigger is disabled"}}
    end
  end

  @doc """
  Test-fire a trigger NOW, bypassing enabled/filters/dedup/cooldown. Event
  triggers fire on a synthetic payload (every declared field = \"test\");
  condition triggers do a LIVE metric evaluation and fire with the real value
  regardless of the threshold. The action runs for real — that is the point.
  The fire is recorded flagged `test`; the armed state is untouched.
  """
  @spec fire_now(integer()) :: {:ok, map()} | {:error, String.t()}
  def fire_now(id) when is_integer(id) do
    with {:ok, trigger} <- get(id), do: fire_now_trigger(trigger)
  end

  def fire_now(_), do: {:error, "id must be an integer"}

  @doc false
  def execute_fire_now_effect(%{"fire" => fire} = effect) when is_map(fire) do
    with {:ok, trigger} <- current_definition(effect) do
      if action_binding_matches?(trigger),
        do: execute_prepared_fire(trigger, fire, true),
        else: {:error, :drift}
    end
  end

  def execute_fire_now_effect(_), do: {:error, :invalid_effect}

  defp prepare_test_fire(%{"kind" => "condition"} = trigger) do
    case Mcp.Triggers.Metrics.fetch(trigger["metric"], trigger["metric_args"] || %{}) do
      {:ok, value, extra} ->
        fields = condition_payload(trigger, value, extra)

        {:ok,
         %{
           "action" => trigger["action"],
           "rendered" => render_fields(trigger["payload_template"], fields),
           "snapshot" => fields,
           "subject" => condition_subject(trigger),
           "value" => to_string(value)
         }}

      {:no_value, reason} ->
        {:error, "metric has no value right now: #{reason}"}

      {:error, msg} ->
        {:error, "metric fetch failed: #{msg}"}
    end
  end

  defp prepare_test_fire(trigger) do
    fields = (Topics.get(trigger["event_topic"]) || %{})["fields"] || []
    snapshot = Map.new(fields, fn f -> {f, "test"} end)

    {:ok,
     %{
       "action" => trigger["action"],
       "rendered" =>
         render_template(trigger["payload_template"], trigger["event_topic"], snapshot),
       "snapshot" => snapshot,
       "subject" => nil,
       "value" => nil
     }}
  end

  defp execute_prepared_fire(trigger, fire, test?) do
    started = System.monotonic_time(:millisecond)

    {status, detail} =
      if fire["action"] == trigger["action"] do
        run_bound_action(trigger, fire["rendered"])
      else
        {"error", "Staged action no longer matches the trigger definition."}
      end

    duration = System.monotonic_time(:millisecond) - started

    record_fire(
      trigger,
      fire["snapshot"] || %{},
      fire["subject"],
      status,
      detail,
      duration,
      test?
    )

    result = %{"status" => status, "detail" => detail}
    {:ok, if(fire["value"], do: Map.put(result, "value", fire["value"]), else: result)}
  end

  defp fire_now_trigger(%{"kind" => "condition"} = trigger),
    do: fire_now_condition(trigger)

  defp fire_now_trigger(trigger) do
    fields = (Topics.get(trigger["event_topic"]) || %{})["fields"] || []
    payload = Map.new(fields, fn f -> {f, "test"} end)
    execute_fire_trigger(trigger, payload, nil, true)
  end

  defp fire_now_condition(t) do
    case Mcp.Triggers.Metrics.fetch(t["metric"], t["metric_args"] || %{}) do
      {:ok, value, extra} ->
        fields = condition_payload(t, value, extra)
        rendered = render_fields(t["payload_template"], fields)
        started = System.monotonic_time(:millisecond)
        {status, detail} = run_bound_action(t, rendered)
        duration = System.monotonic_time(:millisecond) - started
        record_fire(t, fields, condition_subject(t), status, detail, duration, true)
        {:ok, %{"status" => status, "detail" => detail, "value" => to_string(value)}}

      {:no_value, reason} ->
        {:error, "metric has no value right now: #{reason}"}

      {:error, msg} ->
        {:error, "metric fetch failed: #{msg}"}
    end
  end

  defp record_fire(trigger, payload, subject, status, detail, duration, test?) do
    Repo.query!(
      """
      INSERT INTO trigger_fires (trigger_id, subject, snapshot, action_status, detail, duration_ms, test)
      VALUES (?, ?, ?, ?, ?, ?, ?)
      """,
      [
        trigger["id"],
        subject,
        Jason.encode!(payload),
        status,
        detail,
        duration,
        bool_to_int(test?)
      ]
    )

    Repo.query!(
      """
      UPDATE triggers SET last_fired_at = datetime('now'), last_status = ?,
        last_detail = ?, fire_count = fire_count + 1, updated_at = datetime('now')
      WHERE id = ?
      """,
      [status, detail, trigger["id"]]
    )

    prune_fires(trigger["id"])
    maybe_notify(trigger, status, detail)
    broadcast(trigger["id"])
  end

  defp prune_fires(trigger_id) do
    Repo.query!(
      """
      DELETE FROM trigger_fires WHERE trigger_id = ? AND id NOT IN (
        SELECT id FROM trigger_fires WHERE trigger_id = ? ORDER BY id DESC LIMIT ?
      )
      """,
      [trigger_id, trigger_id, @fire_history_limit]
    )
  end

  # Error transitions + recovery only (cron's anti-flood pattern); never raises.
  defp maybe_notify(trigger, status, detail) do
    prev = trigger["last_status"]

    cond do
      status == "error" and prev != "error" ->
        Mcp.Approvals.Notifier.notify(
          "[mcp] trigger #{trigger["name"]} failed: #{String.slice(detail || "", 0, 200)}"
        )

      status == "ok" and prev == "error" ->
        Mcp.Approvals.Notifier.notify("[mcp] trigger #{trigger["name"]} recovered")

      true ->
        :ok
    end
  rescue
    _ -> :ok
  end

  defp broadcast(trigger_id) do
    Phoenix.PubSub.broadcast(Mcp.PubSub, "triggers:updates", {:trigger_fired, trigger_id})
  rescue
    _ -> :ok
  end

  # ── template rendering ──────────────────────────────────────────────────────

  @doc """
  Replace `{{field}}` placeholders with payload values — ONLY for the topic's
  declared whitelist; anything else stays literal. Values are short scalars by
  catalog design (the injection boundary: no document body text in prompts).
  """
  @spec render_template(String.t(), String.t() | nil, map()) :: String.t()
  def render_template(template, topic, payload) do
    fields = (Topics.get(topic || "") || %{})["fields"] || []
    render_fields(template, Map.take(stringify(payload), fields))
  end

  # The generalized renderer: replace {{k}} for exactly the given fields map
  # (condition fires build theirs from the evaluation context + metric args).
  defp render_fields(template, fields) when is_map(fields) do
    Enum.reduce(fields, template, fn {k, v}, acc ->
      String.replace(acc, "{{#{k}}}", to_string(v || ""))
    end)
  end

  # ── filters ─────────────────────────────────────────────────────────────────

  @doc "Evaluate a normalized filter list (AND) against a string-keyed payload."
  @spec filters_match?([map()], map()) :: boolean()
  def filters_match?(filters, payload) do
    Enum.all?(filters, fn %{"field" => f, "op" => op, "value" => v} ->
      match_one?(payload[f], op, v)
    end)
  end

  defp match_one?(actual, "eq", expected), do: loose_eq(actual, expected)
  defp match_one?(actual, "neq", expected), do: not loose_eq(actual, expected)

  defp match_one?(actual, "contains", expected),
    do: String.contains?(String.downcase(to_string(actual)), String.downcase(expected))

  defp match_one?(actual, op, expected) when op in ["gt", "gte", "lt", "lte"] do
    with {:ok, a} <- to_number(actual),
         {:ok, b} <- to_number(expected) do
      case op do
        "gt" -> a > b
        "gte" -> a >= b
        "lt" -> a < b
        "lte" -> a <= b
      end
    else
      _ -> false
    end
  end

  defp match_one?(_, _, _), do: false

  defp loose_eq(actual, expected) do
    case {to_number(actual), to_number(expected)} do
      {{:ok, a}, {:ok, b}} -> a == b
      _ -> to_string(actual) == expected
    end
  end

  defp to_number(v) when is_number(v), do: {:ok, v}

  defp to_number(v) when is_binary(v) do
    case Float.parse(v) do
      {n, ""} -> {:ok, n}
      _ -> :error
    end
  end

  defp to_number(_), do: :error

  # Accept "field op value" strings (tool wire form) or already-shaped maps
  # (Console / stored JSON); validate fields against the topic catalog.
  defp normalize_filters(filters, topic) when is_list(filters) do
    filters
    |> Enum.reduce_while({:ok, []}, fn f, {:ok, acc} ->
      case normalize_filter(f, topic) do
        {:ok, nf} -> {:cont, {:ok, [nf | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  defp normalize_filters(_, _), do: {:error, "filters must be a list"}

  defp normalize_filter(f, topic) when is_binary(f) do
    case String.split(f, " ", parts: 3) do
      [field, op, value] ->
        normalize_filter(%{"field" => field, "op" => op, "value" => value}, topic)

      _ ->
        {:error, "filter \"#{f}\" must be \"<field> <op> <value>\""}
    end
  end

  defp normalize_filter(%{} = f, topic) do
    field = trimmed(f["field"] || f[:field])
    op = trimmed(f["op"] || f[:op])
    value = to_string(f["value"] || f[:value] || "")
    fields = topic["fields"]

    cond do
      field == nil or field not in fields ->
        {:error,
         "unknown filter field \"#{field}\" for #{topic["topic"]} (fields: #{Enum.join(fields, ", ")})"}

      op not in @filter_ops ->
        {:error, "unknown filter op \"#{op}\" (one of: #{Enum.join(@filter_ops, ", ")})"}

      String.trim(value) == "" ->
        {:error, "filter on \"#{field}\" needs a value"}

      true ->
        {:ok, %{"field" => field, "op" => op, "value" => String.trim(value)}}
    end
  end

  defp normalize_filter(_, _), do: {:error, "each filter must be a \"field op value\" string"}

  # ── validation helpers ──────────────────────────────────────────────────────

  defp validate_metric(nil), do: {:error, "metric is required (see trigger_list_metrics)"}

  defp validate_metric(name) do
    case Mcp.Triggers.Metrics.get(name) do
      nil -> {:error, "unknown metric \"#{name}\" (see trigger_list_metrics)"}
      m -> {:ok, m}
    end
  end

  # Args arrive as a map (tool/Console) or the stored decoded JSON; every
  # value is stringified, required args must be present and non-empty.
  defp validate_metric_args(metric, args) when is_map(args) do
    args =
      Map.new(args, fn {k, v} -> {to_string(k), v |> to_string() |> String.trim()} end)
      |> Map.reject(fn {_k, v} -> v == "" end)

    declared = MapSet.new(metric["args"], & &1["name"])

    missing =
      metric["args"]
      |> Enum.filter(&(&1["required"] and not Map.has_key?(args, &1["name"])))
      |> Enum.map(& &1["name"])

    unknown = args |> Map.keys() |> Enum.reject(&MapSet.member?(declared, &1))

    cond do
      missing != [] ->
        {:error, "metric #{metric["metric"]} needs args: #{Enum.join(missing, ", ")}"}

      unknown != [] ->
        {:error,
         "unknown args for #{metric["metric"]}: #{Enum.join(unknown, ", ")} " <>
           "(takes: #{Enum.map_join(metric["args"], ", ", & &1["name"])})"}

      true ->
        {:ok, args}
    end
  end

  defp validate_metric_args(metric, _),
    do: {:error, "metric_args must be a map of #{metric["metric"]}'s args"}

  defp validate_condition_op(op) when op in @condition_ops, do: {:ok, op}

  defp validate_condition_op(op),
    do: {:error, "unknown condition op \"#{op}\" (one of: #{Enum.join(@condition_ops, ", ")})"}

  # Cost-based floors: a remote metric must not be hammered minutely, and an
  # expensive one (a remote call PER portfolio and the like) polls hourly at
  # most. Only a CHANGED poll or metric re-validates on update, so a
  # pre-floor rule stays editable (same pattern as action re-validation).
  defp validate_poll(nil, metric), do: {:ok, max(@default_poll_minutes, poll_floor(metric))}

  defp validate_poll(n, metric) when is_integer(n) and n >= 1 and n <= @max_poll_minutes do
    floor = poll_floor(metric)

    if n >= floor,
      do: {:ok, n},
      else:
        {:error, "poll_interval_minutes must be at least #{floor} for a #{metric["cost"]} metric"}
  end

  defp validate_poll(_, _),
    do: {:error, "poll_interval_minutes must be an integer between 1 and #{@max_poll_minutes}"}

  defp poll_floor(%{"cost" => "expensive"}), do: 60
  defp poll_floor(%{"cost" => "remote"}), do: 15
  defp poll_floor(_), do: 1

  defp updated_poll(current, changes, metric, metric_changed) do
    case changes[:poll_interval_minutes] do
      nil when not metric_changed ->
        {:ok, current["poll_interval_minutes"] || @default_poll_minutes}

      nil ->
        validate_poll(current["poll_interval_minutes"], metric)

      n ->
        validate_poll(n, metric)
    end
  end

  defp optional_pos_int(nil, _field), do: {:ok, nil}
  defp optional_pos_int(n, _field) when is_integer(n) and n >= 1, do: {:ok, n}
  defp optional_pos_int(_, field), do: {:error, "#{field} must be a positive integer"}

  defp validate_topic("event", nil),
    do: {:error, "event_topic is required (see trigger_list_topics)"}

  defp validate_topic("event", topic) do
    case Topics.get(topic) do
      nil -> {:error, "unknown event_topic \"#{topic}\" (see trigger_list_topics)"}
      t -> {:ok, t}
    end
  end

  defp validate_action(nil),
    do: {:error, "action is required (the cron action registry plus the built-in \"notify\")"}

  defp validate_action(name) do
    if action_available?(name) do
      {:ok, name}
    else
      names = available_actions() |> Enum.map(& &1["name"]) |> Enum.join(", ")
      {:error, "unknown action \"#{name}\" (available: #{names})"}
    end
  end

  # Every {{placeholder}} must be a declared field — catches typos AND keeps
  # interpolation inside the whitelist by construction.
  defp validate_template(template, fields) when is_binary(template) and is_list(fields) do
    unknown =
      Regex.scan(~r/\{\{(\w+)\}\}/, template)
      |> Enum.map(fn [_, f] -> f end)
      |> Enum.uniq()
      |> Enum.reject(&(&1 in fields))

    case unknown do
      [] ->
        {:ok, template}

      bad ->
        {:error,
         "template references unknown fields: #{Enum.join(bad, ", ")} " <>
           "(available: #{Enum.join(fields, ", ")})"}
    end
  end

  defp validate_template(_, _), do: {:error, "payload_template must be a string"}

  defp non_neg_int(n, _field) when is_integer(n) and n >= 0, do: {:ok, n}
  defp non_neg_int(_, field), do: {:error, "#{field} must be a non-negative integer"}

  # ── row shaping / small helpers ─────────────────────────────────────────────

  defp trigger_row([
         id,
         name,
         enabled,
         kind,
         event_topic,
         filters,
         once,
         metric,
         metric_args,
         op,
         threshold,
         poll,
         next_poll_at,
         state,
         last_value,
         refire,
         action,
         action_kind,
         action_fingerprint,
         template,
         cooldown,
         last_fired_at,
         last_status,
         last_detail,
         fire_count,
         inserted_at,
         updated_at
       ]) do
    %{
      "id" => id,
      "name" => name,
      "enabled" => enabled == 1,
      "kind" => kind,
      "event_topic" => event_topic,
      "filters" => decode_json(filters, []),
      "once_per_subject" => once == 1,
      "metric" => metric,
      "metric_args" => decode_json(metric_args, nil),
      "op" => op,
      "threshold" => threshold,
      "poll_interval_minutes" => poll,
      "next_poll_at" => next_poll_at,
      "state" => state,
      "last_value" => last_value,
      "refire_after_hours" => refire,
      "action" => action,
      "action_kind" => action_kind,
      "action_fingerprint" => action_fingerprint,
      "payload_template" => template,
      "cooldown_minutes" => cooldown,
      "last_fired_at" => last_fired_at,
      "last_status" => last_status,
      "last_detail" => last_detail,
      "fire_count" => fire_count,
      "inserted_at" => inserted_at,
      "updated_at" => updated_at
    }
  end

  defp decode_json(nil, default), do: default

  defp decode_json(s, default) when is_binary(s) do
    case Jason.decode(s) do
      {:ok, v} -> v
      _ -> default
    end
  end

  defp existing_effect(trigger, extra \\ %{}) do
    Map.merge(
      %{
        "targets" => policy_targets(trigger, {:id, trigger["id"]}),
        "trigger_id" => trigger["id"],
        "expected" => trigger_definition(trigger)
      },
      extra
    )
  end

  # Only rule-definition fields participate in drift detection. Runtime state
  # (fire counters, last result/value, next poll) may legitimately change while
  # an approval waits and does not alter the approved authority.
  defp trigger_definition(trigger) do
    Map.take(trigger, [
      "id",
      "name",
      "enabled",
      "kind",
      "event_topic",
      "filters",
      "once_per_subject",
      "metric",
      "metric_args",
      "op",
      "threshold",
      "poll_interval_minutes",
      "refire_after_hours",
      "action",
      "action_kind",
      "action_fingerprint",
      "payload_template",
      "cooldown_minutes"
    ])
  end

  defp current_definition(%{"trigger_id" => id, "expected" => expected})
       when is_integer(id) and is_map(expected) do
    case get(id) do
      {:ok, trigger} ->
        if trigger_definition(trigger) == expected, do: {:ok, trigger}, else: {:error, :drift}

      {:error, _} ->
        {:error, :drift}
    end
  end

  defp current_definition(_), do: {:error, :invalid_effect}

  defp with_current_definition(effect, fun) do
    case Repo.transaction(
           fn ->
             with {:ok, trigger} <- current_definition(effect),
                  {:ok, result} <- fun.(trigger) do
               result
             else
               {:error, reason} -> Repo.rollback(reason)
             end
           end,
           mode: :immediate
         ) do
      {:ok, result} -> {:ok, result}
      {:error, reason} -> {:error, reason}
    end
  end

  defp policy_targets(trigger, identity) do
    binding = binding_for_effect(trigger)

    [
      trigger_identity_target(identity),
      Target.automation("action-binding", [
        trigger["action"],
        binding["kind"],
        binding["fingerprint"]
      ])
    ]
  end

  defp trigger_identity_target({:name, name}),
    do: Target.automation("trigger-name", [name])

  defp trigger_identity_target({:id, id}),
    do: Target.automation("trigger-id", [Integer.to_string(id)])

  defp binding_for_effect(trigger) do
    if present?(trigger["action_kind"]) and present?(trigger["action_fingerprint"]) do
      %{
        "name" => trigger["action"],
        "kind" => trigger["action_kind"],
        "fingerprint" => trigger["action_fingerprint"]
      }
    else
      case action_binding(trigger["action"]) do
        {:ok, binding} -> binding
        {:error, _} -> %{"kind" => "unavailable", "fingerprint" => "unavailable"}
      end
    end
  end

  defp require_bound_action(trigger) do
    if action_binding_matches?(trigger),
      do: :ok,
      else: {:error, "The action definition changed; update and approve this trigger again."}
  end

  defp name_taken?(name) do
    match?(%{rows: [[_]]}, Repo.query!("SELECT id FROM triggers WHERE name = ?", [name]))
  end

  defp present?(value), do: is_binary(value) and value != ""

  defp fingerprint(value) do
    value
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp stringify(map) do
    Map.new(map, fn {k, v} -> {to_string(k), v} end)
  end

  defp parse_sqlite_dt(s) when is_binary(s) do
    iso = String.replace(s, " ", "T") <> "Z"

    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  defp require_text(nil, field), do: {:error, "#{field} is required"}
  defp require_text(v, _), do: {:ok, v}

  defp trimmed(v) when is_binary(v) do
    case String.trim(v) do
      "" -> nil
      t -> t
    end
  end

  defp trimmed(_), do: nil

  defp bool_to_int(true), do: 1
  defp bool_to_int(false), do: 0

  defp clamp(n, _default, max) when is_integer(n) and n > 0, do: min(n, max)
  defp clamp(_, default, _), do: default
end
