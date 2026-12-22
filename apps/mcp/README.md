# mcp — the domain app

The domain half of the umbrella: the bounded contexts, the MCP tools, and the
shared cross-cutting services (auth, the approval gate, secrets, the LLM gateway,
the request log). No HTTP lives here — `apps/mcp_web` wires the transport.
See the umbrella **[../../README.md](../../README.md)** for the big picture and
**[../../AGENTS.md](../../AGENTS.md)** for the working guide for coding agents
and maintainers (conventions + gotchas).
Detailed domain, scope, persistence, and cross-domain behavior lives in the
versioned **[Wiki source](../../docs/wiki/Home.md)**.

Module documentation and comments that mention "the earlier TypeScript server"
or "the predecessor" refer to the separate single-purpose servers this umbrella
replaced. Those predecessors were private and are not published; the notes are
provenance only.

## Layout

```
lib/mcp/
  <ctx>.ex, <ctx>/        # one bounded context per domain/integration;
                          #   see docs/wiki/Architecture.md for the domain map
  tools/<ctx>_tools.ex    # grouped anubis components for compact contexts
  tools/<ctx>/*.ex        # one-module-per-file tools for larger contexts
  registry.ex             # static list of tool modules (source of truth) +
                          #   the fail-closed boot scope assertion
  server.ex               # MCP server for session-era and stateless clients
  auth/                   # OAuth 2.1 provider, scopes, service tokens, validator
  approvals/              # stage→passkey→execute gate, executor, exact targets
  secrets.ex, secrets/, vault.ex
                          # encrypted credentials + typed settings + boot barrier
  persona.ex, persona/    # factorized daily state + episodes, rituals, typed signals
  llm*.ex                 # internal-only OpenRouter gateway + cost ledger
  insights/               # aggregate feature matrix, statistical v2,
                          #   immutable evidence ledger + queued weekly scans
  data_sources.ex, provider.ex, providers/   # the Data Sources registry + adapters
  repos/<ctx>.ex          # one Ecto SQLite repo per context
priv/skills/               # installable client skills served over MCP
priv/repos/<ctx>/migrations/   # additive migrations; adopt-in-place where required
```

`Mcp.Secrets` stores raw-string credentials and versioned typed runtime settings
in the same encrypted override catalog. `Mcp.Secrets.Boot` applies stored values
after migrations and before outbound, automation, or MCP consumers; malformed or
undecryptable stored state fails startup. Environment home is separate: one
canonical place is persisted in `environment.db` after a reviewable candidate
selection.

Secret values remain write-only by default. The only recoverable catalog entry
is the encrypted-store `beeper.ingest_token`: its value-free
`console.reveal_secret` action binds a vault-keyed exact stored revision and can
authorize one short-lived, origin-capability delivery after a fresh passkey.
Environment fallback values must first be copied unchanged into the encrypted
store with the existing import operation.

## Simulated agent Persona

`Mcp.Persona` materializes one deterministic local snapshot per logical
project-agent slug and local date in `persona.db`. V2 jointly selects five
separately persisted facets under profile, compatibility, novelty, and optional
episode-bias rules, then combines them with four day phases, fixed rituals, and
explicit typed signal overlays. OAuth subjects remain authorization and audit
identities; they do not select this state. The generator uses no
conversation content, remote provider, or LLM, and Persona can never change
accuracy, safety, authority, respect, or task completion. Existing V1 days stay
V1; only missing days receive V2 compositions.

MCP access is through `persona.get_today`, the ritual and signal catalog reads,
and their typed write companions. `mcp.get_context` can include the current
Persona when the connection holds `persona:read` and supplies a logical agent.
The MCP initialize hint asks compatible clients to make that bootstrap call once
and execute the compact schema-2 `persona.session_style.response_habits` presentation
directives consistently. Only those four code-owned habits are executable;
the retained voice, moves, and humor maps are bounded inert compatibility
identifiers. All applicable habits, including their structural and register
directions, apply at low caps; the expression strength and cap scale only
intensity and flourish, and a suppressed expression permits neither flourish
nor humor. The contract remains advisory and yields to user requests and
sensitive contexts.
The private Console uses the same materializing read contract to show today's
state for every code-owned or previously persisted Persona agent, including the
exact four intended response habits and expression bound, plus a bounded
Persona-bearing `mcp.get_context` response receipt derived from the Request Log.
The receipt has no conversation correlation and cannot establish that bootstrap
happened before an answer.
See **[Agent Persona](../../docs/wiki/Domain-Agent-Persona.md)** for identity,
novelty, episodes, phases, overlays, persistence, and disclosure.

## Persistent cross-domain Insights

`Mcp.Insights.PatternDiscovery` composes aggregate daily features from the owning
health, mood, music, food, location, weather, and biometric stores, runs the local
statistical v2 scanner, and persists aggregate provenance in `insights.db`.
`Mcp.Insights.DiscoveryV2` applies coverage/source readiness gates, calendar
adjustment, AR(1) prewhitening, deterministic scan-family null inference, and a
newest-91-day temporal holdout. Its shared Statistics boundary treats factor,
outcome, or optional travel magnitudes above `1.0e12` as a neutral
`unsafe_observation` instead of attempting float arithmetic, including for
adopted legacy and provider rows. `Mcp.Insights.PatternLedger` keeps immutable
per-run decisions separate from the canonical candidate projection.
Candidate headline direction and association fields use the training segment
that selected the candidate; the nested training and holdout maps preserve each
segment's separately evaluated evidence.

Only a ready, source-complete, default-window canonical run can move that
projection. Diagnostic, partial, failed, and completed-but-non-ready runs retain
their privacy-safe run metadata; non-authoritative hypothesis evidence, when
available, is immutable and never projected. Truncated reads record a failed run
without hypothesis evidence. Successful expected reads with zero observations
remain visible in run provenance as `no_history`; skipped and truncated reads
retain their unavailable states. The ledger distinguishes hits, explicit
comparable misses, contradictions, and neutral non-evaluable checks. Machine
evidence (`tentative`/`recurring`/`robust`/`weakened`) remains independent from owner
preference (`new`/`following`/`dismissed`), including during unambiguous legacy-v1
adoption.

`Mcp.Insights.ScanRequests` owns durable receipts while the overlap-safe
`Mcp.Insights.DiscoveryWorker` owns retryable Oban delivery. The same queued path
serves the weekly schedule, Console refresh, and MCP. Canonical requests retain
one active receipt; diagnostics likewise allow one active request, coalesce exact
active retries, while Console and MCP share at most six successfully queued
requests across both lanes per rolling hour. The trusted weekly canonical
schedule keeps its independent cadence. Biometric source pins are exact bounded
code identifiers, and invalid legacy biometric provenance fails closed before
reaching evidence.
`insights.discover_patterns` requires sensitive `insights:write` and returns a
stable scan id immediately;
`insights.get_pattern_scan`, `insights.list_pattern_runs`,
`insights.get_pattern_run`, `insights.list_patterns`, and
`insights.get_pattern` require sensitive `insights:read`. Persisted payloads are
aggregate-only: raw notes, tracks, labels, coordinates, daily series, and provider
payloads remain in their source contexts.

See **[Insights and Pattern Discovery](../../docs/wiki/Insights-and-Pattern-Discovery.md)**
for the public evidence lifecycle, privacy boundary, tools, and operator behavior.

## CRM chat metadata foundation

`Mcp.Crm.ChatActivity` exposes a non-mutating preflight contract, coordinates a
destination-wide writer lease, and accepts absolute daily snapshots of direct
Signal, Telegram, and WhatsApp activity through three dedicated non-MCP HTTP
routes owned by `mcp_web`. All three use the same `BEEPER_INGEST_TOKEN` bearer
and `X-Beeper-Installation-ID` header.
Preflight returns the schema, configured timezone, batch raw-body and row limits,
and the advisory next sequence for one installation/account lane without
creating that lane or a receipt. The writer-lease route binds a client-generated
grant to the installation and returns only an active/standby/released state,
monotonic writer epoch, server timestamps, and renewal interval. Once the first
compatible Companion claims the lease, every new batch must carry the current
installation/grant/epoch fence; an exact previously accepted retry is still
acknowledged before fence validation so an older client can clear bytes whose
successful response was lost. The lease and batch admission are serialized by
immediate CRM transactions, and a higher writer epoch wins over an older epoch's
delayed absolute snapshot. The closed batch schema stores only first/last
timestamps, inbound/outbound counts, bounded identity hints, and
HMAC-pseudonymized provider identifiers. It has no message-body or chat-title
fields, and unknown fields are rejected. Because allowed display-name and
username strings cannot be
semantically distinguished from arbitrary text, the bridge remains the
trusted boundary that must source those hints only from profile metadata.
The HMAC account/peer mapping is durable across bridge installation ids, so the
same Beeper accounts and peers keep the same CRM identity lanes on multiple
Macs; receipts and contiguous sequences remain installation-specific. A
<code>deleted: true</code> day marker retracts a bad aggregate while retaining
its monotonic ordering tombstone.

New external identities remain candidates until the owner confirms an exact
CardDAV-backed suggestion or selects a contact in Console → CRM → Identity
matching. Suggestions, manual search, and confirmation share the CRM's
five-minute success-only strict CardDAV snapshot of at most 5,001 allowlisted
contacts; the supervised provider task has a configurable 60-second default
deadline. The review loads at most 100 current identities and indexes the
retained exact evidence once for that set. Exact phone, email, or
service-qualified username may support a unique suggestion; a display name is
never match evidence.
A capped source cannot produce an automatic suggestion, while incomplete locator
evidence suppresses only identities that supply that relevant evidence category.
Manual search returns at most 20 owner-selectable
results, normalizes formatted phone input and
multi-token names without auto-linking, and keeps the selected CardDAV UID behind
a server-held result index. Confirmation revalidates that UID against the current
snapshot and writes no link when a missing UID is only unknown outside the
safety bound. Local confirmation does not itself mutate CardDAV. When the
confirmed identity carries a supported WhatsApp, Signal, or Telegram profile
hint, the owner may separately prepare a Console-only additive contact
enrichment. That effect preserves existing vCard fields, adds only the reviewed
service-labelled messaging endpoint, binds the current contact ETag plus the
meaningful identity state, and requires a fresh passkey before CardDAV changes.
Bulk local confirmation and ignore accept at most 100 unique id/revision pairs,
validate the full selection, and commit all selected rows or none in one local
transaction. Targets and revisions are resolved from server-held review state.
Bulk enrichment accepts at most 25 identities and 25 unique contacts in one
bounded plural approval. Preparation resolves each unique private UID-to-href
target from the same TTL- and generation-bound strict snapshot, performs one
current-card GET and ETag check per contact, and folds every same-contact
addition into that card instead of repeating a directory crawl or issuing
competing updates for one href.
The href, ETag, and other raw provider target data remain absent from the public
snapshot projection, UI, and logs. The bounded CardDAV UID remains only a
server-side join key and never becomes browser input or rendered copy.
A phone-backed handle produces one service-labelled `IMPP`; a separate labelled
`TEL` is added only when the messaging handle is a genuinely distinct username
and its phone is otherwise absent. Exact plus-prefixed E.164 normalization
deduplicates URI-escaped and Unicode-spaced variants, while conflicting
phone-shaped username and phone hints fail closed for Signal and Telegram. The
effect never writes a Beeper account, peer, or installation identifier. Ignored identities and
forgotten-contact tombstones prevent replay from restoring purged activity; a
later reconsider action does not silently delete an endpoint already approved
into CardDAV. One fresh passkey authorizes the bounded plural effect, but CardDAV
does not provide a cross-contact transaction. Mixed results are reported as
possibly partial and failures without a certain success may remain outcome
uncertain. Local links are already committed and survive cancellation, denial,
expiry, drift, remote failure, or partial/uncertain execution. A CardDAV write
invalidates matching evidence without starting another match pass; remaining
suggestions stay stale until the owner explicitly refreshes them.

`Mcp.Crm.Workspace.list_directory/1` applies its source selection on the server
before submitted search, count, and paging. All merges the bounded local and
CardDAV rows, CRM selects locally tracked rows without contacting CardDAV, and
CardDAV selects every row present in CardDAV. A row present in both sources
therefore belongs to both filtered source views. If CardDAV is unavailable, the
CardDAV selection has an unknown total rather than an exact zero, while All
returns only a bounded local lower-bound fallback; neither state claims global
absence. The Console defaults to the CRM selection, so opening <code>/crm</code>
performs only this local directory read; All and CardDAV are explicit opt-ins to
the remote snapshot.

MCP reads use
`crm.list_chat_activity` under `crm:read` and disclose confirmed daily aggregates
only, including a privacy-safe stable account lane; inbound-only activity stays
visible but does not reset keep-in-touch cadence. Reads are bounded and say when
older matches were truncated. The selected Console relationship read likewise
keeps its existing newest-20 confirmed-day projection with an exact total and
truncation flag; presentation inside a closed disclosure does not change this
domain payload or persistence. The repository's fixture-capable macOS bridge
core and native Xcode menu-bar app implement the intended trusted source
boundary; a workflow run or a draft is not publication, and no build is
production-authorized until the release gates pass. Beeper's content-bearing
responses enter its process memory, but content fields are not intentionally
modeled, logged, persisted, or uploaded. Its encrypted local synchronization
state necessarily contains its random writer grant/epoch, exact current and
superseded outbox bytes with frozen fences, raw provider identifiers, bounded
profile hints, and a bounded metadata index; the server
HMAC-pseudonymizes provider identifiers before persistence.

See **[Contacts and CRM](../../docs/wiki/Domain-Contacts-and-CRM.md)** for the
ingest, matching, review, lifecycle, and disclosure contracts.

## Scalable Capital hosted MCP boundary

`Mcp.Scalable` is a broker-scoped, read-only gateway to Scalable Capital's
hosted MCP endpoint. `Mcp.Scalable.OAuth` dynamically registers one native
public client with the fixed
`http://127.0.0.1:49179/oauth/scalable/callback` redirect, completes
Authorization Code with S256 PKCE, refreshes the provider bearer, and persists
registration/token/state in the dedicated `scalable.db`; bearer and refresh
tokens and PKCE verifiers use encrypted Ecto fields. Hosted HTTPS callbacks are
provider-allowlisted, so the browser's loopback redirect is completed manually:
the signed Connect link renders a no-store handoff page, the owner opens
Scalable authorization in a new tab, then copies the full failed-loopback
address back into that original page. Its completion POST is CSRF-protected and
request logging is disabled. Neither callback URL, authorization code, nor state
is written to umbrella application request logs; the callback URL and code are
not persisted. Only the pre-existing, one-use OAuth-state row with its opaque
lookup key, encrypted verifier, and
15-minute expiry is retained until completion. Outbound
OAuth and Streamable HTTP MCP traffic stays behind the named `Mcp.Finch` pool
and injectable seams. A telemetry-private HTTP/1 checkout drives the pooled
connection without invoking ordinary Finch request telemetry, whose metadata
would otherwise contain credentials and financial response bodies. Safe pool
metrics and connection lifecycle telemetry remain available.
OAuth responses have a 15-second request deadline and 256 KiB streaming limit;
token responses without a positive lifetime are rejected.
Each hosted operation uses one ephemeral session, does not follow redirects from
the fixed endpoint, keeps discovery pagination in that session, enforces a
60-second total deadline, and stops response streaming at 10 MiB.
The telemetry-private transport and its Finch pool each admit at most 16
concurrent requests so retry storms cannot create unbounded tasks or sockets.

The local surface is `scalable.status`, `scalable.connect_url`,
`scalable.list_capabilities`, and `scalable.read` under `scalable:read` or
`scalable:write`. Hosted schemas are discoverable only after authentication, so
the context intersects runtime `tools/list` with a fixed 18-operation read
allowlist. Eleven published mutations/orders are withheld regardless of remote
annotations; there is no generic call tool or `scalable:trade` scope. Trading
must remain absent until fixed schemas and upstream confirmation can be wrapped
through the normal content-bound approval substrate.

Before connecting, the owner activates MCP access in Scalable under Profile →
Security, then opens the short-lived URL returned by `scalable.connect_url`.
After authorization, the loopback page is expected not to load: copy its full
address, return to the original handoff page, paste it into
`Scalable callback URL`, and choose `Complete connection`. If token exchange
fails after submission, request a fresh Connect link and repeat the browser
step; the old state has already been consumed and cannot be retried.

Scalable is also a peer `Mcp.Finance.AccountSource`, making `scalable:read` part
of `finance:read`. Its aggregate net-worth, balance, and holding rows remain
explicitly unavailable until authenticated schemas and payload shapes have been
reviewed; direct allowlisted reads continue to work. Finance derives the read
scope of every configured adapter, so `finance:read` intentionally expands with
future configured sources.

Every scope in the `parqet:*`, `scalable:*`, `alpaca:*`, `bank:*`, and
`finance:*` namespaces is sensitive to grant. A future addition to an OAuth
connection or named service token requires fresh passkey review; existing grants
are not revoked or retroactively re-approved. This is connection authority, not
an execution policy: reads and other direct-tier tools continue inline after the
grant, while a tool such as an Alpaca trade separately enters per-action approval.

## Structured provider diagnostics

`Mcp.Diagnostics` exposes provider discovery, one-source snapshots, retained
failed/partial run summaries, and bounded component-error detail through four
read-only MCP tools under sensitive `diagnostics:read`. Responses are assembled
from an explicit source-field allowlist and the centrally redacted
`Mcp.SyncFailures` ledger. They never include Request Log data, runtime logs,
provider payloads, query strings, credentials, account labels, or storage paths.

The scope is connection authority, not an action approval policy. Once an OAuth
connection or named service token has the scope, diagnostic calls execute inline
and remain covered by the ordinary MCP request audit; none of the four tools
defines `policy/0` or enters the delegated-action executor.

## Adding / changing a tool

A tool is an anubis component (`use Anubis.Server.Component, type: :tool`) that also
`@behaviour Mcp.Tool` (`name/0` dotted, `scopes/0`, `schema do .. end`, `execute/2`).
It must be registered in **both** `Mcp.Registry` (the scope assertion) **and**
`Mcp.Server` (the `component`s anubis serves) — a guard test enforces parity, and
boot refuses any tool that declares zero scopes. Tools that execute sensitive
effects add a `policy/0` and route through `Mcp.Approvals` instead of executing
inline. A sensitive read scope such as a financial provider read or
`diagnostics:read` is granted with step-up but its read-only tools execute inline;
see the
"Sensitive tools + the approval gate" and "Adding a tool / context" sections in
[../../AGENTS.md](../../AGENTS.md).

## Commands (run inside this app)

```bash
mix test                 # ExUnit, per-context SQLite sandbox
mix test test/mcp/foo_test.exs
mix compile --warnings-as-errors
MIX_ENV=dev mix mcp.health.replay --help
```

Each stateful context owns its repo + migrations. Stores migrated from standalone services
are adopted in place; newer local stores are created normally. Schema changes remain
**additive** so production data keeps working across deploys.

The Health replay task accepts only a credential-scrubbed, self-contained local
snapshot and runs migration, WHOOP/Withings backfill, no-op, integrity, event,
and cross-domain compatibility checks on disposable private copies. Baseline is
captured and removed before the candidate copy is created, so only one working
copy exists beside the frozen snapshot. It never starts providers or effects.
The full preparation and interpretation contract
is in [../../TESTING.md](../../TESTING.md#offline-full-history-health-replay).
For the production-shaped gate, the repository also owns a default-inactive
`health-replay` Compose profile. It snapshots the existing data volume through
read-only SQLite connections, scrubs provider credentials entirely inside a
private tmpfs, and runs the same comparison without exposing the live volume to
the replay runtime. Build and invocation instructions are in
[../../TESTING.md](../../TESTING.md#isolated-production-volume-replay); the
production Mix task intentionally refuses ordinary host or application-container
execution.
