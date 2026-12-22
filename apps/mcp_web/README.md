# mcp_web — HTTP transport + Console

The Phoenix half of the umbrella: the public HTTP surface (OAuth 2.1 + the
Streamable-HTTP `/mcp` endpoint) and the private-network operations **Console**
(LiveView). All business logic lives in `apps/mcp`; this app is the transport and
the UI over it. See **[../../README.md](../../README.md)** and
**[../../AGENTS.md](../../AGENTS.md)** (the working guide for coding agents and
maintainers). Detailed transport,
authorization, and operator behavior lives in the versioned
**[Wiki source](../../docs/wiki/Home.md)**.

## Surfaces

**Public (behind a TLS-terminating reverse proxy):**
- `POST/GET/DELETE /mcp` — the MCP endpoint. Session-era clients use the Anubis initialize
  handshake. Revision 2026-07-28 serves stateless POST requests, including
  scoped skill discovery, Insights tasks, and URL elicitation. Gated by `McpWeb.RequireMcpAuth`, which accepts an OAuth
  access token **or** a named service token (`Mcp.Auth.ServiceTokens`) and emits the
  RFC 9728 `WWW-Authenticate` challenge on failure.
- OAuth 2.1: `/.well-known/oauth-protected-resource`, `/.well-known/
  oauth-authorization-server`, `/oauth/register` (DCR), `/oauth/authorize`
  (validates and stages a short-lived request, then redirects to Console
  consent), `/oauth/token` (PKCE, rotating refresh). DCR omits absent optional
  metadata instead of emitting JSON nulls, accepts only the advertised grant
  types, bounds persisted metadata, and serializes a global tokenless-client
  capacity check. When that transient capacity is full, registration returns
  OAuth `temporarily_unavailable` with HTTP 503 and a one-hour `Retry-After`;
  write contention on the auth store that outlasts the transaction's bounded
  retries returns the same error with a five-second `Retry-After`; invalid
  metadata and redirects remain HTTP 400 errors. Authorization-server discovery
  advertises refresh continuity with `offline_access`; protected-resource
  metadata remains limited to MCP tool scopes.
- `/oauth/parqet/start|callback`, `/oauth/scalable/start|callback`, and
  `POST /oauth/scalable/complete` — fixed outbound Finance-provider OAuth routes.
  Scalable performs DCR plus S256 PKCE after the owner activates MCP access under
  Scalable Profile → Security, but registers as a native client because hosted
  HTTPS callbacks are provider-allowlisted. Its provider redirect is fixed at
  `http://127.0.0.1:49179/oauth/scalable/callback`; the application does not
  expose that loopback listener. The signed Start link renders a public-origin,
  owner-gated, no-store handoff page instead of redirecting immediately. The
  owner opens Scalable in a new tab, copies the complete loopback redirect back
  into the original page, and submits `POST /oauth/scalable/complete`. That
  completion is CSRF-protected; all Scalable routes disable request logging. The
  form strictly validates the fixed callback, consumes the 15-minute state once,
  and never persists or reflects the pasted callback URL, authorization code, or
  query values. It parses but never fetches the pasted URL, caps that field at
  8,192 bytes inside a 32,000-byte URL-encoded request ceiling, and shares the
  bounded provider-OAuth request throttle.
- `/oauth/<provider>/start|callback` — Whoop / Withings connect flows.
- `POST /food-photo` — out-of-band food-photo intake (multipart, gated by a static
  `IMAGE_UPLOAD_TOKEN` via `McpWeb.RequireUploadToken`). It creates or reuses the
  durable Food entry and queues analysis directly, so an external workflow can
  upload a photo without waking an agent just to call `food.log_food`.
- `POST /upload-document` and `POST /location` — separately credentialed,
  write-only document and location intake routes.
- `POST /crm/chat-activity/batches` — strict write-only intake for absolute
  daily direct-chat metadata snapshots. It requires its own
  `BEEPER_INGEST_TOKEN` bearer and an `X-Beeper-Installation-ID` transport
  header, returns receipt metadata only, and has no message-body, attachment, or
  chat-title field. Unknown keys are rejected; allowed profile-hint strings are
  trusted bridge metadata and therefore must be filtered locally. Its
  512,000-byte ceiling applies to the raw JSON request body, not a normalized or
  canonicalized representation.
- `POST /crm/chat-activity/preflight` — authenticated, non-mutating setup and
  recovery probe for the same bridge bearer and installation header. Its closed
  three-field request returns schema version, configured timezone, batch limits,
  and the advisory next sequence for one account lane without creating a lane or
  receipt. It has an independent 4,096-byte body ceiling and 64-request/minute
  per-IP budget, covering two probes for each of the 32 supported account lanes
  without consuming the batch intake allowance.
- `POST /crm/chat-activity/writer-lease` — authenticated coordination for one
  destination-wide compatible Companion writer. A client-generated durable
  grant is HMAC-bound to its installation; the response exposes only
  active/standby/released state, the monotonic writer epoch, server timestamps,
  and the next poll or renewal interval. The first claim activates batch
  fencing, after which a new batch must carry the current
  `X-Beeper-Writer-Grant` and `X-Beeper-Writer-Epoch`. Exact accepted retries
  are acknowledged before fence validation so a legacy durable outbox can clear
  a lost response without becoming a new write. The route has an independent
  4,096-byte ceiling and 30-request/minute per-IP budget.
  The repository client is a fixture-capable Swift core plus a native Xcode
  menu-bar app and controlled draft-signing workflow; a workflow run or a draft
  is not publication, and no build is authorized as a production sender until
  its release gates pass.
- `POST /health/apple/batches` — write-only Apple Health companion intake for
  bounded version-1, version-2, or version-3 JSON batches. It requires its own bearer token
  and stable installation UUID header, persists a Health receipt, and queues
  normalized projection without granting Health read access. Installations share one
  server-owned logical Apple connection and retain only a pseudonymous batch
  transport reference. Workout and sleep composites require the last observed
  server head as `base_revision` (`0` on first delivery); the server returns only
  ordinal revision acknowledgements and stale-predecessor hints, never object
  UUIDs or Health values. Tombstones are terminal for new upserts, while an exact
  accepted batch retry remains idempotent. Leave the token unset until durable
  per-store/query-lane HealthKit anchors, an on-device fixture, and a controlled
  companion canary pass; omission never implies deletion or complete coverage.
  Versions 2 and 3 retain raw sleep samples as evidence. Version 2 keeps a
  compatibility-only bounded condensed series inline; version 3 binds a
  `chunked-v1` manifest staged through the static series route below. Those
  shapes are not yet projected into established MCP reads. The
  repository client is a manual canary with a shared static bearer, not a
  per-installation pairing flow, and it does not poll receipts for later
  projection completion. Fresh/legacy client state is inactive: local HealthKit
  authorization and credential storage do not capture or upload. Only explicit
  activation begins the nil-anchor import; pause retains synchronization state
  while gating observer and foreground attempts until explicit resume.
- `PUT /health/apple/series/chunks` — authenticated static-path staging for a
  version-3 condensed quantity series. The JSON body carries the parent,
  `chunk_index`, `point_offset`, and at most 2,000 points/512,000 normalized
  bytes; no HealthKit UUID or chunk index appears in the URL. Chunks are
  idempotent, contiguous, evidence-only, and must complete before the parent
  batch is accepted. HTTP 409 `series_prefix_missing` or `series_incomplete`
  asks the client to reset its durable cursor and replay from zero; HTTP 413 is
  the per-series staging quota, while HTTP 429 plus `Retry-After` is aggregate
  source staging pressure. The first chunk reserves the effective full-series
  byte ceiling; a valid final chunk hashes/validates and releases that reservation
  before its receipt, while the parent POST still owns source-object/receipt
  binding. Seven-day pruning selects only stale unbound staging or validated
  rows; it never prunes accepted/completed or tombstoned evidence.
- `POST /health/apple/scan-status` — bounded write-only side channel protected by
  the Apple Health bearer and stable installation UUID header. It stores the
  companion's explicitly unverified per-lane scan-progress claim, carries no
  Health values, changes no anchor, outbox, or batch state, and can never raise a
  completeness statement.
- `GET /health` — liveness probe.
- `GET /ready` — readiness probe for the required repositories, Finch, and tool
  registry.

`McpWeb.Plugs.PreBodyGate` runs before `Plug.Parsers`: it rejects declared
oversize bodies, charges configured per-IP limits for body-bearing intake and
OAuth routes, and validates credentials for protected intake and MCP routes
before multipart or JSON parsing. This includes all three Apple Health routes and
all three Beeper routes before their JSON bodies can be allocated. The Router repeats credential checks and remains
the authoritative route boundary; pre-body rate-limit marks prevent double
charging where a route has a configured limit. `/mcp` is authenticated early
but is not assigned an application rate limit.

**Private network only (bound to loopback; the maintainer's Compose file
publishes it onto a Tailscale tailnet through a sidecar):**
- the **Console** — a brutalist terminal-style LiveView under `/` with numbered
  pages (Home, Connections, Tools, Approvals, Automation, Tasks, Triggers,
  Documents, CRM, Data Sources), utility pages for Patterns (`/patterns`, key `p`),
  Agent Personas (`/personas`, key `a`), LLM (`/llm`, key `l`), Inspector,
  Requests, Security, and Settings, plus `/login` (owner password or WebAuthn
  passkey). Approval-gated MCP
  responses link to `/approvals/:id`, which isolates the exact persisted request
  and returns there after login without weakening the fresh passkey requirement.
  Data Sources links to a contextual `/data-sources/email` page when SMTP
  attempts have unknown transport outcomes. Exact Sent-folder Message-ID
  evidence may close a claim, while either manual classification stages a
  revision-bound, nondelegatable fresh-passkey action. Approve later preserves
  that staged row in Approvals; no reconciliation action retransmits the
  original message.
  CRM is a dedicated workspace. `/crm` presents a bounded Contacts index and
  master-detail relationship view. Explicit-submit search sits beside a labelled
  segmented radio with In CRM (default), All, and In CardDAV. Choosing a segment
  immediately selects source membership on the server before search, count, and
  100-row paging: a contact present in both sources appears in both filtered
  views. The submitted query and selected source remain active across paging and
  refresh; choosing a different source resets the offset and selected detail and
  immediately reruns the current submitted query. The default In CRM view reads
  at most 100 local relationship summaries and starts no CardDAV directory
  request. Selecting All or In CardDAV explicitly projects a strict all-or-error
  CardDAV fetch within a 5,000-contact safety bound. Exact totals appear only when
  the selected source is complete; otherwise the page names a lower bound.
  Successful strict reads share a five-minute, success-only in-memory
  snapshot of at most 5,001 allowlisted contacts. Manual refresh bypasses that
  TTL, failures are not cached, and successful CardDAV writes invalidate it. If
  CardDAV is unavailable, In CardDAV is unknown rather than exact zero and All
  switches to a bounded local fallback with no exact global total;
  if the refresh task fails before producing any result, the current rows stay
  visible as stale results. Padded CRM notices visually separate loading,
  warning, and severe error states. The directory status line remains the one
  polite live status region; loading and warning notices are visual, while severe
  storage and refresh failures are alerts.
  Selecting one contact renders its shell immediately, then starts independent,
  generation-guarded reads for current CardDAV contact points and the local CRM
  profile. Local interactions, notes, tags, cadence, and confirmed metadata-only
  chat-day aggregates remain withheld until that local profile read is
  authoritative; a stale task cannot replace a newer selection. The newest 20 confirmed days,
  exact total, and truncation state are unchanged; the UI places that already
  loaded list in a native disclosure closed by default to keep the page compact.
  The selected detail is
  read-first: distinct contact-point, relationship-summary, action, notes,
  interactions, and chat regions use consistent padding and wrap-safe entry
  headers. Those reads remain loaded, while a compact action bar opens at
  most one interaction, note, tag, or cadence editor and defaults to no open
  editor. The controls expose their expanded region, and closing detail restores
  focus to the selected opaque directory row. A miss in a capped snapshot is
  labelled unknown outside the safety bound rather than absent. Contact-point
  snapshot projection considers at most the first 32 source locator entries per
  contact-point category before validation and deduplication. Crossing that
  ceiling or omitting an invalid or oversized locator marks the category
  incomplete, so its raw source total is unavailable; the count remains exact
  for unique displayable values retained by the bounded projection. The page's
  independent 20-value display truncation may apply at the same time.
  Local-detail failure withholds the local editors, while unavailable CardDAV
  does not erase already loaded local relationship state. Raw
  CardDAV UIDs and raw chat account identifiers are never rendered.
  `/crm/identities` owns candidate,
  confirmed, and ignored chat-identity review and renders a compact table of the
  newest 100 rows while reporting the full status total. Candidate columns
  separate identity, bridge-supplied profile hints, suggested contact, exact
  evidence basis, activity, and review actions. Exact phone, email, or
  service-qualified username may suggest a contact; a name never does.
  Checkboxes select individual rows, all shown rows, all current exact
  suggestions, or up to 25 exact suggestions with a supported Contacts addition.
  The bulk bar can link only, link + add to Contacts, or ignore the selected
  rows. Selection intent is kept in LiveView state, while current revisions,
  manual-result choices, and CardDAV targets remain server-held. Suggestions, manual search, and
  confirmation reuse the same five-minute success-only strict snapshot of at most
  5,001 allowlisted contacts. The supervised provider task has a configurable
  60-second default deadline. Each review load indexes exact evidence once.
  Automatic suggestions fail closed for a capped source; incomplete contact-point
  evidence marks only identities with that relevant locator category as not
  checked. These degraded suggestion states are calm warnings and keep manual
  review available; only transient unavailability gets retry wording, and that
  explicit retry bypasses the snapshot TTL. Explicitly submitted
  manual search returns at most 20 results and normalizes formatted phone input
  and multi-token names only to help the owner
  choose; it never auto-links. The browser submits a server-held result index,
  not a CardDAV UID. Search waits at most 12 seconds in the UI and may be
  cancelled or closed; its state stays in the picker instead of rerendering or
  disabling unrelated identity rows. Detaching the UI waiter leaves the shared
  single-flight provider work running, so it may still finish and populate the
  snapshot, and late results are
  ignored. Confirmation is non-cancellable after submit and revalidates the UID
  against the current snapshot, refetching after expiry or invalidation. A known
  UID may link even when the source is capped; a missing UID is unknown outside
  the bound and produces no write. Every link still requires explicit owner
  confirmation. Bulk local link-only and ignore validate at most 100 selected
  current revisions and apply all or none in one local transaction. The owner may
  also link up to 25 eligible identities locally and prepare one bounded plural
  WhatsApp, Signal, or Telegram contact-point approval. Preparation reuses each
  private, TTL- and generation-bound unique UID-to-href target from the same
  snapshot, performs one current-card GET plus ETag check per unique contact, and
  composes all same-contact additions into that one card instead of another full
  directory crawl. Hrefs, ETags, and other raw provider
  target data remain absent from the public projection, browser, and logs. The
  bounded CardDAV UID remains a server-side join key and never becomes browser
  input or rendered copy.
  The resulting staged effect opens one shared in-place passkey review and
  preserves the pending row through Approve later. It never replaces an existing vCard field or exposes
  message content, raw CardDAV locators, or Beeper identifiers in browser input.
  CardDAV cannot make multiple contact updates atomic: the executor reports
  possibly partial or outcome-uncertain failures instead of claiming rollback.
  Cancelled, denied, expired, drifted, failed, or partially applied CardDAV
  approval leaves every valid local link intact. Local decisions remove only
  their affected table rows. A CardDAV write invalidates the shared snapshot but
  does not rematch the remaining rows; their suggestions are marked stale and
  require explicit Refresh. Confirmed identities retain a retry/review action,
  while an already-present endpoint is a no-op. Data Sources reports only the
  chat-intake lifecycle and links to Settings for credential management; CRM owns
  identity-review discovery and actions. The old
  `/data-sources/contact-identities` path remains only as a compatibility alias.
  Documents projects exact stored doctypes into collapsed virtual folders,
  including Unfiled for missing types. Opening one folder lazily fetches its
  rows over LiveView; active filename/title, status, or doctype filters use a
  flat Results list, and no folder identity is persisted.
  Agent Personas
  shows the current simulated state of up to 100 known logical project agents,
  reports omissions at that bound, and materializes a missing daily snapshot
  through the same bounded Persona read used by MCP. Each ready card prominently
  renders the exact four ordered model-facing response habits plus their bounded
  expression strength and cap as the intended session style. All four habits
  remain visible and, unless the user or a sensitive context overrides them,
  applicable at low caps; the bound scales intensity and flourish, with no
  flourish or humor at a suppressed cap. Each card also shows the
  newest retained Persona-bearing `mcp.get_context` response for that
  already-known agent; direct Persona calls do not satisfy it, but another client
  or a late/manual context call can. The UI explicitly does not treat either the
  intended style or the receipt as proof of conversation bootstrap, transport
  receipt, or model application.
  Patterns is the owner-facing Trust Ledger over aggregate `insights.db`
  evidence. Its top card reports only the latest canonical run's completion,
  window, sources that supplied data, and eligible comparison count.
  Non-authoritative results explain that existing patterns are unchanged, show
  first eligibility blockers in plain language, and offer relevant history,
  backfill, collection, or source-consistency guidance. An active durable receipt
  overlays queued/running/retrying state without hiding the last persisted result.
  Lazy run inspection retains authority/source-coverage facts and the rejection
  funnel, then pages immutable comparison evidence in groups of 25. Observed
  readiness counts are compared only with the thresholds recorded for that run;
  older missing measurements and thresholds remain unavailable. Refresh queues
  the same canonical worker used by the weekly schedule, disables while a request
  is active, polls the stable scan id, and
  reloads over PubSub only after persistence. Diagnostic runs are intentionally
  absent from this canonical Console view.
  Evidence (`developing`/`replicated`/`strongest`/`not seen`) and owner review
  (`needs review`/`following`/`dismissed`) are separate axes. The bounded,
  revision-aware master/detail ledger defaults to needs-review and strongest
  first, keeps dismissed rows hidden, explains qualification, latest evaluation,
  history, provenance, legacy-v1 status, and the observational-not-causal
  boundary, and distinguishes load failure, never-run, empty, filtered-empty,
  partial/non-ready, and failed-refresh states. Preference writes use optimistic
  concurrency and one-level undo; they never edit machine evidence.
  OAuth consent completes here with the exact client, redirect URI, and scopes.
  Passkey login challenges are server-side, session-bound, expire after two
  minutes, and are atomically consumed before assertion verification. Their
  unauthenticated capacity is independently bounded; saturation leaves owner
  password login available without displacing Inspector or approval ceremonies.
  After any passkey is enrolled, fresh user-verified WebAuthn may grant the complete
  reviewed scope set, including sensitive scopes. The zero-passkey password bootstrap
  remains limited to non-sensitive scopes.
  Every Parqet, Scalable, Alpaca, Bank, and aggregate Finance scope is sensitive
  to add. Existing credentials keep financial scopes they already hold when that
  classification changes; only a future addition stages review. Later direct-tier
  calls do not create per-call approvals, while tool policies such as Alpaca trade
  approval remain a separate execution gate.
  Approvals also derives Diagnostic access rows from the current scopes of named
  OAuth connections and service tokens. Adding `diagnostics:read` stages the same
  exact scope-set action and requires one fresh passkey; removing it applies
  directly (and revokes a diagnostics-only service token, since empty grants are
  invalid). Subsequent structured diagnostic reads execute inline and remain in
  the ordinary request audit. No separate diagnostic policy store or per-read
  approval is created, and the UI does not claim per-scope expiry support.
  Settings applies encrypted credential and typed runtime overrides live.
  Once a passkey exists, high-impact changes such as timezone and the global
  Email recipient boundary step up for save, clear, and env import through
  content-bound approval; zero-passkey bootstrap applies them directly because
  no authenticator can approve yet. Home uses a canonical preview-and-select flow
  backed by the Environment database.
  Credentials otherwise remain write-only. The sole copy action is for an
  encrypted-store Beeper ingest token: it stages a value-free
  `console.reveal_secret` row, requires a fresh passkey, and binds delivery to the
  vault-keyed exact revision, Console session, and still-connected originating
  Settings tab. Only that LiveView can claim the 256-bit capability required by
  the one-use, CSRF-protected, no-log POST. The no-store response goes directly
  to the browser hook, which enforces a 30-second copy deadline, rechecks it when
  the page resumes, and requires an explicit clipboard action. Plaintext never
  enters the URL, LiveView state or events, rendered HTML, approval outcome, or
  audit record; memory cleanup while a browser is suspended remains best effort.
  `internal/*` and the Console are blocked from public traffic.

See **[Authentication and Scopes](../../docs/wiki/Authentication-and-Scopes.md)**
for the public authorization contract and
**[Console and Operations](../../docs/wiki/Console-and-Operations.md)** for the
operator-facing surface.

## Layout

```
lib/mcp_web/
  router.ex                 # the pipelines above + rate limiters
  endpoint.ex
  controllers/              # OAuth, intake routes, MCP support, health/readiness
  plugs/                    # pre-body gate, bearer/static auth, Console auth, rate limits
  live/console/             # the LiveView Console pages + shared components
  console/components.ex     # console_layout / nav / stat / scope_chips / prompt
assets/css/app.css          # the tc-* design system, scoped to .console
assets/js/app.js            # live clock + 0-9/a/p/l/i/r/e/s/'/'/q keyboard nav
```

Rate-limit keys use the socket peer by default. A deployment may set
`TRUST_X_FORWARDED_FOR=true` behind exactly one trusted reverse proxy; when
enabled, the right-most forwarded hop is used. Keep it false unless direct
access to the application port is blocked and the proxy replaces untrusted
forwarding metadata.

## Commands (run inside this app)

```bash
mix test                    # ConnCase + LiveViewTest; includes the OAuth+MCP handshake
mix test test/mcp_web/oauth_mcp_flow_test.exs
mix phx.server              # serve locally (ports in config/dev.exs)
```

Restyle the Console in `assets/css/app.css` (the `tc-*` classes), not per page.
