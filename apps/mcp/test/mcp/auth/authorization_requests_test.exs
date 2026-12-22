defmodule Mcp.Auth.AuthorizationRequestsTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias Mcp.Auth
  alias Mcp.Auth.AuthCode
  alias Mcp.Auth.AuthorizationRequest
  alias Mcp.Auth.AuthorizationRequests
  alias Mcp.Auth.Config
  alias Mcp.Auth.WebauthnCredential
  alias Mcp.Repos.Auth, as: Repo

  @https "https://claude.ai/api/mcp/auth_callback"
  @password "devpassword"

  setup do
    owner = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(owner) end)

    :ok
  end

  defp pkce_challenge do
    :crypto.strong_rand_bytes(40)
    |> Base.url_encode64(padding: false)
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.url_encode64(padding: false)
  end

  defp client(attrs \\ %{}) do
    params =
      Map.merge(
        %{
          "redirect_uris" => [@https],
          "client_name" => "Console Test Client"
        },
        attrs
      )

    {:ok, client} = Auth.register_client(params)
    client
  end

  defp stage(attrs \\ %{}) do
    client = client()

    params =
      Map.merge(
        %{
          "client_id" => client.client_id,
          "redirect_uri" => @https,
          "response_type" => "code",
          "code_challenge" => pkce_challenge(),
          "code_challenge_method" => "S256",
          "scope" => "time:read mcp:read",
          "state" => "state-123",
          "resource" => Config.resource()
        },
        attrs
      )

    {:ok, request} = AuthorizationRequests.stage(params)
    {client, request}
  end

  defp put_env(key, value) do
    old = Application.get_env(:mcp, key)
    Application.put_env(:mcp, key, value)

    on_exit(fn ->
      if is_nil(old),
        do: Application.delete_env(:mcp, key),
        else: Application.put_env(:mcp, key, old)
    end)
  end

  defp insert_credential(credential_id \\ "cred-test") do
    %WebauthnCredential{}
    |> Ecto.Changeset.change(%{
      credential_id: credential_id,
      public_key: :erlang.term_to_binary(%{1 => 2, 3 => -7}),
      aaguid: "00000000",
      sign_count: 0,
      created_at: Auth.now()
    })
    |> Repo.insert!()
  end

  defp reload!(%AuthorizationRequest{id: id}), do: Repo.get!(AuthorizationRequest, id)

  describe "stage/1" do
    test "persists a valid request server-side with exact client and PKCE bindings" do
      client = client()
      challenge = pkce_challenge()

      assert {:ok, request} =
               AuthorizationRequests.stage(%{
                 "client_id" => client.client_id,
                 "redirect_uri" => @https,
                 "response_type" => "code",
                 "code_challenge" => challenge,
                 "code_challenge_method" => "S256",
                 "scope" => "mcp:read bank:read",
                 "state" => "opaque-browser-state",
                 "resource" => Config.issuer()
               })

      assert request.client_id == client.client_id
      assert request.client_name == "Console Test Client"
      assert request.redirect_uri == @https
      assert request.code_challenge == challenge
      assert request.code_challenge_method == "S256"
      assert request.requested_scope == "mcp:read bank:read"
      assert request.state == "opaque-browser-state"
      assert request.resource == Config.resource()
      assert request.status == "pending"
      assert request.expires_at > Auth.now()
    end

    test "rejects an unknown client without redirecting" do
      assert AuthorizationRequests.stage(%{
               "client_id" => "mcp_missing",
               "redirect_uri" => @https,
               "response_type" => "code",
               "code_challenge" => pkce_challenge()
             }) == {:error, :bad_request, "unknown client_id"}
    end

    test "rejects an unregistered redirect_uri without redirecting" do
      client = client()

      assert AuthorizationRequests.stage(%{
               "client_id" => client.client_id,
               "redirect_uri" => "https://evil.example/callback",
               "response_type" => "code",
               "code_challenge" => pkce_challenge()
             }) == {:error, :bad_request, "invalid or unregistered redirect_uri"}
    end

    test "redirects unsupported response_type errors with the original safe state" do
      client = client()

      assert AuthorizationRequests.stage(%{
               "client_id" => client.client_id,
               "redirect_uri" => @https,
               "response_type" => "token",
               "code_challenge" => pkce_challenge(),
               "state" => "state-123"
             }) == {:error, :redirect, @https, "unsupported_response_type", "state-123"}
    end

    test "redirects invalid PKCE requests and requires S256" do
      client = client()

      base = %{
        "client_id" => client.client_id,
        "redirect_uri" => @https,
        "response_type" => "code",
        "state" => "state-123"
      }

      assert AuthorizationRequests.stage(base) ==
               {:error, :redirect, @https, "invalid_request", "state-123"}

      assert AuthorizationRequests.stage(
               Map.merge(base, %{
                 "code_challenge" => pkce_challenge(),
                 "code_challenge_method" => "plain"
               })
             ) == {:error, :redirect, @https, "invalid_request", "state-123"}

      assert AuthorizationRequests.stage(
               Map.merge(base, %{
                 "code_challenge" => String.duplicate("a", 129),
                 "code_challenge_method" => "S256"
               })
             ) == {:error, :redirect, @https, "invalid_request", "state-123"}
    end

    test "redirects oversized scope and state without reflecting unsafe state" do
      client = client()

      assert AuthorizationRequests.stage(%{
               "client_id" => client.client_id,
               "redirect_uri" => @https,
               "response_type" => "code",
               "code_challenge" => pkce_challenge(),
               "scope" => String.duplicate("s", 2049),
               "state" => "state-123"
             }) == {:error, :redirect, @https, "invalid_request", nil}

      assert AuthorizationRequests.stage(%{
               "client_id" => client.client_id,
               "redirect_uri" => @https,
               "response_type" => "code",
               "code_challenge" => pkce_challenge(),
               "state" => String.duplicate("s", 2049)
             }) == {:error, :redirect, @https, "invalid_request", nil}
    end

    test "redirects invalid resource with safe state" do
      client = client()

      assert AuthorizationRequests.stage(%{
               "client_id" => client.client_id,
               "redirect_uri" => @https,
               "response_type" => "code",
               "code_challenge" => pkce_challenge(),
               "state" => "state-123",
               "resource" => "https://other.example/mcp"
             }) == {:error, :redirect, @https, "invalid_target", "state-123"}
    end
  end

  describe "password finalization" do
    test "issues one auth code with the selected safe scopes when no passkey is enrolled" do
      {_client, request} = stage(%{"scope" => "time:read mcp:read bank:read"})

      assert {:ok, %{code: code, request: consumed}} =
               AuthorizationRequests.confirm_password(request.id, @password, [
                 "bank:read",
                 "mcp:read"
               ])

      assert consumed.status == "consumed"
      assert consumed.authentication_method == "owner_password"
      assert consumed.credential_id == nil
      assert consumed.selected_scope == "mcp:read"
      assert consumed.consumed_at <= Auth.now()

      assert %AuthCode{} = auth_code = Repo.get(AuthCode, code)
      assert auth_code.client_id == request.client_id
      assert auth_code.redirect_uri == request.redirect_uri
      assert auth_code.code_challenge == request.code_challenge
      assert auth_code.scope == "mcp:read"
      assert auth_code.resource == Config.resource()
      assert auth_code.sub == Config.owner_username()
    end

    test "an all-scopes submission keeps only non-sensitive tool authority" do
      {_client, request} = stage(%{"scope" => Enum.join(Config.scopes_supported(), " ")})

      submitted = Config.scopes_supported() ++ ["offline_access", "unknown:scope"]

      assert {:ok, %{request: consumed}} =
               AuthorizationRequests.confirm_password(request.id, @password, submitted)

      expected =
        Config.scopes_supported()
        |> Enum.reject(&Config.sensitive_scope?/1)
        |> Enum.join(" ")

      assert consumed.selected_scope == expected
      refute consumed.selected_scope =~ "offline_access"
      refute consumed.selected_scope =~ "unknown:scope"
    end

    test "rejects an invalid owner password without consuming the request" do
      {_client, request} = stage()

      assert AuthorizationRequests.confirm_password(request.id, "wrong", ["mcp:read"]) ==
               {:error, :invalid_password}

      assert reload!(request).status == "pending"
      assert Repo.aggregate(AuthCode, :count) == 0
    end

    test "consumes a request only once" do
      {_client, request} = stage()

      assert {:ok, %{code: code}} =
               AuthorizationRequests.confirm_password(request.id, @password, ["mcp:read"])

      assert AuthorizationRequests.confirm_password(request.id, @password, ["mcp:read"]) ==
               {:error, :resolved}

      assert Repo.aggregate(from(c in AuthCode, where: c.code == ^code), :count) == 1
    end

    test "denied requests cannot be finalized later" do
      {_client, request} = stage()

      assert {:ok, denied} = AuthorizationRequests.deny(request.id)
      assert denied.status == "denied"
      assert denied.consumed_at <= Auth.now()

      assert AuthorizationRequests.confirm_password(request.id, @password, ["mcp:read"]) ==
               {:error, :resolved}

      assert Repo.aggregate(AuthCode, :count) == 0
    end

    test "client deletion before finalize denies without issuing a code" do
      {client, request} = stage()
      Repo.delete!(client)

      assert AuthorizationRequests.confirm_password(request.id, @password, ["mcp:read"]) ==
               {:error, :invalid_client}

      assert reload!(request).status == "denied"
      assert Repo.aggregate(AuthCode, :count) == 0
    end
  end

  describe "passkey requirement" do
    test "is true for requests staged after a passkey is enrolled" do
      insert_credential()

      {_client, request} = stage()

      assert request.passkey_required
      assert AuthorizationRequests.passkey_required?(request)

      assert AuthorizationRequests.confirm_password(request.id, @password, ["mcp:read"]) ==
               {:error, :passkey_required}
    end

    test "is monotonic when a passkey is enrolled after staging" do
      {_client, request} = stage()
      refute request.passkey_required

      credential = insert_credential()

      assert AuthorizationRequests.passkey_required?(request)
      assert reload!(request).passkey_required

      Repo.delete!(credential)
      refute Mcp.Webauthn.enrolled?()

      assert AuthorizationRequests.confirm_password(request.id, @password, ["mcp:read"]) ==
               {:error, :passkey_required}
    end

    test "does not downgrade an already passkey-pinned request after credential removal" do
      credential = insert_credential()
      {_client, request} = stage()
      assert request.passkey_required

      Repo.delete!(credential)
      refute Mcp.Webauthn.enrolled?()

      assert AuthorizationRequests.confirm_password(request.id, @password, ["mcp:read"]) ==
               {:error, :passkey_required}

      assert reload!(request).status == "pending"
      assert Repo.aggregate(AuthCode, :count) == 0
    end

    test "prepare_passkey binds selected safe and sensitive scopes and rotates the challenge" do
      insert_credential()
      {_client, request} = stage()

      assert {:ok, prepared1} =
               AuthorizationRequests.prepare_passkey(request.id, [
                 "bank:read",
                 "mcp:read",
                 "unknown:read",
                 "mcp:read"
               ])

      assert prepared1.status == "prepared"
      assert prepared1.passkey_required
      assert prepared1.selected_scope == "mcp:read bank:read"
      assert is_binary(prepared1.challenge)
      assert byte_size(prepared1.challenge) == 32
      assert prepared1.challenge_expires_at <= prepared1.expires_at

      assert {:ok, prepared2} = AuthorizationRequests.prepare_passkey(request.id, ["time:read"])
      assert prepared2.status == "prepared"
      assert prepared2.selected_scope == "time:read"
      assert prepared2.challenge != prepared1.challenge
    end

    test "an all-scopes passkey preparation binds every tool scope but no protocol scope" do
      insert_credential()
      {_client, request} = stage(%{"scope" => Enum.join(Config.scopes_supported(), " ")})

      submitted = Config.scopes_supported() ++ ["offline_access", "unknown:scope"]

      assert {:ok, prepared} = AuthorizationRequests.prepare_passkey(request.id, submitted)
      assert prepared.selected_scope == Enum.join(Config.scopes_supported(), " ")
      refute prepared.selected_scope =~ "offline_access"
      refute prepared.selected_scope =~ "unknown:scope"
    end

    test "confirm_passkey rejects expired challenges and clears preparation" do
      put_env(:oauth_authorization_challenge_ttl_seconds, -1)
      insert_credential()
      {_client, request} = stage()

      assert {:ok, prepared} = AuthorizationRequests.prepare_passkey(request.id, ["mcp:read"])
      assert prepared.status == "prepared"

      assert AuthorizationRequests.confirm_passkey(request.id, %{}) ==
               {:error, :challenge_expired}

      reloaded = reload!(request)
      assert reloaded.status == "pending"
      assert reloaded.challenge == nil
      assert reloaded.challenge_expires_at == nil
    end
  end

  describe "expiry and capacity" do
    test "expired requests are deleted on access and cannot be finalized" do
      put_env(:oauth_authorization_request_ttl_seconds, -1)
      {_client, request} = stage()

      assert AuthorizationRequests.get(request.id) == {:error, :expired}

      assert AuthorizationRequests.confirm_password(request.id, @password, ["mcp:read"]) ==
               {:error, :expired}

      assert Repo.get(AuthorizationRequest, request.id) == nil
    end

    test "delete_expired/1 removes only expired rows" do
      {_client, expired} = stage()
      {_client, active} = stage()

      Repo.update!(Ecto.Changeset.change(expired, expires_at: Auth.now() - 1))

      assert {1, nil} = AuthorizationRequests.delete_expired(Auth.now())
      assert Repo.get(AuthorizationRequest, expired.id) == nil
      assert Repo.get(AuthorizationRequest, active.id) != nil
    end

    test "stage deletes expired rows before enforcing active capacity" do
      put_env(:oauth_authorization_max_active, 1)
      {_client, expired} = stage()
      Repo.update!(Ecto.Changeset.change(expired, expires_at: Auth.now() - 1))

      assert {:ok, _request} =
               AuthorizationRequests.stage(%{
                 "client_id" => client().client_id,
                 "redirect_uri" => @https,
                 "response_type" => "code",
                 "code_challenge" => pkce_challenge()
               })

      assert Repo.aggregate(AuthorizationRequest, :count) == 1
    end

    test "stage returns capacity when the active request cap is reached" do
      put_env(:oauth_authorization_max_active, 1)
      {_client, _request} = stage()

      assert AuthorizationRequests.stage(%{
               "client_id" => client().client_id,
               "redirect_uri" => @https,
               "response_type" => "code",
               "code_challenge" => pkce_challenge()
             }) == {:error, :capacity}
    end
  end

  describe "concurrency" do
    test "concurrent password confirmation issues exactly one code" do
      {_client, request} = stage()

      tasks =
        for _ <- 1..2 do
          Task.async(fn ->
            AuthorizationRequests.confirm_password(request.id, @password, ["mcp:read"])
          end)
        end

      results = Task.await_many(tasks, 5_000)

      assert Enum.count(results, &match?({:ok, %{code: _}}, &1)) == 1
      assert Enum.count(results, &match?({:error, :resolved}, &1)) == 1
      assert Repo.aggregate(AuthCode, :count) == 1
    end
  end
end
