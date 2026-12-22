defmodule Mcp.Approvals.Policy do
  @moduledoc """
  Delegated auto-execution policy engine (owner decision 2026-06-23). Decides
  whether a sensitive tool call from a given connection may execute WITHOUT
  per-action approval. Fail-safe by construction: any missing policy, unknown
  amount, exceeded limit, or expiry yields `{:fallback, reason}` → the caller
  stages for passkey approval instead. Only the explicit, in-bounds case returns
  `:auto`.

  Limits are optional and capability-dependent: `daily_count_cap`, optional
  `expires_at`, notional tools' `per_action_cap` / `daily_notional_cap`, and
  target-bearing tools' `allowlist` / `denylist`.
  """
  import Ecto.Query
  alias Mcp.Repos.Approvals, as: Repo
  alias Mcp.Approvals.{AutoPolicy, PendingAction, Target}

  # Expiry and caps are OPTIONAL (owner decision 2026-07-12 — the mandatory §13.6
  # floor was dropped): a grant may carry no expiry and/or no cap, in which case it
  # auto-executes unbounded until revoked. Every cap/expiry/allowlist that IS set is
  # still enforced, and a SET expiry is still clamped to this horizon. The other
  # guards remain: only auto_grantable tools are ever eligible, every auto-run is
  # notified + audited, and the break-glass passkey reset revokes all policies.
  @max_horizon_days 90
  @max_horizon_seconds @max_horizon_days * 86_400
  @constraint_keys ~w(per_action_cap daily_count_cap daily_notional_cap allowlist denylist)
  @amount_constraint_keys ~w(per_action_cap daily_notional_cap)
  @target_constraint_keys ~w(allowlist denylist)

  @doc "Maximum auto-policy lifetime in days (a grant's expiry is clamped to this)."
  def max_horizon_days, do: @max_horizon_days

  def now, do: System.system_time(:second)

  # ── decision ──────────────────────────────────────────────────────────────────

  @doc "`:auto` if this (connection, tool, effect) is authorized + in bounds; else `{:fallback, reason}`."
  def evaluate(connection_id, tool, effect) do
    case prepare_evaluation(connection_id, tool, effect) do
      {:ok, resolved_amount} ->
        case evaluate_prepared(connection_id, tool, effect, resolved_amount) do
          {:auto, _resolved_amount} -> :auto
          {:fallback, _reason} = fallback -> fallback
        end

      {:fallback, _reason} = fallback ->
        fallback
    end
  end

  @doc false
  def prepare_evaluation(connection_id, tool, effect) do
    with {:ok, _constraints} <- eligible_constraints(connection_id, tool, effect),
         {:ok, resolved_amount} <- resolve_amount(tool, effect) do
      {:ok, resolved_amount}
    end
  end

  @doc false
  def evaluate_prepared(connection_id, tool, effect, resolved_amount) do
    with {:ok, constraints} <- eligible_constraints(connection_id, tool, effect),
         :ok <- validate_resolved_amount(tool, resolved_amount),
         :ok <- check_per_action(constraints, resolved_amount),
         :ok <- check_daily(constraints, connection_id, tool, resolved_amount) do
      {:auto, resolved_amount}
    end
  end

  defp eligible_constraints(nil, _tool, _effect), do: {:fallback, :no_connection}

  # Console/grant actions are NEVER auto-eligible — granting standing authority
  # must always require a fresh passkey (no auto-granting of auto-policies).
  defp eligible_constraints(_connection_id, "console." <> _rest, _effect),
    do: {:fallback, :not_auto_eligible}

  defp eligible_constraints(connection_id, tool, effect) do
    # A sensitive tool that is NOT auto_grantable can never be delegated — every
    # call requires a fresh passkey, so it always falls back to staging
    # regardless of any policy row. email.send is auto-grantable; its separate
    # global recipient boundary is enforced by Mcp.Email before this policy can
    # further narrow auto-execution.
    if Mcp.Registry.policy_for(tool).auto_grantable do
      eligible_policy_constraints(connection_id, tool, effect)
    else
      {:fallback, :not_auto_eligible}
    end
  end

  defp eligible_policy_constraints(connection_id, tool, effect) do
    case active_policy(connection_id, tool) do
      nil ->
        {:fallback, :no_policy}

      %AutoPolicy{} = policy ->
        with {:ok, c} <- decode_constraints(policy),
             :ok <- check_constraint_compatibility(tool, c),
             :ok <- check_expiry(policy),
             :ok <- check_allowlist(c, tool, effect),
             :ok <- check_denylist(c, tool, effect) do
          {:ok, c}
        else
          {:error, :invalid_constraints} -> {:fallback, :invalid_constraints}
          {:fallback, _reason} = fallback -> fallback
        end
    end
  end

  # An unset expiry means "no expiry" — the grant does not lapse on its own (it is
  # revoked explicitly). A set expiry is enforced.
  defp check_expiry(%AutoPolicy{expires_at: nil}), do: :ok

  defp check_expiry(%AutoPolicy{expires_at: exp}),
    do: if(now() < exp, do: :ok, else: {:fallback, :expired})

  # Allow/deny lists apply only to tools that HAVE a target dimension. Grant
  # validation rejects them otherwise; these checks retain a second fail-closed
  # boundary for legacy rows. A target_fn may return a single value (e.g. a
  # ticker) OR a list (e.g. an email's recipient union); a list requires ALL ∈
  # allow / NONE ∈ deny.
  defp check_allowlist(%{"allowlist" => list}, tool, effect) when is_list(list) and list != [] do
    match = target_match(tool)
    targets = target(tool, effect)

    cond do
      # Defense in depth for a legacy/injected row that predates capability
      # validation: never silently ignore an owner-supplied target restriction.
      not has_target?(tool) -> {:fallback, :allowlist_not_applicable}
      match == :invalid -> {:fallback, :invalid_target_match}
      not valid_constraint_targets?(list, match) -> {:fallback, :invalid_target_constraint}
      not valid_effect_targets?(targets, match) -> {:fallback, :invalid_effect_target}
      target_allowed?(targets, list, match) -> :ok
      true -> {:fallback, :not_in_allowlist}
    end
  end

  defp check_allowlist(_c, _tool, _effect), do: :ok

  defp check_denylist(%{"denylist" => list}, tool, effect) when is_list(list) and list != [] do
    match = target_match(tool)
    targets = target(tool, effect)

    cond do
      # Symmetric with the allow-list: a deny-list the owner set can't be honored
      # for a tool with no target dimension, so fail safe rather than auto-run it.
      not has_target?(tool) ->
        {:fallback, :denylist_not_applicable}

      match == :invalid ->
        {:fallback, :invalid_target_match}

      not valid_constraint_targets?(list, match) ->
        {:fallback, :invalid_target_constraint}

      not valid_effect_targets?(targets, match) ->
        {:fallback, :invalid_effect_target}

      target_denied?(targets, list, match) ->
        {:fallback, :in_denylist}

      true ->
        :ok
    end
  end

  defp check_denylist(_c, _tool, _effect), do: :ok

  # All targets must be allowed; an empty target set is not "allowed by any".
  # Human identifiers default to case-insensitive matching. Opaque provider IDs
  # can opt into case-sensitive matching; canonical authority tokens use exact
  # matching because case folding must not merge principals.
  defp target_allowed?(targets, list, match) when is_list(targets),
    do: targets != [] and Enum.all?(targets, &member?(&1, list, match))

  defp target_allowed?(target, list, match), do: member?(target, list, match)

  # Any target in the deny-list denies the whole effect.
  defp target_denied?(targets, list, match) when is_list(targets),
    do: Enum.any?(targets, &member?(&1, list, match))

  defp target_denied?(target, list, match), do: member?(target, list, match)

  defp member?(value, list, :case_insensitive) when is_list(list) do
    v = norm(value)
    Enum.any?(list, fn entry -> norm(entry) == v end)
  end

  defp member?(value, list, :case_sensitive) when is_list(list),
    do: Enum.any?(list, &(&1 === value))

  defp member?(value, list, :exact) when is_list(list),
    do: Enum.any?(list, &(&1 === value))

  defp member?(_value, _list, _invalid_match), do: false

  defp valid_constraint_targets?(list, :exact), do: Enum.all?(list, &Target.automation?/1)

  defp valid_constraint_targets?(list, match)
       when match in [:case_insensitive, :case_sensitive],
       do: Enum.all?(list, &valid_target_value?/1)

  defp valid_effect_targets?(targets, :exact) when is_list(targets),
    do: targets != [] and Enum.all?(targets, &Target.automation?/1)

  defp valid_effect_targets?(target, :exact), do: Target.automation?(target)

  defp valid_effect_targets?(targets, match)
       when is_list(targets) and match in [:case_insensitive, :case_sensitive],
       do: targets != [] and Enum.all?(targets, &valid_target_value?/1)

  defp valid_effect_targets?(target, match)
       when match in [:case_insensitive, :case_sensitive],
       do: valid_target_value?(target)

  defp valid_target_value?(value),
    do: is_binary(value) and String.trim(value) != ""

  defp norm(v), do: v |> to_string() |> String.downcase()

  defp resolve_amount(tool, effect) do
    case amount(tool, effect) do
      {:ok, n} when is_number(n) and n >= 0 -> {:ok, {:ok, n}}
      :not_applicable -> {:ok, :not_applicable}
      :unknown -> {:fallback, :amount_unknown}
      _invalid -> {:fallback, :amount_unknown}
    end
  end

  defp validate_resolved_amount(tool, {:ok, n}) when is_number(n) and n >= 0 do
    if has_amount?(tool), do: :ok, else: {:fallback, :amount_unknown}
  end

  defp validate_resolved_amount(tool, :not_applicable) do
    if has_amount?(tool), do: {:fallback, :amount_unknown}, else: :ok
  end

  defp validate_resolved_amount(_tool, _resolved_amount),
    do: {:fallback, :amount_unknown}

  defp has_amount?(tool) do
    match?(
      %{amount_fn: amount_fn} when is_function(amount_fn, 1),
      Mcp.Registry.policy_for(tool)
    )
  end

  defp check_per_action(%{"per_action_cap" => cap}, {:ok, n}) when is_number(cap) do
    if n <= cap, do: :ok, else: {:fallback, :over_per_action_cap}
  end

  defp check_per_action(%{"per_action_cap" => cap}, :not_applicable) when is_number(cap), do: :ok
  defp check_per_action(_c, _resolved_amount), do: :ok

  defp check_daily(c, connection_id, tool, resolved_amount) do
    count_cap = c["daily_count_cap"]
    notional_cap = c["daily_notional_cap"]

    cond do
      is_nil(count_cap) and is_nil(notional_cap) ->
        :ok

      true ->
        {used_count, used_notional} = today_usage(connection_id, tool)

        cond do
          is_integer(count_cap) and used_count + 1 > count_cap ->
            {:fallback, :over_daily_count}

          is_number(notional_cap) and
              over_daily_notional?(notional_cap, used_notional, resolved_amount) ->
            {:fallback, :over_daily_notional}

          true ->
            :ok
        end
    end
  end

  defp over_daily_notional?(cap, used, {:ok, n}), do: used + n > cap

  # No notional dimension ⇒ the daily-notional cap doesn't apply to this tool.
  defp over_daily_notional?(_cap, _used, :not_applicable), do: false

  # ── per-tool effect interpretation (delegated to each tool's policy/0) ────────

  @doc """
  The risk amount of an effect: `{:ok, number}` (known notional), `:unknown` (the
  tool HAS a notional dimension but it couldn't be resolved → fail-safe before
  any auto-execution, even if the active policy has no dollar cap), or
  `:not_applicable` (the tool has no notional dimension). Grant validation rejects
  notional constraints for a tool in that last category.
  """
  def amount(tool, effect) do
    case Mcp.Registry.policy_for(tool) do
      %{amount_fn: f} when is_function(f, 1) ->
        case f.(effect) do
          {:ok, n} when is_number(n) -> {:ok, n}
          :unknown -> :unknown
          _invalid -> :unknown
        end

      _ ->
        :not_applicable
    end
  end

  @doc "The allow/deny target of an effect (e.g. ticker), or nil."
  def target(tool, effect) do
    case Mcp.Registry.policy_for(tool) do
      %{target_fn: f} when is_function(f, 1) -> f.(effect)
      _ -> nil
    end
  end

  @doc "The target comparison mode declared by the tool policy."
  def target_match(tool) do
    case Mcp.Registry.policy_for(tool) do
      %{target_match: match} when match in [:case_insensitive, :case_sensitive, :exact] -> match
      _ -> :invalid
    end
  end

  @doc "True if the tool declares an allow/deny target dimension."
  def has_target?(tool) do
    match?(%{target_fn: f} when is_function(f, 1), Mcp.Registry.policy_for(tool))
  end

  # ── daily usage (counted from the shared ledger) ──────────────────────────────

  @doc """
  The current UTC day's auto-{count, summed_notional} for (connection, tool).
  Counts BOTH in-flight reservations (`approved`, not yet executed) and completed
  (`executed`) rows, so a concurrent claim serialized behind an IMMEDIATE
  reservation (see `Mcp.Approvals.reserve_or_stage`) sees prior reservations and
  cannot exceed the daily caps (M3).

  An `approved` reservation is counted regardless of when it was approved. It can
  still execute during the current UTC day, so dropping a pre-boundary reservation
  at midnight would briefly free capacity that it may subsequently consume. This
  deliberately carries an abandoned reservation forward until it is resolved.

  The accounting boundary is deliberately independent of `LOCAL_TZ`: changing a
  presentation/domain timezone must not reset, extend, or replay delegated
  authority.
  """
  def today_usage(connection_id, tool) do
    sod = start_of_utc_day()
    principal = "auto:#{connection_id}"

    rows =
      from(p in PendingAction,
        where:
          p.origin_connection_id == ^connection_id and p.tool == ^tool and
            p.approved_by == ^principal and
            ((p.status == "executed" and p.executed_at >= ^sod) or
               p.status == "approved")
      )
      |> Repo.all()

    # L5: sum the notional RESOLVED AND STORED at reservation time, not a live
    # recomputation from current prices (which drifted / undercounted).
    notional = Enum.reduce(rows, 0.0, fn r, acc -> acc + (r.notional_usd || 0.0) end)

    {length(rows), notional}
  end

  defp start_of_utc_day do
    now()
    |> DateTime.from_unix!()
    |> DateTime.to_date()
    |> DateTime.new!(~T[00:00:00], "Etc/UTC")
    |> DateTime.to_unix()
  end

  # ── CRUD ──────────────────────────────────────────────────────────────────────

  def active_policy(connection_id, tool) do
    from(p in AutoPolicy,
      where:
        p.connection_id == ^connection_id and p.tool == ^tool and p.enabled == true and
          p.revoked == false,
      limit: 1
    )
    |> Repo.one()
  end

  def list do
    from(p in AutoPolicy,
      where: p.revoked == false,
      order_by: [asc: p.connection_id, asc: p.tool]
    )
    |> Repo.all()
  end

  def get(id), do: Repo.get(AutoPolicy, id)

  @doc "Classify whether a stored policy can currently authorize auto-execution."
  def authorization_status(%AutoPolicy{revoked: true}), do: :revoked
  def authorization_status(%AutoPolicy{enabled: false}), do: :disabled

  def authorization_status(%AutoPolicy{} = policy) do
    with :ok <- check_auto_grantable(policy.tool),
         {:ok, constraints} <- decode_constraints(policy),
         :ok <- check_constraint_compatibility(policy.tool, constraints),
         :ok <- check_expiry(policy) do
      :active
    else
      {:error, :invalid_constraints} -> {:invalid, :invalid_constraints}
      {:fallback, :expired} -> :expired
      {:fallback, reason} -> {:invalid, reason}
    end
  end

  defp check_auto_grantable(tool) do
    if Mcp.Registry.policy_for(tool).auto_grantable,
      do: :ok,
      else: {:fallback, :not_auto_eligible}
  end

  @doc """
  Validate a grant before staging/creating it. Every bound remains optional, but
  a supplied bound must be well-formed and applicable to the selected tool's
  Registry policy. This is the shared server-side seam for Console proposals,
  executor preflight, and direct policy creation.
  """
  def validate_grant(%{} = grant) do
    connection_id = grant["connection_id"]
    tool = grant["tool"]

    constraints =
      case Map.fetch(grant, "constraints") do
        :error -> %{}
        {:ok, nil} -> %{}
        {:ok, value} -> value
      end

    cond do
      not (is_binary(connection_id) and String.trim(connection_id) != "") ->
        {:error, "connection_id is required"}

      not (is_binary(tool) and String.trim(tool) != "") ->
        {:error, "tool is required"}

      not Mcp.Registry.policy_for(tool).auto_grantable ->
        {:error, "tool is not eligible for delegated auto-execution"}

      not (is_map(constraints) and not is_struct(constraints)) ->
        {:error, "constraints must be a map"}

      not (is_nil(grant["expires_at"]) or is_integer(grant["expires_at"])) ->
        {:error, "expires_at must be an integer timestamp or null"}

      true ->
        case validate_constraints(tool, constraints) do
          :ok -> :ok
          {:error, reason} -> {:error, constraint_error(reason)}
        end
    end
  end

  def validate_grant(_grant), do: {:error, "grant must be a map"}

  @doc "Create several policies atomically after validating every grant."
  def create_many(grants) when is_list(grants) and grants != [] do
    with :ok <- validate_grants(grants) do
      case Repo.transaction(fn ->
             Enum.map(grants, fn grant ->
               case replace_policy(grant) do
                 {:ok, policy} -> policy
                 {:error, reason} -> Repo.rollback(reason)
               end
             end)
           end) do
        {:ok, policies} -> {:ok, policies}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  def create_many([]), do: {:error, "at least one grant is required"}
  def create_many(_grants), do: {:error, "grants must be a list"}

  @doc """
  Create/replace a policy (the passkey-gated grant executor calls this). Bounds are
  optional; a SET expiry is clamped to the max horizon. One active policy per
  (connection, tool) — a new grant supersedes the prior.
  """
  def create(%{} = grant) do
    with :ok <- validate_grant(grant) do
      # One active policy per (connection, tool). Replacement is transactional so
      # an insert failure cannot revoke the previously effective policy.
      case Repo.transaction(fn ->
             case replace_policy(grant) do
               {:ok, policy} -> policy
               {:error, reason} -> Repo.rollback(reason)
             end
           end) do
        {:ok, policy} -> {:ok, policy}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp clamp_expiry(exp) when is_integer(exp), do: min(exp, now() + @max_horizon_seconds)
  defp clamp_expiry(exp), do: exp

  def revoke(id) do
    case Repo.get(AutoPolicy, id) do
      nil ->
        {:error, :not_found}

      p ->
        p
        |> Ecto.Changeset.change(%{revoked: true, revoked_at: now(), enabled: false})
        |> Repo.update()
    end
  end

  @doc """
  Revoke EVERY active delegated policy. Used by the break-glass passkey reset
  (`Mcp.Recovery`) so a policy granted while a passkey existed can't keep
  auto-executing key-free after all passkeys are cleared. Returns the count.
  """
  def revoke_all do
    {n, _} =
      from(p in AutoPolicy, where: p.revoked == false)
      |> Repo.update_all(set: [revoked: true, revoked_at: now(), enabled: false])

    n
  end

  defp revoke_pair(conn, tool) do
    from(p in AutoPolicy,
      where: p.connection_id == ^conn and p.tool == ^tool and p.revoked == false
    )
    |> Repo.update_all(set: [revoked: true, revoked_at: now(), enabled: false])
  end

  defp replace_policy(grant) do
    conn = grant["connection_id"]
    tool = grant["tool"]

    revoke_pair(conn, tool)

    Repo.insert(%AutoPolicy{
      id: Ecto.UUID.generate(),
      connection_id: conn,
      tool: tool,
      enabled: true,
      constraints_json: encode_constraints(grant["constraints"]),
      expires_at: clamp_expiry(grant["expires_at"]),
      created_at: now(),
      created_by: grant["created_by"],
      revoked: false
    })
  end

  # ── helpers ───────────────────────────────────────────────────────────────────

  defp validate_grants(grants) do
    with :ok <-
           Enum.reduce_while(grants, :ok, fn grant, :ok ->
             case validate_grant(grant) do
               :ok -> {:cont, :ok}
               {:error, _reason} = error -> {:halt, error}
             end
           end),
         pairs = Enum.map(grants, &{&1["connection_id"], &1["tool"]}),
         true <- length(pairs) == length(Enum.uniq(pairs)) do
      :ok
    else
      false -> {:error, "each connection/tool pair may appear only once"}
      {:error, _reason} = error -> error
    end
  end

  defp check_constraint_compatibility(tool, constraints) do
    case validate_constraints(tool, constraints) do
      :ok -> :ok
      {:error, reason} -> {:fallback, reason}
    end
  end

  defp validate_constraints(tool, constraints)
       when is_map(constraints) and not is_struct(constraints) do
    policy = Mcp.Registry.policy_for(tool)
    keys = Map.keys(constraints)

    cond do
      Enum.any?(keys, &(&1 not in @constraint_keys)) ->
        {:error, :unknown_constraint}

      Enum.any?(@amount_constraint_keys, &Map.has_key?(constraints, &1)) and
          not is_function(policy.amount_fn, 1) ->
        {:error, :amount_constraint_not_applicable}

      Enum.any?(@target_constraint_keys, &Map.has_key?(constraints, &1)) and
          not is_function(policy.target_fn, 1) ->
        {:error, :target_constraint_not_applicable}

      not valid_optional_number?(constraints["per_action_cap"]) ->
        {:error, :invalid_per_action_cap}

      not valid_optional_count?(constraints["daily_count_cap"]) ->
        {:error, :invalid_daily_count_cap}

      not valid_optional_number?(constraints["daily_notional_cap"]) ->
        {:error, :invalid_daily_notional_cap}

      not valid_optional_target_list?(constraints["allowlist"], policy.target_match) ->
        {:error, :invalid_allowlist}

      not valid_optional_target_list?(constraints["denylist"], policy.target_match) ->
        {:error, :invalid_denylist}

      true ->
        :ok
    end
  end

  defp validate_constraints(_tool, _constraints), do: {:error, :invalid_constraints}

  defp valid_optional_number?(nil), do: true
  defp valid_optional_number?(value), do: is_number(value) and value >= 0

  defp valid_optional_count?(nil), do: true
  defp valid_optional_count?(value), do: is_integer(value) and value > 0

  defp valid_optional_target_list?(nil, _match), do: true

  defp valid_optional_target_list?(list, :exact) when is_list(list),
    do: Enum.all?(list, &Target.automation?/1)

  defp valid_optional_target_list?(list, match)
       when is_list(list) and match in [:case_insensitive, :case_sensitive],
       do: Enum.all?(list, &valid_target_value?/1)

  defp valid_optional_target_list?(_list, _match), do: false

  defp constraint_error(:unknown_constraint), do: "constraints contain an unknown field"
  defp constraint_error(:invalid_constraints), do: "constraints must be a map"

  defp constraint_error(:amount_constraint_not_applicable),
    do: "notional constraints do not apply to this tool"

  defp constraint_error(:target_constraint_not_applicable),
    do: "target lists do not apply to this tool"

  defp constraint_error(:invalid_per_action_cap),
    do: "per_action_cap must be a non-negative number"

  defp constraint_error(:invalid_daily_count_cap),
    do: "daily_count_cap must be a positive integer"

  defp constraint_error(:invalid_daily_notional_cap),
    do: "daily_notional_cap must be a non-negative number"

  defp constraint_error(:invalid_allowlist), do: "allowlist contains an invalid target"
  defp constraint_error(:invalid_denylist), do: "denylist contains an invalid target"

  @doc "Return decoded constraints for display; invalid stored JSON renders as an empty map."
  def constraints(%AutoPolicy{} = policy) do
    case decode_constraints(policy) do
      {:ok, constraints} -> constraints
      {:error, :invalid_constraints} -> %{}
    end
  end

  defp decode_constraints(%AutoPolicy{constraints_json: nil}), do: {:ok, %{}}

  defp decode_constraints(%AutoPolicy{constraints_json: json}) when is_binary(json) do
    case Jason.decode(json) do
      {:ok, constraints} when is_map(constraints) -> {:ok, constraints}
      _ -> {:error, :invalid_constraints}
    end
  end

  defp decode_constraints(%AutoPolicy{}), do: {:error, :invalid_constraints}

  defp encode_constraints(nil), do: nil
  defp encode_constraints(%{} = c) when map_size(c) == 0, do: nil
  defp encode_constraints(%{} = c), do: Jason.encode!(c)
end
