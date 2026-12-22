# Trigger tools — cross-context event/condition rules (Mcp.Triggers):
# "IF <domain event matches> THEN <fire one allowlisted action>". The umbrella
# detects and audits; the intelligence lives in whatever the action wakes (the
# built-in "prompt" action = one external-agent turn). Owner-facing management
# also lives on the Console /triggers page.

defmodule Mcp.Triggers.ToolUtil do
  @moduledoc false
  alias Anubis.Server.Response

  def json(data), do: Response.json(Response.tool(), data)
  def err(msg), do: Response.error(Response.tool(), msg)
  def reply({:ok, data}, frame), do: {:reply, json(data), frame}
  def reply({:error, msg}, frame), do: {:reply, err(msg), frame}

  @doc false
  # Wire form ["symbol=INTC"] -> %{"symbol" => "INTC"}; nil passes through so
  # the context keeps absent-means-keep semantics on update.
  def parse_args(nil), do: nil

  def parse_args(list) when is_list(list) do
    Map.new(list, fn pair ->
      case String.split(to_string(pair), "=", parts: 2) do
        [k, v] -> {String.trim(k), String.trim(v)}
        [k] -> {String.trim(k), ""}
      end
    end)
  end

  def parse_args(other), do: other

  def approval_policy do
    %Mcp.Approvals.ToolPolicy{
      sensitive: true,
      auto_grantable: true,
      target_label: "trigger and action binding",
      target_placeholder: "paste exact canonical targets from approval review",
      target_help:
        "Use the complete canonical target tokens shown in an approval review; readable names do not match.",
      target_fn: &__MODULE__.policy_target/1,
      target_match: :exact
    }
  end

  def policy_target(effect), do: effect["targets"]

  def submit(tool, effect, frame) do
    tool
    |> Mcp.Approvals.submit(effect, connection_id: Mcp.Tools.Conn.id(frame))
    |> Mcp.Tools.ApprovalReply.reply(frame, "trigger.check_approval_status")
  end
end

defmodule Mcp.Tools.TriggerList do
  @moduledoc "List all triggers: name, enabled, kind, event topic, filters, action, cooldown/dedup settings, last fire outcome, and fire count. A trigger is an IF-THEN rule — IF a domain event matches its filters THEN an allowlisted action fires (e.g. wake the external agent with a prompt). Returns {triggers: [...], count}. See trigger_get for one, trigger_history for its fires."
  use Anubis.Server.Component, type: :tool, scopes: ["triggers:read"]
  use Mcp.Tool
  import Mcp.Triggers.ToolUtil
  @impl Mcp.Tool
  def name, do: "trigger.list"
  @impl Mcp.Tool
  def scopes, do: ["triggers:read"]

  schema do
  end

  @impl true
  def execute(_params, frame) do
    triggers = Mcp.Triggers.list()
    {:ok, %{"triggers" => triggers, "count" => length(triggers)}} |> reply(frame)
  end
end

defmodule Mcp.Tools.TriggerGet do
  @moduledoc "One trigger by id: the full rule (topic, filters, action, template, dedup/cooldown) plus last fire outcome and counts. Use trigger_history for the fire log."
  use Anubis.Server.Component, type: :tool, scopes: ["triggers:read"]
  use Mcp.Tool
  import Mcp.Triggers.ToolUtil
  @impl Mcp.Tool
  def name, do: "trigger.get"
  @impl Mcp.Tool
  def scopes, do: ["triggers:read"]

  schema do
    field :id, :integer, required: true, description: "Trigger id (from trigger_list)."
  end

  @impl true
  def execute(%{id: id}, frame), do: Mcp.Triggers.get(id) |> reply(frame)
end

defmodule Mcp.Tools.TriggerCreate do
  @moduledoc """
  Create a trigger — an IF-THEN rule. SENSITIVE / approval-gated: the fully
  normalized rule and exact action implementation fingerprint are staged for
  owner passkey approval, or auto-execute only when both rule identity and
  action binding satisfy a delegated policy. Poll trigger_check_approval_status
  when pending. Approving an enabled rule grants standing authority for all
  future matching firings until it is disabled, deleted, or its bound action
  definition changes.

  Kind "event" (default): IF an event on event_topic (see trigger_list_topics)
  passes ALL filters THEN the action fires with the rendered payload_template.
  Filters are "<field> <op> <value>" strings (ops: eq, neq, contains, gt, gte,
  lt, lte; fields per topic — e.g. "doctype eq lab_report").

  Kind "condition": IF a polled metric (see trigger_list_metrics) compares true
  against threshold (op: eq/neq/gt/gte/lt/lte) THEN the action fires.
  Conditions are edge-triggered: they fire once when true and re-arm only after
  becoming false; refire_after_hours optionally re-nags while true. metric_args
  are "name=value" strings (e.g. ["symbol=INTC"]); poll_interval_minutes
  defaults to 15, and remote metrics should use longer intervals.

  payload_template interpolates {{field}} from the topic catalog for events, or
  metric/value/threshold/op/unit plus metric args for conditions. Values are
  short scalars; a woken agent fetches full content itself. Actions come from
  the cron registry ("prompt" wakes the external agent) plus "notify" (owner push).
  once_per_subject:true applies to events; cooldown_minutes floors consecutive
  fires. A rule is enabled unless enabled:false is supplied.
  """
  use Anubis.Server.Component, type: :tool, scopes: ["triggers:write"]
  use Mcp.Tool
  import Mcp.Triggers.ToolUtil
  @impl Mcp.Tool
  def name, do: "trigger.create"
  @impl Mcp.Tool
  def scopes, do: ["triggers:write"]

  @impl Mcp.Tool
  def policy, do: Mcp.Triggers.ToolUtil.approval_policy()

  schema do
    field :name, :string,
      required: true,
      description: "Unique trigger name (kebab-case reads well)."

    field :kind, :string,
      required: false,
      description: "\"event\" (default) or \"condition\" (polled metric)."

    field :event_topic, :string,
      required: false,
      description:
        "EVENT kind: a topic from trigger_list_topics, e.g. \"vault.document.classified\"."

    field :filters, {:list, :string},
      required: false,
      description:
        "EVENT kind: AND-ed \"<field> <op> <value>\" conditions, e.g. [\"doctype eq lab_report\"]."

    field :metric, :string,
      required: false,
      description:
        "CONDITION kind: a metric from trigger_list_metrics, e.g. \"alpaca.stock_price\"."

    field :metric_args, {:list, :string},
      required: false,
      description: "CONDITION kind: \"name=value\" args, e.g. [\"symbol=INTC\"]."

    field :op, :string,
      required: false,
      description: "CONDITION kind: eq | neq | gt | gte | lt | lte."

    field :threshold, :string,
      required: false,
      description: "CONDITION kind: the comparison value, e.g. \"500\"."

    field :poll_interval_minutes, :integer,
      required: false,
      description: "CONDITION kind: minutes between evaluations (default 15, max 1440)."

    field :refire_after_hours, :integer,
      required: false,
      description:
        "CONDITION kind: re-nag every N hours while the condition stays true (default: only on the edge)."

    field :action, :string,
      required: true,
      description:
        "\"prompt\" (wake the external agent), \"notify\" (owner push), or a configured ACTIONS name."

    field :payload_template, :string,
      required: true,
      description: "What the action receives; {{field}} interpolates the declared fields."

    field :once_per_subject, :boolean,
      required: false,
      description:
        "EVENT kind: fire at most once per subject (e.g. per document id). Default false."

    field :cooldown_minutes, :integer,
      required: false,
      description: "Minimum minutes between fires (default 0)."

    field :enabled, :boolean, required: false, description: "Default true."
  end

  @impl true
  def execute(params, frame) do
    prepared =
      params
      |> Map.put(:metric_args, Mcp.Triggers.ToolUtil.parse_args(params[:metric_args]))
      |> Mcp.Triggers.prepare_create_effect()

    case prepared do
      {:ok, effect} -> Mcp.Triggers.ToolUtil.submit(name(), effect, frame)
      {:error, msg} -> {:reply, err(msg), frame}
    end
  end
end

defmodule Mcp.Tools.TriggerUpdate do
  @moduledoc """
  Edit a trigger by stable id; its kind is fixed at create. SENSITIVE /
  approval-gated: fully resolved before/after definitions and the exact action
  fingerprint are staged for owner passkey approval, or auto-execute only when
  both stable id and action binding satisfy a delegated policy. Definition or
  action drift fails closed. Poll trigger_check_approval_status when pending.
  Approving an enabled rule grants standing authority for future matching fires.

  Event fields: name, event_topic, filters (REPLACES the list), action,
  payload_template, once_per_subject, cooldown_minutes, enabled. Condition
  fields: name, metric, metric_args as "name=value" strings, op, threshold,
  poll_interval_minutes, refire_after_hours, action, payload_template,
  cooldown_minutes, enabled. Changing a condition metric binding re-arms it for
  the next evaluation. Omitted fields keep their value; supplied fields are
  revalidated against the catalogs and action registry. enabled is the
  enable/disable switch.
  """
  use Anubis.Server.Component, type: :tool, scopes: ["triggers:write"]
  use Mcp.Tool
  import Mcp.Triggers.ToolUtil
  @impl Mcp.Tool
  def name, do: "trigger.update"
  @impl Mcp.Tool
  def scopes, do: ["triggers:write"]

  @impl Mcp.Tool
  def policy, do: Mcp.Triggers.ToolUtil.approval_policy()

  schema do
    field :id, :integer, required: true, description: "Trigger id."
    field :name, :string, required: false, description: "New unique name."

    field :event_topic, :string,
      required: false,
      description: "EVENT kind: new topic (see trigger_list_topics)."

    field :filters, {:list, :string},
      required: false,
      description: "EVENT kind: REPLACES the filter list (\"<field> <op> <value>\" each)."

    field :metric, :string,
      required: false,
      description: "CONDITION kind: new metric (resets the armed state)."

    field :metric_args, {:list, :string},
      required: false,
      description: "CONDITION kind: REPLACES the args (\"name=value\" each)."

    field :op, :string, required: false, description: "CONDITION kind: new comparator."
    field :threshold, :string, required: false, description: "CONDITION kind: new threshold."

    field :poll_interval_minutes, :integer,
      required: false,
      description: "CONDITION kind: new poll interval."

    field :refire_after_hours, :integer,
      required: false,
      description: "CONDITION kind: new re-nag interval."

    field :action, :string, required: false, description: "New action name."
    field :payload_template, :string, required: false, description: "New template."
    field :once_per_subject, :boolean, required: false, description: "New dedup setting."
    field :cooldown_minutes, :integer, required: false, description: "New cooldown."
    field :enabled, :boolean, required: false, description: "Enable/disable the trigger."
  end

  @impl true
  def execute(%{id: id} = params, frame) do
    changes =
      params
      |> Map.drop([:id])
      |> Map.put(:metric_args, Mcp.Triggers.ToolUtil.parse_args(params[:metric_args]))

    case Mcp.Triggers.prepare_update_effect(id, changes) do
      {:ok, effect} -> Mcp.Triggers.ToolUtil.submit(name(), effect, frame)
      {:error, msg} -> {:reply, err(msg), frame}
    end
  end
end

defmodule Mcp.Tools.TriggerDelete do
  @moduledoc "Delete a trigger and its fire history permanently. SENSITIVE / approval-gated: deletion is bound to the current rule definition and stages for owner passkey approval, or auto-executes under a delegated policy bounded by `id:<id>`. Poll trigger_check_approval_status when pending."
  use Anubis.Server.Component, type: :tool, scopes: ["triggers:write"]
  use Mcp.Tool
  import Mcp.Triggers.ToolUtil
  @impl Mcp.Tool
  def name, do: "trigger.delete"
  @impl Mcp.Tool
  def scopes, do: ["triggers:write"]

  @impl Mcp.Tool
  def policy, do: Mcp.Triggers.ToolUtil.approval_policy()

  schema do
    field :id, :integer, required: true, description: "Trigger id."
  end

  @impl true
  def execute(%{id: id}, frame) do
    case Mcp.Triggers.prepare_existing_effect(id) do
      {:ok, effect} -> Mcp.Triggers.ToolUtil.submit(name(), effect, frame)
      {:error, msg} -> {:reply, err(msg), frame}
    end
  end
end

defmodule Mcp.Tools.TriggerFireNow do
  @moduledoc "Test-fire a trigger NOW. SENSITIVE / approval-gated: the current action, template, and rule definition stage for owner passkey approval, or auto-execute under a delegated policy bounded by `id:<id>`; definition drift fails closed. Poll trigger_check_approval_status when pending. The action runs for real and bypasses enabled/filters/dedup/cooldown."
  use Anubis.Server.Component, type: :tool, scopes: ["triggers:write"]
  use Mcp.Tool
  import Mcp.Triggers.ToolUtil
  @impl Mcp.Tool
  def name, do: "trigger.fire_now"
  @impl Mcp.Tool
  def scopes, do: ["triggers:write"]

  @impl Mcp.Tool
  def policy, do: Mcp.Triggers.ToolUtil.approval_policy()

  schema do
    field :id, :integer, required: true, description: "Trigger id."
  end

  @impl true
  def execute(%{id: id}, frame) do
    case Mcp.Triggers.prepare_fire_now_effect(id) do
      {:ok, effect} -> Mcp.Triggers.ToolUtil.submit(name(), effect, frame)
      {:error, msg} -> {:reply, err(msg), frame}
    end
  end
end

defmodule Mcp.Tools.TriggerCheckApprovalStatus do
  @moduledoc "Check a staged trigger action by request_id. Returns pending, approved, denied, expired, or executed plus the outcome once execution finishes."
  use Anubis.Server.Component, type: :tool, scopes: ["triggers:read"]
  use Mcp.Tool
  import Mcp.Triggers.ToolUtil
  @impl Mcp.Tool
  def name, do: "trigger.check_approval_status"
  @impl Mcp.Tool
  def scopes, do: ["triggers:read"]

  schema do
    field :request_id, :string,
      required: true,
      description: "The request_id returned by a staged trigger write."
  end

  @impl true
  def execute(%{request_id: id}, frame) do
    case Mcp.Approvals.public_status_for_connection(
           id,
           Mcp.Tools.Conn.id(frame),
           approval_tools()
         ) do
      nil -> {:reply, err("No such trigger request_id: #{id}"), frame}
      status -> {:reply, json(status), frame}
    end
  end

  defp approval_tools,
    do: Enum.filter(Mcp.Registry.sensitive_tools(), &String.starts_with?(&1, "trigger."))
end

defmodule Mcp.Tools.TriggerHistory do
  @moduledoc "Recent fires of one trigger, newest first: when, the event snapshot it fired on, the action outcome (ok/error + detail), duration, and whether it was a test fire. History keeps the last 100 fires per trigger."
  use Anubis.Server.Component, type: :tool, scopes: ["triggers:read"]
  use Mcp.Tool
  import Mcp.Triggers.ToolUtil
  @impl Mcp.Tool
  def name, do: "trigger.history"
  @impl Mcp.Tool
  def scopes, do: ["triggers:read"]

  schema do
    field :id, :integer, required: true, description: "Trigger id."
    field :limit, :integer, required: false, description: "Max fires (default 20, max 100)."
  end

  @impl true
  def execute(%{id: id} = params, frame) do
    with {:ok, _} <- Mcp.Triggers.get(id) do
      fires = Mcp.Triggers.history(id, params[:limit])
      {:ok, %{"fires" => fires, "count" => length(fires)}}
    end
    |> reply(frame)
  end
end

defmodule Mcp.Tools.TriggerListTopics do
  @moduledoc "The catalog of domain-event topics triggers can listen on: topic name, emitting context, the payload fields available to filters and {{field}} templates, and the subject field used for once-per-subject dedup. Code-owned and deny-by-default — a trigger cannot reference an undeclared topic."
  use Anubis.Server.Component, type: :tool, scopes: ["triggers:read"]
  use Mcp.Tool
  import Mcp.Triggers.ToolUtil
  @impl Mcp.Tool
  def name, do: "trigger.list_topics"
  @impl Mcp.Tool
  def scopes, do: ["triggers:read"]

  schema do
  end

  @impl true
  def execute(_params, frame) do
    topics = Mcp.Triggers.Topics.all()
    actions = Mcp.Triggers.available_actions()

    {:ok, %{"topics" => topics, "actions" => actions, "count" => length(topics)}}
    |> reply(frame)
  end
end

defmodule Mcp.Tools.TriggerListMetrics do
  @moduledoc "The catalog of pollable metrics for CONDITION triggers (\"IF alpaca.stock_price(symbol=INTC) lte 500 THEN ...\"): metric name, its args, the unit, polling cost (local SQLite vs remote HTTP — pick longer poll intervals for remote), and the extra {{fields}} its evaluation offers templates. Code-owned and deny-by-default — a rule cannot reference an undeclared metric."
  use Anubis.Server.Component, type: :tool, scopes: ["triggers:read"]
  use Mcp.Tool
  import Mcp.Triggers.ToolUtil
  @impl Mcp.Tool
  def name, do: "trigger.list_metrics"
  @impl Mcp.Tool
  def scopes, do: ["triggers:read"]

  schema do
  end

  @impl true
  def execute(_params, frame) do
    metrics = Mcp.Triggers.Metrics.all()

    {:ok,
     %{
       "metrics" => metrics,
       "count" => length(metrics),
       "ops" => Mcp.Triggers.condition_ops()
     }}
    |> reply(frame)
  end
end
