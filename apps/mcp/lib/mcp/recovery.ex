defmodule Mcp.Recovery do
  @moduledoc """
  Break-glass recovery for the passkey (WebAuthn) tier (§13.2 lockout escape).

  Enrolling or removing a passkey requires proving possession of an EXISTING one
  (a step-up assertion) once any is enrolled, and the §13.5 approval ceremony
  cannot run with zero credentials. So losing every passkey makes the sensitive
  tier unrecoverable from the Console UI *by design* — the step-up has no key to
  satisfy it. This is the deliberate escape hatch, gated by HOST/deploy access
  (SSH / the Dokploy terminal) — a factor a network attacker (a scoped MCP
  client, or a peer that reaches the Console port) does NOT have.

  Run it in the release from the host:

      bin/mcp eval "Mcp.Recovery.reset_passkeys() |> IO.inspect()"

  (or `docker exec <container> /app/bin/mcp eval "..."`). It removes every
  enrolled passkey AND revokes every delegated auto-execution policy — so a policy
  granted while a passkey existed can't keep auto-running key-free after the reset
  — returning the node to the bootstrap state: log in with the owner password and
  enroll two fresh passkeys (a platform key + a roaming backup).
  """
  require Logger

  @doc "Clear all passkeys + revoke all delegated policies. Returns a summary map."
  @spec reset_passkeys() :: %{required(String.t()) => non_neg_integer()}
  def reset_passkeys do
    creds = Mcp.Webauthn.delete_all()
    policies = Mcp.Approvals.Policy.revoke_all()

    safe_audit("passkeys_reset", "creds_removed=#{creds} policies_revoked=#{policies}")

    Logger.warning(
      "[recovery] break-glass passkey reset: removed #{creds} passkey(s), " <>
        "revoked #{policies} delegated policy(ies)"
    )

    %{"passkeys_removed" => creds, "policies_revoked" => policies}
  end

  defp safe_audit(event, target) do
    Mcp.Approvals.console_audit("break-glass", event, target)
  rescue
    _ -> :ok
  end
end
