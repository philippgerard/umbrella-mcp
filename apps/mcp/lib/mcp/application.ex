defmodule Mcp.Application do
  @moduledoc false
  use Application

  @impl true
  def start(_type, _args) do
    # Anubis includes the full request context in transport-detail logs when a
    # session call times out. Keep its useful summary and failure category, but
    # replace the detail before Logger handlers can persist request credentials.
    Mcp.LogSanitizer.install!()

    # Fail-closed: refuse to boot if any MCP tool is missing required scopes,
    # or if the operator's cron ACTIONS allowlist is malformed JSON.
    Mcp.Registry.assert_scopes!()
    Mcp.Cron.Actions.validate!()

    Supervisor.start_link(children(), strategy: :one_for_one, name: Mcp.Supervisor)
  end

  @doc false
  def children do
    [
      # Passkey login and fresh step-up challenges are server-side, single-use,
      # and session-bound.
      Mcp.Security.StepUpChallenges,
      # Active Inspector windows are server-side authority; signed cookie fields
      # alone never grant access and copied old cookies can be revoked.
      Mcp.Security.InspectorGrants,
      # A fresh passkey may authorize one transient copy of the stored Beeper
      # ingest token. The registry contains metadata only and drops authority on
      # disconnect, session rotation, expiry, redemption, or node restart.
      Mcp.Security.SecretRevealGrants,
      # Auth-endpoint rate limiter / lockout (ETS); started before HTTP serves.
      Mcp.Security.RateLimiter,
      Mcp.Repos.Auth,
      Mcp.Repos.Oban,
      Mcp.Repos.Logbook,
      Mcp.Repos.Zettel,
      Mcp.Repos.Health,
      Mcp.Repos.Music,
      Mcp.Repos.Mood,
      Mcp.Repos.Persona,
      Mcp.Repos.Insights,
      Mcp.Repos.Environment,
      Mcp.Repos.Todos,
      Mcp.Repos.Parqet,
      Mcp.Repos.Scalable,
      Mcp.Repos.Cron,
      Mcp.Repos.Approvals,
      Mcp.Repos.Llm,
      Mcp.Repos.Food,
      Mcp.Repos.Email,
      Mcp.Repos.Bank,
      Mcp.Repos.Crm,
      Mcp.Repos.Documents,
      Mcp.Repos.Triggers,
      Mcp.Repos.Audit,
      Mcp.Repos.SyncDiagnostics,
      Mcp.Repos.Secrets,
      # Secrets-store vault (AES-256-GCM); no DB dep, started before the store is used.
      Mcp.Vault,
      {Ecto.Migrator, repos: Application.fetch_env!(:mcp, :ecto_repos), skip: skip_migrations?()},
      # Normalize abandoned `in_flight` SMTP claims before Console/MCP traffic
      # can offer reconciliation. Exact persisted process ownership keeps a
      # still-running one-shot attempt hidden across an application-only restart.
      Mcp.Email.SendClaimBoot,
      # A VTODO executor exception or application interruption must not leave its
      # diagnostic row looking live forever. Recovery changes only the Todo
      # ledger; consumed approval effects remain single-use and are never replayed.
      Mcp.Todos.SyncRunBoot,
      # Synchronous boot barrier: stored Settings must replace env-derived config
      # before any process can make an outbound request, execute automation, or
      # serve MCP traffic. A read/decrypt failure aborts application startup.
      Mcp.Secrets.Boot,
      # MCP request-log writer (serializes inserts + opportunistic pruning); starts
      # after the migrator so the audit table exists before the first tool call.
      Mcp.RequestLog,
      {DNSCluster, query: Application.get_env(:mcp, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: Mcp.PubSub},
      {Finch,
       name: Mcp.Finch,
       pools: %{
         # WHOOP access and rotating-token requests are roughly 15 minutes apart.
         # Discard an idle HTTP/1 connection before the next checkout so a silent
         # intermediary timeout cannot turn a one-use refresh into a lost response.
         "https://api.prod.whoop.com" => [conn_max_idle_time: 5 * 60_000],
         # Secret-bearing Scalable traffic checks out this real Finch HTTP/1 pool
         # through a telemetry-private request seam. Pool metrics remain available
         # for readiness and saturation diagnostics without exposing payloads.
         "https://mcp.scalable.capital" => Mcp.Finch.PrivateHTTP.pool_options()
       }},
      {Task.Supervisor, Mcp.Finch.PrivateHTTP.task_supervisor_options()},
      # Live OpenRouter model catalog (24h cache) for the Console model picker.
      Mcp.Llm.Models,
      # TTL read-cache for the CardDAV contacts fetch (public ETS; disabled at TTL 0).
      Mcp.Contacts.Cache,
      {Task.Supervisor, name: Mcp.Crm.DirectorySnapshot.TaskSupervisor},
      # Strict-success-only, short-lived CardDAV snapshot shared by CRM list/search/detail reads.
      Mcp.Crm.DirectorySnapshot,
      {Oban, Application.fetch_env!(:mcp, Oban)},
      # The MCP server (anubis Streamable HTTP). `start: true` forces session/
      # registry init even when the Phoenix HTTP server isn't running in-process
      # (e.g. ExUnit ConnTest with server: false). `authorization` plugs our
      # opaque-token validator into anubis so tools/list is scope-filtered and
      # tools/call is scope-denied per connection (§10.0).
      {Mcp.Server,
       transport: {:streamable_http, start: true},
       authorization: [
         authorization_servers: [Mcp.Auth.Config.issuer()],
         resource: Mcp.Auth.Config.resource(),
         scopes_supported: Mcp.Auth.Config.scopes_supported(),
         validator: {Mcp.Auth.AnubisValidator, []}
       ]}
    ]
  end

  defp skip_migrations?() do
    # In a release, RELEASE_NAME is set and migrations run on boot.
    System.get_env("RELEASE_NAME") == nil
  end
end
