defmodule Mcp.RequestLog do
  @moduledoc """
  The MCP request log (§ observability). Every `tools/call` is captured at the
  tool `execute/2` seam (the wrapper injected by `use Mcp.Tool`) with its
  arguments, result, calling connection (`client_id` + granted scope at call
  time), status and duration. Writes go through this GenServer so they never
  block or break the tool call — `record/5` only casts (and is fully defensive),
  and bodies are serialized + size-capped on the writer process.

  Retention is a rolling window: prune drops rows older than 30 days and keeps at
  most #{2000} entries. Pruning runs on writer startup, hourly, and opportunistically
  after writes so a quiet installation still honors the age boundary. Owner-only;
  surfaced in the Console "requests" page.
  """
  use GenServer
  import Ecto.Query
  alias Mcp.Repos.Audit, as: Repo
  alias Mcp.RequestLog.Entry

  @max_rows 2_000
  @max_age_seconds 30 * 86_400
  # Per-body size cap. Large enough that typical tool responses (e.g. a full
  # blood-panel read) serialize whole and stay valid JSON for the Console's
  # pretty-printer; bodies above this are truncated (the Console renders the
  # truncated remainder leniently rather than as an escaped blob).
  @body_cap 64_000
  @prune_every 200
  @prune_interval_ms :timer.hours(1)
  @persona_bootstrap_tool "mcp.get_context"

  defmodule Entry do
    @moduledoc false
    use Ecto.Schema

    schema "mcp_requests" do
      field(:at, :integer)
      field(:client_id, :string)
      field(:tool, :string)
      field(:scope, :string)
      field(:status, :string)
      field(:duration_ms, :integer)
      field(:params_json, :string)
      field(:result_json, :string)
    end
  end

  # ── capture (called from the Mcp.Tool execute wrapper) ──────────────────────

  @doc """
  Record a completed tool call. Extracts the calling connection from the frame,
  splits the result into a status + the response payload (dropping the frame),
  and casts to the writer. Never raises into the caller.
  """
  def record(tool, params, frame, started_ms, result) do
    auth = safe_auth(frame)
    {status, payload} = split_result(result)
    dur = System.monotonic_time(:millisecond) - started_ms

    GenServer.cast(
      __MODULE__,
      {:log,
       %{
         at: System.system_time(:second),
         client_id: auth[:client_id],
         tool: tool,
         scope: auth[:scope],
         status: status,
         duration_ms: dur,
         params: params,
         payload: payload
       }}
    )

    :ok
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp safe_auth(%{assigns: %{mcp_auth: a}}) when is_map(a), do: a
  defp safe_auth(_), do: %{}

  # Drop the frame (elem 2) so the auth claims / assigns are never serialized.
  defp split_result({:reply, resp, _frame}), do: {"ok", resp}
  defp split_result({:error, err, _frame}), do: {"error", err}
  defp split_result({:noreply, _frame}), do: {"noreply", nil}
  defp split_result(other), do: {"ok", other}

  # ── reads (Console) ─────────────────────────────────────────────────────────

  def recent(opts \\ []) do
    Entry
    |> filter(opts)
    |> order_by([e], desc: e.at, desc: e.id)
    |> limit(^Keyword.get(opts, :limit, 100))
    |> Repo.all()
  end

  def get(id), do: Repo.get(Entry, id)
  def count, do: Repo.aggregate(Entry, :count, :id)

  @doc """
  Return the newest retained Persona-bearing `mcp.get_context` response for each
  requested agent.

  A receipt is counted only when a successful `mcp.get_context` response can be
  decoded and contains a ready simulated Persona for one of `agent_ids`. It
  proves that the server produced the context response before the transport
  seam; it does not prove conversation timing, transport receipt, or model
  application. The scan is limited to the request-log retention window.
  """
  def latest_persona_context_responses(agent_ids, opts \\ []) when is_list(agent_ids) do
    limit = opts |> Keyword.get(:limit, @max_rows) |> receipt_limit()
    now = Keyword.get(opts, :now, System.system_time(:second))
    cutoff = now - @max_age_seconds
    requested_agents = canonical_agent_set(agent_ids)
    tool = @persona_bootstrap_tool

    if MapSet.size(requested_agents) == 0 do
      %{}
    else
      Entry
      |> where(
        [e],
        e.status == "ok" and e.tool == ^tool and e.at >= ^cutoff and e.at <= ^now
      )
      |> order_by([e], desc: e.at, desc: e.id)
      |> limit(^limit)
      |> select([e], %{
        at: e.at,
        tool: e.tool,
        result_json: e.result_json
      })
      |> Repo.all()
      |> Enum.reduce(%{}, &put_persona_bootstrap_response(&1, &2, requested_agents))
    end
  end

  @doc """
  Aggregate the bounded request log into the operational snapshot used by the
  Console overview. The default window is the last 24 hours. The returned
  buckets cover the complete window in 24 equal slices and are deliberately
  body-free: only counts, durations, tools and distinct caller ids are read.

  `:now` is an internal deterministic-test seam; production callers omit it.
  """
  def summary(seconds \\ 86_400, opts \\ [])
      when is_integer(seconds) and seconds > 0 and is_list(opts) do
    now = Keyword.get(opts, :now, System.system_time(:second))
    cutoff = now - seconds

    rows =
      Entry
      |> where([e], e.at >= ^cutoff and e.at <= ^now)
      |> select([e], %{
        at: e.at,
        client_id: e.client_id,
        tool: e.tool,
        status: e.status,
        duration_ms: e.duration_ms
      })
      |> Repo.all()

    durations =
      rows
      |> Enum.map(& &1.duration_ms)
      |> Enum.filter(&(is_integer(&1) and &1 >= 0))
      |> Enum.sort()

    errors = Enum.count(rows, &(&1.status == "error"))

    %{
      window_seconds: seconds,
      calls: length(rows),
      errors: errors,
      ok: length(rows) - errors,
      avg_duration_ms: average(durations),
      p95_duration_ms: percentile(durations, 95),
      active_clients:
        rows
        |> Enum.map(& &1.client_id)
        |> Enum.reject(&is_nil/1)
        |> MapSet.new()
        |> MapSet.size(),
      retained: count(),
      top_tools: top_tools(rows),
      buckets: buckets(rows, cutoff, seconds, 24)
    }
  end

  def clients do
    Entry
    |> distinct(true)
    |> select([e], e.client_id)
    |> Repo.all()
    |> Enum.reject(&is_nil/1)
    |> Enum.sort()
  end

  @doc """
  Count distinct calling connections that made a `tools/call` within the last
  `seconds` — a live-activity pulse. Because the log tags every call by the
  auth's `client_id` (OAuth clients as-is, service tokens as `service:<name>`),
  this spans both credential types. Nil client_ids (unauthenticated frames) are
  ignored. Bounded by the retention window (≤ #{@max_rows} rows).
  """
  def active_clients(seconds \\ 3_600) do
    cutoff = System.system_time(:second) - seconds

    Entry
    |> where([e], e.at >= ^cutoff and not is_nil(e.client_id))
    |> distinct(true)
    |> select([e], e.client_id)
    |> Repo.all()
    |> length()
  end

  def tools_seen do
    Entry |> distinct(true) |> select([e], e.tool) |> order_by([e], asc: e.tool) |> Repo.all()
  end

  defp average([]), do: 0
  defp average(values), do: round(Enum.sum(values) / length(values))

  defp percentile([], _percent), do: 0

  defp percentile(values, percent) do
    index = max(div(length(values) * percent + 99, 100) - 1, 0)
    Enum.at(values, index, 0)
  end

  defp top_tools(rows) do
    rows
    |> Enum.group_by(& &1.tool)
    |> Enum.map(fn {tool, entries} ->
      %{tool: tool, calls: length(entries), errors: Enum.count(entries, &(&1.status == "error"))}
    end)
    |> Enum.sort_by(&{-&1.calls, &1.tool})
    |> Enum.take(5)
  end

  defp buckets(rows, cutoff, seconds, count) do
    width = max(div(seconds + count - 1, count), 1)

    counts =
      Enum.group_by(rows, fn row ->
        row.at
        |> Kernel.-(cutoff)
        |> max(0)
        |> div(width)
        |> min(count - 1)
      end)

    buckets =
      for index <- 0..(count - 1) do
        entries = Map.get(counts, index, [])

        %{
          from: cutoff + index * width,
          calls: length(entries),
          errors: Enum.count(entries, &(&1.status == "error"))
        }
      end

    max_calls = buckets |> Enum.map(& &1.calls) |> Enum.max(fn -> 0 end)
    Enum.map(buckets, &Map.put(&1, :height, bucket_height(&1.calls, max_calls)))
  end

  defp bucket_height(0, _max), do: 0
  defp bucket_height(_calls, 0), do: 0
  defp bucket_height(calls, max_calls), do: max(round(calls / max_calls * 100), 8)

  defp filter(q, opts) do
    q
    |> maybe(opts[:client_id], fn q, v -> where(q, [e], e.client_id == ^v) end)
    |> maybe(opts[:tool], fn q, v -> where(q, [e], e.tool == ^v) end)
    |> maybe(opts[:status], fn q, v -> where(q, [e], e.status == ^v) end)
    |> maybe(present(opts[:query]), fn q, v ->
      like = "%#{v}%"

      where(
        q,
        [e],
        like(e.tool, ^like) or like(e.params_json, ^like) or like(e.result_json, ^like)
      )
    end)
  end

  defp maybe(q, v, _f) when v in [nil, ""], do: q
  defp maybe(q, v, f), do: f.(q, v)

  defp present(s) when is_binary(s) do
    case String.trim(s) do
      "" -> nil
      t -> t
    end
  end

  defp present(_), do: nil

  defp receipt_limit(value) when is_integer(value), do: value |> max(1) |> min(@max_rows)
  defp receipt_limit(_value), do: @max_rows

  defp canonical_agent_set(agent_ids) do
    Enum.reduce(agent_ids, MapSet.new(), fn agent_id, agents ->
      case Mcp.AgentId.validate(agent_id) do
        {:ok, agent_id} -> MapSet.put(agents, agent_id)
        {:error, _reason} -> agents
      end
    end)
  end

  defp put_persona_bootstrap_response(%{at: at} = row, receipts, requested_agents)
       when is_integer(at) do
    with {:ok, payload} <- decode_tool_payload(row.result_json),
         %{"agent" => agent, "simulated" => true, "status" => "ready"} <-
           payload["persona"],
         {:ok, agent} <- Mcp.AgentId.validate(agent),
         true <- MapSet.member?(requested_agents, agent) do
      Map.put_new(receipts, agent, %{
        "at" => at,
        "tool" => row.tool
      })
    else
      _other -> receipts
    end
  end

  defp put_persona_bootstrap_response(_row, receipts, _requested_agents), do: receipts

  defp decode_tool_payload(result_json) when is_binary(result_json) do
    with {:ok, response} when is_map(response) <- Jason.decode(result_json),
         false <- response["isError"] do
      decoded_response_payload(response)
    else
      _other -> :error
    end
  end

  defp decode_tool_payload(_result_json), do: :error

  defp decoded_response_payload(%{"structured_content" => payload}) when is_map(payload),
    do: {:ok, payload}

  defp decoded_response_payload(%{"content" => content}) when is_list(content) do
    Enum.find_value(content, :error, fn
      %{"type" => "text", "text" => text} when is_binary(text) ->
        case Jason.decode(text) do
          {:ok, payload} when is_map(payload) -> {:ok, payload}
          _other -> nil
        end

      _content ->
        nil
    end)
  end

  defp decoded_response_payload(_response), do: :error

  # ── GenServer (serialized writer + opportunistic pruner) ────────────────────

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true
  def init(:ok), do: {:ok, %{since_prune: 0}, {:continue, :prune}}

  @impl true
  def handle_continue(:prune, state) do
    schedule_prune()
    safe_prune()
    {:noreply, state}
  end

  @impl true
  def handle_info(:prune, state) do
    schedule_prune()
    safe_prune()
    {:noreply, %{state | since_prune: 0}}
  end

  @impl true
  def handle_cast({:log, m}, state) do
    Repo.insert!(%Entry{
      at: m.at,
      client_id: m.client_id,
      tool: m.tool,
      scope: m.scope,
      status: m.status,
      duration_ms: m.duration_ms,
      params_json: encode(m.params),
      result_json: encode(m.payload)
    })

    if state.since_prune + 1 >= @prune_every do
      prune()
      {:noreply, %{state | since_prune: 0}}
    else
      {:noreply, %{state | since_prune: state.since_prune + 1}}
    end
  rescue
    # Logging must never crash the writer (e.g. sandbox ownership in tests, or a
    # transient DB error) — drop the entry and keep going.
    _ -> {:noreply, state}
  end

  @doc "Prune to the retention window: drop > 30 days old, then keep only the newest #{@max_rows}."
  def prune do
    cutoff = System.system_time(:second) - @max_age_seconds
    Repo.delete_all(from(e in Entry, where: e.at < ^cutoff))

    if count() > @max_rows do
      stale =
        Entry
        |> order_by([e], desc: e.at, desc: e.id)
        # SQLite rejects OFFSET without LIMIT; -1 means "no limit".
        |> limit(-1)
        |> offset(^@max_rows)
        |> select([e], e.id)
        |> Repo.all()

      if stale != [], do: Repo.delete_all(from(e in Entry, where: e.id in ^stale))
    end

    :ok
  end

  defp safe_prune do
    prune()
  rescue
    # Retention maintenance must not take down the request-log writer if the
    # audit store is temporarily unavailable during startup or maintenance.
    _ -> :ok
  end

  defp schedule_prune, do: Process.send_after(self(), :prune, @prune_interval_ms)

  # ── serialization (JSON-able, size-capped) ──────────────────────────────────

  @doc false
  def encode(nil), do: nil

  def encode(term) do
    case Jason.encode(jsonable(term)) do
      {:ok, json} -> cap(json)
      _ -> cap(inspect(term, limit: :infinity, printable_limit: @body_cap))
    end
  rescue
    _ -> cap(inspect(term))
  end

  defp cap(s) when byte_size(s) <= @body_cap, do: s
  defp cap(s), do: binary_part(s, 0, @body_cap) <> "…[truncated]"

  # Coerce arbitrary terms into something Jason can encode: structs -> maps,
  # tuples -> lists, anything exotic (pids, refs, fns) -> inspect string.
  defp jsonable(%_{} = struct),
    do: struct |> Map.from_struct() |> Map.drop([:__meta__]) |> jsonable()

  defp jsonable(m) when is_map(m), do: Map.new(m, fn {k, v} -> {jkey(k), jsonable(v)} end)
  defp jsonable(l) when is_list(l), do: Enum.map(l, &jsonable/1)
  defp jsonable(t) when is_tuple(t), do: t |> Tuple.to_list() |> jsonable()

  defp jsonable(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v) or is_atom(v),
    do: v

  defp jsonable(v), do: inspect(v)

  defp jkey(k) when is_atom(k) or is_binary(k), do: k
  defp jkey(k), do: inspect(k)
end
