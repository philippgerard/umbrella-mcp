# Cron tools (scheduler registry). Scope split: cron:read (list_actions / list /
# get) vs cron:write (create / update / delete / run_now). Agents pick an
# operator-allowlisted action + payload; they cannot define what runs.

defmodule Mcp.Cron.ToolUtil do
  @moduledoc false
  alias Anubis.Server.Response

  def json(data), do: Response.json(Response.tool(), data)
  def err(msg), do: Response.error(Response.tool(), msg)

  # Atom-keyed peri params -> string-keyed map (only the provided keys).
  def s(params), do: Map.new(params, fn {k, v} -> {to_string(k), v} end)

  def approval_policy do
    %Mcp.Approvals.ToolPolicy{
      sensitive: true,
      auto_grantable: true,
      target_label: "schedule and action binding",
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
    |> Mcp.Tools.ApprovalReply.reply(frame, "cron.check_approval_status")
  end
end

defmodule Mcp.Tools.CronListActions do
  @moduledoc "List the actions a scheduled job may fire: the operator-allowlisted set, plus the built-in \"prompt\" action when the agent wake endpoint is configured (its payload is a natural-language instruction the external agent runs once; ask for owner delivery explicitly in the prompt). Agents cannot create actions."
  use Anubis.Server.Component, type: :tool, scopes: ["cron:read"]
  use Mcp.Tool
  import Mcp.Cron.ToolUtil
  @impl Mcp.Tool
  def name, do: "cron.list_actions"
  @impl Mcp.Tool
  def scopes, do: ["cron:read"]

  schema do
  end

  @impl true
  def execute(_params, frame), do: {:reply, json(%{"actions" => Mcp.Cron.Actions.list()}), frame}
end

defmodule Mcp.Tools.CronScheduleCreate do
  @moduledoc "Create a new scheduled job. SENSITIVE / approval-gated: the exact agent, name, action implementation fingerprint, payload, and schedule are staged for owner passkey approval, or auto-execute only when both the schedule identity and action binding satisfy a delegated policy. Poll cron_check_approval_status when pending. Approving an enabled recurring job grants standing authority for all future scheduled firings until it is disabled, deleted, or its bound action definition changes. Provide EITHER cron (recurring) OR run_at (one-shot timestamp), never both."
  use Anubis.Server.Component, type: :tool, scopes: ["cron:write"]
  use Mcp.Tool
  import Mcp.Cron.ToolUtil
  @impl Mcp.Tool
  def name, do: "cron.schedule_create"
  @impl Mcp.Tool
  def scopes, do: ["cron:write"]

  @impl Mcp.Tool
  def policy, do: Mcp.Cron.ToolUtil.approval_policy()

  schema do
    field :agent, :string,
      required: true,
      description: ~s(Your agent identifier, e.g. "assistant".)

    field :name, :string,
      required: true,
      description: ~s(Short unique job name within your agent, e.g. "morning-brief".)

    field :action, :string,
      required: true,
      description: "Name of an allowlisted action (from cron_list_actions)."

    field :payload, :string,
      required: false,
      description: "String passed to the action (e.g. the prompt)."

    field :cron, :string,
      required: false,
      description:
        ~s(5-field cron "m h dom mon dow", e.g. "30 7 * * *". Mutually exclusive with run_at.)

    field :run_at, :string,
      required: false,
      description:
        "ISO 8601 one-shot timestamp in UTC, e.g. \"2026-07-01T09:00:00Z\". Mutually exclusive with cron."

    field :timezone, :string,
      required: false,
      description: "IANA timezone for cron (default \"UTC\", e.g. \"Europe/Berlin\")."
  end

  @impl true
  def execute(params, frame) do
    case Mcp.Cron.prepare_create_effect(s(params)) do
      {:ok, effect} -> Mcp.Cron.ToolUtil.submit(name(), effect, frame)
      {:error, msg} -> {:reply, err(msg), frame}
    end
  end
end

defmodule Mcp.Tools.CronScheduleList do
  @moduledoc "List scheduled jobs (optionally filtered by agent), each with its next run time and last result."
  use Anubis.Server.Component, type: :tool, scopes: ["cron:read"]
  use Mcp.Tool
  import Mcp.Cron.ToolUtil
  @impl Mcp.Tool
  def name, do: "cron.schedule_list"
  @impl Mcp.Tool
  def scopes, do: ["cron:read"]

  schema do
    field :agent, :string, required: false, description: "Filter to one agent. Omit to list all."

    field :include_disabled, :boolean,
      required: false,
      description: "Include disabled jobs (default true)."
  end

  @impl true
  def execute(params, frame) do
    jobs =
      Mcp.Cron.list_jobs(Map.get(params, :agent), Map.get(params, :include_disabled, true))
      |> Enum.map(&Mcp.Cron.public_job/1)

    {:reply, json(%{"jobs" => jobs}), frame}
  end
end

defmodule Mcp.Tools.CronScheduleGet do
  @moduledoc "Get one job by (agent, name), including its next run time and recent run history. Use this when you know the exact agent and name; use cron_schedule_list to browse or discover jobs."
  use Anubis.Server.Component, type: :tool, scopes: ["cron:read"]
  use Mcp.Tool
  import Mcp.Cron.ToolUtil
  @impl Mcp.Tool
  def name, do: "cron.schedule_get"
  @impl Mcp.Tool
  def scopes, do: ["cron:read"]

  schema do
    field :agent, :string,
      required: true,
      description: "The job's owning agent, e.g. \"assistant\"."

    field :name, :string, required: true, description: "The job's name within that agent."

    field :history, :integer,
      required: false,
      description: "How many recent runs to include (default 10, max 100)."
  end

  @impl true
  def execute(%{agent: agent, name: name} = p, frame) do
    case Mcp.Cron.get_job(agent, name) do
      nil ->
        {:reply, err("No job \"#{name}\" for agent \"#{agent}\""), frame}

      job ->
        runs = Mcp.Cron.recent_runs(job["id"], Map.get(p, :history, 10))
        {:reply, json(Map.put(Mcp.Cron.public_job(job), "recent_runs", runs)), frame}
    end
  end
end

defmodule Mcp.Tools.CronScheduleUpdate do
  @moduledoc "Update an existing job. SENSITIVE / approval-gated: the fully resolved before/after definitions and exact action fingerprint are staged for owner passkey approval, or auto-execute only when both schedule identity and action binding satisfy a delegated policy; drift fails closed. Poll cron_check_approval_status when pending. Approving an enabled recurring job grants standing authority for its future scheduled firings. The job identity cannot be changed; omitted fields stay unchanged."
  use Anubis.Server.Component, type: :tool, scopes: ["cron:write"]
  use Mcp.Tool
  import Mcp.Cron.ToolUtil
  @impl Mcp.Tool
  def name, do: "cron.schedule_update"
  @impl Mcp.Tool
  def scopes, do: ["cron:write"]

  @impl Mcp.Tool
  def policy, do: Mcp.Cron.ToolUtil.approval_policy()

  schema do
    field :agent, :string,
      required: true,
      description: "The job's owning agent (identifies the job; not changed)."

    field :name, :string,
      required: true,
      description: "The job's name within that agent (identifies the job; not changed)."

    field :action, :string,
      required: false,
      description:
        "Replacement allowlisted action name (from cron_list_actions). Omit to keep the current action."

    field :payload, :string,
      required: false,
      description:
        "Replacement payload string passed to the action. Omit to keep the current payload."

    field :cron, :string,
      required: false,
      description: "New 5-field cron expression (switches job to recurring)."

    field :run_at, :string,
      required: false,
      description: "New one-shot ISO 8601 timestamp in UTC (switches job to one-shot)."

    field :timezone, :string, required: false
    field :enabled, :boolean, required: false, description: "Enable or disable without deleting."
  end

  @impl true
  def execute(%{agent: agent, name: name} = params, frame) do
    patch = params |> Map.drop([:agent, :name]) |> s()

    case Mcp.Cron.prepare_update_effect(agent, name, patch) do
      {:ok, effect} -> Mcp.Cron.ToolUtil.submit(name(), effect, frame)
      {:error, msg} -> {:reply, err(msg), frame}
    end
  end
end

defmodule Mcp.Tools.CronScheduleDelete do
  @moduledoc "Delete a job and its run history permanently. SENSITIVE / approval-gated: deletion is bound to the current schedule definition and stages for owner passkey approval, or auto-executes under a delegated policy bounded by `agent/name`. Poll cron_check_approval_status when pending."
  use Anubis.Server.Component, type: :tool, scopes: ["cron:write"]
  use Mcp.Tool
  import Mcp.Cron.ToolUtil
  @impl Mcp.Tool
  def name, do: "cron.schedule_delete"
  @impl Mcp.Tool
  def scopes, do: ["cron:write"]

  @impl Mcp.Tool
  def policy, do: Mcp.Cron.ToolUtil.approval_policy()

  schema do
    field :agent, :string,
      required: true,
      description: "The job's owning agent, e.g. \"assistant\"."

    field :name, :string, required: true, description: "The job's name within that agent."
  end

  @impl true
  def execute(%{agent: agent, name: name}, frame) do
    case Mcp.Cron.prepare_existing_effect(agent, name) do
      {:ok, effect} -> Mcp.Cron.ToolUtil.submit(name(), effect, frame)
      {:error, msg} -> {:reply, err(msg), frame}
    end
  end
end

defmodule Mcp.Tools.CronScheduleRunNow do
  @moduledoc "Queue a job to fire immediately, outside its normal schedule. SENSITIVE / approval-gated: the current action binding, payload, and schedule definition are staged for owner passkey approval, or auto-execute only when schedule identity and action binding satisfy a delegated policy. Poll cron_check_approval_status when pending. Approval enqueues a durable run so a long command/agent action never blocks the approval request; the worker revalidates the exact staged definition and action fingerprint immediately before firing. The action has real side effects."
  use Anubis.Server.Component, type: :tool, scopes: ["cron:write"]
  use Mcp.Tool
  import Mcp.Cron.ToolUtil
  @impl Mcp.Tool
  def name, do: "cron.schedule_run_now"
  @impl Mcp.Tool
  def scopes, do: ["cron:write"]

  @impl Mcp.Tool
  def policy, do: Mcp.Cron.ToolUtil.approval_policy()

  schema do
    field :agent, :string,
      required: true,
      description: "The job's owning agent, e.g. \"assistant\"."

    field :name, :string, required: true, description: "The job's name within that agent."
  end

  @impl true
  def execute(%{agent: agent, name: name}, frame) do
    case Mcp.Cron.prepare_run_now_effect(agent, name) do
      {:ok, effect} -> Mcp.Cron.ToolUtil.submit(name(), effect, frame)
      {:error, msg} -> {:reply, err(msg), frame}
    end
  end
end

defmodule Mcp.Tools.CronCheckApprovalStatus do
  @moduledoc "Check a staged cron action by request_id. Returns pending, approved, denied, expired, or executed plus the outcome once execution finishes."
  use Anubis.Server.Component, type: :tool, scopes: ["cron:read"]
  use Mcp.Tool
  import Mcp.Cron.ToolUtil
  @impl Mcp.Tool
  def name, do: "cron.check_approval_status"
  @impl Mcp.Tool
  def scopes, do: ["cron:read"]

  schema do
    field :request_id, :string,
      required: true,
      description: "The request_id returned by a staged cron write."
  end

  @impl true
  def execute(%{request_id: id}, frame) do
    case Mcp.Approvals.public_status_for_connection(
           id,
           Mcp.Tools.Conn.id(frame),
           approval_tools()
         ) do
      nil -> {:reply, err("No such cron request_id: #{id}"), frame}
      status -> {:reply, json(status), frame}
    end
  end

  defp approval_tools,
    do: Enum.filter(Mcp.Registry.sensitive_tools(), &String.starts_with?(&1, "cron."))
end
