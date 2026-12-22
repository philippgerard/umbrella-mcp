defmodule Mcp.Auth.Config do
  @moduledoc """
  Central derivation of OAuth issuer / resource identifiers and the two discovery
  documents (RFC 8414 authorization-server metadata + RFC 9728 protected-resource
  metadata). Everything derives from `McpWeb.Endpoint.url/0` so the issuer always
  equals the public URL EXACTLY (issuer/resource mismatch silently breaks
  connectors after auth).
  """

  # Per-connection scope vocabulary (service:action). A tool declares the scopes
  # it requires; anubis filters tools/list + denies tools/call accordingly.
  @scopes [
    "time:read",
    "mcp:read",
    "diagnostics:read",
    "logbook:read",
    "logbook:write",
    "zettel:read",
    "zettel:write",
    "health:read",
    "health:log",
    "health:write",
    "music:read",
    "mood:read",
    "mood:write",
    "persona:read",
    "persona:write",
    "parqet:read",
    "parqet:write",
    "cron:read",
    "cron:write",
    "kagi:read",
    "knowledge:read",
    "timeline:read",
    "environment:read",
    "location:write",
    "todo:read",
    "todo:write",
    "insights:read",
    "insights:write",
    "cal:read",
    "cal:write",
    "contacts:read",
    "contacts:write",
    "crm:read",
    "crm:write",
    "vault:read",
    "vault:write",
    "triggers:read",
    "triggers:write",
    "alpaca:read",
    "alpaca:trade",
    "scalable:read",
    "scalable:write",
    "finance:read",
    "food:read",
    "food:write",
    "email:read",
    "email:write",
    "email:send",
    "bank:read",
    "bank:write"
  ]

  @protocol_scopes ["offline_access"]

  def scopes_supported, do: @scopes
  def authorization_scopes_supported, do: @protocol_scopes ++ @scopes

  @doc """
  Scopes whose ADDITION to a connection/token confers high authority and must
  be passkey-approved before it takes effect (owner decision; removing a scope
  is always allowed — de-escalation needs no ceremony). This is the single
  source of truth for factor-aware initial consent, grant-time staging on the
  Connections page, AND the sensitive badge on the Tools page — display and
  enforcement must never disagree.
  Every scope in the aggregate finance namespace and in each configured finance
  source's authorization namespace is sensitive because it grants access to
  financial data or mutations. Built-in namespaces remain sensitive regardless
  of runtime adapter configuration; future source ids and `read_scope/0`
  namespace overrides are added automatically.
  :trade / :send additions are defense-in-depth around their per-action gates.
  mood:* is listed wholesale because both the raw observations and their
  aggregates are unusually sensitive personal data.
  `diagnostics:read` is explicitly sensitive because it federates provider
  lifecycle state and retained failed/partial run history across integrations.

  Other aggregate scopes INHERIT sensitivity from the per-context scopes whose
  data they federate: `timeline:read` exposes bank summaries and `insights:read`
  exposes mood-derived aggregates, so each must be exactly as hard to grant as
  its sensitive upstream scope.
  """
  def sensitive_scope?(s),
    do:
      base_sensitive?(s) or financial_scope?(s) or
        Enum.any?(upstream_scopes(s), &base_sensitive?/1)

  defp base_sensitive?(s),
    do:
      s == "diagnostics:read" or String.ends_with?(s, ":trade") or
        String.ends_with?(s, ":send") or
        String.starts_with?(s, "bank:") or String.starts_with?(s, "mood:")

  defp financial_scope?(scope) do
    case scope_namespace(scope) do
      nil ->
        false

      namespace ->
        namespace == "finance" or namespace in Mcp.Finance.authorization_scope_namespaces()
    end
  end

  defp scope_namespace(scope) do
    case String.split(scope, ":", parts: 2) do
      [namespace, action] when namespace != "" and action != "" -> namespace
      _ -> nil
    end
  end

  # The per-context read scopes an aggregate scope's data derives from. Source
  # lists and scope callbacks are pure (module attributes / config, no I/O).
  defp upstream_scopes("timeline:read"), do: Enum.map(Mcp.Timeline.sources(), &(&1 <> ":read"))
  defp upstream_scopes("insights:read"), do: Enum.map(Mcp.Insights.sources(), &(&1 <> ":read"))
  defp upstream_scopes("insights:write"), do: Enum.map(Mcp.Insights.sources(), &(&1 <> ":read"))
  defp upstream_scopes(_), do: []

  def issuer do
    (Application.get_env(:mcp, :public_url) || "http://localhost:4000")
    |> String.trim_trailing("/")
  end

  def resource, do: issuer() <> "/mcp"
  def acceptable_audiences, do: [resource(), issuer()]

  def access_ttl, do: 3_600
  def refresh_ttl, do: 60 * 60 * 24 * 30
  def refresh_reuse_grace_seconds, do: 10
  def code_ttl, do: 600

  def owner_username, do: owner()[:username] || "owner"
  def owner_password, do: owner()[:password]
  defp owner, do: Application.get_env(:mcp, :owner, [])

  def authorization_server_metadata do
    iss = issuer()

    %{
      "issuer" => iss,
      "authorization_endpoint" => iss <> "/oauth/authorize",
      "token_endpoint" => iss <> "/oauth/token",
      "registration_endpoint" => iss <> "/oauth/register",
      "scopes_supported" => authorization_scopes_supported(),
      "response_types_supported" => ["code"],
      "response_modes_supported" => ["query"],
      "grant_types_supported" => ["authorization_code", "refresh_token"],
      "token_endpoint_auth_methods_supported" => ["none"],
      "code_challenge_methods_supported" => ["S256"]
    }
  end

  def protected_resource_metadata do
    %{
      "resource" => resource(),
      "authorization_servers" => [issuer()],
      "scopes_supported" => scopes_supported(),
      "bearer_methods_supported" => ["header"]
    }
  end
end
