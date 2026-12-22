# umbrella-mcp

<code>umbrella-mcp</code> is a single-user Elixir/Phoenix system that exposes one
OAuth-gated Model Context Protocol endpoint and one private-network-only operations
Console. It combines many personal-data integrations as bounded contexts inside
one BEAM node while keeping their persistence, credentials, and authorization
boundaries explicit.

It is one person's self-hosted system, published as-is: single owner and single
tenant by design, with no user accounts or tenant isolation. Integrations are
optional and stay disabled until configured. The repository's
<code>README.md</code> states the full status and scope, and
<code>SECURITY.md</code> gives the private route for reporting a vulnerability.

## Start here

- New operator: [Getting Started](Getting-Started)
- System shape: [Architecture](Architecture)
- Factorized simulated daily agent state: [Agent Persona](Domain-Agent-Persona)
- Client authorization: [Authentication and Scopes](Authentication-and-Scopes)
- Complete grant catalog: [Scope Reference](Scope-Reference)
- Cross-context behavior: [Cross-Domain Surfaces](Cross-Domain-Surfaces)
- Pattern discovery: [Insights and Pattern Discovery](Insights-and-Pattern-Discovery)
- Threat model and controls: [Security Model](Security-Model)
- Runtime settings: [Configuration](Configuration)
- Day-to-day administration: [Console and Operations](Console-and-Operations)
- Failure recovery: [Troubleshooting and Recovery](Troubleshooting-and-Recovery)

## Product surfaces

| Surface | Exposure | Purpose |
|---|---|---|
| <code>https://&lt;public-host&gt;/mcp</code> | Public internet, bearer required | Streamable HTTP MCP transport |
| OAuth endpoints and discovery documents | Public internet | Dynamic client registration, staged authorization request intake, token exchange, refresh |
| Health/readiness endpoints | Public internet | Deployment health and readiness checks |
| Out-of-band intake, preflight, and writer-coordination endpoints | Public internet, dedicated bearer/token | Bounded route-specific ingestion, non-mutating bridge setup, and fenced-writer coordination |
| Console | Private-network only | Connections, scopes, approvals, data sources, documents, patterns, settings, audit, security |
| Inspector | Private-network only plus fresh passkey | Curated, read-only inspection of allowlisted records and logical assets |

## Design invariants

These are properties the code and tests enforce. They are not an assurance about
any particular deployment, and the project has not been independently audited.

- Every MCP request carries an OAuth access token or service token.
- Public OAuth authorization requests finish consent in the private Console.
- Every tool declares at least one scope; startup fails if a tool is scopeless.
- Persona can color presentation only; it never changes accuracy, safety,
  authority, respect, or task completion.
- Sensitive effects are content-bound and approval-gated unless a
  passkey-granted delegation for that connection and tool permits
  auto-execution. Caps, target lists, and expiry on a grant are optional; a
  grant without them auto-executes until revoked.
- Scope sensitivity and per-action sensitivity are separate concepts.
- Each stateful context owns a dedicated SQLite repository.
- Federated reads expose documented summaries, not unrestricted joins.
- Raw personal records remain in their owning context unless a specific surface
  explicitly documents otherwise.
- Application secrets saved in Console Settings are encrypted at rest and
  write-only by default. The sole recovery exception is the stored Beeper
  ingest token, whose
  short-lived single-copy flow requires a fresh passkey and the originating live
  Settings tab.
- The Console is a separate loopback-bound endpoint. Publishing it only through
  a private-network access layer is a deployment requirement, not something the
  application can enforce.

## Domain map

| Area | Contexts |
|---|---|
| Core | time, mcp, persona |
| Knowledge | logbook, zettel, knowledge, vault |
| Wellbeing | health, mood, music, food |
| Place and chronology | timeline, environment, location |
| Planning | todo, caldav, cron, triggers |
| People | contacts, crm |
| Finance | parqet, alpaca, scalable, finance, bank |
| Communications and search | email, kagi |
| Cross-domain analysis | insights |

The MCP surface is generated from the runtime registry. Tool descriptions are
derived from each tool module's module documentation and are visible through MCP
discovery and Console → Tools.

## Documentation status

This Wiki is published from the repository's version-controlled
<code>docs/wiki/</code> source. It describes the behavior of the code, operating
constraints, and security boundaries. It intentionally does not contain live
credentials, owner data, provider payloads, database contents, or private
infrastructure identifiers.
