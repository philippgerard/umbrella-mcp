defmodule Mcp.Auth do
  @moduledoc """
  Hand-rolled OAuth 2.1 authorization server (proven in the Phase 0 spike, now
  the umbrella's Auth/Gateway context over `Mcp.Repos.Auth`).

  Single user ("owner"), opaque SHA-256-hashed tokens, PKCE S256 mandatory,
  RFC 7591 dynamic client registration, RFC 8707 resource/audience binding,
  private-Console authorization consent, and rotating single-use refresh tokens
  with replay-detection.
  """
  import Ecto.Query

  alias Mcp.Auth.AuthCode
  alias Mcp.Auth.AuthorizationRequests
  alias Mcp.Auth.Client
  alias Mcp.Auth.Config
  alias Mcp.Auth.Token
  alias Mcp.Repos.Auth, as: Repo

  # ── primitives ─────────────────────────────────────────────────────────────

  def now, do: System.system_time(:second)

  defp gen_token, do: 32 |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)
  defp hash(token), do: :sha256 |> :crypto.hash(token) |> Base.encode16(case: :lower)

  # ── owner authentication ────────────────────────────────────────────────────

  def verify_owner(password) when is_binary(password) do
    expected = Config.owner_password()
    is_binary(expected) and expected != "" and Plug.Crypto.secure_compare(password, expected)
  end

  def verify_owner(_), do: false

  # ── dynamic client registration (RFC 7591) ──────────────────────────────────

  # Metadata size caps — DCR is unauthenticated, so unbounded fields would let
  # anyone grow oauth.db arbitrarily. Generous for every legitimate client.
  @max_client_name_bytes 512
  @max_scope_bytes 2048
  @max_redirect_uris 20
  @max_redirect_uri_bytes 2048
  @max_redirect_uri_total_bytes @max_redirect_uris * @max_redirect_uri_bytes
  @supported_grant_types ["authorization_code", "refresh_token"]
  @max_pending_clients 1_024

  def register_client(params) when is_map(params) do
    redirect_uris = params["redirect_uris"]

    grant_types =
      case Map.fetch(params, "grant_types") do
        {:ok, nil} -> @supported_grant_types
        {:ok, value} -> value
        :error -> @supported_grant_types
      end

    cond do
      not is_list(redirect_uris) or redirect_uris == [] ->
        {:error, :invalid_redirect_uri}

      not redirect_uri_count_within_limit?(redirect_uris) ->
        {:error, :invalid_client_metadata}

      not Enum.all?(redirect_uris, &is_binary/1) ->
        {:error, :invalid_redirect_uri}

      not redirect_uri_bytes_within_limits?(redirect_uris) ->
        {:error, :invalid_client_metadata}

      not Enum.all?(redirect_uris, &valid_registered_uri?/1) ->
        {:error, :invalid_redirect_uri}

      not metadata_within_limits?(params, grant_types) ->
        {:error, :invalid_client_metadata}

      true ->
        attrs = %{
          client_id: "mcp_" <> gen_token(),
          client_name: params["client_name"],
          redirect_uris: Jason.encode!(redirect_uris),
          grant_types: Jason.encode!(grant_types),
          token_endpoint_auth_method: "none",
          scope: params["scope"],
          client_id_issued_at: now()
        }

        insert_registered_client(attrs)
    end
  end

  def get_client(client_id) when is_binary(client_id), do: Repo.get(Client, client_id)
  def get_client(_), do: nil

  def client_redirect_uris(%Client{redirect_uris: json}), do: Jason.decode!(json)

  defp metadata_within_limits?(params, grant_types) do
    optional_string_within?(params["client_name"], @max_client_name_bytes) and
      optional_string_within?(params["scope"], @max_scope_bytes) and
      valid_grant_types?(grant_types)
  end

  defp redirect_uri_count_within_limit?(redirect_uris),
    do: list_length_within?(redirect_uris, @max_redirect_uris)

  defp list_length_within?([], _remaining), do: true
  defp list_length_within?([_value | _rest], 0), do: false

  defp list_length_within?([_value | rest], remaining),
    do: list_length_within?(rest, remaining - 1)

  defp list_length_within?(_improper_tail, _remaining), do: false

  defp redirect_uri_bytes_within_limits?(redirect_uris) do
    Enum.reduce_while(redirect_uris, 0, fn uri, total ->
      size = byte_size(uri)
      new_total = total + size

      if size <= @max_redirect_uri_bytes and new_total <= @max_redirect_uri_total_bytes,
        do: {:cont, new_total},
        else: {:halt, :too_large}
    end) != :too_large
  end

  defp valid_grant_types?([grant_type]),
    do: grant_type in @supported_grant_types

  defp valid_grant_types?([first, second]),
    do: first != second and first in @supported_grant_types and second in @supported_grant_types

  defp valid_grant_types?(_grant_types), do: false

  defp optional_string_within?(nil, _max), do: true
  defp optional_string_within?(value, max) when is_binary(value), do: byte_size(value) <= max
  defp optional_string_within?(_, _), do: false

  # SQLite allows one writer per database, so a concurrent write to auth.db can
  # make this fail with SQLITE_BUSY. `mode: :immediate` takes the write lock at
  # BEGIN rather than upgrading to it mid-transaction, which is what lets
  # exqlite's busy handler wait instead of failing instantly — but the handler
  # can still spend its whole `busy_timeout` and give up.
  #
  # Registration is unauthenticated and internet-facing, so an escaping
  # Exqlite.Error becomes an HTTP 500 for what is a transient, retryable
  # condition. Retry the whole transaction a bounded number of times and then
  # report it honestly as busy, so the endpoint answers 503 rather than
  # inventing a client error or leaking a crash.
  @registration_attempts 3
  @registration_retry_backoff_ms 25

  defp insert_registered_client(attrs, attempt \\ 1) do
    Repo.transaction(
      fn ->
        if pending_client_count() >= max_pending_clients() do
          Repo.rollback(:registration_capacity)
        end

        case Repo.insert(Ecto.Changeset.change(%Client{}, attrs)) do
          {:ok, client} -> client
          {:error, changeset} -> Repo.rollback(changeset)
        end
      end,
      mode: :immediate
    )
  rescue
    error in Exqlite.Error ->
      if sqlite_busy?(error) and attempt < @registration_attempts do
        Process.sleep(@registration_retry_backoff_ms * attempt)
        insert_registered_client(attrs, attempt + 1)
      else
        if sqlite_busy?(error), do: {:error, :storage_busy}, else: reraise(error, __STACKTRACE__)
      end
  end

  # Matches on the engine's own wording rather than a status code because
  # Exqlite.Error carries only a message. SQLITE_BUSY and SQLITE_LOCKED both
  # surface here, and their text differs by which lock was contended.
  defp sqlite_busy?(%Exqlite.Error{message: message}) when is_binary(message) do
    normalized = String.downcase(message)
    String.contains?(normalized, "busy") or String.contains?(normalized, "locked")
  end

  defp sqlite_busy?(_error), do: false

  defp pending_client_count do
    live_client_ids =
      from(t in Token,
        where: not is_nil(t.client_id),
        select: t.client_id
      )

    from(c in Client,
      where: c.client_id not in subquery(live_client_ids),
      select: count(c.client_id)
    )
    |> Repo.one()
  end

  defp max_pending_clients do
    case Application.get_env(:mcp, :oauth_dcr_max_pending_clients, @max_pending_clients) do
      value when is_integer(value) and value > 0 -> value
      _invalid -> @max_pending_clients
    end
  end

  defp valid_registered_uri?(uri) when is_binary(uri) do
    case URI.parse(uri) do
      %URI{scheme: "https"} -> true
      %URI{scheme: "http", host: host} when host in ~w(localhost 127.0.0.1 ::1) -> true
      _ -> false
    end
  end

  # ── redirect URI matching (exact, or port-agnostic loopback per RFC 8252) ────

  def valid_redirect_uri?(%Client{} = client, redirect_uri) when is_binary(redirect_uri) do
    registered = client_redirect_uris(client)

    cond do
      redirect_uri in registered ->
        true

      loopback?(redirect_uri) ->
        Enum.any?(registered, fn r -> loopback?(r) and same_loopback_target?(r, redirect_uri) end)

      true ->
        false
    end
  end

  def valid_redirect_uri?(_, _), do: false

  defp loopback?(uri) do
    case URI.parse(uri) do
      %URI{host: host} when host in ~w(localhost 127.0.0.1 ::1) -> true
      _ -> false
    end
  end

  defp same_loopback_target?(a, b) do
    pa = URI.parse(a)
    pb = URI.parse(b)
    pa.scheme == pb.scheme and pa.host == pb.host and (pa.path || "/") == (pb.path || "/")
  end

  # ── authorization code issuance ─────────────────────────────────────────────

  def create_auth_code(attrs) when is_map(attrs) do
    code = gen_token()

    %AuthCode{}
    |> Ecto.Changeset.change(
      Map.merge(attrs, %{code: code, expires_at: now() + Config.code_ttl(), used: false})
    )
    |> Repo.insert!()

    code
  end

  # ── token endpoint: authorization_code grant ────────────────────────────────

  def exchange_authorization_code(params) when is_map(params) do
    with code when is_binary(code) <- params["code"],
         %AuthCode{} = ac <- Repo.get(AuthCode, code),
         :ok <- check(ac.used == false, :invalid_grant),
         :ok <- check(ac.expires_at > now(), :invalid_grant),
         :ok <- check(ac.client_id == params["client_id"], :invalid_grant),
         :ok <- check(ac.redirect_uri == params["redirect_uri"], :invalid_grant),
         :ok <- check(pkce_valid?(ac, params["code_verifier"]), :invalid_grant),
         :ok <- check(resource_request_ok?(params["resource"], ac.resource), :invalid_target) do
      Repo.transaction(fn ->
        {consumed, _} =
          from(c in AuthCode, where: c.code == ^ac.code and c.used == false)
          |> Repo.update_all(set: [used: true])

        if consumed != 1, do: Repo.rollback(:invalid_grant)

        issue_tokens(%{
          client_id: ac.client_id,
          scope: ac.scope,
          resource: ac.resource,
          sub: ac.sub
        })
      end)
    else
      {:error, reason} -> {:error, reason}
      _ -> {:error, :invalid_grant}
    end
  end

  # ── token endpoint: refresh_token grant (rotating, replay-detecting) ─────────

  def refresh(params) when is_map(params) do
    case params["refresh_token"] do
      refresh_token when is_binary(refresh_token) ->
        refresh_hash = hash(refresh_token)
        client_id = params["client_id"]

        # Reject random tokens without taking SQLite's write lock. A candidate
        # is re-read inside the IMMEDIATE transaction before classification.
        case Repo.get_by(Token, refresh_token_hash: refresh_hash) do
          nil ->
            {:error, :invalid_grant}

          %Token{} ->
            case Repo.transaction(
                   fn -> refresh_locked(refresh_hash, client_id, now()) end,
                   mode: :immediate
                 ) do
              {:ok, result} -> result
              {:error, _reason} -> {:error, :invalid_grant}
            end
        end

      _ ->
        {:error, :invalid_grant}
    end
  end

  defp refresh_locked(refresh_hash, client_id, timestamp) do
    case Repo.get_by(Token, refresh_token_hash: refresh_hash) do
      %Token{} = tok -> refresh_token_locked(tok, client_id, timestamp)
      nil -> {:error, :invalid_grant}
    end
  end

  defp refresh_token_locked(tok, client_id, timestamp) do
    cond do
      not valid_refresh_client?(client_id, tok.client_id) ->
        {:error, :invalid_grant}

      tok.revoked and recent_rotation?(tok, timestamp) ->
        # Concurrent clients commonly repeat the previous refresh request. It
        # remains invalid, but a bounded duplicate must not revoke the valid
        # successor that the first request already received.
        {:error, :invalid_grant}

      tok.revoked ->
        revoke_family(tok.family_id)
        {:error, :invalid_grant}

      is_nil(tok.refresh_expires_at) or tok.refresh_expires_at <= timestamp ->
        {:error, :invalid_grant}

      true ->
        {rotated, _} =
          from(t in Token, where: t.id == ^tok.id and t.revoked == false)
          |> Repo.update_all(set: [revoked: true, rotated_at: timestamp])

        if rotated == 1 do
          tokens =
            issue_tokens(
              %{
                client_id: tok.client_id,
                scope: tok.scope,
                resource: tok.resource,
                sub: tok.sub
              },
              tok.family_id
            )

          {:ok, tokens}
        else
          {:error, :invalid_grant}
        end
    end
  end

  defp valid_refresh_client?(nil, _registered), do: true

  defp valid_refresh_client?(requested, registered) when is_binary(requested),
    do: requested == registered

  defp valid_refresh_client?(_requested, _registered), do: false

  defp recent_rotation?(%Token{rotated_at: rotated_at}, timestamp) when is_integer(rotated_at) do
    timestamp <= rotated_at + Config.refresh_reuse_grace_seconds()
  end

  defp recent_rotation?(_token, _timestamp), do: false

  defp issue_tokens(grant, family_id \\ nil) do
    access = gen_token()
    refresh = gen_token()

    %Token{}
    |> Ecto.Changeset.change(%{
      access_token_hash: hash(access),
      refresh_token_hash: hash(refresh),
      client_id: grant.client_id,
      scope: grant.scope,
      resource: grant.resource,
      sub: grant.sub,
      access_expires_at: now() + Config.access_ttl(),
      refresh_expires_at: now() + Config.refresh_ttl(),
      family_id: family_id || gen_token(),
      revoked: false
    })
    |> Repo.insert!()

    %{
      access_token: access,
      refresh_token: refresh,
      token_type: "Bearer",
      expires_in: Config.access_ttl(),
      scope: grant.scope
    }
  end

  defp revoke_family(nil), do: :ok

  defp revoke_family(family_id) do
    from(t in Token, where: t.family_id == ^family_id)
    |> Repo.update_all(set: [revoked: true])

    :ok
  end

  # ── resource-server access token verification ───────────────────────────────

  def verify_access_token(access) when is_binary(access) do
    case Repo.get_by(Token, access_token_hash: hash(access)) do
      %Token{revoked: false} = t ->
        if t.access_expires_at > now() and t.resource in Config.acceptable_audiences() do
          {:ok, %{sub: t.sub, scope: t.scope, client_id: t.client_id, resource: t.resource}}
        else
          {:error, :invalid_token}
        end

      _ ->
        {:error, :invalid_token}
    end
  end

  def verify_access_token(_), do: {:error, :invalid_token}

  # ── retention sweep (Oban job target, Mcp.Auth.DcrSweeper) ──────────────────

  # Registrations older than this with no tokens ever issued are abandoned
  # (comfortably beyond the auth-code TTL window).
  @client_retention_seconds 7 * 86_400

  @doc """
  Prune stale OAuth artifacts: expired authorization requests and codes, revoked
  tokens past their refresh window, and dynamically-registered clients older than 7 days
  that never obtained a token (DCR is unauthenticated, so abandoned
  registrations otherwise accumulate forever). Live clients, live tokens, and
  unexpired codes are never touched. Returns per-table delete counts.
  """
  def sweep_stale do
    t = now()

    {authorization_requests, _} = AuthorizationRequests.delete_expired(t)

    {codes, _} =
      from(c in AuthCode, where: c.expires_at < ^t)
      |> Repo.delete_all()

    {tokens, _} =
      from(tk in Token,
        where: tk.revoked == true,
        where: not is_nil(tk.refresh_expires_at) and tk.refresh_expires_at < ^t
      )
      |> Repo.delete_all()

    cutoff = t - @client_retention_seconds
    live_client_ids = from(tk in Token, where: not is_nil(tk.client_id), select: tk.client_id)

    {clients, _} =
      from(c in Client,
        where: not is_nil(c.client_id_issued_at) and c.client_id_issued_at < ^cutoff,
        where: c.client_id not in subquery(live_client_ids)
      )
      |> Repo.delete_all()

    %{
      authorization_requests: authorization_requests,
      auth_codes: codes,
      tokens: tokens,
      clients: clients
    }
  end

  # ── helpers ─────────────────────────────────────────────────────────────────

  defp pkce_valid?(%AuthCode{code_challenge_method: "S256", code_challenge: challenge}, verifier)
       when is_binary(verifier) do
    computed = :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false)
    Plug.Crypto.secure_compare(computed, challenge)
  end

  defp pkce_valid?(_, _), do: false

  defp resource_request_ok?(nil, _bound), do: true
  defp resource_request_ok?(requested, bound) when is_binary(requested), do: requested == bound
  defp resource_request_ok?(_, _), do: false

  defp check(true, _), do: :ok
  defp check(false, reason), do: {:error, reason}
end
