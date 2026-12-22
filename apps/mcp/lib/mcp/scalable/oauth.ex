defmodule Mcp.Scalable.OAuth do
  @moduledoc """
  Owner-bound OAuth client for Scalable Capital's hosted MCP server.

  Scalable uses Authorization Code + PKCE and Dynamic Client Registration.
  Hosted HTTPS callbacks are provider-allowlisted, so this integration registers
  as a native client with one fixed IPv4 loopback redirect. The browser handoff
  returns the one-time callback URL to the deployment without exposing it to an
  MCP client. Access tokens, refresh tokens, and PKCE verifiers are encrypted at
  rest. A fresh authorization never replaces an existing account binding;
  disconnect first to rebind.

  The authorization server and resource URLs are fixed first-party endpoints.
  Outbound POSTs use the telemetry-private branch of the `Mcp.Finch` transport
  boundary and are injectable through `:scalable_oauth_requester` for hermetic
  tests.
  """

  import Ecto.Query

  alias Mcp.DataSources.Events
  alias Mcp.Repos.Scalable, as: Repo
  alias Mcp.Scalable.{OAuthRegistration, OAuthState, OAuthToken}

  @authorize_url "https://mcp.scalable.capital/authorize"
  @token_url "https://mcp.scalable.capital/token"
  @registration_url "https://mcp.scalable.capital/register"
  @resource "https://mcp.scalable.capital/mcp"
  @issuer "https://mcp.scalable.capital/"
  @scope "openid profile offline_access"
  @loopback_host "127.0.0.1"
  @loopback_port 49_179
  @loopback_path "/oauth/scalable/callback"
  @loopback_redirect_uri "http://#{@loopback_host}:#{@loopback_port}#{@loopback_path}"
  @callback_url_max_bytes 8 * 1024
  @connect_label "mcp.scalable.connect.v1"
  @connect_max_age_s 600
  @state_ttl_s 15 * 60
  @refresh_skew_s 60
  @request_timeout_ms 15_000
  @max_response_bytes 256 * 1024

  @doc "The fixed hosted MCP resource protected by this OAuth grant."
  def resource, do: @resource

  @doc "Scalable needs no operator credential: it registers a public client on demand."
  def configured?, do: true

  @doc "The fixed native-client callback Scalable redirects the owner's browser to."
  def redirect_uri, do: @loopback_redirect_uri

  @doc "A short-lived, owner-only URL that starts the Scalable browser handshake."
  def connect_url, do: public_base() <> "/oauth/scalable/start?k=" <> sign_connect_key()

  def sign_connect_key,
    do: Mcp.Providers.ConnectKey.sign("scalable", @connect_label, @connect_max_age_s)

  def verify_connect_key(token),
    do: Mcp.Providers.ConnectKey.verify("scalable", @connect_label, token)

  @doc "Register the deployment if needed, persist a one-use PKCE state, and return the authorize URL."
  def build_authorize_url do
    case with_oauth_lock(&build_authorize_url_locked/0) do
      :aborted -> {:error, "Scalable OAuth mutation lock could not be acquired"}
      result -> result
    end
  rescue
    _ -> {:error, "Scalable authorization could not be started"}
  end

  @doc "Exchange a callback code exactly once without replacing an existing account binding."
  def exchange_code(code, state)
      when is_binary(code) and code != "" and is_binary(state) and state != "" do
    case with_oauth_lock(fn -> exchange_code_locked(code, state) end) do
      :aborted -> {:error, "Scalable OAuth mutation lock could not be acquired"}
      :ok -> broadcast_change(:ok)
      result -> result
    end
  end

  def exchange_code(_code, _state), do: {:error, "Missing authorization code or state"}

  @doc "Complete the native loopback handoff from one owner-pasted callback URL."
  def complete_callback_url(callback_url)
      when is_binary(callback_url) and byte_size(callback_url) <= @callback_url_max_bytes do
    with {:ok, params} <- parse_callback_url(callback_url),
         :ok <- validate_callback_issuer(params) do
      complete_callback_params(params)
    end
  rescue
    _ -> {:error, :invalid_callback}
  catch
    _, _ -> {:error, :invalid_callback}
  end

  def complete_callback_url(_callback_url), do: {:error, :invalid_callback}

  @doc "Consume a terminal provider callback state without exchanging an authorization code."
  def consume_callback_state(state) when is_binary(state) and state != "" do
    case with_oauth_lock(fn -> take_state(state) end) do
      :aborted -> {:error, "Scalable OAuth mutation lock could not be acquired"}
      {:ok, _verifier} -> :ok
      {:error, _message} = error -> error
    end
  rescue
    _ -> {:error, "Scalable OAuth state could not be consumed"}
  end

  def consume_callback_state(_state), do: {:error, "Unknown or expired OAuth state"}

  @doc "Return a usable bearer token, refreshing it shortly before expiry."
  def valid_access_token do
    case Repo.get(OAuthToken, 1) do
      nil ->
        {:error, "Scalable is not connected"}

      %OAuthToken{} = token ->
        if expiring_soon?(token) do
          refresh(token)
        else
          {:ok, token.access_token}
        end
    end
  rescue
    _ -> {:error, "Scalable connection state could not be read"}
  end

  @doc "True when an OAuth token set is stored."
  def connected?, do: Repo.get(OAuthToken, 1) != nil

  @doc "Privacy-safe connection state for the Console and scalable.status."
  def connection_status do
    token = Repo.get(OAuthToken, 1)
    registration = Repo.get(OAuthRegistration, 1)

    %{
      configured: true,
      registered: registration != nil,
      connected: token != nil,
      scope: token && token.scope,
      obtained_at: token && token.obtained_at,
      expires_at: token && token.expires_at,
      token_expired: token_expired?(token),
      last_error: token && token.last_error,
      last_error_at: token && token.last_error_at
    }
  rescue
    _ ->
      %{
        configured: true,
        registered: false,
        connected: false,
        scope: nil,
        obtained_at: nil,
        expires_at: nil,
        token_expired: false,
        last_error: "Scalable connection state could not be read",
        last_error_at: nil
      }
  end

  @doc "Forget the account binding and every outstanding callback state."
  def disconnect do
    case with_oauth_lock(fn ->
           Repo.transaction(fn ->
             Repo.delete_all(OAuthToken)
             Repo.delete_all(OAuthState)
           end)
         end) do
      :aborted -> :error
      {:ok, _} -> broadcast_change(:ok)
      _ -> :error
    end
  rescue
    _ -> :error
  end

  defp exchange_code_locked(code, state) do
    cond do
      Repo.get(OAuthToken, 1) != nil ->
        {:error, "already connected; disconnect in Console first"}

      true ->
        with {:ok, verifier} <- take_state(state),
             %OAuthRegistration{} = registration <- Repo.get(OAuthRegistration, 1),
             {:ok, tokens} <-
               token_request(%{
                 "grant_type" => "authorization_code",
                 "client_id" => registration.client_id,
                 "redirect_uri" => redirect_uri(),
                 "resource" => @resource,
                 "code" => code,
                 "code_verifier" => verifier
               }),
             :ok <- save_authorization_tokens(tokens) do
          :ok
        else
          nil -> {:error, "Scalable OAuth client registration is missing"}
          {:error, _} = error -> error
        end
    end
  end

  defp refresh(%OAuthToken{refresh_token: refresh_token}) when refresh_token in [nil, ""],
    do: {:error, "Scalable authorization has expired; reconnect in Console"}

  defp refresh(%OAuthToken{obtained_at: expected_obtained_at}) do
    case with_oauth_lock(fn -> refresh_locked(expected_obtained_at) end) do
      :aborted -> {:error, "Scalable OAuth mutation lock could not be acquired"}
      result -> result
    end
  end

  defp refresh_locked(expected_obtained_at) do
    case Repo.get(OAuthToken, 1) do
      nil ->
        {:error, "Scalable is not connected"}

      %OAuthToken{obtained_at: current} when current != expected_obtained_at ->
        {:error, "Scalable connection changed; retry the request"}

      %OAuthToken{} = token ->
        if expiring_soon?(token) do
          refresh_expiring_token(token, token.refresh_token)
        else
          {:ok, token.access_token}
        end
    end
  end

  defp refresh_expiring_token(token, refresh_token) do
    case Repo.get(OAuthRegistration, 1) do
      %OAuthRegistration{} = registration ->
        case token_request(%{
               "grant_type" => "refresh_token",
               "client_id" => registration.client_id,
               "resource" => @resource,
               "refresh_token" => refresh_token
             }) do
          {:ok, tokens} -> rotate_tokens(token, tokens)
          {:error, message} = error -> record_refresh_error(token, message, error)
        end

      nil ->
        {:error, "Scalable OAuth client registration is missing"}
    end
  end

  defp build_authorize_url_locked do
    if Repo.get(OAuthToken, 1) do
      {:error, "already connected; disconnect in Console first"}
    else
      with {:ok, registration} <- ensure_registration_locked(),
           {:ok, %{state: state, challenge: challenge}} <- create_state() do
        query =
          URI.encode_query(%{
            "client_id" => registration.client_id,
            "redirect_uri" => redirect_uri(),
            "response_type" => "code",
            "scope" => @scope,
            "resource" => @resource,
            "prompt" => "consent",
            "code_challenge" => challenge,
            "code_challenge_method" => "S256",
            "state" => state
          })

        {:ok, @authorize_url <> "?" <> query}
      end
    end
  end

  defp ensure_registration_locked do
    expected_redirect_uri = redirect_uri()

    case Repo.get(OAuthRegistration, 1) do
      %OAuthRegistration{redirect_uri: ^expected_redirect_uri} = registration ->
        {:ok, registration}

      current ->
        register_client(current)
    end
  end

  defp register_client(current) do
    body = %{
      "application_type" => "native",
      "client_name" => "mcp_umbrella Scalable integration",
      "redirect_uris" => [redirect_uri()],
      "grant_types" => ["authorization_code", "refresh_token"],
      "response_types" => ["code"],
      "scope" => @scope,
      "token_endpoint_auth_method" => "none"
    }

    with {:ok, response} <- json_request(@registration_url, body, "registration"),
         client_id when is_binary(client_id) and client_id != "" <- response["client_id"],
         :ok <- validate_registration_response(response),
         {:ok, registration} <- persist_registration(current, response, client_id) do
      {:ok, registration}
    else
      nil -> {:error, "Scalable registration response is missing client_id"}
      "" -> {:error, "Scalable registration response is missing client_id"}
      {:error, _} = error -> error
      _ -> {:error, "Scalable client registration could not be stored"}
    end
  end

  defp persist_registration(current, response, client_id) do
    now = now_s()

    attrs = %{
      id: 1,
      client_id: client_id,
      redirect_uri: redirect_uri(),
      client_id_issued_at: integer_or_nil(response["client_id_issued_at"]),
      registered_at: now,
      updated_at: next_revision(current, now)
    }

    changeset = OAuthRegistration.changeset(current || %OAuthRegistration{}, attrs)
    if current, do: Repo.update(changeset), else: Repo.insert(changeset)
  end

  defp create_state do
    verifier = random_urlsafe(64)
    state = random_urlsafe(32)
    now = now_s()

    attrs = %{
      state: state,
      code_verifier: verifier,
      created_at: now,
      expires_at: now + @state_ttl_s
    }

    Repo.delete_all(from(s in OAuthState, where: s.expires_at <= ^now))

    case %OAuthState{} |> OAuthState.changeset(attrs) |> Repo.insert() do
      {:ok, _} ->
        challenge = :crypto.hash(:sha256, verifier) |> Base.url_encode64(padding: false)
        {:ok, %{state: state, challenge: challenge}}

      {:error, _} ->
        {:error, "Scalable OAuth state could not be stored"}
    end
  rescue
    _ -> {:error, "Scalable OAuth state could not be stored"}
  end

  defp take_state(state) do
    now = now_s()

    case Repo.transaction(fn ->
           case Repo.get(OAuthState, state) do
             nil -> nil
             record -> Repo.delete!(record)
           end
         end) do
      {:ok, %OAuthState{code_verifier: verifier, expires_at: expires_at}}
      when expires_at > now ->
        {:ok, verifier}

      {:ok, _} ->
        {:error, "Unknown or expired OAuth state"}

      {:error, _} ->
        {:error, "Scalable OAuth state could not be consumed"}
    end
  end

  defp save_authorization_tokens(tokens) do
    now = now_s()

    case Repo.transaction(fn ->
           registration = Repo.get!(OAuthRegistration, 1)
           obtained_at = next_revision(registration, now)

           registration
           |> OAuthRegistration.changeset(%{updated_at: obtained_at})
           |> Repo.update!()

           attrs = tokens |> token_attrs(nil, now) |> Map.put(:obtained_at, obtained_at)
           %OAuthToken{} |> OAuthToken.changeset(attrs) |> Repo.insert!()
         end) do
      {:ok, _token} -> :ok
      {:error, _} -> {:error, "Scalable tokens could not be stored"}
    end
  rescue
    _ -> {:error, "Scalable tokens could not be stored"}
  end

  defp rotate_tokens(token, tokens) do
    attrs = token_attrs(tokens, token, now_s())

    case token |> OAuthToken.changeset(attrs) |> Repo.update() do
      {:ok, updated} -> {:ok, updated.access_token}
      {:error, _} -> {:error, "Scalable refreshed tokens could not be stored"}
    end
  rescue
    _ -> {:error, "Scalable refreshed tokens could not be stored"}
  end

  defp token_attrs(tokens, current, now) do
    %{
      id: 1,
      access_token: tokens["access_token"],
      refresh_token: tokens["refresh_token"] || (current && current.refresh_token),
      token_type: tokens["token_type"] || (current && current.token_type) || "Bearer",
      scope: tokens["scope"] || (current && current.scope) || @scope,
      expires_at: expires_at(tokens["expires_in"], now),
      obtained_at: if(current, do: current.obtained_at, else: now),
      updated_at: now,
      last_error: nil,
      last_error_at: nil
    }
  end

  defp record_refresh_error(token, message, return_value) do
    token
    |> OAuthToken.changeset(%{last_error: message, last_error_at: now_s(), updated_at: now_s()})
    |> Repo.update()

    return_value
  rescue
    _ -> return_value
  end

  defp token_request(params) do
    with {:ok, response} <- form_request(@token_url, params, "token"),
         :ok <- validate_access_token(response),
         {:ok, expires_in} <- validate_expires_in(response) do
      {:ok, Map.put(response, "expires_in", expires_in)}
    end
  end

  defp validate_access_token(%{"access_token" => token})
       when is_binary(token) and token != "",
       do: :ok

  defp validate_access_token(_),
    do: {:error, "Scalable token response is missing access_token"}

  defp validate_expires_in(response) do
    case integer_or_nil(response["expires_in"]) do
      seconds when is_integer(seconds) and seconds > 0 -> {:ok, seconds}
      _ -> {:error, "Scalable token response has invalid expires_in"}
    end
  end

  defp json_request(url, params, endpoint) do
    request(:json, url, params)
    |> decode_response(endpoint)
  end

  defp form_request(url, params, endpoint) do
    request(:form, url, params)
    |> decode_response(endpoint)
  end

  defp decode_response({:ok, status, body}, _endpoint) when status in 200..299 do
    case Jason.decode(body) do
      {:ok, %{} = decoded} -> {:ok, decoded}
      _ -> {:error, "Scalable OAuth response was not valid JSON"}
    end
  end

  defp decode_response({:ok, status, body}, "registration") do
    case safe_registration_error(body) do
      nil ->
        {:error, "Scalable registration endpoint returned HTTP #{status}"}

      code ->
        {:error, "Scalable registration endpoint returned HTTP #{status} (#{code})"}
    end
  end

  defp decode_response({:ok, status, _body}, endpoint),
    do: {:error, "Scalable #{endpoint} endpoint returned HTTP #{status}"}

  defp decode_response({:error, _reason}, endpoint),
    do: {:error, "Scalable #{endpoint} endpoint request failed"}

  defp request(kind, url, params) do
    requester =
      Application.get_env(:mcp, :scalable_oauth_requester, &__MODULE__.default_request/3)

    requester.(kind, url, params)
  rescue
    _ -> {:error, :request_failed}
  catch
    _, _ -> {:error, :request_failed}
  end

  @doc false
  def default_request(kind, url, params) when kind in [:json, :form] do
    {content_type, body} =
      case kind do
        :json -> {"application/json", Jason.encode!(params)}
        :form -> {"application/x-www-form-urlencoded", URI.encode_query(params)}
      end

    headers = [{"accept", "application/json"}, {"content-type", content_type}]

    case Mcp.Scalable.HTTP.request(:post, url, headers, body,
           timeout: @request_timeout_ms,
           max_response_bytes: @max_response_bytes
         ) do
      {:ok, status, _headers, response_body} ->
        {:ok, status, response_body}

      {:error, error} ->
        {:error, error}
    end
  end

  defp expiring_soon?(%OAuthToken{expires_at: nil}), do: false

  defp expiring_soon?(%OAuthToken{expires_at: expires_at}),
    do: expires_at <= now_s() + @refresh_skew_s

  defp token_expired?(nil), do: false

  defp token_expired?(%OAuthToken{expires_at: expires_at, refresh_token: refresh_token}) do
    is_integer(expires_at) and expires_at <= now_s() and refresh_token in [nil, ""]
  end

  defp expires_at(seconds, now) when is_integer(seconds) and seconds > 0, do: now + seconds
  defp expires_at(_value, _now), do: nil

  defp integer_or_nil(value) when is_integer(value), do: value

  defp integer_or_nil(value) when is_binary(value) do
    case Integer.parse(value) do
      {number, ""} -> number
      _ -> nil
    end
  end

  defp integer_or_nil(_), do: nil

  defp validate_registration_response(response) do
    case Map.fetch(response, "redirect_uris") do
      {:ok, [uri]} when uri == @loopback_redirect_uri ->
        validate_registration_auth_method(response)

      :error ->
        validate_registration_auth_method(response)

      _ ->
        {:error, "Scalable registration response changed the redirect URI"}
    end
  end

  defp validate_registration_auth_method(response) do
    case Map.fetch(response, "token_endpoint_auth_method") do
      {:ok, "none"} ->
        :ok

      :error ->
        :ok

      _ ->
        {:error, "Scalable registration response changed the token authentication method"}
    end
  end

  defp safe_registration_error(body) when is_binary(body) do
    with {:ok, %{"error" => code}} <- Jason.decode(body),
         true <- code in ["invalid_redirect_uri", "invalid_client_metadata"] do
      code
    else
      _ -> nil
    end
  end

  defp safe_registration_error(_body), do: nil

  defp parse_callback_url(callback_url) do
    expected = URI.parse(@loopback_redirect_uri)
    uri = callback_url |> String.trim() |> URI.parse()

    if uri.scheme == expected.scheme and uri.host == expected.host and
         uri.port == expected.port and uri.path == expected.path and uri.userinfo == nil and
         uri.fragment == nil and is_binary(uri.query) do
      decode_unique_query(uri.query)
    else
      {:error, :invalid_callback}
    end
  end

  defp decode_unique_query(query) do
    pairs = query |> URI.query_decoder() |> Enum.to_list()
    params = Map.new(pairs)

    if length(pairs) == map_size(params),
      do: {:ok, params},
      else: {:error, :invalid_callback}
  end

  defp validate_callback_issuer(%{"iss" => @issuer}), do: :ok
  defp validate_callback_issuer(%{"iss" => _issuer}), do: {:error, :invalid_callback}
  defp validate_callback_issuer(_params), do: :ok

  defp complete_callback_params(%{"code" => code, "state" => state} = params)
       when is_binary(code) and code != "" and is_binary(state) and state != "" do
    if Map.has_key?(params, "error") do
      {:error, :invalid_callback}
    else
      case exchange_code(code, state) do
        :ok -> :ok
        {:error, "Unknown or expired OAuth state"} -> {:error, :invalid_callback}
        {:error, message} -> {:error, {:exchange_failed, message}}
      end
    end
  end

  defp complete_callback_params(%{"error" => error, "state" => state} = params)
       when is_binary(error) and error != "" and is_binary(state) and state != "" do
    if Map.has_key?(params, "code") do
      {:error, :invalid_callback}
    else
      case consume_callback_state(state) do
        :ok -> {:error, :authorization_denied}
        _ -> {:error, :invalid_callback}
      end
    end
  end

  defp complete_callback_params(_params), do: {:error, :invalid_callback}

  # The public-client registration survives disconnects, so its revision is a
  # durable high-water mark for account bindings. Refreshes preserve the token's
  # obtained_at value; a new authorization always advances it, even when an owner
  # disconnects and reconnects within the same wall-clock second.
  defp next_revision(nil, now), do: now

  defp next_revision(%{updated_at: updated_at}, now) when is_integer(updated_at),
    do: max(now, updated_at + 1)

  defp random_urlsafe(bytes),
    do: bytes |> :crypto.strong_rand_bytes() |> Base.url_encode64(padding: false)

  defp with_oauth_lock(fun),
    do: :global.trans({{__MODULE__, :oauth_mutation}, self()}, fun)

  defp broadcast_change(value) do
    Events.broadcast("scalable", "scalable")
    value
  end

  defp public_base do
    (Application.get_env(:mcp, :public_url) || "http://localhost:4000")
    |> String.trim_trailing("/")
  end

  defp now_s, do: System.system_time(:second)
end
