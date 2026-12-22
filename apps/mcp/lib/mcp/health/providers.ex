defmodule Mcp.Health.ProviderToken do
  @moduledoc "A single-row provider OAuth token set (whoop_tokens / withings_tokens). unix-ms."
  use Ecto.Schema

  @primary_key {:id, :integer, autogenerate: false}
  schema "whoop_tokens" do
    field :access_token, :string
    field :refresh_token, :string
    field :expires_at, :integer
    field :scope, :string
    field :updated_at, :integer
  end
end

defmodule Mcp.Health.OAuthState do
  @moduledoc "Short-lived OAuth CSRF state (whoop_oauth_state / withings_oauth_state). unix-ms."
  use Ecto.Schema

  @primary_key {:state, :string, autogenerate: false}
  schema "whoop_oauth_state" do
    field :created_at, :integer
    field :expires_at, :integer
  end
end

defmodule Mcp.Health.SyncState do
  @moduledoc "Per-(source, resource_type) sync bookkeeping (last run/success/error/count). unix-ms."
  use Ecto.Schema

  @primary_key false
  schema "sync_state" do
    field :source, :string, primary_key: true
    field :resource_type, :string, primary_key: true
    field :last_run_at, :integer
    field :last_success_at, :integer
    field :last_error, :string
    field :last_row_count, :integer
  end
end

defmodule Mcp.Health.ProviderAuthorizationState do
  @moduledoc """
  Credential-generation bookkeeping for post-authorization sync verification.

  Routine OAuth refreshes do not change this row. Only a fresh owner grant bumps
  `authorization_version`, and only a sync that started for that exact version
  may advance `completed_sync_version`. `connection_id` retains the pseudonymous
  provider-account binding independently from rotating credentials.
  """
  use Ecto.Schema

  @primary_key {:provider, :string, autogenerate: false}
  schema "provider_authorization_state" do
    field :authorization_version, :integer
    field :completed_sync_version, :integer
    field :connection_id, :string
    field :authorized_at, :integer
    field :updated_at, :integer
  end
end

defmodule Mcp.Health.Providers do
  @moduledoc """
  Persistence + status for the Whoop/Withings sync adapters (ported from
  the earlier TypeScript server): single-row token stores, OAuth CSRF state (10-min TTL), and the
  `sync_state` ledger. Tokens are stored as-is (plaintext, matching the live
  health.db so it adopts in place) on the single-user host volume.

  The OAuth flow, API clients and sync jobs build on this layer.
  """
  import Ecto.Query
  alias Mcp.DataSources.Events
  alias Mcp.Repos.Health, as: Repo

  alias Mcp.Health.{
    OAuthState,
    ProviderAuthorizationState,
    ProviderRefreshState,
    ProviderToken,
    SyncState
  }

  alias Mcp.Health.Withings.SourceIdentity, as: WithingsSourceIdentity

  @state_ttl_ms 10 * 60 * 1000
  @refresh_attempt_lease_ms 2 * 60_000
  @refresh_in_flight "in_flight"
  @refresh_reauthorization_required "reauthorization_required"
  @refresh_reauthorization_reasons [
    :refresh_rejected,
    :rotation_outcome_unknown,
    :rotation_persistence_failed
  ]

  @providers %{
    whoop: %{tokens: "whoop_tokens", state: "whoop_oauth_state"},
    withings: %{tokens: "withings_tokens", state: "withings_oauth_state"}
  }

  def providers, do: Map.keys(@providers)
  def provider?(p), do: Map.has_key?(@providers, p)
  def now_ms, do: System.system_time(:millisecond)

  defp tbl(provider, kind), do: @providers |> Map.fetch!(provider) |> Map.fetch!(kind)

  # ── token store ───────────────────────────────────────────────────────────────

  @doc """
  Serialize provider token mutations across refresh, reconnect, and disconnect.

  WHOOP invalidates both tokens immediately on refresh, while Withings also
  replaces the stored token set. Keeping every mutation under the same
  provider-scoped lock prevents a callback or disconnect from racing an
  in-flight refresh.
  """
  def with_token_lock(provider, fun)
      when provider in [:whoop, :withings] and is_function(fun, 0) do
    lock_trans =
      Application.get_env(
        :mcp,
        token_lock_config(provider),
        &:global.trans/2
      )

    lock_trans.({{{__MODULE__, :token_mutation}, provider}, self()}, fun)
  end

  @doc "Serialize full sync runs for one provider; `:lock_trans` is a hermetic test seam."
  def with_sync_lock(provider, fun, opts \\ [])
      when provider in [:whoop, :withings] and is_function(fun, 0) do
    lock_trans = Keyword.get(opts, :lock_trans, &:global.trans/2)
    lock_trans.({{{__MODULE__, :sync}, provider}, self()}, fun)
  end

  defp token_lock_config(:whoop), do: :whoop_refresh_lock_trans
  defp token_lock_config(:withings), do: :withings_refresh_lock_trans

  @doc "The stored token set for `provider`, or nil if never connected."
  def load_tokens(provider) do
    Repo.one(from(t in {tbl(provider, :tokens), ProviderToken}, where: t.id == 1))
  end

  @doc "Upsert the single token row (id=1). `attrs`: access_token/refresh_token/expires_at(ms)/scope."
  def save_tokens(provider, attrs) do
    struct =
      %ProviderToken{
        id: 1,
        access_token: attrs[:access_token] || attrs["access_token"],
        refresh_token: attrs[:refresh_token] || attrs["refresh_token"],
        expires_at: attrs[:expires_at] || attrs["expires_at"],
        scope: attrs[:scope] || attrs["scope"],
        updated_at: now_ms()
      }
      |> Ecto.put_meta(source: tbl(provider, :tokens))

    Repo.insert(struct,
      on_conflict: {:replace, [:access_token, :refresh_token, :expires_at, :scope, :updated_at]},
      conflict_target: :id
    )
  end

  @doc """
  Store a token set issued by a fresh owner authorization and bump its durable
  credential generation. Routine refresh paths deliberately preserve this
  generation: WHOOP uses `begin_refresh_attempt/2` plus `complete_refresh/4`,
  while Withings uses `rotate_tokens/3`. A Withings authorization must include
  the pseudonymous `connection_id` derived from its OAuth `userid`; another
  account cannot replace an existing binding.
  """
  def save_authorization_tokens(provider, attrs) do
    Repo.transaction(fn ->
      connection_id = authorization_identity(provider, attrs)

      with :ok <- validate_fresh_authorization_identity(provider, connection_id),
           {:ok, %ProviderToken{} = tokens} <- save_tokens(provider, attrs) do
        now = now_ms()
        source = to_string(provider)
        Repo.delete_all(refresh_state_query(provider))

        Repo.query!(
          """
          INSERT INTO provider_authorization_state
            (provider, authorization_version, completed_sync_version, connection_id,
             authorized_at, updated_at)
          VALUES (?, 1, 0, ?, ?, ?)
          ON CONFLICT(provider) DO UPDATE SET
            authorization_version = provider_authorization_state.authorization_version + 1,
            connection_id = COALESCE(excluded.connection_id, provider_authorization_state.connection_id),
            authorized_at = excluded.authorized_at,
            updated_at = excluded.updated_at
          """,
          [source, connection_id, now, now]
        )

        %{authorization_version: version} = authorization_state(provider)

        %{
          tokens: tokens,
          authorization_version: version,
          connection_id: connection_id
        }
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
  end

  defp authorization_identity(:withings, attrs),
    do: attrs[:connection_id] || attrs["connection_id"]

  defp authorization_identity(_provider, _attrs), do: nil

  defp validate_fresh_authorization_identity(:withings, connection_id) do
    if WithingsSourceIdentity.valid_connection_id?(connection_id) do
      case authorization_state(:withings) do
        %ProviderAuthorizationState{connection_id: nil} ->
          :ok

        %ProviderAuthorizationState{connection_id: ^connection_id} ->
          :ok

        %ProviderAuthorizationState{connection_id: stored} when is_binary(stored) ->
          {:error, :provider_account_mismatch}

        nil ->
          :ok
      end
    else
      {:error, :missing_source_identity}
    end
  end

  defp validate_fresh_authorization_identity(_provider, _connection_id), do: :ok

  @doc """
  Replace the single stored token set only when its refresh token still matches
  `expected_refresh_token`.

  Returns `{:error, :stale}` when another refresh already rotated the token set
  (or the provider has no stored token row).
  """
  def rotate_tokens(provider, expected_refresh_token, attrs)
      when is_binary(expected_refresh_token) do
    rotate_tokens_transaction(provider, expected_refresh_token, attrs, false)
  end

  @doc """
  Atomically persist a provider-issued rotating token set and clear the durable
  refresh attempt that preceded the request.

  The access/refresh-token compare-and-swap and attempt removal share one SQLite
  transaction. A crash can therefore leave either the old token plus an
  `in_flight` marker, or the new token without one, but never the unsafe middle
  state where the old token looks reusable after a committed rotation.
  """
  def complete_refresh(provider, expected_refresh_token, attempt_id, attrs)
      when is_binary(expected_refresh_token) and is_binary(attempt_id) do
    rotate_tokens_transaction(provider, expected_refresh_token, attrs, attempt_id)
  end

  defp rotate_tokens_transaction(provider, expected_refresh_token, attrs, refresh_attempt) do
    query =
      from(t in {tbl(provider, :tokens), ProviderToken},
        where: t.id == 1 and t.refresh_token == ^expected_refresh_token
      )

    updates = [
      access_token: attrs[:access_token] || attrs["access_token"],
      refresh_token: attrs[:refresh_token] || attrs["refresh_token"],
      expires_at: attrs[:expires_at] || attrs["expires_at"],
      scope: attrs[:scope] || attrs["scope"],
      updated_at: now_ms()
    ]

    Repo.transaction(fn ->
      with :ok <- validate_rotation_identity(provider, attrs) do
        case Repo.update_all(query, set: updates) do
          {1, _} ->
            if is_binary(refresh_attempt) do
              fingerprint = token_fingerprint(expected_refresh_token)

              case Repo.delete_all(
                     exact_refresh_attempt_query(provider, refresh_attempt, fingerprint)
                   ) do
                {1, _} -> :ok
                {0, _} -> Repo.rollback(:stale_refresh_attempt)
                {count, _} -> Repo.rollback({:unexpected_refresh_attempt_count, count})
              end
            end

            case load_tokens(provider) do
              %ProviderToken{} = stored -> stored
              nil -> Repo.rollback(:missing_after_rotation)
            end

          {0, _} ->
            Repo.rollback(:stale)

          {count, _} ->
            Repo.rollback({:unexpected_update_count, count})
        end
      else
        {:error, reason} -> Repo.rollback(reason)
      end
    end)
    |> case do
      {:ok, %ProviderToken{} = stored} -> {:ok, stored}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_rotation_identity(:withings, attrs) do
    connection_id = authorization_identity(:withings, attrs)
    stored_connection_id = authorization_connection_id(:withings)

    cond do
      not WithingsSourceIdentity.valid_connection_id?(connection_id) ->
        {:error, :missing_source_identity}

      stored_connection_id == connection_id ->
        :ok

      is_binary(stored_connection_id) ->
        {:error, :provider_account_mismatch}

      true ->
        {:error, :missing_source_identity}
    end
  end

  defp validate_rotation_identity(_provider, _attrs), do: :ok

  @doc """
  Durably reserve one rotating refresh token before any provider network I/O.

  This function is called while the provider token lock is held. A recent
  same-token `in_flight` marker may still belong to an overlapping runtime and
  receives a short lease. Once that lease expires, the prior outcome is unknown
  and the token is quarantined instead of replayed.
  """
  def begin_refresh_attempt(provider, refresh_token)
      when provider in [:whoop, :withings] and is_binary(refresh_token) do
    fingerprint = token_fingerprint(refresh_token)
    now = now_ms()
    attempt_id = random_id()

    attrs = %{
      provider: to_string(provider),
      state: @refresh_in_flight,
      attempt_id: attempt_id,
      token_fingerprint: fingerprint,
      reason: nil,
      started_at: now,
      updated_at: now
    }

    Repo.transaction(fn ->
      case load_tokens(provider) do
        %ProviderToken{refresh_token: ^refresh_token} ->
          case Repo.insert_all(ProviderRefreshState, [attrs],
                 on_conflict: :nothing,
                 conflict_target: :provider
               ) do
            {1, _} ->
              {:ok, attempt_id}

            {0, _} ->
              resolve_existing_refresh_attempt(provider, refresh_token, fingerprint, attrs)
          end

        %ProviderToken{} ->
          {:error, :stale}

        nil ->
          {:error, :missing}
      end
    end)
    |> case do
      {:ok, result} -> result
      {:error, _reason} -> {:error, :storage}
    end
  rescue
    _ -> {:error, :storage}
  end

  @doc "Mark a started rotation as requiring a fresh owner authorization."
  def require_reauthorization(provider, refresh_token, attempt_id, reason)
      when provider in [:whoop, :withings] and is_binary(refresh_token) and
             is_binary(attempt_id) and
             reason in @refresh_reauthorization_reasons do
    now = now_ms()
    fingerprint = token_fingerprint(refresh_token)

    case Repo.update_all(
           exact_refresh_attempt_query(provider, attempt_id, fingerprint),
           set: [
             state: @refresh_reauthorization_required,
             reason: Atom.to_string(reason),
             updated_at: now
           ]
         ) do
      {1, _} -> :ok
      {0, _} -> :stale
    end
  rescue
    _ -> :error
  end

  @doc "Clear a proven non-consuming refresh failure so a bounded retry may run."
  def clear_refresh_attempt(provider, refresh_token, attempt_id)
      when provider in [:whoop, :withings] and is_binary(refresh_token) and
             is_binary(attempt_id) do
    fingerprint = token_fingerprint(refresh_token)

    case Repo.delete_all(exact_refresh_attempt_query(provider, attempt_id, fingerprint)) do
      {1, _} -> :ok
      {0, _} -> :stale
      _ -> :error
    end
  rescue
    _ -> :error
  end

  @doc "The durable refresh safety row for `provider`, if one exists."
  def refresh_state(provider) when provider in [:whoop, :withings],
    do: Repo.get(ProviderRefreshState, to_string(provider))

  @doc "Whether scheduled sync must stop until the owner reconnects the provider."
  def refresh_blocked?(provider) when provider in [:whoop, :withings] do
    case refresh_state(provider) do
      %ProviderRefreshState{state: @refresh_reauthorization_required} -> true
      _ -> false
    end
  end

  defp resolve_existing_refresh_attempt(provider, refresh_token, fingerprint, attrs) do
    case refresh_state(provider) do
      %ProviderRefreshState{token_fingerprint: stored} when stored != fingerprint ->
        updates = attrs |> Map.delete(:provider) |> Map.to_list()

        case Repo.update_all(
               refresh_state_query(provider)
               |> where([r], r.token_fingerprint == ^stored),
               set: updates
             ) do
          {1, _} -> {:ok, attrs.attempt_id}
          _ -> {:error, :stale}
        end

      %ProviderRefreshState{
        state: @refresh_in_flight,
        attempt_id: attempt_id,
        started_at: started_at
      } ->
        if recent_refresh_attempt?(started_at) do
          {:error, :in_progress}
        else
          case require_reauthorization(
                 provider,
                 refresh_token,
                 attempt_id,
                 :rotation_outcome_unknown
               ) do
            :ok -> {:error, {:reauthorization_required, :rotation_outcome_unknown}}
            _ -> {:error, :stale}
          end
        end

      %ProviderRefreshState{
        state: @refresh_reauthorization_required,
        reason: reason
      } ->
        {:error, {:reauthorization_required, refresh_reason(reason)}}

      _ ->
        {:error, :storage}
    end
  end

  defp refresh_state_query(provider),
    do: from(r in ProviderRefreshState, where: r.provider == ^to_string(provider))

  defp exact_refresh_attempt_query(provider, attempt_id, fingerprint) do
    from(r in ProviderRefreshState,
      where:
        r.provider == ^to_string(provider) and r.attempt_id == ^attempt_id and
          r.token_fingerprint == ^fingerprint and r.state == @refresh_in_flight
    )
  end

  defp refresh_reason(reason) when is_binary(reason) do
    Enum.find(@refresh_reauthorization_reasons, :rotation_outcome_unknown, fn candidate ->
      Atom.to_string(candidate) == reason
    end)
  end

  defp refresh_reason(_reason), do: :rotation_outcome_unknown

  defp recent_refresh_attempt?(started_at) when is_integer(started_at),
    do: started_at > now_ms() - @refresh_attempt_lease_ms

  defp recent_refresh_attempt?(_started_at), do: false

  defp token_fingerprint(token),
    do: token |> then(&:crypto.hash(:sha256, &1)) |> Base.url_encode64(padding: false)

  defp random_id,
    do: 16 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  @doc "Forget the stored tokens for `provider` (disconnect)."
  def clear_tokens(provider) do
    case with_token_lock(provider, fn ->
           Repo.transaction(fn ->
             Repo.delete_all(from(t in tbl(provider, :tokens), where: t.id == 1))
             Repo.delete_all(from(s in tbl(provider, :state)))
             Repo.delete_all(refresh_state_query(provider))
             :ok
           end)
         end) do
      {:ok, :ok} ->
        Events.broadcast("health", to_string(provider))
        :ok

      _ ->
        :error
    end
  end

  def connected?(provider), do: load_tokens(provider) != nil

  # ── OAuth CSRF state ────────────────────────────────────────────────────────────

  @doc "Mint + persist a fresh random OAuth `state` (10-min TTL). WHOOP keeps only the latest."
  def create_state(provider) do
    state = :crypto.strong_rand_bytes(32) |> Base.encode16(case: :lower)
    now = now_ms()
    src = tbl(provider, :state)

    case with_token_lock(provider, fn ->
           Repo.transaction(fn ->
             case provider do
               :whoop -> Repo.delete_all(from(s in src))
               _ -> Repo.delete_all(from(s in src, where: s.expires_at < ^now))
             end

             Repo.insert_all(src, [
               [state: state, created_at: now, expires_at: now + @state_ttl_ms]
             ])

             state
           end)
         end) do
      {:ok, ^state} -> state
      _ -> raise "could not persist OAuth state"
    end
  end

  @doc "Single-use check: deletes the row and returns true iff it existed and is unexpired."
  def consume_state(provider, state) when is_binary(state) do
    src = tbl(provider, :state)
    row = Repo.one(from(s in {src, OAuthState}, where: s.state == ^state))
    Repo.delete_all(from(s in src, where: s.state == ^state))
    row != nil and row.expires_at > now_ms()
  end

  def consume_state(_provider, _), do: false

  # ── sync_state ledger ───────────────────────────────────────────────────────────

  @doc "Upsert a sync outcome for (source, resource_type). `attrs` set the result columns."
  def record_sync(source, resource_type, attrs) do
    attrs = Map.new(attrs)

    authorization_version =
      Map.get(attrs, :authorization_version) || Map.get(attrs, "authorization_version")

    fields =
      attrs
      |> Map.drop([:authorization_version, "authorization_version"])
      |> then(&Map.merge(%{last_run_at: now_ms()}, &1))

    struct =
      struct(SyncState, Map.merge(%{source: source, resource_type: resource_type}, fields))

    result =
      Repo.transaction(fn ->
        case Repo.insert(struct,
               on_conflict: {:replace, Map.keys(fields)},
               conflict_target: [:source, :resource_type]
             ) do
          {:ok, %SyncState{} = stored} ->
            complete_authorization_sync(source, authorization_version)
            stored

          {:error, reason} ->
            Repo.rollback(reason)
        end
      end)

    case result do
      {:ok, %SyncState{} = stored} ->
        Events.broadcast("health", source)
        {:ok, stored}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "All sync_state rows for `source` (e.g. \"whoop\")."
  def sync_states(source), do: Repo.all(from(s in SyncState, where: s.source == ^source))

  @doc "The durable fresh-authorization generation for `provider`, or nil for legacy rows."
  def authorization_version(provider) do
    case authorization_state(provider) do
      %ProviderAuthorizationState{authorization_version: version} -> version
      nil -> nil
    end
  end

  @doc "The pseudonymous account identity bound to the current provider authorization."
  def authorization_connection_id(provider) do
    case authorization_state(provider) do
      %ProviderAuthorizationState{connection_id: connection_id} -> connection_id
      nil -> nil
    end
  end

  @doc "True only while a connected provider awaits a run for its newest owner grant."
  def authorization_pending?(provider) do
    case authorization_state(provider) do
      %ProviderAuthorizationState{
        authorization_version: current,
        completed_sync_version: completed
      }
      when is_integer(current) and is_integer(completed) ->
        current > completed

      _ ->
        false
    end
  end

  @doc "Whether `version` is still the provider's newest owner authorization."
  def current_authorization?(provider, version) when is_integer(version),
    do: authorization_version(provider) == version

  def current_authorization?(_provider, _version), do: false

  defp authorization_state(provider),
    do: Repo.get(ProviderAuthorizationState, to_string(provider))

  defp complete_authorization_sync(source, version)
       when source in ["whoop", "withings"] and is_integer(version) do
    now = now_ms()

    Repo.update_all(
      from(a in ProviderAuthorizationState,
        where: a.provider == ^source and a.authorization_version == ^version
      ),
      set: [completed_sync_version: version, updated_at: now]
    )

    :ok
  end

  defp complete_authorization_sync(_source, _version), do: :ok

  # ── combined status (for the Data Sources screen + the *_oauth_status tools) ─────

  @doc """
  A UI/agent-friendly status map for `provider`: whether it is connected, the
  token scope + expiry (+ whether the connection needs re-authorization), and the
  most recent sync run/success/error/row-count across its resources.

  `token_expired` means the connection needs manual RE-AUTHORIZATION — not merely
  that the short-lived access token is past its expiry. The clients refresh the
  access token transparently (`valid_access_token/0`), so a past-expiry access
  token with a refresh token to renew it is a HEALTHY connection; it is flagged
  only when the access token is expired AND there is no refresh token to renew it.
  """
  def status(provider) do
    tokens = load_tokens(provider)
    refresh_state = refresh_state(provider)
    syncs = sync_states(to_string(provider))
    now = now_ms()
    connected = tokens != nil
    sync_pending = connected and authorization_pending?(provider)

    reauthorization_required =
      match?(
        %ProviderRefreshState{state: @refresh_reauthorization_required},
        refresh_state
      )

    %{
      provider: provider,
      connected: connected,
      scope: tokens && tokens.scope,
      token_expires_at: tokens && tokens.expires_at,
      token_expired:
        reauthorization_required or
          (tokens != nil and tokens.expires_at <= now and tokens.refresh_token in [nil, ""]),
      last_run_at: syncs |> Enum.map(& &1.last_run_at) |> max_or_nil(),
      last_success_at: syncs |> Enum.map(& &1.last_success_at) |> max_or_nil(),
      last_error: if(sync_pending, do: nil, else: latest_error(syncs)),
      last_outcome: if(sync_pending, do: :unknown, else: latest_outcome(syncs)),
      sync_pending: sync_pending,
      resources:
        Enum.map(
          syncs,
          fn sync ->
            sync
            |> Map.take([
              :resource_type,
              :last_run_at,
              :last_success_at,
              :last_error,
              :last_row_count
            ])
            |> maybe_mask_historical_resource(sync_pending)
          end
        )
    }
  end

  defp maybe_mask_historical_resource(resource, true),
    do: resource |> Map.put(:last_error, nil) |> Map.put(:current, false)

  defp maybe_mask_historical_resource(resource, false), do: Map.put(resource, :current, true)

  defp max_or_nil(list) do
    case Enum.reject(list, &is_nil/1) do
      [] -> nil
      xs -> Enum.max(xs)
    end
  end

  # the error from the most recent run that recorded one
  defp latest_error(syncs) do
    syncs
    |> Enum.reject(&(is_nil(&1.last_error) or is_nil(&1.last_run_at)))
    |> Enum.sort_by(& &1.last_run_at, :desc)
    |> case do
      [%{last_error: e} | _] -> e
      [] -> nil
    end
  end

  defp latest_outcome(syncs) do
    case Enum.max_by(syncs, &(&1.last_run_at || 0), fn -> nil end) do
      nil ->
        :unknown

      %{last_error: error, last_row_count: rows}
      when is_binary(error) and error != "" and is_integer(rows) and rows > 0 ->
        :partial

      %{last_error: error} when is_binary(error) and error != "" ->
        :failed

      %{last_run_at: run_at} when is_integer(run_at) ->
        :ok

      _ ->
        :unknown
    end
  end
end
