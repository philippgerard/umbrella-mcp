# umbrella-mcp

`umbrella-mcp` is a single-user Elixir/Phoenix umbrella that exposes one
OAuth-gated Model Context Protocol endpoint and one private-network operations
Console. Its integrations are implemented as bounded contexts inside one BEAM
node, with shared authorization, approvals, secrets, auditing, background jobs,
and cross-domain analysis.

[Versioned Wiki source](docs/wiki/Home.md) · [Published Wiki](../../wiki) ·
[Contributor guide](CONTRIBUTING.md) · [Security policy](SECURITY.md) ·
[Design source](DESIGN.md) · [Testing guide](TESTING.md) ·
[Working guide for coding agents and maintainers](AGENTS.md)

## Status and scope

This is one person's self-hosted system, published as-is, without a support or
stability promise.

- **Single owner and single tenant by design.** There are no user accounts,
  roles, or tenant isolation.
- **Not independently security-audited.** The design invariants below are
  enforced by code and tests in this repository; nobody outside the project has
  reviewed them.
- **The deployment files describe the maintainer's own deployment.** That covers
  `docker-compose.yml`, the CI deploy job, and `scripts/tailscale/`. Another
  setup needs its own TLS-terminating reverse proxy for the public endpoint and
  its own private route to the Console; see
  [Getting Started](docs/wiki/Getting-Started.md).
- **Integrations are optional** and stay disabled until configured. Two features
  need data the published code cannot load: the bank tools read a store that
  nothing in this repository fills, and the CIQUAL food table starts empty.
  Defaults reflect a European setup: EUR as the default portfolio currency,
  English and German text heuristics, and European food portions.
- **Bug reports are welcome.** Discuss a change in an issue before opening a
  pull request; see [CONTRIBUTING.md](CONTRIBUTING.md).
- **Report vulnerabilities privately** through the route in
  [SECURITY.md](SECURITY.md), never in a public issue.

## Repository shape

```text
apps/
  mcp/        # contexts, tools, persistence, auth, approvals, secrets, jobs
  mcp_web/    # OAuth and MCP HTTP transport, private operations Console
clients/
  apple_health_companion/ # native iPhone HealthKit exporter and tests
  beeper_bridge/          # Swift bridge core + native macOS menu-bar app target
docs/wiki/    # canonical source for the published GitHub Wiki
```

Each stateful context owns a dedicated SQLite repository and additive migrations.
`Mcp.Registry` is the authoritative tool catalog, while
`Mcp.Auth.Config.scopes_supported/0` is the authoritative MCP tool-scope vocabulary;
authorization-server metadata adds protocol-only capabilities separately.
The MCP surface is filtered per connection and fails closed when a tool has no
declared supported scope.

## Capability map

| Area | Contexts and surfaces |
|---|---|
| Core | time, MCP connection context, factorized simulated agent persona, privacy-safe provider diagnostics, request audit |
| Knowledge | logbook, Zettel notes, federated search, encrypted document vault |
| Wellbeing | health, mood, music, food |
| Place and chronology | timeline, environment, location |
| Planning | local todos, CalDAV, schedules, triggers |
| People | CardDAV contacts, personal CRM |
| Finance | local portfolio, Alpaca and Scalable brokerage, bank reads and curation over an externally populated store, federated finance |
| Communications | email and web search |
| Cross-domain analysis | daily factors, correlations, persisted pattern discovery |

Detailed behavior, setup, configuration, persistence, and scope/tool references
live in the Wiki rather than being duplicated here:

- [Architecture](docs/wiki/Architecture.md)
- [Getting Started](docs/wiki/Getting-Started.md)
- [Authentication and Scopes](docs/wiki/Authentication-and-Scopes.md)
- [Scope Reference](docs/wiki/Scope-Reference.md)
- [Tool Naming and Discovery](docs/wiki/Tool-Naming-and-Discovery.md)
- [Install the provider diagnostics skill for Codex or pi](apps/mcp/priv/skills/README.md)
- [Agent Persona](docs/wiki/Domain-Agent-Persona.md)
- [Cross-Domain Surfaces](docs/wiki/Cross-Domain-Surfaces.md)
- [Insights and Pattern Discovery](docs/wiki/Insights-and-Pattern-Discovery.md)
- [Configuration](docs/wiki/Configuration.md)
- [Persistence and Data Lifecycle](docs/wiki/Persistence-and-Data-Lifecycle.md)
- [Security Model](docs/wiki/Security-Model.md)
- [Console and Operations](docs/wiki/Console-and-Operations.md)
- [Troubleshooting and Recovery](docs/wiki/Troubleshooting-and-Recovery.md)

## Product surfaces

- A public Streamable HTTP MCP endpoint protected by OAuth access tokens or
  scoped service tokens.
- OAuth discovery, registration, authorization-code/PKCE, token, and provider
  callback endpoints; public authorization requests finish consent in the
  private Console.
- Narrow token-gated ingestion endpoints for supported out-of-band data.
- A Console endpoint that binds to loopback. Keeping it private depends on how
  the deployment publishes it; the maintainer's Compose file uses a
  private-network sidecar.
- An owner-only, read-only Inspector requiring a fresh passkey assertion.

See [Architecture](docs/wiki/Architecture.md) for the topology and
[Console and Operations](docs/wiki/Console-and-Operations.md) for the operator
surface.

## Design invariants

These are properties the code and tests enforce. They are not an assurance about
any particular deployment.

- Every MCP request is authenticated and scope-gated.
- Every tool declares at least one supported scope; startup fails otherwise.
- Sensitive effects are staged and content-bound before a fresh passkey approval,
  unless the owner has granted that connection a delegated policy for the tool
  through a fresh passkey ceremony. Caps, target lists, and expiry on a grant
  are optional; a grant without them auto-executes until revoked.
- OAuth consent for staged public authorization requests requires fresh WebAuthn
  once any passkey exists; that ceremony may grant the complete reviewed scope set,
  including sensitive scopes. Owner password is only the zero-passkey bootstrap path
  and cannot grant sensitive scopes.
- Scope sensitivity and per-action sensitivity remain separate controls.
- Cross-domain reads expose documented summaries rather than unrestricted joins.
- Raw records stay in their owning context unless a named surface documents a
  narrower disclosure.
- Credentials saved in Console Settings are encrypted at rest and write-only by
  default. The sole recovery exception is the stored Beeper ingest token: one
  fresh passkey may authorize a vault-keyed, short-lived, single-copy delivery
  whose redemption capability is released only to the originating Settings tab,
  without rotating the token. A value supplied only through the process
  environment is protected by that environment, not by the application.
- Persisted cross-domain patterns contain aggregate evidence, not raw notes,
  track names, place labels, exact coordinates, or provider payloads.

The complete threat model and recovery posture are documented in
[Security Model](docs/wiki/Security-Model.md),
[Approvals and Delegation](docs/wiki/Approvals-and-Delegation.md), and
[Troubleshooting and Recovery](docs/wiki/Troubleshooting-and-Recovery.md).

## Local development

CI builds and tests with Elixir 1.20.5 on Erlang/OTP 29.2. From the umbrella
root:

```bash
mix setup
mix phx.server
mix precommit
```

`mix phx.server` serves the public endpoint on `http://localhost:4000` and the
Console on `http://localhost:4001`, both bound to loopback. The Console login
asks only for a password; locally it is `devpassword`. That is a
development-only default from `config/config.exs`; production reads
`OWNER_PASSWORD` and refuses to start when it is missing or blank.

Run targeted commands from `apps/mcp` or `apps/mcp_web` when working inside one
application. Tests use isolated SQLite sandboxes and replace outbound providers
through bounded seams; they do not require live credentials or network access.
Run them inside a Git clone: the publication privacy check lists files through
Git and fails in a source archive without a repository.
See [TESTING.md](TESTING.md) for the test architecture and CI contract.

## Documentation ownership

- Application code, configuration, migrations, and tests are authoritative for
  behavior.
- `docs/wiki/` is the canonical source for the published GitHub Wiki.
- The remote Wiki is a generated publication target and should not be edited
  independently.
- [CONTRIBUTING.md](CONTRIBUTING.md) is the contributor guide.
  [AGENTS.md](AGENTS.md) is the working guide for coding agents and
  maintainers; it defines which code changes require corresponding Wiki updates
  and the privacy rules for public documentation.
- [DESIGN.md](DESIGN.md) remains the repository-local source of truth for Console
  product and interaction decisions.
- [TESTING.md](TESTING.md) remains the repository-local source of truth for test
  patterns and CI behavior.
- [apps/mcp/README.md](apps/mcp/README.md) and
  [apps/mcp_web/README.md](apps/mcp_web/README.md) describe their local module and
  transport boundaries.

Publication and validation instructions are in
[docs/wiki/README.md](docs/wiki/README.md). That maintainer file is intentionally
excluded from the published Wiki.

## License

Apache-2.0; see [LICENSE](LICENSE). Third-party notices are in
[NOTICE](NOTICE) and [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md).

The names of integrated products and services, such as Beeper, Apple Health,
WHOOP, and Withings, are trademarks of their respective owners. This project is
independent and is not affiliated with or endorsed by any of them.
