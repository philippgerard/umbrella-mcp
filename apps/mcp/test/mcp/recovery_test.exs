defmodule Mcp.RecoveryTest do
  @moduledoc "Break-glass passkey reset: clears all credentials + revokes all delegated policies."
  use ExUnit.Case, async: false

  alias Mcp.Repos.Auth
  alias Mcp.Repos.Approvals
  alias Mcp.Approvals.Policy

  setup do
    a = Ecto.Adapters.SQL.Sandbox.start_owner!(Auth, shared: true)
    b = Ecto.Adapters.SQL.Sandbox.start_owner!(Approvals, shared: true)

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.stop_owner(a)
      Ecto.Adapters.SQL.Sandbox.stop_owner(b)
    end)

    :ok
  end

  test "reset_passkeys removes every credential and revokes every delegated policy" do
    {:ok, _} =
      %Mcp.Auth.WebauthnCredential{}
      |> Ecto.Changeset.change(%{
        credential_id: "c1",
        public_key: :erlang.term_to_binary(%{}),
        aaguid: "0",
        sign_count: 0,
        created_at: System.system_time(:second)
      })
      |> Auth.insert()

    {:ok, _} =
      Policy.create(%{
        "connection_id" => "conn",
        "tool" => "alpaca.cancel_order",
        "constraints" => %{"daily_count_cap" => 1},
        "expires_at" => Policy.now() + 86_400,
        "created_by" => "webauthn:test"
      })

    assert Mcp.Webauthn.enrolled?()
    assert Policy.active_policy("conn", "alpaca.cancel_order")

    assert %{"passkeys_removed" => 1, "policies_revoked" => 1} = Mcp.Recovery.reset_passkeys()

    # Back to the bootstrap state: no keys, no standing auto-execution authority.
    refute Mcp.Webauthn.enrolled?()
    refute Policy.active_policy("conn", "alpaca.cancel_order")
  end
end
