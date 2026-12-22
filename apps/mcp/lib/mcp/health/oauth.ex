defmodule Mcp.Health.OAuth do
  @moduledoc """
  OAuth handshake + token exchange/refresh for the Whoop and Withings sync
  adapters. Provider specifics live here: authorize/token URLs, scopes, and the
  Withings `{status, body}` envelope + `action=requesttoken` quirk. Withings
  exchange and refresh responses must also carry the stable `userid` used for
  the provider-account binding.

  The owner-only connect gate is a signed `connect_key` minted by the (tailnet,
  owner-authed) Console Data Sources page and verified at `/oauth/<p>/start`, so a
  random internet visitor cannot initiate a flow and attach THEIR provider account.
  The token endpoint POST is injectable (`:health_oauth_poster`) for tests.
  """
  alias Mcp.Health.Providers
  alias Mcp.Health.Withings.SourceIdentity, as: WithingsSourceIdentity

  @whoop_authorize "https://api.prod.whoop.com/oauth/oauth2/auth"
  @whoop_token "https://api.prod.whoop.com/oauth/oauth2/token"
  @whoop_scopes "read:recovery read:cycles read:workout read:sleep read:profile read:body_measurement offline"
  @whoop_token_timeout_ms 60_000

  @withings_authorize "https://account.withings.com/oauth2_user/authorize2"
  @withings_token "https://wbsapi.withings.net/v2/oauth2"
  @withings_scopes "user.metrics,user.activity,user.sleepevents"

  @rfc6749_token_errors %{
    "invalid_request" => :invalid_request,
    "invalid_client" => :invalid_client,
    "invalid_grant" => :invalid_grant,
    "unauthorized_client" => :unauthorized_client,
    "unsupported_grant_type" => :unsupported_grant_type,
    "invalid_scope" => :invalid_scope,
    "server_error" => :server_error,
    "temporarily_unavailable" => :temporarily_unavailable
  }

  @connect_max_age 600
  @connect_label "mcp.health.connect.v1"

  @type whoop_token_error :: %{
          kind: :oauth_http | :oauth_transport | :oauth_response,
          message: String.t(),
          status: non_neg_integer() | nil,
          oauth_error: atom() | nil
        }

  # ── config ────────────────────────────────────────────────────────────────────

  # Flat app-keys (not a nested keyword list) so client_id/client_secret are
  # overridable via the Secrets store / Console Settings, exactly like every other
  # credential. runtime.exs seeds them from the WHOOP_*/WITHINGS_* env.
  @keys %{
    whoop: %{
      id: :whoop_client_id,
      secret: :whoop_client_secret,
      enabled: :whoop_adapter_enabled,
      lookback: :whoop_lookback_days,
      backfill: :whoop_backfill_days
    },
    withings: %{
      id: :withings_client_id,
      secret: :withings_client_secret,
      enabled: :withings_adapter_enabled,
      lookback: :withings_lookback_days,
      backfill: :withings_backfill_days
    }
  }

  def config(provider) when provider in [:whoop, :withings] do
    k = @keys[provider]

    %{
      client_id: Application.get_env(:mcp, k.id),
      client_secret: Application.get_env(:mcp, k.secret),
      enabled: Application.get_env(:mcp, k.enabled) == true,
      lookback_days: Application.get_env(:mcp, k.lookback),
      backfill_days: Application.get_env(:mcp, k.backfill)
    }
  end

  @doc "True iff the provider has client_id + client_secret set (else fail closed)."
  def configured?(provider) do
    c = config(provider)
    present?(c.client_id) and present?(c.client_secret)
  end

  def scopes(:whoop), do: @whoop_scopes
  def scopes(:withings), do: @withings_scopes

  @doc "The redirect URI the provider sends the browser back to (derived from PUBLIC_URL)."
  def redirect_uri(provider) do
    public_base() <> "/oauth/#{provider}/callback"
  end

  @doc """
  The owner-only connect URL (Console renders this as the Connect button). Mints a
  fresh short-lived connect-key and points at the public `/start` route — opening
  it kicks off the provider authorization.
  """
  def connect_url(provider) do
    public_base() <> "/oauth/#{provider}/start?k=" <> sign_connect_key(provider)
  end

  defp public_base do
    (Application.get_env(:mcp, :public_url) || "http://localhost:4000")
    |> String.trim_trailing("/")
  end

  # ── owner connect-key (Console-minted, verified at /start) ──────────────────────
  # A short-lived HMAC token (no Phoenix dep in the domain layer): the tailnet,
  # owner-authed Console mints it; `/oauth/<p>/start` verifies the signature +
  # provider binding + expiry before redirecting to the provider.

  def sign_connect_key(provider),
    do: Mcp.Providers.ConnectKey.sign(provider, @connect_label, @connect_max_age)

  def verify_connect_key(provider, token),
    do: Mcp.Providers.ConnectKey.verify(provider, @connect_label, token)

  # ── authorize URL ───────────────────────────────────────────────────────────────

  def authorize_url(provider, state) do
    c = config(provider)

    qs =
      URI.encode_query(%{
        "response_type" => "code",
        "client_id" => c.client_id,
        "redirect_uri" => redirect_uri(provider),
        "scope" => scopes(provider),
        "state" => state
      })

    authorize_endpoint(provider) <> "?" <> qs
  end

  defp authorize_endpoint(:whoop), do: @whoop_authorize
  defp authorize_endpoint(:withings), do: @withings_authorize

  # ── token exchange / refresh ────────────────────────────────────────────────────

  @doc """
  Exchange an authorization `code` for a token set.

  Exchange failures retain the existing privacy-safe string interface used by
  the provider callback.
  """
  def exchange_code(provider, code),
    do: token_request(provider, exchange_params(provider, code), :exchange)

  @doc """
  Refresh using a stored refresh token (Whoop rotates the refresh token; persist
  the result). WHOOP refresh requests use only its documented `offline` scope.
  """
  def refresh(provider, refresh_token),
    do: token_request(provider, refresh_params(provider, refresh_token), :refresh)

  defp exchange_params(:whoop, code) do
    c = config(:whoop)

    %{
      "client_id" => c.client_id,
      "client_secret" => c.client_secret,
      "code" => code,
      "grant_type" => "authorization_code",
      "redirect_uri" => redirect_uri(:whoop)
    }
  end

  defp exchange_params(:withings, code) do
    c = config(:withings)

    %{
      "action" => "requesttoken",
      "grant_type" => "authorization_code",
      "client_id" => c.client_id,
      "client_secret" => c.client_secret,
      "code" => code,
      "redirect_uri" => redirect_uri(:withings)
    }
  end

  defp refresh_params(:whoop, rt) do
    c = config(:whoop)

    %{
      "client_id" => c.client_id,
      "client_secret" => c.client_secret,
      "refresh_token" => rt,
      "grant_type" => "refresh_token",
      "scope" => "offline"
    }
  end

  defp refresh_params(:withings, rt) do
    c = config(:withings)

    %{
      "action" => "requesttoken",
      "grant_type" => "refresh_token",
      "client_id" => c.client_id,
      "client_secret" => c.client_secret,
      "refresh_token" => rt
    }
  end

  defp token_endpoint(:whoop), do: @whoop_token
  defp token_endpoint(:withings), do: @withings_token

  defp token_request(provider, params, operation) do
    case post_form(token_endpoint(provider), params) do
      {:ok, 200, body} ->
        parse_token(provider, body, operation)

      {:ok, status, _body} when status in 200..299 ->
        token_invalid_response(provider, operation, status)

      {:ok, status, body} when is_integer(status) ->
        token_http_error(provider, operation, status, body)

      {:ok, _status, _body} ->
        token_invalid_response(provider, operation, nil)

      {:error, _reason} ->
        token_transport_error(provider, operation)
    end
  end

  # Whoop returns a flat token JSON; Withings wraps it in {status, body} (status 0 = ok).
  defp parse_token(:whoop, body, operation) do
    case Jason.decode(body) do
      {:ok, %{"access_token" => at, "refresh_token" => rt, "expires_in" => ein} = m} ->
        with true <- present?(at),
             true <- present?(rt),
             {:ok, expires_in} <- positive_seconds(ein) do
          {:ok, normalize(at, rt, expires_in, m["scope"])}
        else
          _ -> whoop_response_error(operation, body)
        end

      _ ->
        whoop_response_error(operation, body)
    end
  end

  defp parse_token(:withings, body, _operation) do
    case Jason.decode(body) do
      {:ok,
       %{
         "status" => 0,
         "body" => %{"access_token" => at, "refresh_token" => rt, "expires_in" => ein} = b
       }} ->
        with true <- present?(at),
             true <- present?(rt),
             {:ok, expires_in} <- positive_seconds(ein),
             {:ok, connection_id} <- WithingsSourceIdentity.from_oauth(b) do
          {:ok,
           at
           |> normalize(rt, expires_in, b["scope"])
           |> Map.put(:connection_id, connection_id)}
        else
          _ -> {:error, "withings token response missing required fields"}
        end

      {:ok, %{"status" => s} = m} when is_integer(s) ->
        code = allowlisted_oauth_error(m["error"])
        suffix = if code, do: " error=#{code}", else: ""
        {:error, "withings token error status=#{s}#{suffix}"}

      _ ->
        {:error, "withings token response malformed"}
    end
  end

  defp token_http_error(:whoop, :refresh, status, body),
    do: {:error, whoop_token_error(:oauth_http, status, body)}

  defp token_http_error(:whoop, :exchange, status, _body),
    do: {:error, "whoop token endpoint -> HTTP #{status}"}

  defp token_http_error(:withings, _operation, status, _body),
    do: {:error, "withings token endpoint -> HTTP #{status}"}

  defp token_transport_error(:whoop, :refresh),
    do: {:error, whoop_token_error(:oauth_transport, nil, nil)}

  defp token_transport_error(:whoop, :exchange),
    do: {:error, "whoop token endpoint failed"}

  defp token_transport_error(:withings, _operation),
    do: {:error, "withings token endpoint failed"}

  defp token_invalid_response(:whoop, :refresh, status),
    do: {:error, whoop_token_error(:oauth_response, status, nil)}

  defp token_invalid_response(:whoop, :exchange, _status),
    do: {:error, "whoop token endpoint returned an invalid response"}

  defp token_invalid_response(:withings, _operation, _status),
    do: {:error, "withings token endpoint returned an invalid response"}

  defp whoop_response_error(:refresh, body),
    do: {:error, whoop_token_error(:oauth_response, 200, body)}

  defp whoop_response_error(:exchange, _body),
    do: {:error, "whoop token response missing required fields"}

  defp whoop_token_error(kind, status, body) do
    %{
      kind: kind,
      message: whoop_error_message(kind, status),
      status: status,
      oauth_error: oauth_error_from_body(body)
    }
  end

  defp whoop_error_message(:oauth_http, status),
    do: "Whoop OAuth token endpoint returned HTTP #{status}"

  defp whoop_error_message(:oauth_transport, _status),
    do: "Whoop OAuth token endpoint request failed"

  defp whoop_error_message(:oauth_response, _status),
    do: "Whoop OAuth token endpoint returned an invalid token response"

  defp oauth_error_from_body(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"error" => error}} -> allowlisted_oauth_error(error)
      _ -> nil
    end
  end

  defp oauth_error_from_body(_body), do: nil

  defp allowlisted_oauth_error(error) when is_binary(error),
    do: Map.get(@rfc6749_token_errors, error)

  defp allowlisted_oauth_error(_error), do: nil

  defp normalize(at, rt, expires_in, scope) do
    secs = if is_integer(expires_in), do: expires_in, else: to_int(expires_in, 3600)

    %{
      access_token: at,
      refresh_token: rt,
      expires_at: Providers.now_ms() + secs * 1000,
      scope: scope
    }
  end

  defp positive_seconds(value) when is_integer(value) and value > 0, do: {:ok, value}

  defp positive_seconds(value) when is_binary(value) do
    case Integer.parse(value) do
      {seconds, ""} when seconds > 0 -> {:ok, seconds}
      _ -> :error
    end
  end

  defp positive_seconds(_value), do: :error

  # ── injectable HTTP ─────────────────────────────────────────────────────────────

  defp post_form(url, params) do
    poster = Application.get_env(:mcp, :health_oauth_poster, &__MODULE__.default_post/2)
    poster.(url, params)
  end

  @doc false
  def default_post(@whoop_token, params),
    do: Mcp.Providers.HTTP.post_form(@whoop_token, params, timeout_ms: @whoop_token_timeout_ms)

  def default_post(url, params), do: Mcp.Providers.HTTP.post_form(url, params)

  defp present?(v), do: is_binary(v) and v != ""

  defp to_int(v, default) when is_binary(v) do
    case Integer.parse(v) do
      {n, _} -> n
      :error -> default
    end
  end

  defp to_int(_, default), do: default
end
