defmodule Mcp.Auth.ServiceTokensTest do
  @moduledoc "Named scoped service tokens: mint/verify/revoke, scope filtering, expiry, and the anubis-validator bridge."
  use ExUnit.Case, async: false

  alias Mcp.Auth.{ServiceTokens, AnubisValidator}
  alias Mcp.Repos.Auth, as: Repo

  setup do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Repo, shared: true)
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
    :ok
  end

  test "create mints a prefixed token; verify returns its (sorted) scope; revoke denies it" do
    assert {:ok, %{token: token, scope: scope}} =
             ServiceTokens.create("lethe", ["food:write", "food:read"])

    assert String.starts_with?(token, "mcpt_")
    assert scope == "food:read food:write"
    assert {:ok, %{name: "lethe", scope: ^scope}} = ServiceTokens.verify(token)

    [st] = ServiceTokens.list()
    assert :ok = ServiceTokens.revoke(st.id)
    assert ServiceTokens.verify(token) == :error
  end

  test "create filters scopes to the supported vocabulary and rejects empty name/scope" do
    assert {:ok, %{scope: "food:read"}} = ServiceTokens.create("x", ["food:read", "bogus:scope"])
    assert {:error, _} = ServiceTokens.create("y", ["bogus:only"])
    assert {:error, _} = ServiceTokens.create("", ["food:read"])
  end

  test "set_scopes replaces a token's grant (filtered + sorted), effective on the next verify" do
    {:ok, %{token: token, id: id}} = ServiceTokens.create("lethe", ["food:read"])
    assert {:ok, %{scope: "food:read"}} = ServiceTokens.verify(token)

    assert {:ok, "food:read food:write"} =
             ServiceTokens.set_scopes(id, ["food:write", "food:read", "bogus:scope"])

    # same token string, new scope on the very next verify (no re-mint)
    assert {:ok, %{scope: "food:read food:write"}} = ServiceTokens.verify(token)

    # de-escalation works too
    assert {:ok, "food:read"} = ServiceTokens.set_scopes(id, ["food:read"])
    assert {:ok, %{scope: "food:read"}} = ServiceTokens.verify(token)
  end

  test "set_scopes rejects an empty/invalid-only scope set and an unknown id" do
    {:ok, %{id: id}} = ServiceTokens.create("x", ["food:read"])
    assert {:error, _} = ServiceTokens.set_scopes(id, [])
    assert {:error, _} = ServiceTokens.set_scopes(id, ["bogus:only"])
    assert {:error, _} = ServiceTokens.set_scopes(-1, ["food:read"])
  end

  test "revoke_if_scopes_current revokes only the exact reviewed grant" do
    {:ok, %{token: token, id: id}} =
      ServiceTokens.create("diagnostics", ["diagnostics:read"])

    assert {:error, :drift} =
             ServiceTokens.revoke_if_scopes_current(id, ["diagnostics:read", "mcp:read"])

    assert {:ok, %{scope: "diagnostics:read"}} = ServiceTokens.verify(token)
    assert {:ok, :revoked} = ServiceTokens.revoke_if_scopes_current(id, ["diagnostics:read"])
    assert :error = ServiceTokens.verify(token)
  end

  test "the approval executor applies a staged service-token scope change" do
    {:ok, %{token: token, id: id}} = ServiceTokens.create("n8n", ["food:read"])

    assert {:ok, %{"scope" => "food:read food:write"}} =
             Mcp.Approvals.Executor.run("console.set_service_token_scopes", %{
               "token_id" => to_string(id),
               "previous_scopes" => ["food:read"],
               "scopes" => ["food:read", "food:write"]
             })

    assert {:ok, %{scope: "food:read food:write"}} = ServiceTokens.verify(token)
  end

  test "the approval executor rejects stale service-token scope changes without overwriting newer state" do
    {:ok, %{token: token, id: id}} = ServiceTokens.create("n8n", ["food:read"])

    stale_payload = %{
      "token_id" => to_string(id),
      "previous_scopes" => ["food:read"],
      "scopes" => ["food:read", "email:send"]
    }

    assert {:ok, "food:write"} = ServiceTokens.set_scopes(id, ["food:write"])

    assert {:error, :drift} =
             Mcp.Approvals.Executor.run("console.set_service_token_scopes", stale_payload)

    assert {:ok, %{scope: "food:write"}} = ServiceTokens.verify(token)
  end

  test "the service-token scope executor requires a staged previous scope precondition" do
    {:ok, %{token: token, id: id}} = ServiceTokens.create("n8n", ["food:read"])

    assert {:error, :missing_precondition} =
             Mcp.Approvals.Executor.run("console.set_service_token_scopes", %{
               "token_id" => to_string(id),
               "scopes" => ["food:read", "email:send"]
             })

    assert {:ok, %{scope: "food:read"}} = ServiceTokens.verify(token)
  end

  test "an expired token does not verify" do
    {:ok, %{token: token}} =
      ServiceTokens.create("past", ["food:read"], expires_at: System.system_time(:second) - 1)

    assert ServiceTokens.verify(token) == :error
  end

  test "garbage / unknown / non-binary tokens do not verify" do
    assert ServiceTokens.verify("mcpt_nope") == :error
    assert ServiceTokens.verify("not-a-token") == :error
    assert ServiceTokens.verify(nil) == :error
  end

  test "the anubis validator resolves a service token to the same scoped claims shape as OAuth" do
    {:ok, %{token: token}} = ServiceTokens.create("n8n", ["food:write"])

    assert {:ok, claims} = AnubisValidator.validate_token(token, [])
    assert claims.scope == "food:write"
    assert claims.sub == "service:n8n"
    assert claims.client_id == "service:n8n"
    assert is_binary(claims.aud)

    assert {:error, _} = AnubisValidator.validate_token("mcpt_bad", [])
  end
end
