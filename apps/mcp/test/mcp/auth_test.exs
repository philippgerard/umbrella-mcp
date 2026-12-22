defmodule Mcp.AuthTest do
  @moduledoc "Direct unit tests of the OAuth 2.1 provider over Mcp.Repos.Auth: DCR, PKCE code exchange, rotating/replay-detecting refresh, access-token + owner verification."
  use ExUnit.Case, async: false

  alias Mcp.Auth
  alias Mcp.Auth.{AuthCode, Client, Config, Token}
  alias Mcp.Repos.Auth, as: Repo

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  @https "https://claude.ai/api/mcp/auth_callback"

  defp hash(t), do: :sha256 |> :crypto.hash(t) |> Base.encode16(case: :lower)

  defp pkce do
    verifier = :crypto.strong_rand_bytes(40) |> Base.url_encode64(padding: false)
    challenge = :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false)
    {verifier, challenge}
  end

  defp https_client(uris \\ [@https]) do
    {:ok, client} = Auth.register_client(%{"redirect_uris" => uris})
    client
  end

  defp staged_code(client, opts \\ []) do
    {verifier, challenge} = pkce()

    code =
      Auth.create_auth_code(%{
        client_id: client.client_id,
        redirect_uri: @https,
        code_challenge: challenge,
        code_challenge_method: "S256",
        scope: opts[:scope] || "time:read mcp:read",
        resource: Keyword.get(opts, :resource, Config.resource()),
        sub: "owner"
      })

    {code, verifier}
  end

  defp exchange(client, code, verifier, overrides \\ %{}) do
    Auth.exchange_authorization_code(
      Map.merge(
        %{
          "code" => code,
          "client_id" => client.client_id,
          "redirect_uri" => @https,
          "code_verifier" => verifier,
          "resource" => Config.resource()
        },
        overrides
      )
    )
  end

  defp put_token(overrides) do
    access = :crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)
    refresh = :crypto.strong_rand_bytes(16) |> Base.url_encode64(padding: false)

    attrs =
      Map.merge(
        %{
          access_token_hash: hash(access),
          refresh_token_hash: hash(refresh),
          client_id: "mcp_seed",
          scope: "time:read",
          resource: Config.resource(),
          sub: "owner",
          access_expires_at: Auth.now() + 3600,
          refresh_expires_at: Auth.now() + 3600,
          family_id: "fam",
          revoked: false
        },
        overrides
      )

    Repo.insert!(struct(Token, attrs))
    {access, refresh}
  end

  # ── now/0 ─────────────────────────────────────────────────────────────────

  test "now/0 returns the current unix-second" do
    assert is_integer(Auth.now())
    assert_in_delta Auth.now(), System.system_time(:second), 2
  end

  # ── register_client/1 (RFC 7591 DCR) ───────────────────────────────────────

  test "register_client mints a prefixed client with defaulted grant types and 'none' auth" do
    assert {:ok, client} = Auth.register_client(%{"redirect_uris" => [@https]})
    assert String.starts_with?(client.client_id, "mcp_")
    assert client.token_endpoint_auth_method == "none"
    assert is_integer(client.client_id_issued_at)
    assert Auth.client_redirect_uris(client) == [@https]
    assert Jason.decode!(client.grant_types) == ["authorization_code", "refresh_token"]
  end

  test "register_client honours an explicit grant_types/scope/client_name" do
    assert {:ok, client} =
             Auth.register_client(%{
               "redirect_uris" => [@https],
               "grant_types" => ["authorization_code"],
               "scope" => "time:read",
               "client_name" => "umbrella-test"
             })

    assert client.client_name == "umbrella-test"
    assert client.scope == "time:read"
    assert Jason.decode!(client.grant_types) == ["authorization_code"]
  end

  test "register_client rejects missing, empty, non-binary, and non-loopback http redirects" do
    assert Auth.register_client(%{}) == {:error, :invalid_redirect_uri}
    assert Auth.register_client(%{"redirect_uris" => nil}) == {:error, :invalid_redirect_uri}
    assert Auth.register_client(%{"redirect_uris" => []}) == {:error, :invalid_redirect_uri}
    assert Auth.register_client(%{"redirect_uris" => [123]}) == {:error, :invalid_redirect_uri}

    assert Auth.register_client(%{"redirect_uris" => ["http://evil.example/cb"]}) ==
             {:error, :invalid_redirect_uri}
  end

  test "register_client allows loopback http redirects" do
    assert {:ok, _} = Auth.register_client(%{"redirect_uris" => ["http://127.0.0.1:8765/cb"]})
    assert {:ok, _} = Auth.register_client(%{"redirect_uris" => ["http://localhost/cb"]})
  end

  test "register_client caps metadata sizes (DCR is unauthenticated)" do
    long_name = String.duplicate("n", 513)
    long_scope = String.duplicate("s", 2049)
    many_uris = for i <- 1..21, do: "https://claude.ai/cb/#{i}"
    long_uri = "https://claude.ai/cb/" <> String.duplicate("a", 2048)
    oversized_invalid_uri = "not-a-uri:" <> String.duplicate("a", 8 * 1024 * 1024)

    assert Auth.register_client(%{"redirect_uris" => [@https], "client_name" => long_name}) ==
             {:error, :invalid_client_metadata}

    assert Auth.register_client(%{"redirect_uris" => [@https], "scope" => long_scope}) ==
             {:error, :invalid_client_metadata}

    assert Auth.register_client(%{"redirect_uris" => many_uris}) ==
             {:error, :invalid_client_metadata}

    assert Auth.register_client(%{"redirect_uris" => [long_uri]}) ==
             {:error, :invalid_client_metadata}

    # Count and byte limits are evaluated before URI parsing. The first value
    # would otherwise fail URI validation, but the oversized metadata class wins.
    assert Auth.register_client(%{
             "redirect_uris" => ["not a registered URI" | many_uris]
           }) == {:error, :invalid_client_metadata}

    assert Auth.register_client(%{"redirect_uris" => [oversized_invalid_uri]}) ==
             {:error, :invalid_client_metadata}

    # non-string metadata is rejected, not crashed on
    assert Auth.register_client(%{"redirect_uris" => [@https], "client_name" => %{"x" => 1}}) ==
             {:error, :invalid_client_metadata}

    for invalid_grant_types <- [
          "authorization_code",
          [],
          ["authorization_code", "authorization_code"],
          ["authorization_code", "refresh_token", "authorization_code"],
          ["client_credentials"],
          [%{"nested" => "authorization_code"}],
          [String.duplicate("g", 1_000_000)],
          ["authorization_code", String.duplicate("g", 8 * 1024 * 1024)]
        ] do
      assert Auth.register_client(%{
               "redirect_uris" => [@https],
               "grant_types" => invalid_grant_types
             }) == {:error, :invalid_client_metadata}
    end

    assert Auth.register_client(%{"redirect_uris" => [@https], "grant_types" => false}) ==
             {:error, :invalid_client_metadata}

    assert Repo.aggregate(Client, :count) == 0
  end

  test "register_client accepts metadata at the cap boundaries" do
    assert {:ok, _} =
             Auth.register_client(%{
               "redirect_uris" => Enum.map(1..20, &"https://claude.ai/cb/#{&1}"),
               "client_name" => String.duplicate("n", 512),
               "scope" => String.duplicate("s", 2048),
               "grant_types" => ["authorization_code", "refresh_token"]
             })
  end

  test "register_client enforces the tokenless-client quota and releases capacity for a live client" do
    put_env(:oauth_dcr_max_pending_clients, 1)

    assert {:ok, first} = Auth.register_client(%{"redirect_uris" => [@https]})

    assert Auth.register_client(%{"redirect_uris" => [@https]}) ==
             {:error, :registration_capacity}

    # Invalid metadata remains a permanent caller error even while otherwise
    # valid registrations would be rejected by the transient capacity gate.
    assert Auth.register_client(%{
             "redirect_uris" => [@https],
             "client_name" => String.duplicate("n", 513)
           }) == {:error, :invalid_client_metadata}

    put_token(%{client_id: first.client_id})

    assert {:ok, _second} = Auth.register_client(%{"redirect_uris" => [@https]})
  end

  test "concurrent registrations cannot overrun the tokenless-client quota" do
    put_env(:oauth_dcr_max_pending_clients, 1)

    results =
      1..2
      |> Task.async_stream(
        fn _ -> Auth.register_client(%{"redirect_uris" => [@https]}) end,
        max_concurrency: 2,
        timeout: :infinity
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(results, &match?({:ok, %Client{}}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :registration_capacity})) == 1
    assert Repo.aggregate(Client, :count) == 1
  end

  # ── get_client/1 + client_redirect_uris/1 ──────────────────────────────────

  test "get_client returns a registered client and nil for unknown/non-binary ids" do
    client = https_client()
    assert %Mcp.Auth.Client{} = fetched = Auth.get_client(client.client_id)
    assert fetched.client_id == client.client_id
    assert Auth.get_client("mcp_nope") == nil
    assert Auth.get_client(nil) == nil
  end

  # ── valid_redirect_uri?/2 ──────────────────────────────────────────────────

  test "valid_redirect_uri? matches exactly and is port-agnostic for loopback" do
    exact = https_client()
    assert Auth.valid_redirect_uri?(exact, @https)
    refute Auth.valid_redirect_uri?(exact, "https://evil.example/cb")
    refute Auth.valid_redirect_uri?(exact, nil)

    loop = https_client(["http://127.0.0.1:1111/cb"])
    assert Auth.valid_redirect_uri?(loop, "http://127.0.0.1:2222/cb")
    refute Auth.valid_redirect_uri?(loop, "http://127.0.0.1:2222/other")
    refute Auth.valid_redirect_uri?(loop, "https://claude.ai/cb")
  end

  # ── create_auth_code/1 + exchange_authorization_code/1 ─────────────────────

  test "exchange returns an access+refresh pair, carries scope, and the token verifies" do
    client = https_client()
    {code, verifier} = staged_code(client, scope: "time:read mcp:read")

    assert {:ok, tokens} = exchange(client, code, verifier)
    assert is_binary(tokens.access_token) and is_binary(tokens.refresh_token)
    assert tokens.token_type == "Bearer"
    assert tokens.expires_in == Config.access_ttl()
    assert tokens.scope == "time:read mcp:read"

    assert {:ok, claims} = Auth.verify_access_token(tokens.access_token)
    assert claims.sub == "owner"
    assert claims.scope == "time:read mcp:read"
    assert claims.client_id == client.client_id
    assert claims.resource == Config.resource()
  end

  test "exchange succeeds when the request omits resource (defaults to the bound audience)" do
    client = https_client()
    {code, verifier} = staged_code(client)
    assert {:ok, _tokens} = exchange(client, code, verifier, %{"resource" => nil})
  end

  test "exchange fails on a PKCE verifier mismatch" do
    client = https_client()
    {code, _verifier} = staged_code(client)
    assert exchange(client, code, "wrong-verifier") == {:error, :invalid_grant}
  end

  test "an authorization code is single-use" do
    client = https_client()
    {code, verifier} = staged_code(client)
    assert {:ok, _} = exchange(client, code, verifier)
    assert exchange(client, code, verifier) == {:error, :invalid_grant}
  end

  test "exchange fails on an expired code" do
    client = https_client()
    {verifier, challenge} = pkce()

    Repo.insert!(%AuthCode{
      code: "expired_code",
      client_id: client.client_id,
      redirect_uri: @https,
      code_challenge: challenge,
      code_challenge_method: "S256",
      scope: "time:read",
      resource: Config.resource(),
      sub: "owner",
      expires_at: Auth.now() - 10,
      used: false
    })

    assert exchange(client, "expired_code", verifier) == {:error, :invalid_grant}
  end

  test "exchange fails on a redirect_uri or client_id mismatch" do
    client = https_client()
    {code, verifier} = staged_code(client)

    assert exchange(client, code, verifier, %{"redirect_uri" => "https://other/cb"}) ==
             {:error, :invalid_grant}

    {code2, verifier2} = staged_code(client)

    assert exchange(client, code2, verifier2, %{"client_id" => "mcp_wrong"}) ==
             {:error, :invalid_grant}
  end

  test "exchange fails with invalid_target on a resource/audience mismatch" do
    client = https_client()
    {code, verifier} = staged_code(client)

    assert exchange(client, code, verifier, %{"resource" => "https://wrong.example/mcp"}) ==
             {:error, :invalid_target}
  end

  test "exchange fails on a missing or unknown code" do
    client = https_client()
    assert Auth.exchange_authorization_code(%{}) == {:error, :invalid_grant}
    assert exchange(client, "nope", "verifier") == {:error, :invalid_grant}
  end

  # ── refresh/1 (rotating, replay-detecting) ─────────────────────────────────

  test "refresh rotates the token, carries scope forward, and revokes the old refresh" do
    client = https_client()
    {code, verifier} = staged_code(client, scope: "time:read mcp:read")
    {:ok, t1} = exchange(client, code, verifier)

    assert {:ok, t2} =
             Auth.refresh(%{"refresh_token" => t1.refresh_token, "client_id" => client.client_id})

    assert t2.refresh_token != t1.refresh_token
    assert t2.scope == "time:read mcp:read"
    assert {:ok, _} = Auth.verify_access_token(t2.access_token)
    # the rotated-away access token is revoked
    assert Auth.verify_access_token(t1.access_token) == {:error, :invalid_token}
  end

  test "a duplicate refresh inside the grace window does not revoke the successor" do
    client = https_client()
    {code, verifier} = staged_code(client)
    {:ok, t1} = exchange(client, code, verifier)
    {:ok, t2} = Auth.refresh(%{"refresh_token" => t1.refresh_token})

    # The old token remains invalid, but a benign retry cannot destroy t2.
    assert Auth.refresh(%{"refresh_token" => t1.refresh_token}) == {:error, :invalid_grant}
    assert {:ok, _t3} = Auth.refresh(%{"refresh_token" => t2.refresh_token})
  end

  test "replaying a rotated refresh after the grace window revokes the whole family" do
    client = https_client()
    {code, verifier} = staged_code(client)
    {:ok, t1} = exchange(client, code, verifier)
    {:ok, t2} = Auth.refresh(%{"refresh_token" => t1.refresh_token})

    t1_row = Repo.get_by!(Token, refresh_token_hash: hash(t1.refresh_token))

    t1_row
    |> Ecto.Changeset.change(%{
      rotated_at: Auth.now() - Config.refresh_reuse_grace_seconds() - 1
    })
    |> Repo.update!()

    assert Auth.refresh(%{"refresh_token" => t1.refresh_token}) == {:error, :invalid_grant}
    assert Auth.refresh(%{"refresh_token" => t2.refresh_token}) == {:error, :invalid_grant}
  end

  test "parallel refreshes produce one successor without punishing its family" do
    client = https_client()
    {code, verifier} = staged_code(client)
    {:ok, t1} = exchange(client, code, verifier)

    results =
      1..2
      |> Task.async_stream(
        fn _ -> Auth.refresh(%{"refresh_token" => t1.refresh_token}) end,
        max_concurrency: 2,
        ordered: false,
        timeout: 5_000
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(results, &match?({:ok, _}, &1)) == 1
    assert Enum.count(results, &(&1 == {:error, :invalid_grant})) == 1

    {:ok, successor} = Enum.find(results, &match?({:ok, _}, &1))
    assert {:ok, _next} = Auth.refresh(%{"refresh_token" => successor.refresh_token})
  end

  test "a mismatched client cannot use an old token to revoke its family" do
    client = https_client()
    {code, verifier} = staged_code(client)
    {:ok, t1} = exchange(client, code, verifier)
    {:ok, t2} = Auth.refresh(%{"refresh_token" => t1.refresh_token})

    t1_row = Repo.get_by!(Token, refresh_token_hash: hash(t1.refresh_token))

    t1_row
    |> Ecto.Changeset.change(%{
      rotated_at: Auth.now() - Config.refresh_reuse_grace_seconds() - 1
    })
    |> Repo.update!()

    assert Auth.refresh(%{
             "refresh_token" => t1.refresh_token,
             "client_id" => "mcp_other"
           }) == {:error, :invalid_grant}

    assert {:ok, _t3} =
             Auth.refresh(%{
               "refresh_token" => t2.refresh_token,
               "client_id" => client.client_id
             })
  end

  test "refresh rejects expired, unknown, missing, and client-mismatched tokens" do
    {_access, expired} = put_token(%{refresh_expires_at: Auth.now() - 10})
    assert Auth.refresh(%{"refresh_token" => expired}) == {:error, :invalid_grant}

    assert Auth.refresh(%{"refresh_token" => "unknown"}) == {:error, :invalid_grant}
    assert Auth.refresh(%{}) == {:error, :invalid_grant}

    {_a, refresh} = put_token(%{client_id: "mcp_owner"})

    assert Auth.refresh(%{"refresh_token" => refresh, "client_id" => "mcp_other"}) ==
             {:error, :invalid_grant}
  end

  test "OAuth token storage remains hash-only while recording rotation time" do
    fields = Token.__schema__(:fields)

    assert :access_token_hash in fields
    assert :refresh_token_hash in fields
    assert :rotated_at in fields
    refute :access_token in fields
    refute :refresh_token in fields
  end

  # ── verify_access_token/1 ──────────────────────────────────────────────────

  test "verify_access_token rejects expired, revoked, wrong-audience, unknown, and non-binary tokens" do
    {expired, _r} = put_token(%{access_expires_at: Auth.now() - 10})
    assert Auth.verify_access_token(expired) == {:error, :invalid_token}

    {revoked, _r} = put_token(%{revoked: true})
    assert Auth.verify_access_token(revoked) == {:error, :invalid_token}

    {off_aud, _r} = put_token(%{resource: "https://wrong.example/mcp"})
    assert Auth.verify_access_token(off_aud) == {:error, :invalid_token}

    assert Auth.verify_access_token("unknown") == {:error, :invalid_token}
    assert Auth.verify_access_token(nil) == {:error, :invalid_token}
  end

  # ── sweep_stale/0 (DCR retention) ──────────────────────────────────────────

  defp put_client(overrides) do
    suffix = :crypto.strong_rand_bytes(8) |> Base.url_encode64(padding: false)

    attrs =
      Map.merge(
        %{
          client_id: "mcp_" <> suffix,
          redirect_uris: Jason.encode!([@https]),
          grant_types: Jason.encode!(["authorization_code"]),
          token_endpoint_auth_method: "none",
          client_id_issued_at: Auth.now()
        },
        overrides
      )

    Repo.insert!(struct(Client, attrs))
  end

  defp put_env(key, value) do
    previous = Application.fetch_env(:mcp, key)
    Application.put_env(:mcp, key, value)

    on_exit(fn ->
      case previous do
        {:ok, old} -> Application.put_env(:mcp, key, old)
        :error -> Application.delete_env(:mcp, key)
      end
    end)
  end

  test "sweep_stale deletes expired codes, dead tokens, and orphaned old clients only" do
    week = 7 * 86_400

    # codes: one expired, one live
    live_client = put_client(%{})
    expired_code = "expired_sweep_code"

    Repo.insert!(%AuthCode{
      code: expired_code,
      client_id: live_client.client_id,
      redirect_uri: @https,
      code_challenge: "c",
      code_challenge_method: "S256",
      scope: "time:read",
      resource: Config.resource(),
      sub: "owner",
      expires_at: Auth.now() - 10,
      used: false
    })

    {live_code, _verifier} = staged_code(live_client)

    # tokens: one revoked + past refresh expiry (dead), one revoked but still in
    # its refresh window, one live
    put_token(%{client_id: "mcp_dead_tok", revoked: true, refresh_expires_at: Auth.now() - 10})
    {_a1, revoked_fresh} = put_token(%{client_id: "mcp_gone_1", revoked: true})
    {live_access, _r} = put_token(%{client_id: live_client.client_id})

    # clients: an old orphan (no tokens), an old client WITH a token, a fresh orphan
    old_orphan = put_client(%{client_id_issued_at: Auth.now() - week - 3600})
    old_with_token = put_client(%{client_id_issued_at: Auth.now() - week - 3600})
    put_token(%{client_id: old_with_token.client_id})
    fresh_orphan = put_client(%{})

    counts = Auth.sweep_stale()
    assert counts.auth_codes == 1
    assert counts.tokens == 1
    assert counts.clients == 1

    # stale rows are gone
    assert Repo.get(AuthCode, expired_code) == nil
    assert Auth.get_client(old_orphan.client_id) == nil

    # live rows survive
    assert Repo.get(AuthCode, live_code) != nil
    assert Auth.get_client(live_client.client_id) != nil
    assert Auth.get_client(old_with_token.client_id) != nil
    assert Auth.get_client(fresh_orphan.client_id) != nil
    assert {:ok, _} = Auth.verify_access_token(live_access)
    assert Repo.get_by(Token, refresh_token_hash: hash(revoked_fresh)) != nil
  end

  test "DcrSweeper.perform/1 runs the sweep and completes" do
    assert Mcp.Auth.DcrSweeper.perform(%Oban.Job{}) == :ok
  end

  # ── verify_owner/1 ─────────────────────────────────────────────────────────

  test "verify_owner accepts the configured password and rejects everything else" do
    assert Auth.verify_owner("devpassword")
    refute Auth.verify_owner("wrong")
    refute Auth.verify_owner("")
    refute Auth.verify_owner(nil)
  end
end
