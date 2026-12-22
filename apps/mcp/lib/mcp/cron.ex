defmodule Mcp.Cron do
  @moduledoc """
  Cron context (ported from the earlier TypeScript server): a scheduler registry. Agents register
  recurring (cron) or one-shot jobs that fire an OPERATOR-allowlisted action with
  a payload — the operator owns what runs (see `Mcp.Cron.Actions`). The hand-
  rolled polling loop is replaced by Oban: `Mcp.Cron.Tick` (an Oban cron entry,
  every minute) enqueues a `Mcp.Cron.RunJob` per due job. Schema/semantics are
  preserved so the live SQLite file is adoptable in place.
  """
  alias Mcp.Repos.Cron, as: Repo
  alias Mcp.Approvals.Target
  alias Mcp.Cron.Expr
  alias Mcp.Cron.Actions

  # A run that came due during a brief downtime (crash/deploy) should still fire;
  # beyond this grace a long-overdue run is stale and skipped, not fired late.
  @restart_catchup_grace_s 10 * 60
  @run_history_limit 100

  # ── helpers ───────────────────────────────────────────────────────────────────

  defp iso(%DateTime{} = dt), do: dt |> DateTime.truncate(:second) |> DateTime.to_iso8601()
  defp now_iso, do: iso(DateTime.utc_now())

  defp rows_to_maps(%{rows: rows, columns: cols}),
    do: Enum.map(rows, fn row -> cols |> Enum.zip(row) |> Map.new() end)

  defp one_map(result) do
    case rows_to_maps(result) do
      [m | _] -> m
      [] -> nil
    end
  end

  # ── reads ─────────────────────────────────────────────────────────────────────

  def get_job(agent, name),
    do: one_map(Repo.query!("SELECT * FROM jobs WHERE agent = ? AND name = ?", [agent, name]))

  def get_job_by_id(id), do: one_map(Repo.query!("SELECT * FROM jobs WHERE id = ?", [id]))

  def list_jobs(agent \\ nil, include_disabled \\ true) do
    {sql, params} =
      case {agent, include_disabled} do
        {nil, true} ->
          {"SELECT * FROM jobs ORDER BY next_run_at IS NULL, next_run_at ASC", []}

        {nil, false} ->
          {"SELECT * FROM jobs WHERE enabled = 1 ORDER BY next_run_at IS NULL, next_run_at ASC",
           []}

        {a, true} ->
          {"SELECT * FROM jobs WHERE agent = ? ORDER BY next_run_at IS NULL, next_run_at ASC",
           [a]}

        {a, false} ->
          {"SELECT * FROM jobs WHERE agent = ? AND enabled = 1 ORDER BY next_run_at IS NULL, next_run_at ASC",
           [a]}
      end

    rows_to_maps(Repo.query!(sql, params))
  end

  def recent_runs(job_id, limit \\ 10) do
    limit = limit |> max(0) |> min(100)

    rows_to_maps(
      Repo.query!(
        "SELECT id, fired_at, status, detail, duration_ms FROM runs WHERE job_id = ? ORDER BY fired_at DESC LIMIT ?",
        [job_id, limit]
      )
    )
  end

  @doc "Public, shaped view of a job row (mirrors the earlier TypeScript server's publicJob)."
  def public_job(j) do
    schedule =
      if j["schedule_kind"] == "cron" do
        %{"kind" => "cron", "cron" => j["cron_expr"], "timezone" => j["timezone"]}
      else
        %{"kind" => "once", "run_at" => j["run_at"], "timezone" => j["timezone"]}
      end

    %{
      "id" => j["id"],
      "agent" => j["agent"],
      "name" => j["name"],
      "action" => j["action"],
      "payload" => j["payload"],
      "schedule" => schedule,
      "enabled" => j["enabled"] == 1,
      "next_run_at" => j["next_run_at"],
      "last_run_at" => j["last_run_at"],
      "last_status" => j["last_status"],
      "last_detail" => j["last_detail"],
      "run_count" => j["run_count"],
      "created_at" => j["created_at"],
      "updated_at" => j["updated_at"]
    }
  end

  # ── create / update / delete ────────────────────────────────────────────────────

  @doc """
  Create a job. `attrs` is a string-keyed map with agent/name/action and EITHER
  cron (+optional timezone) OR run_at. Returns {:ok, public_job} | {:error, msg}.
  """
  def create_job(attrs) do
    with {:ok, definition} <- resolve_create_definition(attrs) do
      try do
        insert_definition(definition)
      rescue
        e in Exqlite.Error ->
          if e.message =~ "UNIQUE" do
            {:error,
             "A job named \"#{attrs["name"]}\" already exists for agent \"#{attrs["agent"]}\". Use schedule_update or pick another name."}
          else
            {:error, e.message}
          end
      end
    end
  end

  @doc """
  Validate and resolve a schedule-create request without mutating the registry.
  The returned effect is suitable for `Mcp.Approvals`: it binds the exact
  requested job plus the delegated-policy target (`agent/name`).
  """
  def prepare_create_effect(attrs) when is_map(attrs) do
    with {:ok, definition} <- resolve_create_definition(attrs) do
      {:ok,
       %{
         "targets" => policy_targets(definition),
         "job" => definition
       }}
    end
  end

  @doc false
  def execute_create_effect(%{"job" => definition}) when is_map(definition) do
    case Repo.transaction(
           fn ->
             cond do
               get_job(definition["agent"], definition["name"]) ->
                 Repo.rollback(:drift)

               not action_binding_matches?(definition) ->
                 Repo.rollback(:drift)

               true ->
                 case insert_definition(definition) do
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

  @doc "Update a job (only provided keys change). Returns {:ok, public_job} | {:error, msg}."
  def update_job(agent, name, patch) do
    case get_job(agent, name) do
      nil ->
        {:error, "No job \"#{name}\" for agent \"#{agent}\""}

      job ->
        with {:ok, definition} <- resolve_update_definition(job, patch),
             do: apply_definition(definition)
    end
  end

  @doc """
  Validate an update without applying it and bind it to the current schedule
  definition. Approval execution fails with `:drift` if that definition changed.
  """
  def prepare_update_effect(agent, name, patch) do
    case get_job(agent, name) do
      nil ->
        {:error, "No job \"#{name}\" for agent \"#{agent}\""}

      job ->
        with {:ok, definition} <- resolve_update_definition(job, patch) do
          {:ok,
           existing_effect(job, %{
             "desired" => definition,
             "targets" => policy_targets(definition)
           })}
        end
    end
  end

  @doc false
  def execute_update_effect(%{"desired" => desired} = effect) when is_map(desired) do
    with_current_definition(effect, fn job ->
      if desired["id"] == job["id"] and approved_update_binding?(job, desired) do
        apply_definition(desired)
      else
        {:error, :drift}
      end
    end)
  end

  def execute_update_effect(_), do: {:error, :invalid_effect}

  def delete_job(agent, name) do
    %{num_rows: n} = Repo.query!("DELETE FROM jobs WHERE agent = ? AND name = ?", [agent, name])
    if n > 0, do: :ok, else: {:error, "No job \"#{name}\" for agent \"#{agent}\""}
  end

  @doc "Resolve an existing schedule into a content-bound approval effect."
  def prepare_existing_effect(agent, name) do
    case get_job(agent, name) do
      nil -> {:error, "No job \"#{name}\" for agent \"#{agent}\""}
      job -> {:ok, existing_effect(job)}
    end
  end

  @doc "Resolve an immediate run, requiring the rule's persisted action binding to remain current."
  def prepare_run_now_effect(agent, name) do
    case get_job(agent, name) do
      nil ->
        {:error, "No job \"#{name}\" for agent \"#{agent}\""}

      job ->
        with :ok <- require_bound_action(job), do: {:ok, existing_effect(job)}
    end
  end

  @doc false
  def execute_delete_effect(effect) when is_map(effect) do
    with_current_definition(effect, fn job ->
      case delete_job(job["agent"], job["name"]) do
        :ok ->
          {:ok,
           %{
             "deleted" => true,
             "agent" => job["agent"],
             "name" => job["name"]
           }}

        {:error, _} = error ->
          error
      end
    end)
  end

  def execute_delete_effect(_), do: {:error, :invalid_effect}

  @doc "Fire a job immediately (out of band). Returns {:ok, %{last_status, last_detail}} | {:error, msg}."
  def run_now(agent, name) do
    case get_job(agent, name) do
      nil ->
        {:error, "No job \"#{name}\" for agent \"#{agent}\""}

      job ->
        run_now_job(job)
    end
  end

  @doc false
  def execute_run_now_effect(effect) when is_map(effect) do
    with {:ok, job} <- current_definition(effect) do
      if action_binding_matches?(job), do: enqueue_approved_run(effect), else: {:error, :drift}
    end
  end

  def execute_run_now_effect(_), do: {:error, :invalid_effect}

  @doc false
  def execute_queued_run_now_effect(effect) when is_map(effect) do
    with {:ok, job} <- current_definition(effect) do
      if action_binding_matches?(job), do: run_now_job(job), else: {:error, :drift}
    end
  end

  def execute_queued_run_now_effect(_), do: {:error, :invalid_effect}

  @doc false
  def execute_queued_due_effect(effect) when is_map(effect) do
    with {:ok, job} <- current_definition(effect),
         true <- job["enabled"] == 1,
         true <- action_binding_matches?(job) do
      fire(job)
    else
      false -> {:error, :drift}
      {:error, _reason} = error -> error
    end
  end

  def execute_queued_due_effect(_), do: {:error, :invalid_effect}

  # ── schedule resolution ─────────────────────────────────────────────────────────

  defp resolve_schedule(%{"cron" => cron, "run_at" => run_at})
       when is_binary(cron) and is_binary(run_at),
       do: {:error, "Provide only one of \"cron\" or \"run_at\""}

  defp resolve_schedule(%{"cron" => cron} = attrs) when is_binary(cron) do
    tz = attrs["timezone"] || "UTC"

    with :ok <- check_tz(tz),
         :ok <- validate_cron(cron) do
      case Expr.next_run(cron, tz, DateTime.utc_now()) do
        nil -> {:error, "Cron expression yields no upcoming run"}
        d -> {:ok, {"cron", cron, nil, tz, iso(d)}}
      end
    end
  end

  defp resolve_schedule(%{"run_at" => run_at} = attrs) when is_binary(run_at) do
    tz = attrs["timezone"] || "UTC"

    with :ok <- check_tz(tz),
         {:ok, dt} <- parse_future(run_at) do
      {:ok, {"once", nil, iso(dt), tz, iso(dt)}}
    end
  end

  defp resolve_schedule(_), do: {:error, "Provide either \"cron\" or \"run_at\""}

  defp resolve_update_schedule(job, patch, tz) do
    cond do
      is_binary(patch["cron"]) ->
        with :ok <- validate_cron(patch["cron"]), do: {:ok, {"cron", patch["cron"], nil}}

      is_binary(patch["run_at"]) ->
        with {:ok, dt} <- parse_future(patch["run_at"]), do: {:ok, {"once", nil, iso(dt)}}

      true ->
        {:ok, {job["schedule_kind"], job["cron_expr"], job["run_at"]}}
    end
    |> case do
      {:ok, triple} -> maybe_check_tz(tz, triple)
      err -> err
    end
  end

  defp resolve_create_definition(attrs) do
    with :ok <- required_text(attrs["agent"], "agent"),
         :ok <- required_text(attrs["name"], "name"),
         :ok <- required_text(attrs["action"], "action"),
         {:ok, {kind, cron_expr, run_at, timezone, _next}} <- resolve_schedule(attrs),
         {:ok, binding} <- action_binding(attrs["action"]),
         nil <- get_job(attrs["agent"], attrs["name"]) do
      {:ok,
       %{
         "agent" => attrs["agent"],
         "name" => attrs["name"],
         "action" => attrs["action"],
         "action_kind" => binding["kind"],
         "action_fingerprint" => binding["fingerprint"],
         "payload" => attrs["payload"],
         "schedule_kind" => kind,
         "cron_expr" => cron_expr,
         "run_at" => run_at,
         "timezone" => timezone,
         "enabled" => 1
       }}
    else
      %{} ->
        {:error,
         "A job named \"#{attrs["name"]}\" already exists for agent \"#{attrs["agent"]}\". Use schedule_update or pick another name."}

      {:error, _} = error ->
        error
    end
  end

  defp resolve_update_definition(job, patch) do
    action = patch["action"] || job["action"]

    with :ok <- check_xor(patch),
         tz = patch["timezone"] || job["timezone"],
         :ok <- check_tz(tz),
         {:ok, {kind, cron_expr, run_at}} <- resolve_update_schedule(job, patch, tz) do
      enabled =
        case patch["enabled"] do
          nil -> job["enabled"]
          true -> 1
          false -> 0
        end

      with {:ok, binding} <- update_action_binding(job, action, patch, enabled) do
        {:ok,
         %{
           "id" => job["id"],
           "agent" => job["agent"],
           "name" => job["name"],
           "action" => action,
           "action_kind" => binding["kind"],
           "action_fingerprint" => binding["fingerprint"],
           "payload" =>
             if(Map.has_key?(patch, "payload"), do: patch["payload"], else: job["payload"]),
           "schedule_kind" => kind,
           "cron_expr" => cron_expr,
           "run_at" => run_at,
           "timezone" => tz,
           "enabled" => enabled
         }}
      end
    end
  end

  defp required_text(value, _field) when is_binary(value) and value != "", do: :ok
  defp required_text(_value, field), do: {:error, "#{field} is required"}

  defp existing_effect(job, extra \\ %{}) do
    Map.merge(
      %{
        "targets" => policy_targets(job),
        "job_id" => job["id"],
        "expected" => schedule_definition(job)
      },
      extra
    )
  end

  defp policy_targets(job) do
    binding = binding_for_effect(job)

    [
      Target.automation("cron-schedule", [job["agent"], job["name"]]),
      Target.automation("action-binding", [
        job["action"],
        binding["kind"],
        binding["fingerprint"]
      ])
    ]
  end

  defp binding_for_effect(job) do
    if present?(job["action_kind"]) and present?(job["action_fingerprint"]) do
      %{
        "name" => job["action"],
        "kind" => job["action_kind"],
        "fingerprint" => job["action_fingerprint"]
      }
    else
      case Actions.action_binding(job["action"]) do
        {:ok, binding} -> binding
        {:error, _} -> %{"kind" => "unavailable", "fingerprint" => "unavailable"}
      end
    end
  end

  defp schedule_definition(job) do
    Map.take(job, [
      "id",
      "agent",
      "name",
      "action",
      "action_kind",
      "action_fingerprint",
      "payload",
      "schedule_kind",
      "cron_expr",
      "run_at",
      "timezone",
      "enabled"
    ])
  end

  defp current_definition(%{"job_id" => id, "expected" => expected})
       when is_integer(id) and is_map(expected) do
    case get_job_by_id(id) do
      nil -> {:error, :drift}
      job -> if schedule_definition(job) == expected, do: {:ok, job}, else: {:error, :drift}
    end
  end

  defp current_definition(_), do: {:error, :invalid_effect}

  defp with_current_definition(effect, fun) do
    case Repo.transaction(
           fn ->
             with {:ok, job} <- current_definition(effect),
                  {:ok, result} <- fun.(job) do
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

  defp insert_definition(definition) do
    with {:ok, next} <- next_for_definition(definition) do
      Repo.query!(
        """
        INSERT INTO jobs
          (agent, name, action, action_kind, action_fingerprint, payload,
           schedule_kind, cron_expr, run_at, timezone, enabled, next_run_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """,
        [
          definition["agent"],
          definition["name"],
          definition["action"],
          definition["action_kind"],
          definition["action_fingerprint"],
          definition["payload"],
          definition["schedule_kind"],
          definition["cron_expr"],
          definition["run_at"],
          definition["timezone"],
          definition["enabled"],
          next
        ]
      )

      {:ok, public_job(get_job(definition["agent"], definition["name"]))}
    end
  end

  defp apply_definition(definition) do
    Repo.query!(
      """
      UPDATE jobs SET action = ?, action_kind = ?, action_fingerprint = ?, payload = ?,
        schedule_kind = ?, cron_expr = ?, run_at = ?, timezone = ?, enabled = ?,
        updated_at = datetime('now') WHERE id = ?
      """,
      [
        definition["action"],
        definition["action_kind"],
        definition["action_fingerprint"],
        definition["payload"],
        definition["schedule_kind"],
        definition["cron_expr"],
        definition["run_at"],
        definition["timezone"],
        definition["enabled"],
        definition["id"]
      ]
    )

    fresh = get_job_by_id(definition["id"])

    if fresh["enabled"] == 1 do
      recompute_next(fresh)
    else
      Repo.query!("UPDATE jobs SET next_run_at = NULL WHERE id = ?", [definition["id"]])
    end

    {:ok, public_job(get_job_by_id(definition["id"]))}
  end

  defp next_for_definition(%{"schedule_kind" => "once", "run_at" => run_at}) do
    with {:ok, dt} <- parse_future(run_at), do: {:ok, iso(dt)}
  end

  defp next_for_definition(%{
         "schedule_kind" => "cron",
         "cron_expr" => cron,
         "timezone" => timezone
       }) do
    with :ok <- check_tz(timezone),
         :ok <- validate_cron(cron) do
      case Expr.next_run(cron, timezone, DateTime.utc_now()) do
        nil -> {:error, "Cron expression yields no upcoming run"}
        next -> {:ok, iso(next)}
      end
    end
  end

  defp next_for_definition(_), do: {:error, :invalid_effect}

  defp action_binding(action) do
    case Actions.action_binding(action) do
      {:ok, binding} ->
        {:ok, binding}

      {:error, _} ->
        allowed = Enum.join(Actions.names(), ", ")

        {:error,
         "Unknown action \"#{action}\". Allowed: #{if allowed == "", do: "(none configured)", else: allowed}"}
    end
  end

  defp action_binding_matches?(job) do
    Actions.action_binding_matches?(%{
      "name" => job["action"],
      "kind" => job["action_kind"],
      "fingerprint" => job["action_fingerprint"]
    })
  end

  defp update_action_binding(job, action, patch, enabled) do
    if enabled == 0 and action == job["action"] and not Map.has_key?(patch, "action"),
      do: {:ok, binding_for_effect(job)},
      else: action_binding(action)
  end

  defp approved_update_binding?(job, desired) do
    action_binding_matches?(desired) or
      (desired["enabled"] == 0 and desired["action"] == job["action"])
  end

  defp enqueue_approved_run(effect) do
    args = Map.take(effect, ["job_id", "expected"])

    case args |> Mcp.Cron.RunJob.new() |> Oban.insert() do
      {:ok, %Oban.Job{conflict?: true}} ->
        {:error, :already_queued}

      {:ok, %Oban.Job{id: id}} ->
        {:ok,
         %{
           "queued" => true,
           "job_id" => effect["job_id"],
           "queue_job_id" => id
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp require_bound_action(job) do
    if action_binding_matches?(job),
      do: :ok,
      else: {:error, "The action definition changed; update and approve this schedule again."}
  end

  defp present?(value), do: is_binary(value) and value != ""

  defp maybe_check_tz(tz, triple) do
    case check_tz(tz) do
      :ok -> {:ok, triple}
      err -> err
    end
  end

  defp validate_cron(cron) do
    Expr.parse_cron(cron)
    :ok
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp parse_future(run_at) do
    case DateTime.from_iso8601(run_at) do
      {:ok, dt, _} ->
        if DateTime.compare(dt, DateTime.utc_now()) == :gt,
          do: {:ok, dt},
          else: {:error, "run_at must be in the future"}

      _ ->
        {:error, "Invalid run_at timestamp: \"#{run_at}\""}
    end
  end

  defp check_xor(%{"cron" => c, "run_at" => r}) when is_binary(c) and is_binary(r),
    do: {:error, "Provide only one of \"cron\" or \"run_at\""}

  defp check_xor(_), do: :ok

  defp check_tz(tz) do
    if Expr.valid_timezone?(tz), do: :ok, else: {:error, "Invalid IANA timezone: #{tz}"}
  end

  # ── firing (called by RunJob and run_now) ───────────────────────────────────────

  @doc "Run a job's action, record the run, and advance its schedule. Never raises."
  def fire(job) do
    started = System.monotonic_time(:millisecond)

    if action_binding_matches?(job) do
      {status, detail} = Actions.run(job["action"], job["payload"], task_name: job["name"])
      record(job, status, detail, System.monotonic_time(:millisecond) - started)
      maybe_notify(job, status, detail)
      advance(job)
    else
      detail =
        "Unknown action or action binding changed for \"#{job["action"]}\"; disabled until the schedule is updated and approved again."

      record(job, "error", detail, System.monotonic_time(:millisecond) - started)
      maybe_notify(job, "error", detail)
      Repo.query!("UPDATE jobs SET enabled = 0 WHERE id = ?", [job["id"]])
      advance(job)
    end

    :ok
  rescue
    # A long-running action may outlive the row (e.g. the wake deletes its own
    # job). A failed fire must never crash the scheduler.
    _ -> :ok
  end

  defp run_now_job(job) do
    fire(job)
    fresh = get_job_by_id(job["id"])

    {:ok,
     %{
       "fired" => true,
       "last_status" => fresh && fresh["last_status"],
       "last_detail" => fresh && fresh["last_detail"]
     }}
  end

  defp advance(job) do
    if job["schedule_kind"] == "once" do
      Repo.query!(
        "UPDATE jobs SET enabled = 0, next_run_at = NULL, updated_at = datetime('now') WHERE id = ?",
        [job["id"]]
      )
    else
      fresh = get_job_by_id(job["id"])
      if fresh && fresh["enabled"] == 1, do: recompute_next(fresh)
    end
  end

  # Owner notification on failure TRANSITIONS only (and on recovery), so a job
  # that keeps failing every minute doesn't flood the notify channel. `job` is
  # the pre-run row, so last_status is the PREVIOUS run's outcome. Best-effort:
  # the Notifier never blocks and this never raises into the scheduler.
  defp maybe_notify(job, status, detail) do
    label = "#{job["agent"]}/#{job["name"]}"

    cond do
      status == "error" and job["last_status"] != "error" ->
        Mcp.Approvals.Notifier.notify(
          "[mcp] cron job #{label} failed: #{String.slice(detail || "", 0, 200)}"
        )

      status == "ok" and job["last_status"] == "error" ->
        Mcp.Approvals.Notifier.notify("[mcp] cron job #{label} recovered")

      true ->
        :ok
    end
  rescue
    _ -> :ok
  end

  defp record(job, status, detail, duration_ms) do
    if get_job_by_id(job["id"]) do
      Repo.query!("INSERT INTO runs (job_id, status, detail, duration_ms) VALUES (?, ?, ?, ?)", [
        job["id"],
        status,
        detail,
        duration_ms
      ])

      Repo.query!(
        """
        UPDATE jobs SET last_run_at = datetime('now'), last_status = ?, last_detail = ?,
          run_count = run_count + 1, updated_at = datetime('now') WHERE id = ?
        """,
        [status, String.slice(detail || "", 0, 1000), job["id"]]
      )

      Repo.query!(
        """
        DELETE FROM runs WHERE job_id = ? AND id NOT IN (
          SELECT id FROM runs WHERE job_id = ? ORDER BY fired_at DESC LIMIT ?
        )
        """,
        [job["id"], job["id"], @run_history_limit]
      )
    end
  end

  # ── next-run recomputation ──────────────────────────────────────────────────────

  @doc "Recompute and persist next_run_at for one job row. Returns the ISO string or nil."
  def recompute_next(job) do
    next =
      cond do
        job["schedule_kind"] == "cron" and is_binary(job["cron_expr"]) ->
          case Expr.next_run(job["cron_expr"], job["timezone"], DateTime.utc_now()) do
            nil -> nil
            d -> iso(d)
          end

        job["schedule_kind"] == "once" and is_binary(job["run_at"]) ->
          case DateTime.from_iso8601(job["run_at"]) do
            {:ok, dt, _} ->
              if DateTime.compare(dt, DateTime.utc_now()) == :gt, do: job["run_at"], else: nil

            _ ->
              nil
          end

        true ->
          nil
      end

    Repo.query!("UPDATE jobs SET next_run_at = ?, updated_at = datetime('now') WHERE id = ?", [
      next,
      job["id"]
    ])

    next
  end

  @doc """
  Recompute next_run_at for every enabled job at boot. A run that came due while
  we were down but within the catch-up grace is left intact so the first tick
  fires it; otherwise it is advanced past (a long-overdue run is stale). A job
  with an unparseable expression is disabled with an error recorded.
  """
  def recompute_all do
    now = DateTime.utc_now()

    Enum.each(list_jobs(nil, false), fn job ->
      try do
        due = parse_iso(job["next_run_at"])

        missed_within_grace =
          due != nil and DateTime.compare(due, now) != :gt and
            DateTime.diff(now, due, :second) <= @restart_catchup_grace_s

        unless missed_within_grace, do: recompute_next(job)
      rescue
        e ->
          Repo.query!(
            "UPDATE jobs SET enabled = 0, last_status = ?, last_detail = ? WHERE id = ?",
            [
              "error",
              "Disabled on startup: #{Exception.message(e)}",
              job["id"]
            ]
          )
      end
    end)
  end

  defp parse_iso(nil), do: nil

  defp parse_iso(s) do
    case DateTime.from_iso8601(s) do
      {:ok, dt, _} -> dt
      _ -> nil
    end
  end

  # ── due selection (used by the Oban tick) ────────────────────────────────────────

  @doc "IDs of enabled jobs whose next_run_at is due (<= now)."
  def due_job_ids, do: Enum.map(due_jobs(), & &1["id"])

  @doc "Enqueue an Oban RunJob for every due job (called by Mcp.Cron.Tick each minute)."
  def enqueue_due do
    Enum.each(due_jobs(), fn job ->
      %{
        "source" => "due",
        "job_id" => job["id"],
        "expected" => schedule_definition(job)
      }
      |> Mcp.Cron.RunJob.new()
      |> Oban.insert()
    end)

    :ok
  end

  defp due_jobs do
    Repo.query!(
      "SELECT * FROM jobs WHERE enabled = 1 AND next_run_at IS NOT NULL AND next_run_at <= ? ORDER BY next_run_at ASC",
      [now_iso()]
    )
    |> rows_to_maps()
  end
end
