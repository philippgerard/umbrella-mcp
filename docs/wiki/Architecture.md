# Architecture

## System overview

<code>umbrella-mcp</code> is a two-application Phoenix umbrella:

~~~text
apps/
  mcp/      domain contexts, repositories, MCP tools, auth, approvals, secrets
  mcp_web/  public HTTP/OAuth/MCP transport and private-network Console
~~~

The applications run in one release and one BEAM node. Contexts can call each
other through explicit public functions, but stateful contexts retain their own
SQLite repository and schema.

~~~mermaid
flowchart LR
  Client[MCP clients] --> Public[Public Phoenix endpoint]
  Public --> Edge[Pre-body edge gate]
  Edge --> Parsers[Path-bounded body parsers]
  Parsers --> Auth[Router and scope boundary]
  Auth --> Anubis[Anubis MCP server]
  Anubis --> Registry[Tool registry and scopes]
  Registry --> Contexts[Bounded contexts]

  Owner[Owner over private network] --> Console[Loopback Console endpoint]
  Console --> AuthStore[Connections and service tokens]
  Console --> Approvals[Passkeys and approvals]
  Console --> Settings[Encrypted settings]
  Console --> Inspector[Curated read-only inspector]

  Contexts --> Repos[Per-context SQLite repositories]
  SettingsStore[Encrypted Settings store] --> BootBarrier[Fail-closed boot barrier]
  BootBarrier --> Contexts
  Contexts --> Oban[Oban Lite queues and cron]
  Contexts --> Providers[Finch-backed providers]
~~~

## Public endpoint

The public endpoint serves:

- <code>/mcp</code>,
- OAuth authorization request intake, token, and registration endpoints,
- RFC-style authorization-server and protected-resource discovery,
- provider OAuth callbacks,
- bounded token-gated upload, location, Apple Health companion-ingest, and CRM
  chat-metadata routes,
- health and readiness routes.

Every <code>/mcp</code> request must provide a bearer. Network position does not
replace authentication.

Before endpoint-level body parsing, a cheap edge gate rejects invalid
<code>Content-Length</code> headers and declared-oversize bodies, applies the
existing per-IP limits to body-bearing OAuth and ingestion routes, and
authenticates protected MCP, document, food photo, location, Apple Health, and
CRM chat-metadata requests.
Requests without a declared length remain subject to the parser's streaming
length limit. The default parser ceiling is 8 MB; only
<code>/upload-document</code> receives the 50 MB document ceiling, and it accepts
multipart parsing only, with at most 1 MB of form fields and part headers next to
the file. Decoding a JSON body above 250 kB is also bounded in
memory: it runs in a separate process whose heap is limited to 4,000,000 words
(32 MB), and a body that needs more is answered with 413. The two authenticated
routes that take dense JSON near the length ceiling,
<code>POST /health/apple/batches</code> and <code>/mcp</code>, have a limit of
64,000,000 words instead, applied to bodies above 4 MB; smaller bodies on those
two routes are decoded without a separate limit. CRM chat batches are capped at 512,000 raw JSON bytes;
the non-mutating preflight route is capped at 4,096 raw JSON bytes and uses an
independent 64-request/minute per-IP budget that covers the maximum 32-lane
destination-recovery call pattern. Writer-lease coordination has its own 4,096-byte
ceiling and 30-request/minute per-IP budget.

This early gate reduces work performed for unauthorized or oversized input; it
does not replace routing authority. Router pipelines repeat the route-specific
credential and scope checks. A successful early rate-limit decision is marked
on the connection so the matching router pipeline does not charge the same
request twice.

The public authorization endpoint validates client, redirect, PKCE, and scope
inputs, stores a short-lived single-use request in the auth database, and
redirects the browser to the private Console for consent. Codes are minted only
after Console consent completes.

## Console endpoint

The Console is a separate Phoenix endpoint:

- separate router and cookie,
- bound to loopback in production,
- published through a private-network access layer,
- authenticated with an owner session for normal operator pages,
- responsible for OAuth consent on staged public authorization requests,
- protected further by fresh passkey ceremonies for sensitive actions,
- protected by a separate 15-minute Inspector step-up window for curated raw-data inspection.

The reverse proxy routes only the public endpoint. The Console is not intentionally exposed
to the public network.

## Bounded contexts

Each domain owns:

- its data model and repository when stateful,
- its provider adapters,
- its public domain API,
- its tool components,
- its configuration and test seams.

Cross-domain modules federate through those public APIs. They do not open arbitrary
databases or erase provenance.

Health's provider-neutral ingestion foundation makes this provenance explicit:
the transport source, original producer/device, immutable source-object
revision, typed fact, and derived daily projection are separate layers. Batch
acceptance is distinct from successful projection, and the internal resolver
reports conflicts instead of applying a global provider ranking. Existing
consumers remain on their compatibility reads during staged migration. WHOOP
and Withings already enter this foundation before their transactional
compatibility rows change; provider cursors advance only after projection.
Apple companion batches are accepted through a write-only endpoint and projected
asynchronously into the foundation, but intentionally have no compatibility
projection or existing-consumer visibility yet. They use one server-owned logical
Apple connection and retain the pseudonymous installation only as batch transport
lineage; producer and device provenance remain independent. Samples that cannot
safely become typed facts remain immutable evidence rather than completeness or
zero-value claims. See
[Health Ingestion Architecture](Health-Ingestion-Architecture).

CRM chat metadata follows a smaller projection boundary. A separately
authenticated write-only route accepts only absolute daily direct-chat
timestamps and direction counts; a second route returns the closed contract and
advisory lane sequence without mutating CRM state; and a third coordinates one
destination-wide fenced writer with a server-time lease and monotonic epoch.
Lease transitions and nonduplicate batch admission are serialized in immediate
CRM transactions. Provider installation,
account, batch, and peer identifiers become domain-separated HMAC values before
storage. External
identities stay undisclosed candidates until owner review against a complete
CardDAV view; only confirmed links enter CRM reads and cadence. The server does
not read Beeper Desktop itself. The repository's fixture-capable Swift bridge
core implements bounded loopback Desktop API reads and filtering to the closed
metadata schema. Its native Xcode menu-bar app provides write-only
configuration, explicit activation, active/standby lease maintenance, serialized
scheduling, aggregate status, reset, and launch-at-login controls. The current app is not a
Developer-ID-signed, notarized, or distributed production client.
Content-bearing responses
necessarily enter the core's process memory, but content fields are not
intentionally modeled, logged, persisted, or uploaded. Encrypted local state
retains a random per-installation writer grant, exact current and superseded
outbox bytes with frozen fences, and bounded synchronization metadata, including
the raw identifiers, profile hints, and message/chat metadata index the bridge
needs. A new epoch forces full bounded reconciliation before replacement bytes
are published; the server independently rejects unknown keys and has no dedicated
content field. The fixed plain-HTTP IPv4 loopback source constrains routing but
does not cryptographically authenticate which local process owns the port; this
explicitly accepted local-threat boundary remains a separate production gate,
as do the exact signed-build privacy review and controlled canary.

### Persona as a bounded context

Persona owns simulated presentation state for logical project agents in its own
<code>persona.db</code>. The state key is a canonical project-agent slug, not an
OAuth subject or client id. This lets one authenticated connection select
separate Persona, Zettel, and Logbook namespaces without confusing project
context with authorization.

The first read on a local date creates one deterministic, versioned daily
snapshot. V2 adds an additive five-facet composition and a persisted active or
inactive multi-day episode chapter. Four stored local-time phases, fixed
rituals, and explicit typed signals are projected into the current effective
axes and response guidance. Generation is local and prompt-free: it has no
provider, LLM, conversation-content, or Oban dependency. Existing V1 rows stay
V1.

<code>mcp.get_context</code> federates the current Persona only when
<code>persona:read</code> is granted and a logical agent can be resolved. Direct
Persona reads and typed overlay writes use their own scopes. A Persona signal
named after calendar, todos, weather, or tone is an explicit local marker, not a
cross-context read. All returned behavior is advisory and cannot modify the
authorization, approval, accuracy, safety, or task-completion paths. See
[Agent Persona](Domain-Agent-Persona).

## Tool registration

<code>Mcp.Registry</code> is the source of truth for registered tool modules.
At startup it asserts that every tool declares at least one scope. The
application refuses to boot if a registered tool would otherwise become
allow-all through an empty scope list.

<code>Mcp.Server</code> registers the modules as Anubis components and supplies
the sanitized wire name. See [Tool Naming and Discovery](Tool-Naming-and-Discovery).

## Persistence model

Production stores context databases below the configured <code>DATA_DIR</code>.
SQLite uses WAL mode. Oban uses its own
<code>oban.db</code> through the Lite engine.

Important properties:

- one repository per domain or shared substrate,
- additive, forward-only migrations,
- adopted legacy SQLite stores retain their live column layout,
- raw source payloads remain in their owning database,
- Health retains immutable provider revisions and raw envelopes in
  <code>health.db</code>; cross-domain readers receive only typed projections and
  bounded provenance,
- Persona retains only generated agent profiles, daily snapshots, V2
  compositions, episode plans, and typed ritual/signal history; it consumes no
  conversation or provider payload,
- the shared Sync Diagnostics substrate retains only redacted, bounded
  failed/partial run metadata and no successful-run log,
- federated pattern persistence separates durable queue receipts, immutable
  aggregate run evidence, and the canonical candidate projection rather than
  storing source rows,
- encrypted document originals use a dedicated nested volume and a separate key.

See [Persistence and Data Lifecycle](Persistence-and-Data-Lifecycle).

## Settings startup barrier

Runtime environment values are only the fallback layer for cataloged Settings.
After repositories and migrations are ready, a synchronous supervision-tree
barrier reads every encrypted Settings row, validates its catalog/type, decrypts
it, normalizes typed fallbacks, and applies the effective values to application
configuration. Only then may later outbound-provider, automation, and
MCP-serving children start.

An unreadable database, decryption failure, unknown stored setting, or malformed
typed value stops the barrier and aborts application startup. The system does
not continue with environment-derived values that differ from stored owner
intent. This ordering also prevents a startup race in which a provider or
automation process could briefly observe fallback configuration before the
encrypted override was loaded.

## Background work

Oban provides:

- the default queue for short operational jobs,
- a bounded documents queue for OCR/classification,
- a serialized music queue for synchronization/backfill,
- a serialized terminology queue for unresolved mood and symptom labels,
- cron-driven provider synchronization,
- scheduled prompts,
- trigger evaluation and firing,
- approval expiry and audit verification,
- weekly Insights discovery.

Workers that can overlap declare uniqueness including suspended jobs where
required.

## Provider boundary

Outbound HTTP is standardized on Finch through <code>Mcp.Finch</code>. Contexts
place provider calls behind injectable functions or behaviours so tests remain
hermetic. Provider failures are generally shaped as a source-specific
unavailable/error result instead of collapsing an unrelated federated response.
When ordinary Finch request telemetry would contain credentials or provider
records, the Scalable telemetry-private path checks an HTTP/1 connection out of
the named Finch pool and drives that checked-out connection without emitting
request, send, receive, or response-accumulator telemetry. Safe connection
lifecycle telemetry and bounded pool metrics remain available.

Scalable Capital is an outbound hosted-MCP provider rather than another local MCP
server namespace. Its OAuth and Streamable HTTP requests use that telemetry-private
branch, authenticate with an encrypted OAuth bearer obtained through DCR and S256
PKCE, and start one bounded client session per operation. Pagination remains
within that session, redirects are rejected at the fixed provider boundary, the
whole operation has a 60-second deadline, and streamed responses stop at 10 MiB.
The private transport admits at most 16 concurrent requests, providing explicit
back-pressure alongside the Scalable Finch pool's matching 16-connection bound.
Hosted discovery supplies runtime schemas only after authorization; a fixed
local 18-name allowlist, not remote annotations, decides what can execute.
Eleven hosted mutations and order operations remain outside the local Registry.

## Shared substrates

| Substrate | Responsibility |
|---|---|
| Auth | OAuth clients, codes, access/refresh tokens, service tokens, passkeys |
| Approvals | Pending sensitive effects, delegated policies, content binding |
| Audit | Hash-chained security audit records |
| Secrets | Encrypted runtime override layer |
| LLM gateway | Internal provider routing and cost ledger |
| Oban | Durable queues and cron |
| Request log | Non-blocking MCP call observability |
| Triggers | Cross-context event and condition rules |

## Design boundaries

- The LLM gateway is internal; there are no <code>llm.*</code> MCP tools.
- Subscription OAuth is not used for LLM providers.
- The finance aggregate does not fabricate cross-currency totals.
- Knowledge requires <code>vault:read</code> before searching vault text.
- Timeline and Insights document their broad federated disclosure explicitly.
- Passkey login and passkey approval are distinct ceremonies.
