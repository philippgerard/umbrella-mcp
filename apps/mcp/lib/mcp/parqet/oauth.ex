defmodule Mcp.Parqet.Oauth do
  @moduledoc """
  Outbound OAuth for the Parqet Connect API (ported from the earlier TypeScript server's
  `parqet/oauth.ts`). This is entirely separate from the umbrella's own OAuth 2.1
  provider that guards `/mcp` — here the umbrella is the *client* authorizing
  against Parqet.

  Parqet Connect is an Authorization-Code + PKCE **public** client (no client
  secret). We run the browser flow once at `/oauth/parqet/start`, store the
  resulting tokens in `parqet_tokens` (single row, id=1, ISO timestamps — the
  same shape the earlier server used, so an adopted parqet.db keeps its row), and lazily
  refresh 60s before expiry. A keep-alive worker refreshes proactively and
  records every outcome in `parqet_token_health`.

  `/oauth/parqet/start` is gated by the same owner-minted connect-key the health
  data sources use, so a random visitor cannot attach THEIR Parqet account. The
  token-endpoint POST is injectable (`:parqet_oauth_poster`) for tests.
  """
  alias Mcp.DataSources.Events
  alias Mcp.Repos.Parqet, as: Repo

  @refresh_skew_ms 60_000
  @connect_max_age 600
  @connect_label "mcp.parqet.connect.v1"
  @state_ttl_ms 15 * 60 * 1000

  @default_authorize "https://connect.parqet.com/oauth2/authorize"
  @default_token "https://connect.parqet.com/oauth2/token"
  @default_scope "portfolio:read portfolio:write"

  # ── config ──────────────────────────────────────────────────────────────────────

  def config do
    %{
      client_id: Application.get_env(:mcp, :parqet_client_id),
      scope: Application.get_env(:mcp, :parqet_scope) || @default_scope,
      authorize_url: Application.get_env(:mcp, :parqet_oauth_authorize) || @default_authorize,
      token_url: Application.get_env(:mcp, :parqet_oauth_token) || @default_token
    }
  end

  @doc "True iff a Parqet client_id is configured (else the integration can't connect)."
  def configured? do
    cid = config().client_id
    is_binary(cid) and cid != ""
  end

  def redirect_uri, do: public_base() <> "/oauth/parqet/callback"

  @doc "The owner-only connect URL (returned by parqet.connect_url and the Console button)."
  def connect_url, do: public_base() <> "/oauth/parqet/start?k=" <> sign_connect_key()

  defp public_base do
    (Application.get_env(:mcp, :public_url) || "http://localhost:4000")
    |> String.trim_trailing("/")
  end

  # ── owner connect-key (HMAC; minted by the Console / connect_url, verified at /start) ──

  def sign_connect_key,
    do: Mcp.Providers.ConnectKey.sign("parqet", @connect_label, @connect_max_age)

  def verify_connect_key(token),
    do: Mcp.Providers.ConnectKey.verify("parqet", @connect_label, token)

  # ── authorize URL (PKCE) ──────────────────────────────────────────────────────────

  @doc """
  Build the Parqet authorize URL and persist the PKCE verifier keyed by a fresh
  `state` (single-use, consumed at the callback). Prunes states older than 15 min.
  """
  def build_authorize_url do
    cfg = config()
    verifier = b64url(:crypto.strong_rand_bytes(32))
    challenge = b64url(:crypto.hash(:sha256, verifier))
    state = b64url(:crypto.strong_rand_bytes(16))

    Repo.query!(
      "INSERT INTO parqet_oauth_state (state, code_verifier, created_at) VALUES (?, ?, ?)",
      [state, verifier, now_iso()]
    )

    Repo.query!(
      "DELETE FROM parqet_oauth_state WHERE created_at < ?",
      [iso_ago(@state_ttl_ms)]
    )

    qs =
      URI.encode_query(%{
        "client_id" => cfg.client_id,
        "redirect_uri" => redirect_uri(),
        "response_type" => "code",
        "scope" => cfg.scope,
        "code_challenge" => challenge,
        "code_challenge_method" => "S256",
        "state" => state
      })

    cfg.authorize_url <> "?" <> qs
  end

  # ── token exchange / refresh ────────────────────────────────────────────────────

  @doc """
  Exchange an authorization `code` (with its stored PKCE verifier) for tokens.
  Refuses to overwrite an existing binding — rebinding requires an explicit
  Console disconnect first. :ok | {:error, msg}.
  """
  def exchange_code(code, state) do
    case with_token_lock(fn ->
           if connected?() do
             {:error, "already connected; disconnect in Console first"}
           else
             do_exchange_code(code, state)
           end
         end) do
      :aborted ->
        {:error, "Parqet token mutation lock could not be acquired"}

      :ok ->
        Events.broadcast("parqet", "parqet")
        :ok

      result ->
        result
    end
  end

  defp do_exchange_code(code, state) do
    cfg = config()

    case take_state(state) do
      nil ->
        {:error, "Unknown or expired OAuth state"}

      verifier ->
        params = %{
          "grant_type" => "authorization_code",
          "client_id" => cfg.client_id,
          "redirect_uri" => redirect_uri(),
          "code" => code,
          "code_verifier" => verifier
        }

        case token_request(cfg, params) do
          {:ok, tokens} ->
            save_authorization_tokens(tokens)

          {:error, _} = err ->
            err
        end
    end
  end

  @doc "Return a valid access token, refreshing within 60s of expiry. nil when never connected."
  def get_valid_access_token do
    case token_row() do
      nil ->
        nil

      row ->
        if expiring_soon?(row) and present?(row["refresh_token"]) do
          case refresh(row["refresh_token"]) do
            {:ok, at} -> at
            {:stale, at} -> at
            {:error, _} -> nil
          end
        else
          row["access_token"]
        end
    end
  end

  @doc """
  Proactively refresh to keep the refresh token warm (Parqet does not document its
  inactivity lifetime) and surface a dead connection early. No-op when never
  connected. Records the outcome in parqet_token_health.
  """
  def keep_alive do
    started_ms = System.monotonic_time(:millisecond)

    case with_token_lock(fn -> keep_alive_locked(started_ms) end) do
      :aborted ->
        reason = "Parqet token mutation lock could not be acquired"
        record_keepalive_failure(reason, started_ms)
        {:error, reason}

      result ->
        result
    end
  end

  defp keep_alive_locked(started_ms) do
    case token_row() do
      nil ->
        record_keepalive("skipped", "not connected")
        {:skipped, "not connected"}

      %{"refresh_token" => rt} when is_binary(rt) and rt != "" ->
        case refresh_locked(rt, keepalive?: true) do
          {:ok, _at} ->
            :ok

          {:stale, _at} ->
            {:skipped, "connection changed"}

          {:error, msg} ->
            # refresh_locked/2 already recorded the failure detail.
            record_keepalive_failure(msg, started_ms)
            {:error, msg}
        end

      _ ->
        record_keepalive("skipped", "no refresh_token")
        {:skipped, "no refresh_token"}
    end
  rescue
    exception ->
      record_keepalive_crash(started_ms, inspect(exception.__struct__))
      reraise exception, __STACKTRACE__
  catch
    kind, reason ->
      record_keepalive_crash(started_ms, "catch:#{kind}")
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  defp record_keepalive_crash(started_ms, code) do
    persist_failure(%{
      mcp: "parqet",
      source_id: "parqet",
      resource: "token_keepalive",
      outcome: "failed",
      summary: "Parqet token keepalive crashed",
      errors: [
        %{
          phase: "worker",
          kind: "unexpected_exception",
          code: code,
          message: "Parqet token keepalive crashed",
          retryable: true
        }
      ],
      row_count: nil,
      duration_ms: max(System.monotonic_time(:millisecond) - started_ms, 0),
      occurred_at: System.system_time(:millisecond)
    })

    safe_record_keepalive_error("Parqet token keepalive crashed")
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp safe_record_keepalive_error(detail) do
    record_keepalive("error", detail)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp record_keepalive_failure(reason, started_ms) do
    error = keepalive_diagnostic(reason)

    persist_failure(%{
      mcp: "parqet",
      source_id: "parqet",
      resource: "token_keepalive",
      outcome: "failed",
      summary: "Parqet token keepalive failed",
      errors: [error],
      row_count: 0,
      duration_ms: max(System.monotonic_time(:millisecond) - started_ms, 0),
      occurred_at: System.system_time(:millisecond)
    })
  rescue
    _ -> :ok
  end

  defp persist_failure(attrs), do: Mcp.SyncFailures.record(attrs)

  defp keepalive_diagnostic(reason) do
    status = http_status(reason)

    %{
      phase: "oauth_refresh",
      kind: if(status, do: "http_error", else: "transport"),
      message:
        if(status,
          do: "Parqet token endpoint returned HTTP #{status}",
          else: "Parqet token refresh request failed"
        ),
      http_status: status,
      retryable: is_nil(status) or status == 429 or status >= 500
    }
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp http_status(reason) do
    text = if is_binary(reason), do: reason, else: ""

    case Regex.run(~r/HTTP\s+(\d{3})/, text) do
      [_, status] -> String.to_integer(status)
      _ -> nil
    end
  end

  defp refresh(refresh_token) do
    case with_token_lock(fn -> refresh_locked(refresh_token, keepalive?: false) end) do
      :aborted -> {:error, "Parqet token mutation lock could not be acquired"}
      result -> result
    end
  end

  defp refresh_locked(expected_refresh_token, opts) do
    case token_row() do
      %{"refresh_token" => ^expected_refresh_token} ->
        do_refresh_locked(expected_refresh_token, opts)

      nil ->
        {:stale, nil}

      current ->
        {:stale, current["access_token"]}
    end
  end

  defp do_refresh_locked(expected_refresh_token, opts) do
    cfg = config()

    params = %{
      "grant_type" => "refresh_token",
      "client_id" => cfg.client_id,
      "refresh_token" => expected_refresh_token
    }

    case token_request(cfg, params) do
      {:ok, tokens} ->
        case rotate_tokens(expected_refresh_token, tokens) do
          :ok ->
            record_refresh_success(Keyword.get(opts, :keepalive?, false))
            {:ok, tokens["access_token"]}

          :stale ->
            current = token_row()
            {:stale, current && current["access_token"]}
        end

      {:error, msg} ->
        case token_row() do
          %{"refresh_token" => ^expected_refresh_token} ->
            # A 4xx here usually means the refresh token was revoked/expired —
            # record it so the status surfaces that a manual re-auth is needed.
            record_keepalive("error", keepalive_status_detail(msg))
            {:error, msg}

          nil ->
            {:stale, nil}

          current ->
            {:stale, current["access_token"]}
        end
    end
  end

  defp token_request(cfg, params) do
    case post_form(cfg.token_url, params) do
      {:ok, status, body} when status in 200..299 ->
        case Jason.decode(body) do
          {:ok, %{"access_token" => _} = m} -> {:ok, m}
          _ -> {:error, "parqet token response missing access_token"}
        end

      {:ok, status, _body} ->
        {:error, "parqet token endpoint -> HTTP #{status}"}

      {:error, _reason} ->
        {:error, "parqet token endpoint failed"}
    end
  end

  # ── connection status (for parqet.status + the Console) ──────────────────────────

  def connection_status do
    row = token_row()
    health = health_row()
    cfg = config()

    %{
      connected: row != nil,
      client_configured: configured?(),
      scope: row && row["scope"],
      obtained_at: row && row["obtained_at"],
      expires_at: row && row["expires_at"],
      # "token_expired" means the connection needs manual RE-AUTHORIZATION — not
      # merely that the short-lived access token is past its expiry. The access
      # token is refreshed transparently on demand (get_valid_access_token/0) and
      # by the keep-alive worker, so a past-expiry access token with a refresh
      # token to renew it is a HEALTHY connection. Flag it only when connected,
      # the access token is expired, AND there is nothing to refresh with. (A
      # present-but-revoked refresh token surfaces via last_error once a refresh
      # is attempted.)
      token_expired:
        row != nil and not future?(row["expires_at"]) and not present?(row["refresh_token"]),
      has_write_scope: String.contains?((row && row["scope"]) || cfg.scope, "portfolio:write"),
      keepalive: %{
        last_keepalive_at: health && health["last_keepalive_at"],
        last_refresh_at: health && health["last_refresh_at"],
        last_status: health && health["last_status"],
        last_detail: health && health["last_detail"],
        consecutive_failures: (health && health["consecutive_failures"]) || 0
      }
    }
  end

  # ── persistence (parqet_tokens / parqet_oauth_state / parqet_token_health) ────────

  defp token_row, do: one_map(Repo.query!("SELECT * FROM parqet_tokens WHERE id = 1", []))
  defp health_row, do: one_map(Repo.query!("SELECT * FROM parqet_token_health WHERE id = 1", []))

  @doc "True iff a Parqet token set is stored (the integration was authorized at least once)."
  def connected?, do: token_row() != nil

  @doc "Forget the stored Parqet tokens (disconnect)."
  def clear_tokens do
    case with_token_lock(fn ->
           Repo.query!("DELETE FROM parqet_tokens WHERE id = 1", [])
           :ok
         end) do
      :aborted ->
        :error

      :ok ->
        Events.broadcast("parqet", "parqet")
        :ok

      _ ->
        :error
    end
  end

  defp take_state(state) when is_binary(state) and state != "" do
    case one_map(
           Repo.query!("SELECT code_verifier FROM parqet_oauth_state WHERE state = ?", [state])
         ) do
      nil ->
        nil

      %{"code_verifier" => v} ->
        Repo.query!("DELETE FROM parqet_oauth_state WHERE state = ?", [state])
        v
    end
  end

  defp take_state(_), do: nil

  defp save_tokens(t) do
    iso = now_iso()
    expires_at = expires_at_iso(t["expires_in"])

    Repo.query!(
      """
      INSERT INTO parqet_tokens (id, access_token, refresh_token, token_type, scope, expires_at, obtained_at, updated_at)
      VALUES (1, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(id) DO UPDATE SET
        access_token=excluded.access_token,
        refresh_token=COALESCE(excluded.refresh_token, parqet_tokens.refresh_token),
        token_type=excluded.token_type,
        scope=excluded.scope,
        expires_at=excluded.expires_at,
        updated_at=excluded.updated_at
      """,
      [
        t["access_token"],
        t["refresh_token"],
        t["token_type"] || "Bearer",
        t["scope"],
        expires_at,
        iso,
        iso
      ]
    )

    :ok
  end

  defp save_authorization_tokens(tokens) do
    case Repo.transaction(fn ->
           save_tokens(tokens)
           reset_token_health()
         end) do
      {:ok, :ok} -> :ok
      {:error, _reason} -> {:error, "Parqet tokens could not be stored"}
    end
  rescue
    _ -> {:error, "Parqet tokens could not be stored"}
  catch
    _, _ -> {:error, "Parqet tokens could not be stored"}
  end

  defp rotate_tokens(expected_refresh_token, tokens) do
    iso = now_iso()
    expires_at = expires_at_iso(tokens["expires_in"])

    result =
      Repo.query!(
        """
        UPDATE parqet_tokens
        SET access_token = ?,
            refresh_token = COALESCE(?, refresh_token),
            token_type = COALESCE(?, token_type),
            scope = COALESCE(?, scope),
            expires_at = COALESCE(?, expires_at),
            updated_at = ?
        WHERE id = 1 AND refresh_token = ?
        """,
        [
          tokens["access_token"],
          tokens["refresh_token"],
          tokens["token_type"],
          tokens["scope"],
          expires_at,
          iso,
          expected_refresh_token
        ]
      )

    if result.num_rows == 1, do: :ok, else: :stale
  end

  defp record_refresh_success(keepalive?) do
    now = now_iso()

    changes =
      %{"last_refresh_at" => now}
      |> then(fn changes ->
        if keepalive? do
          Map.merge(changes, %{
            "last_keepalive_at" => now,
            "last_status" => "ok",
            "last_detail" => nil,
            "consecutive_failures" => 0
          })
        else
          changes
        end
      end)

    upsert_health(changes)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  # A fresh authorization supersedes the prior binding's operational health.
  # Retained failure diagnostics live separately and intentionally remain.
  defp reset_token_health do
    Repo.query!("DELETE FROM parqet_token_health WHERE id = 1", [])
    :ok
  end

  defp record_keepalive(status, detail) do
    cur = health_row()
    failures = if status == "error", do: ((cur && cur["consecutive_failures"]) || 0) + 1, else: 0

    upsert_health(%{
      "last_keepalive_at" => now_iso(),
      "last_status" => status,
      "last_detail" => detail,
      "consecutive_failures" => failures
    })
  end

  defp keepalive_status_detail(reason) do
    case http_status(reason) do
      status when is_integer(status) -> "Parqet token endpoint returned HTTP #{status}"
      _ -> "Parqet token refresh request failed"
    end
  end

  # Upsert the single health row, preserving any columns not in `changes`.
  defp upsert_health(changes) do
    cur = health_row() || %{}
    iso = now_iso()

    merged = fn key, default -> Map.get(changes, key, Map.get(cur, key, default)) end

    Repo.query!(
      """
      INSERT INTO parqet_token_health
        (id, last_keepalive_at, last_refresh_at, last_status, last_detail, consecutive_failures, updated_at)
      VALUES (1, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(id) DO UPDATE SET
        last_keepalive_at=excluded.last_keepalive_at,
        last_refresh_at=excluded.last_refresh_at,
        last_status=excluded.last_status,
        last_detail=excluded.last_detail,
        consecutive_failures=excluded.consecutive_failures,
        updated_at=excluded.updated_at
      """,
      [
        merged.("last_keepalive_at", nil),
        merged.("last_refresh_at", nil),
        merged.("last_status", nil),
        merged.("last_detail", nil),
        merged.("consecutive_failures", 0),
        iso
      ]
    )

    :ok
  end

  defp with_token_lock(fun) when is_function(fun, 0) do
    :global.trans({{{__MODULE__, :token_mutation}, :parqet}, self()}, fun)
  end

  # ── injectable HTTP ─────────────────────────────────────────────────────────────

  defp post_form(url, params) do
    poster = Application.get_env(:mcp, :parqet_oauth_poster, &__MODULE__.default_post/2)
    poster.(url, params)
  end

  @doc false
  def default_post(url, params), do: Mcp.Providers.HTTP.post_form(url, params)

  # ── helpers ─────────────────────────────────────────────────────────────────────

  defp expiring_soon?(row) do
    case parse_iso(row["expires_at"]) do
      nil -> false
      ms -> System.system_time(:millisecond) > ms - @refresh_skew_ms
    end
  end

  defp future?(iso) do
    case parse_iso(iso) do
      nil -> false
      ms -> ms > System.system_time(:millisecond)
    end
  end

  defp expires_at_iso(nil), do: nil

  defp expires_at_iso(expires_in) when is_integer(expires_in) do
    DateTime.utc_now()
    |> DateTime.add(expires_in, :second)
    |> DateTime.truncate(:millisecond)
    |> DateTime.to_iso8601()
  end

  defp expires_at_iso(expires_in) when is_binary(expires_in) do
    case Integer.parse(expires_in) do
      {n, _} -> expires_at_iso(n)
      :error -> nil
    end
  end

  defp expires_at_iso(_), do: nil

  defp parse_iso(nil), do: nil

  defp parse_iso(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :millisecond)
      _ -> nil
    end
  end

  defp parse_iso(_), do: nil

  defp now_iso, do: DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()

  defp iso_ago(ms) do
    DateTime.utc_now()
    |> DateTime.add(-ms, :millisecond)
    |> DateTime.truncate(:millisecond)
    |> DateTime.to_iso8601()
  end

  defp b64url(bin), do: Base.url_encode64(bin, padding: false)

  defp present?(v), do: is_binary(v) and v != ""

  defp one_map(%{rows: rows, columns: cols}) do
    case rows do
      [row | _] -> cols |> Enum.zip(row) |> Map.new()
      [] -> nil
    end
  end
end
