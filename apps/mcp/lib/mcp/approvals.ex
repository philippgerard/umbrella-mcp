defmodule Mcp.Approvals do
  @moduledoc """
  The human out-of-band confirmer (§13.5) — the safety model that CalDAV-write
  (§10.1), Bank (§10.2) and Email-send (§10.3) all route through. A stage →
  confirm → execute state machine over its own `approvals.db`.

  The three independent layers (none substitutes for another, §13.5.1):

    1. **Content-bound staged action.** `stage/3` writes the FULLY-RESOLVED
       side effect (not raw args) to a `pending_actions` row; `payload_sha256`
       covers everything that determines the effect. `execute/2` reads bytes from
       that row (never re-parsed from the click) and the executor re-validates
       drift, HARD-FAILing on any change.

    2. **Fresh per-action WebAuthn assertion, challenge DERIVED from the row.**
       `challenge/1` = `HMAC(server_secret, id ‖ payload_sha256 ‖ nonce)`.
       `confirm/2` RECOMPUTES the expected challenge from the staged row and
       compares it to the signed `clientDataJSON.challenge` independently of any
       mutable lookup map — so even a compromised Console process cannot retarget
       a human's assertion onto different bytes. `origin` must equal the Console
       origin. (Wax verifies the assertion signature/UV upstream; this module is
       the anti-substitution + content-binding authority.)

    3. **Single-use, atomic state transition.** Every transition is a single-row
       `UPDATE … WHERE status=…` precondition (0 rows ⇒ conflict ⇒ reject).

  Every transition appends to the hash-chained, append-only `approval_audit`
  (§13.5.8). Park/resume is poll-based: the staged row is the single source of
  truth, restart-safe across the frequent auto-deploys (§13.5.6).
  """
  import Ecto.Query
  alias Mcp.Repos.Approvals, as: Repo
  alias Mcp.Approvals.{PendingAction, AuditEntry, ConsoleAuditEntry}

  @inbox_topic "approvals:inbox"
  @default_ttl 600
  @min_human_seconds 2

  def inbox_topic, do: @inbox_topic

  # The §10.0 #2 set — token possession is NEVER authority; each needs a fresh
  # Console WebAuthn ceremony (§13.5.4). Derived from each tool's declared
  # `policy/0` (`Mcp.Registry.sensitive_tools/0`) so adding a sensitive tool is a
  # one-place change — no separate hardcoded list to keep in sync.
  def sensitive_tools, do: Mcp.Registry.sensitive_tools()
  def sensitive_tool?(tool), do: tool in sensitive_tools()

  def now, do: System.system_time(:second)

  @doc "Milliseconds until a staged row has satisfied the human-review floor."
  def human_review_remaining_ms(%{requested_at: requested_at})
      when is_integer(requested_at) do
    max((requested_at + min_human_seconds() - now()) * 1_000, 0)
  end

  # ── stage (layer 1) ─────────────────────────────────────────────────────────

  @doc """
  Stage a fully-resolved side effect for human confirmation. `effect` is the
  resolved effect map (recipients + allow-list verdict / href + ETag / SCA
  session), NOT raw tool args. Returns `{:ok, pending_action}`; the MCP handler
  then parks and returns `{status: "pending_approval", request_id}`.

  Opts: `:ttl` (seconds, default #{@default_ttl}), `:connection_id`, `:principal`.
  """
  def stage(tool, effect, opts \\ []) when is_binary(tool) and is_map(effect) do
    row = persist_staged(tool, effect, opts)
    broadcast_new_pending(row)
    {:ok, row}
  end

  defp persist_staged(tool, effect, opts) do
    id = Ecto.UUID.generate()
    payload_json = canonical_json(effect)
    sha = sha256_hex(payload_json)
    nonce = random_hex(16)
    at = now()
    ttl = Keyword.get(opts, :ttl, @default_ttl)
    conn_id = Keyword.get(opts, :connection_id)

    row =
      Repo.insert!(%PendingAction{
        id: id,
        tool: tool,
        payload_json: payload_json,
        payload_sha256: sha,
        nonce: nonce,
        status: "pending",
        origin_connection_id: conn_id,
        requested_at: at,
        expires_at: at + ttl,
        notional_usd: Keyword.get(opts, :notional_usd)
      })

    append_audit(%{
      pending_id: id,
      event: "staged",
      principal: Keyword.get(opts, :principal, "agent"),
      payload_sha256: sha,
      matched: nil,
      connection_id: conn_id
    })

    row
  end

  @doc """
  Stage an idempotent effect once, reusing an identical unexpired pending row.

  By default, the dedupe key is the canonical payload plus tool and origin
  connection. `:dedupe_fields` may name payload keys that identify one logical
  target; in that mode a pending request for the same target wins even when the
  rest of the effect differs. The lookup and insert run under an IMMEDIATE
  transaction so concurrent Console tabs cannot multiply the same scope-set
  request. Ordinary sensitive actions continue to use `stage/3` and remain
  distinct.

  Returns `{:ok, row, :staged | :existing}`.
  """
  def stage_once(tool, effect, opts \\ []) when is_binary(tool) and is_map(effect) do
    payload_sha256 = effect |> canonical_json() |> sha256_hex()
    connection_id = Keyword.get(opts, :connection_id)
    dedupe_fields = dedupe_fields!(opts, effect)
    at = now()

    query =
      from(p in PendingAction,
        where: p.tool == ^tool and p.status == "pending" and p.expires_at > ^at,
        order_by: [desc: p.requested_at]
      )
      |> pending_origin_query(connection_id)

    {:ok, {disposition, row}} =
      Repo.transaction(
        fn ->
          case pending_dedupe_candidate(query, payload_sha256, effect, dedupe_fields) do
            nil ->
              row = persist_staged(tool, effect, opts)
              {:staged, row}

            row ->
              {:existing, row}
          end
        end,
        mode: :immediate
      )

    if disposition == :staged, do: broadcast_new_pending(row)
    {:ok, row, disposition}
  end

  @doc """
  Entry point for a sensitive tool: auto-execute if a delegated policy authorizes
  this (connection, tool, effect) within bounds (§ owner decision 2026-06-23),
  else stage for passkey approval. Returns `{:pending, row}` | `{:auto_ok,
  outcome}` | `{:auto_error, reason}`. Fail-safe: any doubt ⇒ stage.
  """
  def submit(tool, effect, opts \\ []) when is_binary(tool) and is_map(effect) do
    conn = Keyword.get(opts, :connection_id)

    case reserve_or_stage(tool, effect, conn, opts) do
      {:auto, row} ->
        # Execute OUTSIDE the reservation lock: the slow tool call (HTTP/SMTP)
        # must not hold the per-connection cap-claim serialization. The row is
        # already `approved` (and counted as in-flight usage) at this point.
        result = execute(row.id, fn payload -> Mcp.Approvals.Executor.run(tool, payload) end)
        Mcp.Approvals.Notifier.auto_executed(tool, conn, row, result)

        emit_event("approval.auto_executed", row, %{
          "status" => if(match?({:ok, _}, result), do: "ok", else: "error")
        })

        case result do
          {:ok, outcome} -> {:auto_ok, outcome}
          {:error, reason} -> {:auto_error, reason}
        end

      {:pending, row} ->
        {:pending, row}
    end
  end

  # Resolve any provider-backed amount before acquiring the SQLite write lock.
  # The policy and all constraints are rechecked under an IMMEDIATE transaction,
  # where the daily cap check and slot reservation cannot interleave across the
  # WAL pool (M3). On `:auto` the row is staged AND transitioned to `approved`
  # inside the lock, so `Policy.today_usage` sees it for any concurrent claim.
  # The same pre-resolved amount is used for admission and persistence; the actual
  # execute happens after commit, in `submit/3`.
  defp reserve_or_stage(tool, effect, conn, opts) do
    prepared = Mcp.Approvals.Policy.prepare_evaluation(conn, tool, effect)

    {:ok, outcome} =
      Repo.transaction(
        fn ->
          decision =
            case prepared do
              {:ok, resolved_amount} ->
                Mcp.Approvals.Policy.evaluate_prepared(conn, tool, effect, resolved_amount)

              {:fallback, _reason} = fallback ->
                fallback
            end

          case decision do
            {:auto, resolved_amount} ->
              principal = "auto:#{conn}"

              # The policy engine resolves the notional exactly once. Persist
              # that same value used for admission so daily-cap accounting never
              # recomputes a drifting market price after authorization.
              notional =
                case resolved_amount do
                  {:ok, n} -> n * 1.0
                  _ -> nil
                end

              {:ok, row} =
                stage(
                  tool,
                  effect,
                  opts
                  |> Keyword.put(:principal, principal)
                  |> Keyword.put(:notional_usd, notional)
                )

              case transition(row.id, "pending", "approved",
                     approved_at: now(),
                     approved_by: principal
                   ) do
                {:ok, _} ->
                  append_audit(%{
                    pending_id: row.id,
                    event: "auto_approved",
                    principal: principal,
                    payload_sha256: row.payload_sha256,
                    matched: true,
                    connection_id: conn
                  })

                  {:auto, get(row.id)}

                _ ->
                  {:pending, row}
              end

            {:fallback, _reason} ->
              # Only the manual path honours the tool's declared review window.
              # An auto reservation stays on the short default so an orphaned
              # one stops charging the daily cap quickly.
              opts = Keyword.put_new(opts, :ttl, manual_ttl(tool, effect))
              {:ok, row} = stage(tool, effect, opts)
              {:pending, row}
          end
        end,
        mode: :immediate
      )

    outcome
  end

  defp manual_ttl(tool, %{"etag" => etag}) when is_binary(etag) do
    ttl = Mcp.Registry.policy_for(tool).approval_ttl

    # DAV readers can return an unquoted tag. A quoted list or a wildcard
    # does not bind the request to one resource version.
    tag = String.trim(etag)

    if is_integer(ttl) and ttl > 0 and tag != "*" and
         Regex.match?(~r/\A(?:"[^"\x00-\x20\x7f]+"|[^"\x00-\x20\x7f]+)\z/, tag) do
      ttl
    else
      @default_ttl
    end
  end

  defp manual_ttl(_tool, _effect), do: @default_ttl

  # ── confirm (layers 2 + 3) ──────────────────────────────────────────────────

  @doc """
  Approve a staged action after a fresh WebAuthn ceremony. `assertion` is a map
  with `:credential_id` and the raw `:client_data_json` (the bytes the
  authenticator signed). The Wax assertion-signature/UV check happens in the
  caller (Console LiveView); THIS function is the independent anti-substitution
  authority: it recomputes the challenge from the staged row and checks origin,
  then performs the atomic single-use transition.
  """
  def confirm(id, %{} = assertion) do
    with {:ok, row} <- fetch_pending(id),
         :ok <- check_not_expired(row),
         {:ok, client_data} <- decode_client_data(assertion),
         :ok <- check_type(client_data),
         :ok <- check_origin(client_data),
         :ok <- check_challenge(row, client_data),
         :ok <- speed_ok(row) do
      approve_atomic(row, assertion[:credential_id])
    else
      {:error, reason} ->
        audit_reject(id, reason, assertion)
        {:error, reason}
    end
  end

  @doc """
  The full approve path for the Console (§13.5): verify a fresh WebAuthn assertion
  whose challenge is the row-derived bytes (Wax signature + UV check), then the
  independent `confirm/2` (origin + recomputed-challenge + atomic single-use),
  then `execute/2` dispatching to the context executor. Returns the execute
  result (`{:ok, outcome}` | `{:error, reason}`); `{:error, :drift}` ⇒ re-stage.
  """
  def confirm_with_assertion(id, assertion) when is_map(assertion),
    do: confirm_with_assertion(id, assertion, %{})

  @doc """
  Trusted-Console variant of `confirm_with_assertion/2`.

  `execution_context` is built from server-side socket/session state, never
  browser event parameters. Console secret recovery uses it to prove that the
  prepared, still-connected Settings origin and the approving Console session
  match before the pending row is consumed. Other executors ignore it.
  """
  def confirm_with_assertion(id, assertion, execution_context)
      when is_map(assertion) and is_map(execution_context) do
    case Repo.get(PendingAction, id) do
      nil ->
        {:error, :not_found}

      %PendingAction{status: "pending"} = row ->
        challenge = Mcp.Webauthn.authentication_challenge(challenge(row))

        case Mcp.Webauthn.verify_assertion(assertion, challenge) do
          {:ok, verified} ->
            context = Map.put(execution_context, :pending_id, id)

            case Mcp.Approvals.Executor.preflight(row.tool, resolved_payload(row), context) do
              :ok ->
                with {:ok, _} <- confirm(id, verified) do
                  execute(id, fn payload ->
                    Mcp.Approvals.Executor.run(row.tool, payload, context)
                  end)
                end

              {:error, reason} ->
                audit_reject(id, reason, verified)
                {:error, reason}
            end

          {:error, _reason} = error ->
            error
        end

      %PendingAction{status: s} ->
        {:error, {:not_pending, s}}
    end
  end

  @doc "Reject a staged action. No passkey required (§13.5.4); atomic + audited."
  def deny(id, opts \\ []) do
    case transition(id, "pending", "denied", []) do
      {:ok, row} ->
        append_audit(%{
          pending_id: id,
          event: "denied",
          principal: Keyword.get(opts, :principal, "owner"),
          payload_sha256: row.payload_sha256,
          matched: nil,
          connection_id: row.origin_connection_id
        })

        emit_event("approval.resolved", row, %{"status" => "denied"})
        broadcast_resolved(row)
        {:ok, row}

      err ->
        err
    end
  end

  defp approve_atomic(row, cred_id) do
    principal = "webauthn:" <> to_string(cred_id)

    case transition(row.id, "pending", "approved",
           approved_at: now(),
           approved_by: principal
         ) do
      {:ok, updated} ->
        append_audit(%{
          pending_id: row.id,
          event: "approved",
          principal: principal,
          payload_sha256: row.payload_sha256,
          matched: true,
          connection_id: row.origin_connection_id
        })

        {:ok, updated}

      {:error, _} = err ->
        err
    end
  end

  # ── execute (layer 1 re-validation) ─────────────────────────────────────────

  @doc """
  Execute an approved action. Atomically claims the row (`approved` → `executed`,
  single-use), decodes the RESOLVED payload FROM THE ROW, and hands it to
  `executor`. The executor MUST re-validate drift (allow-list / ETag / SCA) and
  return `{:error, :drift}` on any change — the row stays consumed (no silent
  retry of stale bytes; the caller re-stages a fresh action, §13.5.1).

  `executor.(resolved_payload)` returns `{:ok, outcome}` | `{:error, reason}`.
  """
  def execute(id, executor) when is_function(executor, 1) do
    case transition(id, "approved", "executed", executed_at: now()) do
      {:ok, row} ->
        payload = Jason.decode!(row.payload_json)

        try do
          executor.(payload)
        rescue
          e -> {:error, {:exception, Exception.message(e)}}
        catch
          kind, val -> {:error, {kind, val}}
        end
        |> finish_execution(row)

      {:error, _} = err ->
        err
    end
  end

  defp finish_execution({:ok, outcome} = ok, row) do
    persist_outcome(row, %{"ok" => true, "outcome" => safe(outcome)})
    resolved_row = Repo.get!(PendingAction, row.id)

    append_audit(%{
      pending_id: row.id,
      event: "executed",
      principal: "system",
      payload_sha256: row.payload_sha256,
      matched: true,
      connection_id: row.origin_connection_id
    })

    emit_event("approval.resolved", row, %{"status" => "executed"})
    broadcast_resolved(resolved_row)
    ok
  end

  defp finish_execution({:error, reason} = err, row) do
    persist_outcome(row, %{"ok" => false, "error" => inspect(reason)})
    resolved_row = Repo.get!(PendingAction, row.id)

    append_audit(%{
      pending_id: row.id,
      event: "execute_failed",
      principal: "system",
      payload_sha256: row.payload_sha256,
      matched: false,
      connection_id: row.origin_connection_id
    })

    emit_event("approval.resolved", row, %{"status" => "error"})
    broadcast_resolved(resolved_row)
    err
  end

  # ── reads (Approval Inbox, §13.5.3) ─────────────────────────────────────────

  def get(id), do: Repo.get(PendingAction, id)

  def list_pending do
    now = now()

    from(p in PendingAction, where: p.status == "pending", order_by: [desc: p.requested_at])
    |> Repo.all()
    |> Enum.reject(&(&1.expires_at <= now))
    |> Enum.map(&summary/1)
  end

  @doc """
  Count of pending, unexpired actions — the header/nav badge signal. Mirrors
  `list_pending/0`'s predicate but selects only `expires_at`, so it is cheap
  enough to read on every Console render without materializing summaries.
  """
  def pending_count do
    now = now()

    from(p in PendingAction, where: p.status == "pending", select: p.expires_at)
    |> Repo.all()
    |> Enum.count(&(&1 > now))
  end

  @doc """
  Pending actions with their resolved payload, in one query — the Approval
  Inbox view. Same predicate/order as `list_pending/0` but maps the loaded
  rows directly instead of re-fetching each by id (the inbox's former N+1).
  """
  def list_pending_with_payload, do: list_pending_with_payload(nil)

  @doc "Pending actions with payloads, optionally restricted to an explicit tool allowlist."
  def list_pending_with_payload(tools) when is_list(tools) or is_nil(tools) do
    now = now()

    query =
      from(p in PendingAction, where: p.status == "pending", order_by: [desc: p.requested_at])
      |> pending_tools_query(tools)

    query
    |> Repo.all()
    |> Enum.reject(&(&1.expires_at <= now))
    |> Enum.map(&Map.put(summary(&1), :payload, resolved_payload(&1)))
  end

  def recent(limit \\ 50) do
    from(p in PendingAction, order_by: [desc: p.requested_at], limit: ^limit)
    |> Repo.all()
    |> Enum.map(&summary/1)
  end

  @doc "Non-sensitive summary for the inbox list + PubSub (NEVER the payload)."
  def summary(%PendingAction{} = p) do
    %{
      id: p.id,
      tool: p.tool,
      sensitive: sensitive_tool?(p.tool),
      sha_short: String.slice(p.payload_sha256, 0, 12),
      status: p.status,
      execution_ok: execution_ok(p.outcome_json),
      requested_at: p.requested_at,
      expires_at: p.expires_at,
      origin_connection_id: p.origin_connection_id
    }
  end

  @doc """
  The exact resolved payload bound to the pending row.

  Console approval surfaces render this before the fresh WebAuthn ceremony so
  the owner can review what the assertion authorizes. Never expose it through
  the payload-free PubSub summary or agent-facing status APIs.
  """
  def resolved_payload(%PendingAction{payload_json: j}), do: Jason.decode!(j)

  defp execution_ok(nil), do: nil

  defp execution_ok(outcome_json) do
    case Jason.decode(outcome_json) do
      {:ok, %{"ok" => ok}} when is_boolean(ok) -> ok
      _ -> nil
    end
  end

  @doc """
  Global payload-free status lookup for trusted internal callers. nil if unknown.

  Agent-facing tools must use `public_status_for_connection/3` so possession of
  another connection's request id is not sufficient to observe its status.

  The internal `executed` transition is the atomic single-use claim and happens
  before the executor call. Until an outcome is durably recorded, publish that
  in-flight/indeterminate claim as `approved`; this keeps the public `executed`
  state reserved for a completed executor return with an explicit outcome.
  """
  def public_status(id) do
    case get(id) do
      nil -> nil
      p -> public_view(p)
    end
  end

  @doc """
  Payload-free status for one connection and an explicit set of allowed tools.

  Returns nil when the request is unknown, belongs to another connection, is
  outside `allowed_tools`, or the caller has no connection identity. The common
  nil result deliberately avoids revealing which authorization check failed.
  """
  def public_status_for_connection(id, connection_id, allowed_tools)
      when is_binary(id) and id != "" and is_binary(connection_id) and connection_id != "" and
             is_list(allowed_tools) and allowed_tools != [] do
    if Enum.all?(allowed_tools, &is_binary/1) do
      PendingAction
      |> where(
        [p],
        p.id == ^id and p.origin_connection_id == ^connection_id and p.tool in ^allowed_tools
      )
      |> Repo.one()
      |> case do
        nil -> nil
        p -> public_view(p)
      end
    end
  end

  def public_status_for_connection(_id, _connection_id, _allowed_tools), do: nil

  defp public_view(%PendingAction{} = p) do
    public_state =
      if p.status == "executed" and is_nil(p.outcome_json),
        do: "approved",
        else: p.status

    status = %{
      "request_id" => p.id,
      "tool" => p.tool,
      "status" => public_state,
      "requested_at" => p.requested_at,
      "expires_at" => p.expires_at,
      "outcome" => p.outcome_json && Jason.decode!(p.outcome_json)
    }

    if p.status == "pending",
      do: Map.put(status, "approval_url", approval_url(p)),
      else: status
  end

  @doc """
  One connection's most recent requests for `tools`, newest first — the
  agent-facing recovery surface for a LOST `request_id`.

  A staging call whose response never arrived leaves the caller unable to poll
  (`public_status/1` needs an id it never saw) and unable to reconcile from the
  provider (a pending request has not reached the provider, so it appears in no
  provider listing). Re-staging is the wrong answer: `stage/3` inserts
  unconditionally, so a retry creates an independent second request that can be
  approved separately. This closes that hole by letting the caller enumerate
  what it already staged.

  Hard-filtered to `connection_id`, so a connection only ever sees requests it
  staged itself, and payload-free: entries carry the same shape
  `public_status/1` returns plus `target` and `descriptor`. Terminal rows are
  included so an already-executed request is distinguishable from one that was
  never staged at all — which also means an active connection accumulates
  history, so `offset` pages beyond the newest `limit` rather than letting a
  still-relevant request fall permanently out of reach.

  The two labels answer different questions and are deliberately not merged.
  `target` is the delegation policy's `target_fn` — the allow/deny dimension, a
  ticker — so it keeps meaning exactly what a grant matches on. `descriptor` is
  the tool's optional `listing_descriptor/1`: a short self-contained summary
  that separates two requests sharing a target, since tool + target + status +
  epoch-second timestamp are otherwise identical for, say, two pending buys of
  the same symbol.

  `amount_fn` is never consulted: a close's notional estimate dials the
  provider, and a listing must not fan out into one network call per row.
  Callers must therefore pass `tools` whose `target_fn` and `listing_descriptor/1`
  are pure reads of the effect map.
  """
  def list_for_connection(tools, connection_id, limit, offset \\ 0)
      when is_list(tools) and is_binary(connection_id) and is_integer(limit) and limit > 0 and
             is_integer(offset) and offset >= 0 do
    # `requested_at` is epoch SECONDS, so a retry and its original routinely tie —
    # exactly the case this listing exists for. SQLite's implicit rowid is the
    # insertion sequence, so it breaks those ties CHRONOLOGICALLY (a random UUID
    # would not) and keeps `limit`/`offset` paging stable across identical
    # queries. VACUUM may renumber rowids but rebuilds in rowid order, so their
    # relative order survives.
    from(p in PendingAction,
      where: p.origin_connection_id == ^connection_id and p.tool in ^tools,
      order_by: [desc: p.requested_at, desc: fragment("rowid")],
      limit: ^limit,
      offset: ^offset
    )
    |> Repo.all()
    |> Enum.map(fn p ->
      effect = resolved_payload(p)

      public_view(p)
      |> Map.put("target", Mcp.Approvals.Policy.target(p.tool, effect))
      |> Map.put("descriptor", Mcp.Registry.listing_descriptor(p.tool, effect))
    end)
  end

  # ── expiry sweep (Oban job target) ──────────────────────────────────────────

  @doc """
  Expires stale pending requests and auto-approved reservations that were
  abandoned before `execute/2` could claim them.

  Auto reservations remain charged against daily caps while they are `approved`.
  Releasing one therefore requires an atomic `approved` → `expired` transition:
  if a late executor wins the competing `approved` → `executed` transition, the
  reservation remains charged as an execution; if expiry wins, that executor is
  refused by the single-use state machine.
  """
  def sweep_expired do
    cutoff = now()

    expired =
      from(p in PendingAction,
        where:
          p.expires_at <= ^cutoff and
            (p.status == "pending" or
               (p.status == "approved" and
                  fragment("? = 'auto:' || ?", p.approved_by, p.origin_connection_id)))
      )
      |> Repo.all()

    Enum.reduce(expired, 0, fn row, count ->
      case transition(row.id, row.status, "expired", []) do
        {:ok, updated} ->
          append_audit(%{
            pending_id: row.id,
            event: "expired",
            principal: "system",
            payload_sha256: row.payload_sha256,
            matched: nil,
            connection_id: row.origin_connection_id
          })

          emit_event("approval.resolved", row, %{"status" => "expired"})
          broadcast_resolved(updated)
          count + 1

        _ ->
          count
      end
    end)
  end

  # Trigger-topic emit on terminal transitions. The approvals flow must never
  # fail because of the triggers context (which itself rescues) — belt and
  # suspenders. Payload is short scalars only, never the staged bytes.
  defp emit_event(topic, %PendingAction{} = row, extra) do
    %{
      "id" => row.id,
      "tool" => row.tool,
      "connection_id" => row.origin_connection_id,
      "notional_usd" => row.notional_usd
    }
    |> Map.merge(extra)
    |> then(&Mcp.Triggers.emit(topic, &1))

    :ok
  rescue
    _ -> :ok
  end

  defp broadcast_resolved(%PendingAction{} = row) do
    Phoenix.PubSub.broadcast(Mcp.PubSub, @inbox_topic, {:resolved, summary(row)})
    :ok
  end

  defp broadcast_new_pending(%PendingAction{} = row) do
    Phoenix.PubSub.broadcast(Mcp.PubSub, @inbox_topic, {:new_pending, summary(row)})
    :ok
  end

  # ── WebAuthn challenge derivation (§13.5.1, the key correction) ──────────────

  @doc "Raw 32-byte challenge derived from the staged row (HMAC over id‖sha‖nonce)."
  def challenge(%PendingAction{} = row) do
    :crypto.mac(:hmac, :sha256, derived_key(), row.id <> row.payload_sha256 <> row.nonce)
  end

  @doc "base64url(no padding) challenge — the value compared to clientDataJSON.challenge."
  def challenge_b64(%PendingAction{} = row), do: Base.url_encode64(challenge(row), padding: false)

  def console_origin do
    Application.get_env(:mcp, :console_origin) || derive_console_origin()
  end

  @doc "Owner-facing Console deep link for one persisted approval row."
  def approval_url(%PendingAction{id: id}) do
    String.trim_trailing(console_origin(), "/") <> "/approvals/" <> id
  end

  # ── console mutation audit (§13.10, 13a) ────────────────────────────────────

  def console_audit(actor, action, target \\ nil) do
    # Read-head + insert under the SQLite IMMEDIATE write lock so two concurrent
    # appends cannot both read the same head and fork the chain (joins an outer
    # transaction if one is already open on this repo).
    {:ok, entry} =
      Repo.transaction(
        fn ->
          at = now()
          prev = latest_hash(ConsoleAuditEntry)

          canon =
            canonical_json(%{
              actor: actor,
              action: action,
              target: target,
              at: at,
              prev_hash: prev
            })

          hash = sha256_hex(canon)

          Repo.insert!(%ConsoleAuditEntry{
            actor: actor,
            action: action,
            target: target,
            at: at,
            prev_hash: prev,
            hash: hash
          })
        end,
        mode: :immediate
      )

    entry
  end

  @doc "Verify a hash chain is intact (tamper detection); returns :ok | {:error, id}."
  def verify_chain(:approval), do: do_verify_chain(AuditEntry, &approval_canon/1)
  def verify_chain(:console), do: do_verify_chain(ConsoleAuditEntry, &console_canon/1)

  # ── internals ───────────────────────────────────────────────────────────────

  defp transition(id, from_status, to_status, set) do
    set = Keyword.put(set, :status, to_status)

    {count, _} =
      from(p in PendingAction, where: p.id == ^id and p.status == ^from_status)
      |> Repo.update_all(set: set)

    case count do
      1 -> {:ok, Repo.get(PendingAction, id)}
      0 -> conflict(id, from_status)
    end
  end

  defp conflict(id, _from_status) do
    case Repo.get(PendingAction, id) do
      nil -> {:error, :not_found}
      %{status: s} -> {:error, {:conflict, s}}
    end
  end

  defp fetch_pending(id) do
    case Repo.get(PendingAction, id) do
      nil -> {:error, :not_found}
      %{status: "pending"} = row -> {:ok, row}
      %{status: s} -> {:error, {:not_pending, s}}
    end
  end

  defp check_not_expired(%PendingAction{expires_at: exp} = row) do
    if now() >= exp do
      case transition(row.id, "pending", "expired", []) do
        {:ok, updated} -> broadcast_resolved(updated)
        _ -> :ok
      end

      {:error, :expired}
    else
      :ok
    end
  end

  defp decode_client_data(%{client_data_json: bin}) when is_binary(bin) do
    case Jason.decode(bin) do
      {:ok, map} when is_map(map) -> {:ok, map}
      _ -> {:error, :bad_client_data}
    end
  end

  defp decode_client_data(_), do: {:error, :bad_client_data}

  defp check_type(%{"type" => "webauthn.get"}), do: :ok
  defp check_type(_), do: {:error, :bad_type}

  defp check_origin(%{"origin" => origin}) do
    if secure_eq(origin, console_origin()), do: :ok, else: {:error, :origin_mismatch}
  end

  defp check_origin(_), do: {:error, :origin_mismatch}

  defp check_challenge(row, %{"challenge" => got}) when is_binary(got) do
    if secure_eq(got, challenge_b64(row)), do: :ok, else: {:error, :challenge_mismatch}
  end

  defp check_challenge(_row, _), do: {:error, :challenge_mismatch}

  defp speed_ok(%PendingAction{requested_at: at}) do
    if now() - at < min_human_seconds(), do: {:error, :too_fast}, else: :ok
  end

  defp min_human_seconds,
    do: Application.get_env(:mcp, :approvals_min_human_seconds, @min_human_seconds)

  defp pending_origin_query(query, nil),
    do: from(p in query, where: is_nil(p.origin_connection_id))

  defp pending_origin_query(query, connection_id),
    do: from(p in query, where: p.origin_connection_id == ^connection_id)

  defp pending_tools_query(query, nil), do: query
  defp pending_tools_query(query, tools), do: from(p in query, where: p.tool in ^tools)

  defp dedupe_fields!(opts, effect) do
    case Keyword.get(opts, :dedupe_fields, []) do
      fields when is_list(fields) ->
        fields = Enum.uniq(fields)
        missing = Enum.reject(fields, &Map.has_key?(effect, &1))

        cond do
          not Enum.all?(fields, &is_binary/1) ->
            raise ArgumentError, ":dedupe_fields must contain only string payload keys"

          missing != [] ->
            raise ArgumentError,
                  ":dedupe_fields keys missing from effect: #{Enum.join(missing, ", ")}"

          true ->
            fields
        end

      _ ->
        raise ArgumentError, ":dedupe_fields must be a list of string payload keys"
    end
  end

  defp pending_dedupe_candidate(query, payload_sha256, _effect, []) do
    query
    |> where([p], p.payload_sha256 == ^payload_sha256)
    |> limit(1)
    |> Repo.one()
  end

  defp pending_dedupe_candidate(query, _payload_sha256, effect, fields) do
    Enum.find(Repo.all(query), fn row ->
      payload = resolved_payload(row)

      Enum.all?(fields, fn field ->
        Map.fetch(payload, field) == Map.fetch(effect, field)
      end)
    end)
  end

  defp persist_outcome(row, outcome_map) do
    from(p in PendingAction, where: p.id == ^row.id)
    |> Repo.update_all(set: [outcome_json: canonical_json(outcome_map)])
  end

  defp audit_reject(id, reason, assertion) do
    principal =
      case assertion[:credential_id] do
        nil -> "system"
        cid -> "webauthn:" <> to_string(cid)
      end

    row = Repo.get(PendingAction, id)

    append_audit(%{
      pending_id: id,
      event: event_for(reason),
      principal: principal,
      payload_sha256: row && row.payload_sha256,
      matched: false,
      connection_id: row && row.origin_connection_id
    })
  end

  defp event_for(:too_fast), do: "speed_block"
  defp event_for(:challenge_mismatch), do: "challenge_mismatch"
  defp event_for(:origin_mismatch), do: "origin_mismatch"
  defp event_for({:not_pending, _}), do: "replay"
  defp event_for(_), do: "confirm_rejected"

  # ── hash-chained audit ──────────────────────────────────────────────────────

  # Read-head + insert under the SQLite IMMEDIATE write lock so two concurrent
  # appends cannot both read the same head and fork the chain. Calls from within
  # an already-open transaction on this repo (e.g. `reserve_or_stage`) simply
  # join the outer transaction — Ecto flattens nested transactions.
  defp append_audit(fields) do
    {:ok, entry} =
      Repo.transaction(
        fn ->
          at = now()
          prev = latest_hash(AuditEntry)
          canon = approval_canon(Map.merge(fields, %{at: at, prev_hash: prev}))
          hash = sha256_hex(canon)

          Repo.insert!(%AuditEntry{
            pending_id: fields[:pending_id],
            event: fields.event,
            principal: fields[:principal],
            payload_sha256: fields[:payload_sha256],
            matched: fields[:matched],
            connection_id: fields[:connection_id],
            at: at,
            prev_hash: prev,
            hash: hash
          })
        end,
        mode: :immediate
      )

    entry
  end

  defp approval_canon(f) do
    canonical_json(%{
      pending_id: f[:pending_id],
      event: f[:event],
      principal: f[:principal],
      payload_sha256: f[:payload_sha256],
      matched: f[:matched],
      connection_id: f[:connection_id],
      at: f[:at],
      prev_hash: f[:prev_hash]
    })
  end

  defp console_canon(f) do
    canonical_json(%{
      actor: f[:actor],
      action: f[:action],
      target: f[:target],
      at: f[:at],
      prev_hash: f[:prev_hash]
    })
  end

  defp latest_hash(schema) do
    from(a in schema, order_by: [desc: a.id], limit: 1, select: a.hash) |> Repo.one()
  end

  defp do_verify_chain(schema, canon_fun) do
    rows = from(a in schema, order_by: [asc: a.id]) |> Repo.all()

    Enum.reduce_while(rows, {:ok, nil}, fn row, {:ok, prev} ->
      expected = sha256_hex(canon_fun.(Map.put(Map.from_struct(row), :prev_hash, prev)))

      if secure_eq(expected, row.hash) and row.prev_hash == prev do
        {:cont, {:ok, row.hash}}
      else
        {:halt, {:error, row.id}}
      end
    end)
    |> case do
      {:ok, _} -> :ok
      err -> err
    end
  end

  # ── crypto / canonical JSON helpers ─────────────────────────────────────────

  @doc "Deterministic JSON: recursively key-sorted, Jason-escaped scalars."
  def canonical_json(term), do: term |> to_canon_iodata() |> IO.iodata_to_binary()

  defp to_canon_iodata(m) when is_map(m) do
    pairs =
      m
      |> Enum.map(fn {k, v} -> {to_string(k), v} end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {k, v} -> [Jason.encode!(k), ":", to_canon_iodata(v)] end)
      |> Enum.intersperse(",")

    ["{", pairs, "}"]
  end

  defp to_canon_iodata(l) when is_list(l) do
    ["[", l |> Enum.map(&to_canon_iodata/1) |> Enum.intersperse(","), "]"]
  end

  defp to_canon_iodata(v), do: Jason.encode!(v)

  defp sha256_hex(bin), do: :crypto.hash(:sha256, bin) |> Base.encode16(case: :lower)
  defp random_hex(n), do: :crypto.strong_rand_bytes(n) |> Base.encode16(case: :lower)

  defp safe(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_nil(v), do: v
  defp safe(v) when is_map(v), do: Map.new(v, fn {k, val} -> {to_string(k), safe(val)} end)
  defp safe(v) when is_list(v), do: Enum.map(v, &safe/1)
  defp safe(v), do: inspect(v)

  defp secure_eq(a, b) when is_binary(a) and is_binary(b) do
    byte_size(a) == byte_size(b) and
      :crypto.hash(:sha256, a) == :crypto.hash(:sha256, b) and a == b
  end

  defp secure_eq(_, _), do: false

  defp derived_key do
    :crypto.mac(:hmac, :sha256, "mcp.approvals.challenge.v1", console_secret_key_base())
  end

  defp console_secret_key_base do
    Application.get_env(:mcp_web, McpWeb.ConsoleEndpoint)[:secret_key_base] ||
      raise "ConsoleEndpoint secret_key_base is not configured (approval challenge derivation)"
  end

  defp derive_console_origin do
    cfg = Application.get_env(:mcp_web, McpWeb.ConsoleEndpoint) || []
    url = cfg[:url] || []
    scheme = url[:scheme] || "http"
    host = System.get_env("CONSOLE_HOST") || url[:host] || "localhost"
    port = url[:port]

    cond do
      port in [nil, 80, 443] -> "#{scheme}://#{host}"
      true -> "#{scheme}://#{host}:#{port}"
    end
  end
end
