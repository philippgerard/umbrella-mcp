defmodule Mcp.Scalable.OAuthTest do
  use ExUnit.Case, async: false

  alias Mcp.Repos.Scalable, as: Repo
  alias Mcp.Scalable.OAuth
  alias Mcp.Scalable.{OAuthRegistration, OAuthState, OAuthToken}

  @authorize_url "https://mcp.scalable.capital/authorize"
  @registration_url "https://mcp.scalable.capital/register"
  @token_url "https://mcp.scalable.capital/token"
  @resource "https://mcp.scalable.capital/mcp"
  @issuer "https://mcp.scalable.capital/"
  @redirect_uri "http://127.0.0.1:49179/oauth/scalable/callback"
  @public_url "https://mcp.example.test"

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    previous_public_url = Application.get_env(:mcp, :public_url)
    previous_requester = Application.get_env(:mcp, :scalable_oauth_requester)
    Application.put_env(:mcp, :public_url, @public_url)

    on_exit(fn ->
      restore_env(:public_url, previous_public_url)
      restore_env(:scalable_oauth_requester, previous_requester)
      Ecto.Adapters.SQL.Sandbox.stop_owner(owner)
    end)

    :ok
  end

  test "dynamic registration and authorization stay on the fixed hosted endpoints" do
    test_pid = self()

    stub_oauth(fn
      :json, @registration_url, params ->
        send(test_pid, {:registration, params})

        json_response(201, %{
          "client_id" => "public-client-1",
          "client_id_issued_at" => 1_775_000_000,
          "client_secret_expires_at" => 0,
          "redirect_uris" => [@redirect_uri],
          "token_endpoint_auth_method" => "none"
        })
    end)

    assert {:ok, authorize_url} = OAuth.build_authorize_url()
    uri = URI.parse(authorize_url)
    query = URI.decode_query(uri.query)

    assert URI.to_string(%{uri | query: nil}) == @authorize_url

    assert_received {:registration,
                     %{
                       "application_type" => "native",
                       "client_name" => "mcp_umbrella Scalable integration",
                       "redirect_uris" => [@redirect_uri],
                       "grant_types" => ["authorization_code", "refresh_token"],
                       "response_types" => ["code"],
                       "scope" => "openid profile offline_access",
                       "token_endpoint_auth_method" => "none"
                     }}

    assert query["client_id"] == "public-client-1"
    assert query["redirect_uri"] == @redirect_uri
    assert query["response_type"] == "code"
    assert query["scope"] == "openid profile offline_access"
    assert query["resource"] == @resource
    assert query["prompt"] == "consent"
    assert query["code_challenge_method"] == "S256"
    assert byte_size(query["state"]) >= 40
    assert byte_size(query["code_challenge"]) == 43
    assert OAuth.resource() == @resource
    assert OAuth.redirect_uri() == @redirect_uri

    assert %OAuthRegistration{
             client_id: "public-client-1",
             redirect_uri: @redirect_uri
           } = Repo.get(OAuthRegistration, 1)

    state = Repo.get!(OAuthState, query["state"])

    expected_challenge =
      state.code_verifier
      |> then(&:crypto.hash(:sha256, &1))
      |> Base.url_encode64(padding: false)

    assert query["code_challenge"] == expected_challenge

    assert %{rows: [[encrypted_verifier]]} =
             Repo.query!(
               "SELECT code_verifier FROM scalable_oauth_states WHERE state = ?",
               [query["state"]]
             )

    assert is_binary(encrypted_verifier)
    refute encrypted_verifier == state.code_verifier
    assert :binary.match(encrypted_verifier, state.code_verifier) == :nomatch
  end

  test "a pasted loopback callback sends PKCE and the exact redirect, encrypts tokens, and consumes state" do
    test_pid = self()

    stub_oauth(fn
      :json, @registration_url, _params ->
        json_response(201, %{"client_id" => "public-client-2"})

      :form, @token_url, params ->
        send(test_pid, {:token_exchange, params})

        json_response(200, %{
          "access_token" => "private-access-token",
          "refresh_token" => "private-refresh-token",
          "token_type" => "Bearer",
          "scope" => "openid profile offline_access",
          "expires_in" => 3_600
        })
    end)

    {state, verifier} = build_state_and_verifier()

    assert :ok =
             OAuth.complete_callback_url(
               callback_url(%{
                 "code" => "private-authorization-code",
                 "state" => state,
                 "iss" => @issuer
               })
             )

    assert_received {:token_exchange,
                     %{
                       "grant_type" => "authorization_code",
                       "client_id" => "public-client-2",
                       "redirect_uri" => @redirect_uri,
                       "resource" => @resource,
                       "code" => "private-authorization-code",
                       "code_verifier" => ^verifier
                     }}

    assert Repo.get(OAuthState, state) == nil

    assert %OAuthToken{
             access_token: "private-access-token",
             refresh_token: "private-refresh-token",
             token_type: "Bearer",
             scope: "openid profile offline_access"
           } = Repo.get(OAuthToken, 1)

    assert %{rows: [[encrypted_access, encrypted_refresh]]} =
             Repo.query!(
               "SELECT access_token, refresh_token FROM scalable_oauth_tokens WHERE id = 1"
             )

    for {encrypted, plaintext} <- [
          {encrypted_access, "private-access-token"},
          {encrypted_refresh, "private-refresh-token"}
        ] do
      assert is_binary(encrypted)
      refute encrypted == plaintext
      assert :binary.match(encrypted, plaintext) == :nomatch
    end
  end

  test "registration errors disclose only allowlisted codes" do
    private_description =
      "owner@example.test callback=#{@redirect_uri} token=PRIVATE-REGISTRATION-TOKEN"

    for code <- ["invalid_redirect_uri", "invalid_client_metadata"] do
      stub_oauth(fn :json, @registration_url, _params ->
        json_response(400, %{
          "error" => code,
          "error_description" => private_description
        })
      end)

      result = OAuth.build_authorize_url()

      assert result ==
               {:error, "Scalable registration endpoint returned HTTP 400 (#{code})"}

      refute inspect(result) =~ private_description
      refute inspect(result) =~ "PRIVATE-REGISTRATION-TOKEN"
      refute Repo.get(OAuthRegistration, 1)
      assert Repo.aggregate(OAuthState, :count) == 0
    end

    stub_oauth(fn :json, @registration_url, _params ->
      json_response(400, %{
        "error" => "provider_private_error",
        "error_description" => private_description
      })
    end)

    result = OAuth.build_authorize_url()
    assert result == {:error, "Scalable registration endpoint returned HTTP 400"}
    refute inspect(result) =~ "provider_private_error"
    refute inspect(result) =~ private_description
  end

  test "registration rejects provider-substituted redirect and token authentication metadata" do
    mismatches = [
      {%{
         "client_id" => "redirect-mismatch-client",
         "redirect_uris" => ["http://127.0.0.1:49180/oauth/scalable/callback"],
         "token_endpoint_auth_method" => "none"
       }, "Scalable registration response changed the redirect URI"},
      {%{
         "client_id" => "auth-method-mismatch-client",
         "redirect_uris" => [@redirect_uri],
         "token_endpoint_auth_method" => "client_secret_basic"
       }, "Scalable registration response changed the token authentication method"}
    ]

    for {response, message} <- mismatches do
      stub_oauth(fn :json, @registration_url, _params -> json_response(201, response) end)

      assert OAuth.build_authorize_url() == {:error, message}
      refute Repo.get(OAuthRegistration, 1)
      assert Repo.aggregate(OAuthState, :count) == 0
    end
  end

  test "a pasted provider denial consumes state once without disclosing provider details" do
    test_pid = self()

    stub_oauth(fn
      :json, @registration_url, _params ->
        json_response(201, %{"client_id" => "denial-client"})

      :form, @token_url, _params ->
        send(test_pid, :token_endpoint_called)
        flunk("a provider denial must not reach the token endpoint")
    end)

    {state, _verifier} = build_state_and_verifier()

    denied_url =
      callback_url(%{
        "error" => "access_denied",
        "error_description" => "owner@example.test token=PRIVATE-DENIAL-TOKEN",
        "state" => state,
        "iss" => @issuer
      })

    assert OAuth.complete_callback_url(denied_url) == {:error, :authorization_denied}
    refute Repo.get(OAuthState, state)
    refute_receive :token_endpoint_called

    assert OAuth.complete_callback_url(denied_url) == {:error, :invalid_callback}
    refute inspect(OAuth.complete_callback_url(denied_url)) =~ "owner@example.test"
    refute inspect(OAuth.complete_callback_url(denied_url)) =~ "PRIVATE-DENIAL-TOKEN"
    refute_receive :token_endpoint_called
  end

  test "invalid pasted callback URLs fail closed without consuming state" do
    test_pid = self()

    stub_oauth(fn
      :json, @registration_url, _params ->
        json_response(201, %{"client_id" => "invalid-callback-client"})

      :form, @token_url, _params ->
        send(test_pid, :token_endpoint_called)

        json_response(200, %{
          "access_token" => "must-not-be-stored",
          "expires_in" => 3_600
        })
    end)

    {state, _verifier} = build_state_and_verifier()
    valid_query = URI.encode_query(%{"code" => "authorization-code", "state" => state})

    invalid_urls = [
      "https://foreign.example.test/oauth/scalable/callback?#{valid_query}",
      "http://localhost:49179/oauth/scalable/callback?#{valid_query}",
      "http://127.0.0.1:49180/oauth/scalable/callback?#{valid_query}",
      "http://127.0.0.1:49179/foreign/callback?#{valid_query}",
      "http://owner@127.0.0.1:49179/oauth/scalable/callback?#{valid_query}",
      @redirect_uri <> "?#{valid_query}#private-fragment",
      @redirect_uri <>
        "?code=authorization-code&state=#{state}&state=#{state}",
      callback_url(%{
        "code" => "authorization-code",
        "state" => state,
        "iss" => "https://foreign.example.test/"
      }),
      callback_url(%{
        "code" => "authorization-code",
        "error" => "access_denied",
        "state" => state
      }),
      callback_url(%{"state" => state}),
      @redirect_uri <>
        "?code=authorization-code&state=#{state}&padding=#{String.duplicate("x", 8 * 1024)}"
    ]

    for invalid_url <- invalid_urls do
      assert OAuth.complete_callback_url(invalid_url) == {:error, :invalid_callback}
      assert Repo.get(OAuthState, state)
    end

    refute_receive :token_endpoint_called
    refute Repo.get(OAuthToken, 1)
  end

  test "token responses without a positive lifetime fail closed" do
    stub_oauth(fn
      :json, @registration_url, _params ->
        json_response(201, %{"client_id" => "public-client-invalid-lifetime"})

      :form, @token_url, %{"code" => "missing-lifetime"} ->
        json_response(200, %{
          "access_token" => "access-without-lifetime",
          "refresh_token" => "refresh-without-lifetime"
        })

      :form, @token_url, %{"code" => "negative-lifetime"} ->
        json_response(200, %{
          "access_token" => "access-negative-lifetime",
          "refresh_token" => "refresh-negative-lifetime",
          "expires_in" => -1
        })
    end)

    {missing_state, _verifier} = build_state_and_verifier()

    assert OAuth.exchange_code("missing-lifetime", missing_state) ==
             {:error, "Scalable token response has invalid expires_in"}

    refute Repo.get(OAuthToken, 1)
    refute Repo.get(OAuthState, missing_state)

    {negative_state, _verifier} = build_state_and_verifier()

    assert OAuth.exchange_code("negative-lifetime", negative_state) ==
             {:error, "Scalable token response has invalid expires_in"}

    refute Repo.get(OAuthToken, 1)
    refute Repo.get(OAuthState, negative_state)
  end

  test "a failed exchange still consumes its callback state and never exposes the response body" do
    test_pid = self()
    private_body = "owner@example.test code=PRIVATE-CODE token=PRIVATE-TOKEN"

    stub_oauth(fn
      :json, @registration_url, _params ->
        json_response(201, %{"client_id" => "public-client-3"})

      :form, @token_url, _params ->
        send(test_pid, :token_endpoint_called)
        {:ok, 400, private_body}
    end)

    {state, _verifier} = build_state_and_verifier()

    assert OAuth.exchange_code("PRIVATE-CODE", state) ==
             {:error, "Scalable token endpoint returned HTTP 400"}

    refute inspect(OAuth.exchange_code("PRIVATE-CODE", state)) =~ private_body
    refute inspect(OAuth.exchange_code("PRIVATE-CODE", state)) =~ "PRIVATE-TOKEN"
    assert Repo.get(OAuthState, state) == nil
    assert_received :token_endpoint_called
    refute_receive :token_endpoint_called
  end

  test "a requester exception is sanitized after consuming callback state" do
    stub_oauth(fn
      :json, @registration_url, _params ->
        json_response(201, %{"client_id" => "public-client-requester-exception"})
    end)

    {state, _verifier} = build_state_and_verifier()

    stub_oauth(fn :form, @token_url, _params ->
      raise "PRIVATE transport failure with token=PRIVATE-TOKEN"
    end)

    assert OAuth.exchange_code("PRIVATE-CODE", state) ==
             {:error, "Scalable token endpoint request failed"}

    assert Repo.get(OAuthState, state) == nil
    refute inspect(OAuth.exchange_code("PRIVATE-CODE", state)) =~ "PRIVATE"
  end

  test "an expiring grant rotates both tokens and records only sanitized refresh failures" do
    test_pid = self()

    stub_oauth(fn
      :json, @registration_url, _params ->
        json_response(201, %{"client_id" => "public-client-4"})

      :form, @token_url, %{"grant_type" => "authorization_code"} ->
        json_response(200, %{
          "access_token" => "access-one",
          "refresh_token" => "refresh-one",
          "expires_in" => 1
        })

      :form, @token_url, %{"grant_type" => "refresh_token"} = params ->
        send(test_pid, {:refresh, params})

        json_response(200, %{
          "access_token" => "access-two",
          "refresh_token" => "refresh-two",
          "expires_in" => 3_600
        })
    end)

    {state, _verifier} = build_state_and_verifier()
    assert :ok = OAuth.exchange_code("authorization-code", state)
    assert OAuth.valid_access_token() == {:ok, "access-two"}

    assert_received {:refresh,
                     %{
                       "grant_type" => "refresh_token",
                       "client_id" => "public-client-4",
                       "resource" => @resource,
                       "refresh_token" => "refresh-one"
                     }}

    assert %OAuthToken{access_token: "access-two", refresh_token: "refresh-two"} =
             Repo.get(OAuthToken, 1)

    assert OAuth.valid_access_token() == {:ok, "access-two"}
    refute_receive {:refresh, _}

    Repo.update_all(OAuthToken, set: [expires_at: 0])

    private_body =
      ~s({"error":"invalid_grant","refresh_token":"refresh-two","owner":"owner@example.test"})

    stub_oauth(fn
      :form, @token_url, %{"grant_type" => "refresh_token"} ->
        {:ok, 401, private_body}
    end)

    assert OAuth.valid_access_token() ==
             {:error, "Scalable token endpoint returned HTTP 401"}

    status = OAuth.connection_status()
    assert status.last_error == "Scalable token endpoint returned HTTP 401"
    refute inspect(status) =~ "refresh-two"
    refute inspect(status) =~ "owner@example.test"
  end

  test "concurrent callers reuse one refresh when the provider rotates the refresh token" do
    test_pid = self()

    stub_oauth(fn
      :json, @registration_url, _params ->
        json_response(201, %{"client_id" => "public-client-concurrent"})

      :form, @token_url, %{"grant_type" => "authorization_code"} ->
        json_response(200, %{
          "access_token" => "expired-access",
          "refresh_token" => "stable-refresh-token",
          "expires_in" => 1
        })

      :form, @token_url, %{"grant_type" => "refresh_token"} ->
        send(test_pid, {:refresh_request, self()})

        receive do
          :complete_refresh ->
            json_response(200, %{
              "access_token" => "fresh-access",
              "refresh_token" => "rotated-refresh-token",
              "expires_in" => 3_600
            })
        after
          1_000 -> flunk("refresh test was not released")
        end
    end)

    {state, _verifier} = build_state_and_verifier()
    assert :ok = OAuth.exchange_code("authorization-code", state)

    handler_id = {__MODULE__, make_ref()}

    assert :ok =
             :telemetry.attach(
               handler_id,
               [:mcp, :repo, :query],
               &__MODULE__.forward_scalable_token_query/4,
               self()
             )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    first = Task.async(fn -> OAuth.valid_access_token() end)
    first_pid = first.pid
    assert_receive {:scalable_token_query, ^first_pid}
    assert_receive {:refresh_request, ^first_pid}

    second = Task.async(fn -> OAuth.valid_access_token() end)
    second_pid = second.pid
    assert_receive {:scalable_token_query, ^second_pid}

    send(first_pid, :complete_refresh)

    assert Task.await(first) == {:ok, "fresh-access"}
    assert Task.await(second) == {:ok, "fresh-access"}
    refute_receive {:refresh_request, _pid}

    assert %OAuthToken{
             access_token: "fresh-access",
             refresh_token: "rotated-refresh-token"
           } = Repo.get(OAuthToken, 1)
  end

  test "a refresh that waited across a connection change cannot borrow the new bearer" do
    test_pid = self()

    stub_oauth(fn
      :json, @registration_url, _params ->
        json_response(201, %{"client_id" => "public-client-rebind-race"})

      :form, @token_url, %{"code" => "account-a-code"} ->
        json_response(200, %{
          "access_token" => "account-a-access",
          "refresh_token" => "account-a-refresh",
          "expires_in" => 1
        })

      :form, @token_url, %{"code" => "account-b-code"} ->
        json_response(200, %{
          "access_token" => "account-b-access",
          "refresh_token" => "account-b-refresh",
          "expires_in" => 3_600
        })

      :form, @token_url, %{"grant_type" => "refresh_token"} ->
        send(test_pid, :stale_refresh_reached_provider)
        flunk("a stale refresh must fail before reaching the token endpoint")
    end)

    {state, _verifier} = build_state_and_verifier()
    assert :ok = OAuth.exchange_code("account-a-code", state)
    account_a_obtained_at = Repo.get!(OAuthToken, 1).obtained_at

    handler_id = {__MODULE__, make_ref()}

    assert :ok =
             :telemetry.attach(
               handler_id,
               [:mcp, :repo, :query],
               &__MODULE__.forward_scalable_token_query/4,
               self()
             )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    task =
      :global.trans({{OAuth, :oauth_mutation}, self()}, fn ->
        task = Task.async(fn -> OAuth.valid_access_token() end)
        task_pid = task.pid
        assert_receive {:scalable_token_query, ^task_pid}

        assert :ok = OAuth.disconnect()
        {account_b_state, _verifier} = build_state_and_verifier()
        assert :ok = OAuth.exchange_code("account-b-code", account_b_state)

        task
      end)

    assert Repo.get!(OAuthToken, 1).obtained_at > account_a_obtained_at
    assert Task.await(task) == {:error, "Scalable connection changed; retry the request"}
    refute_receive :stale_refresh_reached_provider
  end

  test "an existing account binding cannot be overwritten and disconnect is final" do
    test_pid = self()

    stub_oauth(fn
      :json, @registration_url, _params ->
        send(test_pid, :registered)
        json_response(201, %{"client_id" => "public-client-5"})

      :form, @token_url, %{"code" => "first-code"} ->
        json_response(200, %{
          "access_token" => "first-access",
          "refresh_token" => "first-refresh",
          "expires_in" => 3_600
        })

      :form, @token_url, _params ->
        flunk("an overwrite attempt must not reach the token endpoint")
    end)

    {first_state, _first_verifier} = build_state_and_verifier()
    {second_state, _second_verifier} = build_state_and_verifier()
    assert_received :registered
    refute_receive :registered

    assert :ok = OAuth.exchange_code("first-code", first_state)
    assert {:error, message} = OAuth.build_authorize_url()
    assert message =~ "already connected"

    assert {:error, overwrite_message} = OAuth.exchange_code("second-code", second_state)
    assert overwrite_message =~ "already connected"
    assert Repo.get!(OAuthToken, 1).access_token == "first-access"
    assert Repo.get(OAuthState, second_state) != nil

    assert :ok = OAuth.disconnect()
    refute OAuth.connected?()
    assert Repo.get(OAuthState, second_state) == nil
    assert Repo.get!(OAuthRegistration, 1).client_id == "public-client-5"
  end

  test "connect links are owner-bound and tampering fails closed" do
    key = OAuth.sign_connect_key()
    assert OAuth.verify_connect_key(key) == :ok
    assert OAuth.verify_connect_key(key <> "x") == :error
    assert OAuth.verify_connect_key("garbage") == :error
    assert OAuth.connect_url() =~ @public_url <> "/oauth/scalable/start?k="
  end

  defp build_state_and_verifier do
    assert {:ok, authorize_url} = OAuth.build_authorize_url()
    query = authorize_url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    state = Repo.get!(OAuthState, query["state"])
    {state.state, state.code_verifier}
  end

  defp callback_url(params), do: @redirect_uri <> "?" <> URI.encode_query(params)

  defp stub_oauth(fun), do: Application.put_env(:mcp, :scalable_oauth_requester, fun)

  defp json_response(status, body), do: {:ok, status, Jason.encode!(body)}

  defp restore_env(key, nil), do: Application.delete_env(:mcp, key)
  defp restore_env(key, value), do: Application.put_env(:mcp, key, value)

  @doc false
  def forward_scalable_token_query(_event, _measurements, metadata, test_pid) do
    if metadata[:repo] == Repo and
         is_binary(metadata[:query]) and
         String.contains?(metadata[:query], "scalable_oauth_tokens") do
      send(test_pid, {:scalable_token_query, self()})
    end
  end
end
