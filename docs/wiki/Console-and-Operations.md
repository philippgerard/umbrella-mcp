# Console and Operations

The Console is the owner/operator interface. Production binds it to loopback and
publishes it through a private-network access layer.

## Navigation

| Key | Route | Purpose |
|---|---|---|
| <code>1</code> | <code>/</code> | Operational overview: server, local data, requests, LLM usage |
| <code>2</code> | <code>/connections</code> | OAuth clients, service tokens, scope authority |
| <code>3</code> | <code>/tools</code> | MCP registry plus designated HTTP intake routes |
| <code>4</code> | <code>/approvals</code> | Pending sensitive effects and history |
| — | <code>/approvals/&lt;request_id&gt;</code> | Exact pending-effect review reached from an MCP approval deep link |
| <code>5</code> | <code>/automation</code> | Delegated auto-execution policies |
| <code>6</code> | <code>/tasks</code> | Cron/one-shot schedules and runs |
| <code>7</code> | <code>/triggers</code> | Event and condition rules |
| <code>8</code> | <code>/documents</code> | Vault upload, inventory, pipeline state |
| <code>9</code> | <code>/crm</code> | Contacts and local relationship workspace |
| — | <code>/crm/identities</code> | Owner-confirmed external identity matching |
| <code>0</code> | <code>/data-sources</code> | Provider configuration, connection, sync lifecycle |
| — | <code>/data-sources/email</code> | Uncertain Email delivery outcomes and evidence review |
| <code>a</code> | <code>/personas</code> | Current simulated state of known project agents |
| <code>p</code> | <code>/patterns</code> | Persisted cross-domain evidence |
| <code>l</code> | <code>/llm</code> | Internal model routes and cost ledger |
| <code>i</code> | <code>/inspector</code> | Curated read-only records/assets after step-up |
| <code>r</code> | <code>/requests</code> | MCP request log |
| <code>e</code> | <code>/security</code> | Passkeys and security state |
| <code>s</code> | <code>/settings</code> | Encrypted provider/settings overrides |
| <code>j</code> | <code>/oban</code> | Job queues: state, history, retry/cancel |
| — | <code>/dashboard</code> | Phoenix LiveDashboard: processes, ETS, repo stats, metrics |
| <code>q</code> | logout | End the Console session |

Global keyboard shortcuts are suppressed while an approval dialog is open.
In a container release, the header identifies the deployed short source revision
and UTC build time. It falls back to the Mix application version only when the
build has no usable provenance stamp; see [Deployment](Deployment).

## Overview

Overview is the server's compact operational snapshot. It refreshes every 20
seconds and leads with:

- current server health, uptime, and BEAM memory,
- local data footprint,
- MCP request volume and success rate over the last 24 hours,
- internal LLM tokens, calls, and spend for the current UTC month.

The server panel also shows runtime versions, schedulers, paired/active clients,
and the registry size. The data panel reports SQLite database-file and WAL-file
bytes separately, followed by encrypted vault originals and food photos still
retained on the local volume. Each largest-store row shows both file sizes. The
WAL total is the current physical file length across non-empty <code>-wal</code>
files, not the number of uncheckpointed frames or a measure of checkpoint
backlog. The total does not include food photos already archived to remote
object storage.

The authenticated runtime dashboard at <code>/dashboard</code> groups query
execution and connection-queue latency by SQLite repository and includes a
cumulative counter for queries that end in <code>SQLITE_BUSY</code>. An
always-on in-memory accumulator retains the count for each configured repository
across dashboard sessions and seeds the chart when it opens. Counts reset when
the telemetry collector or web application restarts and are not durable
monitoring. Contention absorbed successfully within the configured busy timeout
does not increment the terminal-error counter.

Traffic is derived from the bounded Request Log without loading arguments or
results. Its 24-bucket chart, latency summary, and top-tool counts link to the
full Requests page. LLM totals come from the metadata-only ledger and link to the
per-context/model detail on LLM.

Contexts, tool descriptions, and scopes intentionally remain on Tools so the
start page does not duplicate the discovery catalog.

## Agent Personas

Agent Personas is the owner-facing comparison view for the simulated current
state of logical project agents. It shows the code-owned Health, Coaching,
Finance, and Shopping agents plus canonical custom agents already persisted by
Persona, up to 100 cards per read. The four code-owned agents are always
included, and the summary reports custom agents omitted at that bound.
OAuth subjects and clients are not agent identities and do not merge cards.

Each card exposes the current mood, complete V2 facet composition, local day
phase, optional episode, active ritual and signal overlays, compact behavior
guidance, and effective axes. A prominent intended-session-style block renders
the exact four ordered model-facing response habits returned by Persona, plus
their bounded expression strength and cap. All four remain visible at low caps;
unless a user or sensitive context overrides one, the cap scales intensity and
flourish rather than whether it applies. Suppressed expression permits neither
flourish nor humor. The Console neither rewrites those habits nor claims that a
client applied them.
Existing V1 days remain visible in their legacy shape with neutral style
fallbacks. The page never exposes deterministic seeds, selection traces, request
identities, or the full trusted behavior instruction array.

Immediately below the card header, a retained context-response receipt reports whether
the bounded Request Log contains a ready Persona-bearing
<code>mcp.get_context</code> result for that logical agent, with the exact server
timestamp and canonical tool. Direct Persona reads and writes do not satisfy it,
but another client using the same logical agent or a late/manual context call
can. The receipt therefore does not establish conversation bootstrap. It never says
“delivered” or “applied”: request logging happens before transport completion,
and the server cannot observe whether a client promoted the result into model
context. Missing retained history is not proof that no response was produced;
an unavailable Audit store does not hide otherwise valid Persona state.

Opening or refreshing the page uses the same materializing read contract as
<code>persona.get_today</code>. A missing daily state is generated and persisted
once for that agent and local date; subsequent reads reuse it. The page has no
editing controls. Its refresh action only reprojects the current phase and
time-bounded overlays over the stored day and refreshes the bounded context-response
receipts.

## Connections

Use Connections to:

- identify OAuth clients and service tokens,
- inspect effective scopes,
- add/remove scopes,
- create/revoke service tokens,
- stage sensitive scope additions,
- remove/revoke stale clients.

Sensitive scope additions open an exact in-context review and remain accessible
from Approvals. Scope-set execution checks for intervening changes.
Every Parqet, Scalable, Alpaca, Bank, and aggregate Finance scope follows this
path when newly added. Existing grants are not retroactively staged when the
sensitivity classification changes, and later Direct-tier calls do not create a
new approval. Direct scope edits also compare against the displayed grant before
writing, so a stale tab reloads instead of restoring authority removed elsewhere.

<code>diagnostics:read</code> uses this same connection authority. It is attached
to an OAuth client or named service token, never to a logical Persona
<code>agent</code> value. Normal token refresh carries the scope forward; a later
owner-reviewed reauthorization may select a different final scope set.

The OAuth browser handoff opens a dedicated Console consent route showing the
exact client, redirect URI, and requested scopes. Once any passkey exists,
consent requires a fresh user-verified WebAuthn assertion and that ceremony may
grant the complete reviewed scope set, including sensitive scopes. The owner
password is only the zero-passkey bootstrap path and cannot grant sensitive
scopes. The consent list includes additive <code>all read</code>,
<code>all write</code>, and <code>all</code> selectors over enabled checkboxes;
disabled passkey-protected scopes remain untouched, and the exact checkbox set
is still the submitted authority. An ordinary Console session is not approval
authority for this route.

## Tools

Tools is the human view of the MCP registry:

- canonical context,
- canonical dotted tool name,
- module-derived description,
- required scopes,
- sensitive action marker.

A collapsed HTTP Intake disclosure below the registry lists the route-specific
machine ingestion surfaces. A quiet related-endpoints link above the registry
jumps to it without giving it equal visual weight:

- <code>POST /food-photo</code>,
- <code>POST /upload-document</code>,
- <code>POST /location</code>,
- <code>POST /health/apple/batches</code>,
- <code>PUT /health/apple/series/chunks</code>,
- <code>POST /health/apple/scan-status</code>,
- <code>POST /crm/chat-activity/batches</code>,
- <code>POST /crm/chat-activity/preflight</code>,
- <code>POST /crm/chat-activity/writer-lease</code>.

Each endpoint starts as a compact closed row. Its method, path, route-specific
authentication, operation boundary, and <code>non-MCP</code> status remain visible;
its bounded purpose expands on demand. These neutral endpoint labels do not reuse
MCP scope chips. The Beeper batch is <code>write-only</code>; preflight is
<code>non-mutating</code> and reports only the closed contract and advisory lane
sequence; writer lease coordinates one destination-wide fenced writer without
returning installation or grant identifiers. These routes do not contribute to MCP tool counts, search results,
scopes, or sensitivity filtering.

The Apple scan-status route carries no health values. It records the companion's
own view of its query lanes, which the server keeps as an explicitly unverified
claim. Read the resulting pipeline state through
<code>health.get_intake_status</code>, which separates server-authoritative counts
from that client claim and never lets the claim raise a completeness statement.
The provider-neutral Health tables themselves stay outside the curated Inspector,
so that tool is the operator surface for intake state.

If the Console and MCP discovery disagree, treat the registry/startup state as a
fault and investigate before granting more authority.

## Approvals

The Approvals inbox:

- shows unexpired pending effects,
- starts fresh passkey challenges,
- records approve/deny/expire/execute transitions,
- remains the global fallback for approvals started in other pages.

The inbox also contains a Diagnostic access section derived from the current
OAuth and service-token scope strings. <code>Always allowed</code> stages the
existing connection scope-set action for one passkey approval. After execution,
structured diagnostics run inline and are request-audited without producing a
Pending Action per call. <code>Not allowed</code> removes only the scope directly,
because de-escalation needs no passkey. If diagnostics is a service token's only
scope, the row truthfully offers whole-token revocation instead; empty service-token
grants are not valid. The section is not a delegated action
policy store, and it does not offer misleading per-scope expiry while Auth has
no such representation.

Approval-gated MCP responses include a private-Console
<code>/approvals/&lt;request_id&gt;</code> deep link. That page isolates the exact
persisted request so an agent can direct the owner to the right review without
making them search the inbox. The route preserves its destination across Console
login, but the URL itself grants no authority: approval still requires the owner
session and a fresh passkey assertion bound to that row.
The open detail page updates in place after its matching ceremony or a resolution
from another Console tab. Its passkey callback is request-and-nonce bound, so a
late callback cannot resolve a different row. Resolved or expired requests render
a terminal outcome summary and remove the approval controls.

An in-place approval dialog does not create a second request or a weaker path.
It renders and confirms the same persisted approval row that appears in this
inbox. <code>Approve later</code> closes the dialog and leaves that row pending
here; <code>Discard request</code> denies the row and applies nothing.

Review exact targets, amounts, provider identifiers, and plan payloads before approving.

Automation reviews additionally show the stable schedule/rule identity, action
kind and non-secret specification fingerprint, canonical before/after
definitions, and exact payload/rendered test payload. An enabled recurring
definition carries a standing-authority warning because one approval authorizes
future ticks or matching fires. The policy's management-call count does not
count those later fires.

## Automation

Automation grants/revokes standing policies for auto-grantable tools.

Review:

- connection,
- tool,
- applicable caps,
- applicable allow/deny targets and the exact identifier they match,
- expiry,
- recent usage.

The form derives each limit profile from the selected tools' Registry policies.
It does not show dollar inputs for non-notional tools or target lists for
targetless tools; mixed contexts such as Alpaca split into separate profiles.
Contacts update/delete explains that a list entry is the case-sensitive
vCard UID returned by Contacts reads, with the full contact href used only for a
UID-less card—not an address-book name or URL. Examples are presentation hints,
never submitted defaults.

All rendered constraints are optional. Blank count means no daily count cap and
blank expiry means no automatic expiry (up to 90 days when set). Prefer explicit
constraints and revoke policies that are no longer actively needed.

A delegated-policy grant establishes standing authority, so a valid grant
proposal opens an exact in-place passkey review as soon as its content-bound row
is staged. The effective policy remains unchanged until that same row executes.

Every Task and Trigger proposal initiated in Console—create, update, enable,
disable, delete, run-now, or fire-now—opens an in-place passkey review of the
same content-bound row. Final enabled state does not change that presentation
choice. MCP actions that require fresh manual approval use the global Approvals
inbox; delegated-authorized calls may auto-execute within whatever bounds their
reviewed grant sets. Approve
later from Console preserves the same row in the inbox. An ordinary Console
session cannot bypass the passkey gate.

After successful execution, the originating page refreshes effective state and
shows a concise, payload-free notice. Cron run-now approval queues a durable
execution and returns promptly; the worker checks the staged definition again
before firing.

## Tasks

Tasks is the schedule operator:

- recurring and one-shot jobs,
- next run and enabled state,
- run-now,
- action allowlist,
- history/results.

While a schedule proposal is pending, its existing card remains the effective
definition. The card changes only after approved execution succeeds.

The built-in action calls an optional external agent wake endpoint with a
natural-language prompt.

## Triggers

Triggers provides structured forms for:

- event topics and filters, including retargeting existing event rules,
- condition metrics/comparators/thresholds,
- poll interval and re-nag,
- action selection and bounded templates,
- fire history and errors.

While a rule proposal is pending, its existing card remains the effective
definition. The card changes only after approved execution succeeds.

Use the code-owned topic/metric catalogs rather than assuming arbitrary events.

## Documents

Documents supports:

- auto-upload drag-and-drop,
- up to 100 entries per selection,
- 50 MB per file,
- immediate per-entry ingestion,
- collapsed type folders with lazy LiveView loading,
- an explicit Unfiled folder for documents awaiting or missing classification,
- flat direct results while filename/title, status, or doctype filters are active,
- live OCR/classification state,
- metadata editing,
- reprocessing,
- soft deletion,
- decrypt-on-the-fly original download.

Folders are a visual projection of each document's exact stored doctype, not a
second persisted hierarchy and not a move/copy system. For example,
<code>lab_report</code> is displayed as <strong>Lab reports</strong>. The root
loads folder counts first; opening one folder retrieves only that type without a
page refresh.

Pipeline broadcasts are coalesced before LiveView reload so folder summaries and
the currently open folder update without repeated queries, renders, or a page
refresh.

## CRM

CRM is a dedicated owner workspace rather than a Data Sources detail page.
<code>/crm</code> opens its Contacts root as a bounded master-detail view. The
filter area combines explicit-submit search with an accessible segmented source
radio that switches the directory immediately: <strong>In CRM</strong> is the default
and selects locally
tracked rows, and <strong>In CardDAV</strong> selects rows present in CardDAV. A
third <strong>All</strong> segment selects their bounded merged union. A
contact present in both sources appears in both filtered views; these are source
memberships rather than exclusive set differences. The server applies the source
selection before search, count, and 100-row paging. Typing does not load results
until <strong>search</strong> is submitted. Choosing a segment immediately loads
that source with the current submitted query, resets to the first page, and clears
any selected detail that may no longer be visible. The submitted query and selected
source remain active across previous/next and <strong>refresh</strong>.

The initial default In CRM index renders at most 100 local relationship summaries
and makes no CardDAV directory request. Choosing All or In CardDAV explicitly
performs the strict all-or-error CardDAV fetch and projects the requested rows
within an explicit 5,000-contact source/merge safety bound. The page shows an exact total only when the selected
source is complete; otherwise it shows an <em>at least</em> lower bound and names
the safety-bound state. A
successful strict result is reused for five minutes as an in-memory snapshot of at
most 5,001 allowlisted contacts. Only successes are cached: ordinary directory
and selected-contact reads, identity suggestions, manual identity search, and
confirmation share one single-flight load and may reuse it,
<strong>refresh</strong> bypasses its TTL, and a
successful CardDAV write invalidates it. The supervised provider task has a
configurable 60-second default deadline. The CardDAV provider fetch itself still
fetches and parses the full strict result before applying this caller-side
capacity. A private target multimap shares the same TTL and generation, but only
the unique-target resolver can consume it. Hrefs, ETags, and other raw provider
target data remain absent from the public projection, UI, and logs. The bounded
CardDAV UID remains a server-side join key and never becomes browser input or
rendered copy. If CardDAV is unavailable, In CardDAV says availability is unknown and
does not turn the empty rendered list into an exact zero. All switches to the
bounded local fallback, reports only a local lower bound, and withholds an exact
global total. If the asynchronous refresh itself fails before returning a valid
directory result, the previous rows remain visible and are labelled stale.

The directory status line is the page's canonical polite live status region.
Padded notices add visual separation for loading, CardDAV warnings, and severe
errors without announcing loading or warnings a second time. Local-storage and
refresh failures remain alerts.

The bounded directory projection retains identity-summary fields and local
relationship counts, not contact-point values. Submitted search can still match
allowlisted CardDAV contact-point fields without putting them into a directory
row. Selecting a contact starts a separate contact-point lookup against the same
strict snapshot contract and loads only that contact's local relationship
histories. If the strict source was capped at 5,001 and the selected contact is
not present, the page says its availability is unknown outside the current
safety bound; it does not claim that the CardDAV contact is absent. CardDAV
remains authoritative for contact-card fields and the internal UID link, but raw
UIDs are not rendered or submitted by the page. Emails, phones, messaging
endpoints, and social profiles each expose at most 20 unique displayable
allowlisted values. Before that display projection, the strict snapshot examines
only the first 32 source locator entries in each category, then validates and
deduplicates them. More than 32 source entries, an invalid category shape, or an
invalid or oversized locator marks the category incomplete. Its count remains
exact for the unique displayable values retained by this bounded projection, but
the raw source total is unavailable and is not presented as
<em>showing N of N</em>. Display truncation is independent: a category with more
than 20 retained values reports, for example, <em>showing 20 of 25</em>, and may
also be incomplete. Tags expose at most 50 values with the exact tag count.
Interactions, notes, and confirmed chat days each load the newest 20 rows with
exact totals and explicit truncation. Confirmed chat activity is presented in a
native disclosure closed by default; its summary states the loaded scope, such as
<em>showing newest 20 of 25 days</em>. Opening it reveals the already-loaded
metadata rows, so the compact presentation changes neither payload nor
persistence. Interaction summaries accept at most
2,000 characters and notes at most 8,000 characters; a longer legacy value is
shortened only for display and marked as such.

The selected relationship shell appears immediately. Current CardDAV contact
points and the local relationship profile then load independently under
selection-generation guards. Local relationship state, editors, notes,
interactions, and confirmed chat-day metadata remain withheld until that local
profile is authoritative, so no loading placeholder invents zero values and no
stale task can overwrite a later selection. Once loaded, a compact action
bar opens one local editor at a time for recording an interaction, adding a
note, adding a tag, or changing cadence. No editor is open by default, and
choosing another action replaces the currently open editor. Choosing the active
action again or using its <strong>cancel</strong> control returns to the read-first
detail. Contact points, relationship summary, actions, notes, interactions, and
chat activity use distinct labelled regions with consistent padding. Long entry
headers and timestamps wrap rather than collide, action buttons expose the editor
they control, and closing the detail restores focus to its selected opaque
directory row.

CRM mutations affect only the local relationship store; contact-card changes
remain in the Contacts/CardDAV surface. If CardDAV is unavailable, the bounded
local directory and relationship data remain usable without claiming a remote
contact is absent. If local relationship detail is unavailable, CardDAV contact
points may still be shown but every local write editor is withheld. Confirmed
chat history projects only network, local date, inbound count, and outbound
count. Message content, raw provider peer IDs, raw CardDAV UIDs, and raw chat
account identifiers are never page fields.

<code>/crm/identities</code> is the canonical Identity matching route. It
separates <code>candidate</code>, <code>confirmed</code>, and
<code>ignored</code> rows and renders a compact table of the newest 100 for the
selected state while reporting its full total. Identity, profile hints, suggested
or linked contact, activity, and review action have separate columns. A candidate
may show a conservative exact CardDAV suggestion together with the exact phone,
email, or service-qualified username basis; the displayed name is context only
and never match evidence. One retained-evidence index serves the visible review set.
Suggestions fail closed globally when the strict source reaches its 5,001-contact
capacity; incomplete locator evidence marks only an identity that supplies the
relevant category as <em>not checked</em>. Calm source-bound and incomplete
warnings preserve manual review. Transient provider unavailability receives the
explicit retry action, which bypasses the snapshot TTL. The
owner must confirm a suggestion explicitly, choose another current contact, or
ignore the identity.

Candidate rows have checkboxes plus shortcuts for all shown rows, all current
exact suggestions, and up to 25 current exact suggestions with a supported
Contacts addition. The selection count and eligibility remain visible while the
owner chooses <strong>link only</strong>, <strong>link + add to Contacts</strong>,
or <strong>ignore</strong>. The browser sends row-selection intent only; current
revisions, manual-result choices, CardDAV UIDs, and write targets remain held or
resolved by the server. Bulk link-only and ignore validate at most 100 selected
current rows and apply all or none in one local transaction. Every row in a bulk
link must still have a unique current exact-evidence suggestion.

The manual picker searches only after <strong>search</strong> is submitted and
returns at most 20 owner-selectable results from the same five-minute,
success-only strict snapshot used by the Contacts directory. Formatted phone
input and multi-token names are normalized to improve manual lookup, but neither
becomes automatic link evidence. Selecting a result submits a server-held
result index; a raw CardDAV UID is never a browser field. Picker loading and
results remain row-local and neither rerender nor disable unrelated identity
cards. The UI waits at most 12 seconds. <strong>cancel</strong> or closing the picker stops only that UI
waiter and ignores a result that arrives late; the shared single-flight provider
read may still finish and populate the success cache for a later request.

Confirmation is non-cancellable after submit. It revalidates the selected UID
against the current shared snapshot and performs another strict fetch when the
prior snapshot expired or was invalidated. A known UID can be confirmed even
when the current source is capped. If it is missing from a capped source, its
availability is unknown outside the safety bound and no link is written.
The owner chooses <strong>link only</strong> or, when supported bridge profile
hints are available, <strong>link + add to Contacts</strong>. Both choices confirm
the local CRM links first. The latter accepts at most 25 identities and 25 unique
contacts, groups additions for the same contact into one ETag-bound vCard, then
stages one bounded plural CardDAV effect and opens one shared passkey review;
nothing remote changes
while that row is pending. Approve later preserves it in the global inbox,
Discard request leaves only the local link, and drift/failure can be prepared
again from the confirmed identity. Preparation uses the private, TTL- and
generation-bound unique UID-to-href target retained by the current strict
snapshot, then performs one current-card GET plus ETag check instead of another
directory crawl per contact. The href, ETag, and other raw provider target data remain
absent from the public snapshot projection, UI, and logs; the bounded UID stays
server-side and is never browser input or rendered copy. An equivalent service/value already on the
card requires no approval. CardDAV has no cross-contact transaction, so a batch
can report possibly partial or outcome-uncertain execution. Cancellation, denial,
expiry, drift, failure, or partial execution never rolls back the already-valid
local links. Reconsidering or ignoring the local decision does not remove an
endpoint already written to CardDAV. Local decisions update only their affected
table rows. A CardDAV write invalidates the snapshot without eagerly rematching
the remaining rows: their suggestions stay visible as stale and suggestion-based
actions remain disabled until explicit <strong>refresh</strong>. None of these paths displays
message content or exposes raw provider, raw account, CardDAV UID, href, ETag, or
vCard fields as browser input. The legacy
<code>/data-sources/contact-identities</code> path is retained only as a
compatibility alias and is not the canonical workspace URL.

## LLM

The LLM page is operational, not an MCP tool surface:

- configured routes,
- allowlisted model overrides,
- provider/cost ledger,
- errors/usage.

Vault remains pinned to Mistral regardless of OpenRouter model selection.

## Data Sources

Data Sources lists fixed periodic and on-demand remote flows grouped by area.

Chat activity is a push-intake source in the Other group. It is disabled by
default and remains disabled while <code>BEEPER_INGEST_TOKEN</code> is unset or
invalid. Once configured, its card reports durable last-receipt time, declared
coverage, source-instance count, fenced protocol mode and epoch, and the
privacy-safe writer-lease lifecycle. Its configuration action opens Settings;
the card does not project CRM review counts, status, or actions. A held state says only
that one compatible Companion holds the lease and gives its expiry; it never
names an installation or claims that a Mac is online. Expired or released state
says that the next compatible Companion can acquire ownership. A prior upload or
held lease is not presented as a live connection or proof that the repository's
macOS bridge is configured, active, or currently running.

A held lease offers <strong>release writer lease</strong>. The interaction
stages one revision-bound, nondelegatable
<code>console.release_beeper_writer</code> pending action and opens the shared
inline fresh-passkey review. Approve later preserves that exact row in
Approvals. The effect contains only the expected lease revision, reviewed epoch,
and Console provenance—never the bearer, client grant, installation identifier,
or a derived owner value. Execution atomically fails if ownership drifted or the
lease is no longer held, or releases it; a same-owner heartbeat is not drift. It
does not choose which standby Companion acquires next.

Pending chat identities appear on CRM itself through the Identity matching tab
count and Identity Review stat. The canonical review route remains
<code>/crm/identities</code>. Data Sources owns only intake configuration,
durable lifecycle, receipt, coverage, and writer-lease signals; it does not show
the matching queue or provide an identity-review action.

An SMTP attempt whose final outcome is unknown appears as a needs-review card
only while an unresolved claim exists. That card links to the contextual
<code>/data-sources/email</code> operational exception queue, not to an approval
inbox. <strong>Check Sent</strong> looks only for an exact Message-ID match in
the configured Sent folder, while a missing match or provider error leaves the
outcome unknown. <strong>Record delivered</strong> and <strong>record not
delivered</strong> each stage a nondelegatable, revision-bound owner decision
and immediately open its fresh passkey review. Approve later leaves that same
staged row in Approvals. Neither path resends the original message. See
[Email and Search](Domain-Email-and-Search#unknown-smtp-outcomes).

Cards distinguish:

- not configured,
- disabled,
- not connected,
- connected,
- connected and awaiting a fresh sync,
- connected with automatic sync disabled,
- token expired,
- scheduled,
- history in progress,
- partial,
- needs attention.

Each card states schedule and direction:

- remote → local,
- local → remote,
- bidirectional.

A durable backfill checkpoint is not proof that a worker is running now. The
screen reports lifecycle/outcome, not queue liveness.

After a successful Whoop or Withings authorization, the server saves a new
credential generation and queues a recovery sync immediately. The card changes
to <code>connected · awaiting sync</code>, hides the previous generation's
error from current health, and removes the duplicate re-authorization action.
The original Console tab refreshes from provider lifecycle notifications, with
a bounded pending-only fallback refresh if a notification is missed. A genuine
sync for that credential generation replaces the pending state with healthy,
partial, or failed. If the queue handoff is unavailable, authorization still
succeeds and the normal schedule remains the fallback. A disabled adapter says
so explicitly and does not claim work was queued.

When a source has retained diagnostics, its action strip offers
<code>view recent failures</code>. The dialog shows only failed and partial runs;
successful runs are intentionally absent. Current health and historical failures
remain independent, so a recovered source may be healthy while its recent failure
history remains available for debugging. History shows the newest 20 runs per
source/resource from the last 30 days. Messages and component details are
allowlisted, redacted, and bounded; credential patterns, URL queries, email
addresses, and provider-payload fields are removed before storage.

Environment exposes separate <code>Location forecast</code> and
<code>Weather</code> rows. The former reports CalDAV reconciliation; the latter
reports only Open-Meteo refreshes over stored location hours. A calendar outage
can therefore be diagnosed without making Weather appear unhealthy.
Weather retries transient Open-Meteo transport, HTTP 408/429, and 5xx failures
within each request and retries a still-partial job twice more with bounded
backoff. Successful place/provider portions stay stored between attempts.
Location Forecast also retries a still-partial job only for classified CalDAV or
geocoder transport failures and HTTP 408/429/5xx responses. Semantic location
misses, configuration faults, malformed responses, and ordinary 4xx responses
are retained without repeatedly retrying the same job. Diagnostic row counts are
write counts rather than the size of an already retained location window, so a
failed reconciliation that preserves all existing coverage reports zero rows.

Food analysis has its own on-demand source row covering both logged modalities,
text and photo. It reports the newest analysis outcome, the count of
queued/retrying entries, and retained failed/partial attempts. The dedicated
low-concurrency queue prevents a slow upstream model provider from starving
ordinary scheduled work, while still letting one slow multi-item meal finish
without holding up the meal logged behind it.

The Whoop card also owns a manual <code>import journal</code> action because the
provider API does not expose Journal responses. Its modal accepts only the
bounded Journal CSV shape and reports inserted, updated, unchanged, duplicate,
invalid, conflict, and unmapped-question results. It is available independently of OAuth
connection state, never changes the connection badge, and does not imply that
Journal data participates in the 15-minute API sync. Re-importing overlapping or
identical exports is safe; rows missing from the selected file are retained.
The API sync uses a locally valid token and refreshes only after expiry or a
provider 401. Explicit OAuth <code>server_error</code> and
<code>temporarily_unavailable</code> responses retry twice with bounded backoff.
Because WHOOP rotates one-use tokens, a transport loss, malformed success, or
bare HTTP failure is quarantined rather than retried; <code>invalid_request</code>
and <code>invalid_grant</code> are quarantined as rejected token state. The card
then offers reconnect and scheduled ticks self-gate until fresh authorization
clears the state. Recent failures distinguish OAuth refresh, authentication,
provider HTTP, transport, and privacy-safe rotation-state codes.

Healthy health connections use <code>re-authorize</code> as optional maintenance
copy; <code>reconnect</code> is reserved for credentials that need owner repair.
Parqet requires an explicit disconnect before rebinding, so a connected Parqet
card does not offer a reconnect action. A fresh Parqet grant supersedes the old
binding's keepalive health without deleting retained failure diagnostics.

Scalable Capital appears in the Finance group as an OAuth source with live,
on-demand direction rather than a scheduled synchronization job. Its card shows
connection state, token expiry, granted provider scope, the hosted-MCP transport,
and whether local access is limited to published read operations. When
disconnected, <strong>connect</strong> opens a short-lived owner-bound browser URL
for Scalable native-client registration plus PKCE authorization; MCP access must
first be activated in Scalable under Profile → Security.

Scalable allowlists hosted HTTPS callbacks, so successful consent redirects to
<code>http://127.0.0.1:49179/oauth/scalable/callback</code>. The loopback page is
normally expected not to load because the umbrella does not run a listener on
the owner's device. The signed Connect link first opens an owner-gated, no-store
handoff page and leaves it available while authorization opens in a second tab:

1. On the handoff page, select <strong>Open Scalable authorization</strong>.
2. Grant access in the new provider tab, then copy the entire loopback address
   from its browser address bar.
3. Return to the original handoff page, paste the address into
   <strong>Scalable callback URL</strong>, and select
   <strong>Complete connection</strong>.

The completion POST is CSRF-protected, the handoff page and every response are
no-store, and the Scalable routes disable request logging. The pasted value is
never rendered back into the page. Neither callback URL, authorization code, nor
state enters umbrella application request logs; the callback URL, code, and
provider query do not enter durable storage. The server accepts only the fixed
scheme, host, port, and path with unique callback query keys. The pre-created
opaque state and encrypted PKCE
verifier are single-use and expire after 15 minutes. Invalid, expired, denied,
and already-consumed callbacks fail closed. If provider token exchange fails
after a valid paste, the state is already consumed; return to Data Sources,
request a fresh Connect link, and restart the browser flow instead of submitting
the old URL again.

When connected, only <strong>disconnect</strong> is offered; rebinding another
account requires that explicit disconnect first. Disconnect forgets the
bearer/refresh binding and outstanding callback states. Direct portfolio and
market reads then stop immediately, while the reusable fixed-loopback public
client registration remains local. The card does not claim a sync, import, or
background worker: Scalable data is requested live through the fixed read
gateway.

## Patterns

Patterns is the owner-facing Trust Ledger over persisted aggregate evidence.

The latest-discovery card uses the latest canonical run only. It shows terminal
status and authority, completion time, window/day count, algorithm, ready versus
unavailable source counts, median aggregate source coverage, and warnings.
Expanding it adds lane, terminal status, authority, and evidence-model facts.
Diagnostic runs are intentionally not mixed into this view; inspect them through
the bounded run tools.

Refresh creates a durable canonical receipt and queues the overlap-safe worker.
The control disables while the receipt is queued, running, or retrying, and the
page polls the stable scan id while retaining the last completed evidence. A
duplicate canonical request watches the existing receipt. Terminal partial or
failed state is explicit; a queue or status failure never turns old evidence
into a claimed empty scan. PubSub reload occurs after persistence.

Evidence and owner review are separate axes:

- developing / replicated / strongest / not seen are presentations of the
  machine-owned tentative / recurring / robust / weakened states;
- needs review / following / dismissed are owner workflow choices and never
  alter statistical evidence.

The default view is needs review, all evidence, strongest first, with dismissed
rows hidden. Filters cover review/evidence/sort plus an explicit show-dismissed
control. Sorts are strongest, newest, coverage, or paired sample size. Candidate
pages are bounded to 50 rows and use a revision-bound opaque cursor; if evidence
changes while paging, the view restarts at page one and announces why. There is
no free-text search or diagnostic-run browser in this surface.

The compact index shows the observational summary, labelled Evidence and Review
states, paired days/window, and last confirmation. Selecting a row opens:

- factor and outcome labels/domains,
- latest canonical evaluation and a caveat for a training-only hit, comparable
  miss, contradiction, or non-evaluable check,
- retained qualification facts and recent evidence history,
- aggregate association, family-wise p-value for v2, window, and source
  provenance behind an advanced disclosure,
- an explicit observational-not-causal boundary.

A latest v2 hit is called confirmed only when its retained holdout passed. A
training-only hit is labelled as unconfirmed and does not replace a stronger
recurring/robust projection. Legacy rows remain visibly unverified, preserve
their review choice, and do not receive invented v2 qualification checks.

Review changes use optimistic concurrency. A stale edit reloads instead of
clobbering newer evidence or preference state. One-level Undo uses the returned
revision and restores focus to the affected row. Dismissal hides a row by default
and suppresses owner notifications but does not delete it or stop evidence
collection.

The page renders only bounded aggregate evidence. It never renders raw daily
series, notes, tracks, place labels, coordinates, or provider payloads.

## Inspector

Inspector requires a fresh passkey and grants a fixed 15-minute window.

Features:

- curated contexts/collections,
- allowlisted fields,
- read-only SQLite handles,
- bounded keyset pages,
- lazy large payloads,
- logical asset ids,
- decrypt/preview/integrity actions,
- no SQL console,
- no mutation/export/path browsing.

The window does not extend on navigation or reads.

## Requests

Requests captures every MCP <code>tools/call</code> at the tool execution seam:

- calling connection,
- scope at call time,
- tool,
- arguments,
- result,
- status,
- duration.

The page shows a rolling retention of up to 2,000 requests / 30 days and supports
filtering plus pretty/raw JSON. Because request bodies can contain personal data,
keep the Console private and avoid copying raw rows into tickets or Wiki pages.
Arguments and results are intentionally stored as plaintext JSON in
<code>audit.db</code> (64 KiB cap per body), without field-level redaction.
Physical pruning runs at writer startup, hourly, and after each 200 writes.
The stored-Beeper-token redemption route is not an MCP tool and never enters this
request ledger. Its Phoenix route logging is disabled, and its value-free
approval/redemption audit never contains the response bytes.

## Security and Settings

Security manages passkeys and security state. Settings manages encrypted runtime
overrides. A stored override takes precedence over its validated deployment
environment value; clearing it falls back to that value or, for typed settings,
the privacy-preserving catalog default. Saves and clears update the live
application without a redeploy and are audited.

Changing credential destination hosts/endpoints stages a passkey approval.
Changing <code>LOCAL_TZ</code> also stages a fresh passkey ceremony once any
passkey exists; the zero-passkey bootstrap may set it directly. The timezone
must be a valid IANA name. It controls local-day domain behavior but never the
delegated-approval daily cap boundary, which is fixed to UTC.
Home, travel-calendar inference, and live location do not change this global
setting automatically; their place timezones remain evidence rather than
authority to re-date domain data.

Email's <code>Allowed send recipients</code> is a typed comma-list control.
Exact addresses and whole domains beginning with <code>@</code> restrict the
global To+Cc boundary; empty means all syntactically valid recipients. The
approval review names that empty state as unrestricted. This setting is distinct
from Automation's recipient allowlist, which only controls whether an otherwise
globally valid send may auto-execute. An empty delegated allowlist adds no target
restriction, and a non-empty one can only narrow the global boundary.

Saving, clearing, and importing a step-up setting all use the same gate. The
pending action binds the reviewed setting revision; clears additionally bind the
exact normalized fallback. If state or fallback drifts before approval, the
action fails and must be reviewed again instead of applying stale intent.
After passkey enrollment, a Settings-originated set, clear, or import immediately
opens the shared inline approval modal for that exact pending row. The effective
setting does not change before execution. <code>Approve later</code> closes the
modal while leaving the same row recoverable in Approvals; it does not create a
second request or a second execution path.

The Email recipient boundary is a step-up setting for all three mutation paths,
because saving an empty list, clearing to an empty fallback, or importing a
broader environment value can widen global send authority.

Credentials remain write-only by default. The sole copy control is
<strong>copy stored token · passkey</strong> for an encrypted-store Beeper ingest
token. An environment-only token must first use <strong>import from env</strong>,
which preserves its exact value. Starting a copy stages a value-free
<code>console.reveal_secret</code> row bound to the exact stored revision; nothing
is changed or rotated. A fresh passkey may authorize only the current Console
session and the still-connected Settings tab that originated the request.

The shared review explains that <strong>Approve later</strong> works only while
the original Settings tab stays open. Open Approvals in a new tab in the same
Console session; the inbox can approve the row but cannot display or deliver the
token. On success, only the original LiveView may claim the fresh 256-bit
capability required by the CSRF-protected, route-logging-disabled redemption
POST. The tab holds the no-store response bytes under a 30-second copy deadline,
rechecks that deadline whenever the page resumes, and writes them to the
clipboard only after the owner chooses <strong>copy now</strong>. Dismissal,
expiry, navigation, disconnect, revision drift, replay, session change, or
restart fails closed.

The hook wipes bytes on active-page expiry, dismissal, copy, navigation, and
destruction; heap erasure while a browser is suspended is best effort. Paste
promptly and treat the clipboard write as an explicit owner-authorized transfer
that may be retained or synchronized outside the Console.

No plaintext enters the PendingAction, approval result, audit, URL, LiveView
state or event, rendered HTML, DOM attributes, or browser storage. This recovery
does not rotate the shared bearer or disturb another Mac. The native Companion's
CRM field and each Mac's separate Beeper Desktop Approved Connection token remain
write-only; rotate credentials if exposure or compromise is suspected.

The Todos default-calendar control discovers only VTODO-capable CalDAV
collections. It displays their names for selection but saves the selected
collection's canonical URL. That setting is the write target when a later Todo
sync creates a remote VTODO for a local-only todo; it does not narrow normal
remote reads, which span the available VTODO-capable calendars.
The control reports loading and the loaded, empty, or failed discovery outcome
beside the picker. Discovery does not change the configured default, and a
failure leaves the current selection intact.

Environment data synchronization is an explicit boolean and defaults to
disabled. It permits three independent six-hourly jobs to run: Location Forecast
derives stored location evidence when both home and CalDAV are configured, while
Weather needs home and fetches Open-Meteo weather, air quality, and pollen before
building stored daily summaries. The third, Location Backfill, reconciles older
calendar windows into the same stored location hours and does nothing at all
unless <code>:environment_location_backfill_floor</code> is set, which is a
typed Console setting under Environment. It can rewrite derived location rows
years back, and reports its own cursor and errors on the Location forecast card
rather than under a source of its own. Setting a distant floor commits to days
of extra CalDAV reads and geocoding, so choose it deliberately. Clearing the
Console override stops the walk only when
<code>ENVIRONMENT_LOCATION_BACKFILL_FLOOR</code> is unset in the deployment
environment; otherwise clearing activates that fallback and the walk continues
from its date. Saving and clearing are both step-up mutations once a passkey is
enrolled. Saving <code>enabled</code> does not start either
job immediately; it takes effect at the next scheduled run. This setting does not
synchronize deployment environment variables—the separate <code>import from
env</code> action migrates supported deployment values into the encrypted
Settings store. Disabling scheduled synchronization does not delete already
stored Environment data.

Travel calendars are a typed list: <code>load CalDAV</code> discovers available
calendar names, then the owner checks the calendars whose events count as travel
evidence and saves that list. <code>load CalDAV</code> reports loading and the
loaded, empty, or failed discovery outcome beside the picker. The bounded picker
keeps stored and unsaved checks visible while discovery refreshes. Discovery
itself does not change the stored selection, and an empty or failed discovery
leaves the current draft intact.

Home uses a separate domain-aware card rather than a raw string field:

1. Enter a city or place and resolve it.
2. Review the bounded canonical candidates returned by the geocoder.
3. Choose one candidate to persist as the sole Environment home.

Previewing never changes the current home. After selection, the canonical place
is stored in <code>environment.db</code>. If Environment data synchronization is
disabled, it remains disabled and no refresh is queued. If synchronization is
enabled, Weather is queued; Location is also queued when CalDAV is fully
configured. Queue or audit failures are surfaced but do not roll back the
already-persisted home. Correct the reported operational failure rather than
reselecting a different place; enabled periodic synchronization can reconcile
the retained home on a later run.

Apart from the narrowly scoped Beeper copy delivery above, secret values are
never returned after storage. The home label and non-secret typed settings are
visible only inside the authenticated private Console.

## Scheduled jobs

Default Oban cron:

| Schedule | Worker | Purpose |
|---|---|---|
| Every minute | Cron Tick | Enqueue due schedules |
| Every minute | Trigger Tick | Enqueue due condition evaluation |
| Every minute | Approval Expiry Sweeper | Expire abandoned pending effects |
| Hourly at :17 | Auth DCR Sweeper | Prune expired OAuth artifacts |
| Daily 03:07 | Approval Chain Verifier | Verify security audit chains |
| Daily 03:23 | Sync Diagnostics Pruner | Delete failure rows older than 30 days |
| Every 15 min at :08/:23/:38/:53 | Whoop Sync | Provider sync, self-gated; staggered off shared quarter-hour boundaries |
| Hourly | Withings Sync | Provider sync, self-gated |
| Hourly | Music Sync | Recent Last.fm sync and backfill resume |
| Every 6h at :10 | Location Forecast | CalDAV evidence into stored location hours |
| Every 6h at :20 | Weather Sync | Open-Meteo over stored location hours |
| Every 6h at :40 | Location Backfill | Older CalDAV windows into stored location hours; off unless a floor is set |
| Sunday 04:35 | Insights Discovery | Durable canonical pattern scan receipt |
| Every 6h | Parqet Keepalive | Keep Connect token warm |
| Every 12h at :30 | Parqet Rent Sync | Push due rent |
| Hourly at :15 | Food Image GC | Delete orphaned uploads |
| Every 6h at :45 | Food Archiver | Archive old photos when S3 configured |
| Every 10 min | Email Vault Ingest | Pull attachments from configured folder |

Operational Oban rows are pruned after 24 hours. Current source status remains in
the owning context; failed/partial sync diagnostics use the separate bounded
failure ledger so debugging evidence outlives the queue without becoming a log of
every successful run.

<code>/oban</code> (Oban Web) is the view over that queue state, reachable from
the Console nav. LiveDashboard has no Oban page and no Oban telemetry is wired
into it, so before this route a queue could not be observed at all.

The page is strictly observational. Oban Web's permissive defaults are both
closed by <code>McpWeb.Console.ObanResolver</code>:

- <strong>Read-only.</strong> Retry, cancel, and delete are Console-originated
  administrative effects — retrying a Cron run re-runs its bound action, and
  retrying a Trigger fire re-fires a rendered payload. Such effects are staged
  through the approval gate with content-bound bytes and a passkey, and a generic
  dashboard cannot stage anything, so offering the buttons would create a second
  ungated path to effects the gate exists to own. It is also unnecessary:
  Lifeline returns an orphaned job to <code>available</code> on its own.
- <strong>Arguments and meta are redacted</strong> to key names only. Job args
  carry context-owned payloads such as trigger event snapshots, rendered action
  payloads, and vault filenames. Rendering them would make this an undocumented
  cross-context raw-record surface reachable from an ordinary Console session,
  bypassing the Inspector's separate fresh-passkey tier that exists for exactly
  that data. Worker, queue, state, timing, and attempt counts are unaffected.

<code>Oban.Plugins.Lifeline</code> returns jobs orphaned in <code>executing</code>
back to <code>available</code> after the rescue window. This is load-bearing
rather than cosmetic. A node that stops mid-run leaves its job executing forever; on a
serial queue that occupies the only slot, and a worker whose uniqueness covers
<code>executing</code> then rejects every later insert as a duplicate. One
restart can therefore wedge a recurring job permanently while the scheduler keeps
running everything else — which is exactly how the derived-sleep backfill stalled
before the plugin was added. A job that has exhausted its attempts is discarded
rather than looped.

The rescue window is a correctness boundary rather than a responsiveness knob,
and it is deliberately kept at Oban's 60-minute default. Lifeline cannot
distinguish a dead node from a slow job, so a job still legitimately running when
the window elapses is made available again and may execute a <em>second</em>
time — for a Cron command or webhook action, that means performing an external
effect twice. The window must therefore exceed every legitimate worker runtime.
The longest bounded work here is a Cron action, whose operator-supplied
<code>timeoutMs</code> is clamped to a fixed ceiling for exactly this reason: an
unbounded timeout would leave the bound unprovable. A test asserts the window
stays above that ceiling.

Two further caveats are worth knowing. <code>Oban.Engines.Lite</code> (SQLite)
does not implement <code>rescue_jobs/3</code>, so Oban falls back to the Basic
engine's implementation, which its own source describes as written for Postgres;
that fallback is portable Ecto and does work here, and a test asserts the rescue
against SQLite rather than trusting the assumption. And discarding an orphan
skips the worker's own terminal failure path, so a one-shot worker that marked a
domain row in progress before its node died leaves that row un-finalized.
Lifeline does not introduce that gap — without it the row is stuck anyway and the
job additionally stays <code>executing</code> forever — but terminalizing such
rows needs a per-worker reconciler that does not exist yet.

## Probes

- <code>/health</code>: liveness, returns <code>{"status":"ok"}</code>.
- <code>/ready</code>: verifies Auth repo, Oban repo, Finch, and a non-empty tool
  registry; returns 503 without internal component detail when not ready.
