defmodule Mcp.Insights.ScanRequests do
  @moduledoc """
  Durable queue receipts and lifecycle state for pattern discovery scans.

  The Insights repository owns the user-visible request. Oban owns delivery.
  Those commits cannot be atomic across the two SQLite stores, so an enqueue
  failure is recorded on the request instead of leaving an ambiguous receipt.

  Canonical requests retain their existing active-request coalescing. Diagnostic
  admission is serialized in the same immediate transaction: one diagnostic may
  be active globally and an exact active retry reuses its receipt. Across both
  lanes, Console and MCP callers share a durable six-request rolling-hour budget;
  trusted scheduled canonical work keeps its independent cadence.
  """

  alias Mcp.Repos.Insights, as: Repo

  @terminal_states ~w(completed partial failed)
  @origins ~w(scheduled console mcp legacy)
  @scan_kinds ~w(canonical diagnostic)
  @interactive_hourly_budget 6
  @interactive_budget_window_ms 60 * 60 * 1_000

  @doc "Queue a canonical or diagnostic scan and return its durable receipt."
  @spec request(map(), keyword()) :: {:ok, map()} | {:error, String.t()}
  def request(params \\ %{}, opts \\ [])

  def request(params, opts) when is_map(params) and is_list(opts) do
    params = compact_params(params)
    scan_kind = Keyword.get(opts, :scan_kind, infer_scan_kind(params)) |> to_string()
    origin = Keyword.get(opts, :origin, "mcp") |> to_string()
    request_key = Keyword.get(opts, :request_key)
    task_owner = Keyword.get(opts, :task_owner)

    with :ok <- validate_member(scan_kind, @scan_kinds, "scan_kind"),
         :ok <- validate_member(origin, @origins, "origin"),
         :ok <- validate_request_key(request_key),
         {:ok, _window} <- Mcp.Insights.PatternDiscovery.validate_params(params),
         {:ok, request, duplicate?, task} <-
           insert_or_reuse(params, scan_kind, origin, request_key, task_owner),
         {:ok, queued} <- enqueue_if_needed(request, duplicate?) do
      {:ok, task || receipt(queued, duplicate?)}
    end
  rescue
    _error -> {:error, "pattern scan request could not be created"}
  end

  def request(_params, _opts),
    do: {:error, "params must be a map and opts must be a keyword list"}

  @doc "Fetch a request by public UUID or internal integer id."
  @spec get(String.t() | integer()) :: map() | nil
  def get(public_id) when is_binary(public_id), do: fetch("public_id", public_id)
  def get(id) when is_integer(id), do: fetch("id", id)

  @doc "Fetch a bounded status response by public UUID."
  @spec status(String.t()) :: {:ok, map()} | {:error, String.t()}
  def status(public_id) when is_binary(public_id) do
    case get(public_id) do
      nil -> {:error, "pattern scan request not found"}
      request -> {:ok, request |> reconcile_delivery() |> public_status()}
    end
  end

  @doc "Most recently requested scan, optionally restricted by kind."
  @spec latest(keyword()) :: map() | nil
  def latest(opts \\ []) do
    case Keyword.get(opts, :scan_kind) do
      nil ->
        Repo.query!(
          "SELECT * FROM pattern_scan_requests ORDER BY requested_at DESC, id DESC LIMIT 1",
          []
        )
        |> one_map()
        |> decode()

      kind when kind in @scan_kinds ->
        Repo.query!(
          "SELECT * FROM pattern_scan_requests WHERE scan_kind = ? ORDER BY requested_at DESC, id DESC LIMIT 1",
          [kind]
        )
        |> one_map()
        |> decode()

      kind ->
        raise ArgumentError, "unknown scan_kind: #{kind}"
    end
  end

  @doc "Bounded request history, newest first."
  @spec list(keyword()) :: [map()]
  def list(opts \\ []) do
    limit = opts |> Keyword.get(:limit, 20) |> clamp_limit(50)

    {where, params} =
      case Keyword.get(opts, :scan_kind) do
        nil -> {"", []}
        kind when kind in @scan_kinds -> {"WHERE scan_kind = ?", [kind]}
        kind -> raise ArgumentError, "unknown scan_kind: #{kind}"
      end

    Repo.query!(
      "SELECT * FROM pattern_scan_requests #{where} ORDER BY requested_at DESC, id DESC LIMIT ?",
      params ++ [limit]
    )
    |> rows_to_maps()
    |> Enum.map(&decode/1)
  end

  @doc false
  def claim(id, oban_job_id \\ nil) when is_integer(id) do
    now = now_ms()

    Repo.query!(
      """
      UPDATE pattern_scan_requests
      SET state = 'running', attempt_count = attempt_count + 1,
          started_at = COALESCE(started_at, ?), oban_job_id = COALESCE(?, oban_job_id),
          error_code = NULL, error_summary = NULL, updated_at = ?
      WHERE id = ? AND (
        state IN ('queued', 'retrying') OR
        (state = 'running' AND oban_job_id = ?)
      )
      """,
      [now, oban_job_id, now, id, oban_job_id]
    )

    case get(id) do
      %{"state" => "running"} = request -> {:ok, request}
      %{"state" => state} when state in @terminal_states -> {:terminal, state}
      nil -> {:error, "pattern scan request not found"}
      _ -> {:error, "pattern scan request is already running"}
    end
  end

  @doc false
  def retry(id, reason) when is_integer(id) do
    update_state(id, "retrying", nil, "scan_failed", summarize_error(reason), false)
  end

  @doc false
  def finish(id, state, run_id) when state in ["completed", "partial"] do
    update_state(id, state, run_id, nil, nil, true)
  end

  @doc false
  def fail(id, reason, code \\ "scan_failed", run_id \\ nil) when is_integer(id) do
    update_state(id, "failed", run_id, code, summarize_error(reason), true)
  end

  @doc false
  def terminalize_delivery(id, oban_job_id, state, run_id \\ nil)

  def terminalize_delivery(id, oban_job_id, state, run_id)
      when is_integer(id) and is_integer(oban_job_id) and
             state in ["completed", "partial", "failed"] do
    now = now_ms()
    error_code = if state == "failed", do: "scan_failed", else: nil
    error_summary = if state == "failed", do: summarize_error(:delivery_ended), else: nil

    Repo.query!(
      """
      UPDATE pattern_scan_requests
      SET state = ?, terminal_run_id = COALESCE(?, terminal_run_id), finished_at = ?,
          error_code = ?, error_summary = ?, updated_at = ?
      WHERE id = ? AND oban_job_id = ?
        AND state IN ('queued', 'running', 'retrying')
      """,
      [state, run_id, now, error_code, error_summary, now, id, oban_job_id]
    )

    case get(id) do
      nil -> {:error, "pattern scan request not found"}
      request -> {:ok, request}
    end
  end

  def terminalize_delivery(_id, _oban_job_id, _state, _run_id),
    do: {:error, "invalid delivery transition"}

  @doc false
  def public_status(nil), do: nil

  def public_status(request) do
    Map.take(request, [
      "public_id",
      "scan_kind",
      "origin",
      "params",
      "state",
      "attempt_count",
      "terminal_run_id",
      "requested_at",
      "started_at",
      "finished_at",
      "error_code",
      "error_summary"
    ])
    |> Map.put("scan_id", request["public_id"])
  end

  defp insert_or_reuse(params, kind, origin, key, task_owner) do
    Repo.transaction(
      fn ->
        {request, duplicate?} = find_or_admit(params, kind, origin, key)
        task = task_owner && Mcp.Insights.ScanTasks.attach(request["id"], task_owner)
        {request, duplicate?, task}
      end,
      mode: :immediate
    )
    |> unwrap_transaction()
  end

  defp find_or_admit(params, "canonical" = kind, origin, request_key) do
    case active_canonical() do
      nil ->
        admit_canonical(params, kind, origin, request_key)

      existing ->
        case Mcp.Insights.DiscoveryWorker.reconcile_delivery(existing) do
          {:terminal, _request} ->
            admit_canonical(params, kind, origin, request_key)

          :active ->
            {existing, true}
        end
    end
  end

  defp find_or_admit(params, "diagnostic" = kind, origin, request_key) do
    case active_diagnostic() do
      nil ->
        admit_diagnostic(params, kind, origin, request_key)

      existing ->
        case Mcp.Insights.DiscoveryWorker.reconcile_delivery(existing) do
          {:terminal, _request} ->
            admit_diagnostic(params, kind, origin, request_key)

          :active ->
            if existing["params"] == params,
              do: {existing, true},
              else: Repo.rollback(:diagnostic_active_conflict)
        end
    end
  end

  defp unwrap_transaction({:ok, {request, duplicate?, task}}),
    do: {:ok, request, duplicate?, task}

  defp unwrap_transaction({:error, :diagnostic_active_conflict}),
    do: {:error, "another diagnostic pattern scan is already active"}

  defp unwrap_transaction({:error, :interactive_hourly_budget}),
    do: {:error, "pattern scan hourly limit reached"}

  defp unwrap_transaction({:error, :request_key_conflict}),
    do: {:error, "pattern scan request key is already in use"}

  defp unwrap_transaction({:error, _reason}),
    do: {:error, "pattern scan request could not be created"}

  defp admit_canonical(params, kind, origin, request_key) do
    enforce_interactive_budget(origin)
    {insert_request(params, kind, origin, request_key), false}
  end

  defp admit_diagnostic(params, kind, origin, request_key) do
    case request_key && request_by_key(request_key) do
      %{"scan_kind" => ^kind, "params" => ^params} = existing ->
        {existing, true}

      existing when not is_nil(existing) ->
        Repo.rollback(:request_key_conflict)

      nil ->
        enforce_interactive_budget(origin)
        {insert_request(params, kind, origin, request_key), false}
    end
  end

  defp enforce_interactive_budget(origin) when origin in ["console", "mcp"] do
    if interactive_admissions_since(now_ms() - @interactive_budget_window_ms) >=
         @interactive_hourly_budget do
      Repo.rollback(:interactive_hourly_budget)
    end
  end

  defp enforce_interactive_budget(_origin), do: :ok

  defp insert_request(params, scan_kind, origin, request_key) do
    now = now_ms()
    public_id = Ecto.UUID.generate()

    %{rows: [[id]]} =
      Repo.query!(
        """
        INSERT INTO pattern_scan_requests
          (public_id, request_key, scan_kind, origin, params, state, attempt_count,
           requested_at, inserted_at, updated_at)
        VALUES (?, ?, ?, ?, ?, 'queued', 0, ?, ?, ?)
        RETURNING id
        """,
        [public_id, request_key, scan_kind, origin, Jason.encode!(params), now, now, now]
      )

    get(id)
  end

  defp enqueue_if_needed(%{"state" => state, "oban_job_id" => nil} = request, _duplicate?)
       when state in ["queued", "retrying"],
       do: enqueue_request(request)

  defp enqueue_if_needed(request, true), do: {:ok, request}
  defp enqueue_if_needed(request, false), do: enqueue_request(request)

  defp enqueue_request(request) do
    job = Mcp.Insights.DiscoveryWorker.new(%{"request_id" => request["id"]})

    case Oban.insert(job) do
      {:ok, job} ->
        now = now_ms()

        Repo.query!(
          "UPDATE pattern_scan_requests SET oban_job_id = ?, updated_at = ? WHERE id = ?",
          [job.id, now, request["id"]]
        )

        {:ok, get(request["id"])}

      {:error, reason} ->
        _ = fail(request["id"], reason, "enqueue_failed")
        {:error, "pattern scan could not be queued"}
    end
  end

  defp update_state(id, state, run_id, error_code, error_summary, terminal?) do
    now = now_ms()
    finished_at = if terminal?, do: now, else: nil

    Repo.query!(
      """
      UPDATE pattern_scan_requests
      SET state = ?, terminal_run_id = COALESCE(?, terminal_run_id), finished_at = ?,
          error_code = ?, error_summary = ?, updated_at = ?
      WHERE id = ?
      """,
      [state, run_id, finished_at, error_code, error_summary, now, id]
    )

    case get(id) do
      nil -> {:error, "pattern scan request not found"}
      request -> {:ok, request}
    end
  end

  defp active_canonical do
    Repo.query!(
      """
      SELECT * FROM pattern_scan_requests
      WHERE scan_kind = 'canonical' AND state IN ('queued', 'running', 'retrying')
      ORDER BY requested_at DESC, id DESC LIMIT 1
      """,
      []
    )
    |> one_map()
    |> decode()
  end

  defp active_diagnostic do
    Repo.query!(
      """
      SELECT * FROM pattern_scan_requests
      WHERE scan_kind = 'diagnostic' AND state IN ('queued', 'running', 'retrying')
      ORDER BY requested_at DESC, id DESC LIMIT 1
      """,
      []
    )
    |> one_map()
    |> decode()
  end

  defp interactive_admissions_since(since_ms) do
    %{rows: [[count]]} =
      Repo.query!(
        """
        SELECT COUNT(*) FROM pattern_scan_requests
        WHERE origin IN ('console', 'mcp') AND requested_at >= ?
          AND COALESCE(error_code, '') != 'enqueue_failed'
        """,
        [since_ms]
      )

    count
  end

  defp request_by_key(key) do
    Repo.query!("SELECT * FROM pattern_scan_requests WHERE request_key = ? LIMIT 1", [key])
    |> one_map()
    |> decode()
  end

  defp reconcile_delivery(request) do
    case Mcp.Insights.DiscoveryWorker.reconcile_delivery(request) do
      {:terminal, reconciled} -> reconciled
      :active -> request
    end
  end

  defp fetch(field, value) do
    Repo.query!("SELECT * FROM pattern_scan_requests WHERE #{field} = ? LIMIT 1", [value])
    |> one_map()
    |> decode()
  end

  defp receipt(request, duplicate?) do
    %{
      "accepted" => true,
      "scan_id" => request["public_id"],
      "state" => request["state"],
      "scan_kind" => request["scan_kind"],
      "duplicate" => duplicate?,
      "requested_at" => request["requested_at"]
    }
  end

  defp infer_scan_kind(params) do
    if Enum.any?(~w(from to source), &(Map.get(params, &1) not in [nil, ""])),
      do: "diagnostic",
      else: "canonical"
  end

  defp compact_params(params) do
    params
    |> Enum.reduce(%{}, fn {key, value}, acc ->
      key = to_string(key)
      if value in [nil, ""], do: acc, else: Map.put(acc, key, value)
    end)
    |> Map.take(~w(from to source))
  end

  defp validate_request_key(nil), do: :ok
  defp validate_request_key(key) when is_binary(key) and byte_size(key) in 1..200, do: :ok
  defp validate_request_key(_), do: {:error, "request_key must be 1..200 bytes"}

  defp validate_member(value, allowed, field) do
    if value in allowed,
      do: :ok,
      else: {:error, "unknown #{field}: #{value} (one of #{Enum.join(allowed, ", ")})"}
  end

  # Request rows are exposed through MCP and Console. Provider errors may carry
  # paths, payload fragments, or private identifiers, so only an allowlisted
  # lifecycle summary crosses that boundary.
  defp summarize_error(_reason), do: "Pattern scan failed before completion."

  defp decode(nil), do: nil

  defp decode(row) do
    Map.update!(row, "params", fn json -> Jason.decode!(json) end)
  end

  defp rows_to_maps(%{rows: rows, columns: columns}) do
    Enum.map(rows, fn row -> columns |> Enum.zip(row) |> Map.new() end)
  end

  defp one_map(%{rows: [], columns: _columns}), do: nil
  defp one_map(%{rows: [row | _], columns: columns}), do: columns |> Enum.zip(row) |> Map.new()

  defp clamp_limit(value, max) when is_integer(value) and value > 0, do: min(value, max)
  defp clamp_limit(_value, _max), do: 20

  defp now_ms, do: System.system_time(:millisecond)
end
