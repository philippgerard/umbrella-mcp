# Security Model

The security model assumes a single human owner, potentially untrusted or
over-privileged MCP clients, public network exposure of the MCP endpoint, and
highly sensitive personal data.

This model describes what the code and tests in the repository enforce. It has
not been independently audited. To report a vulnerability, use the private route
in the repository's <code>SECURITY.md</code>; do not open a public issue.

## Trust boundaries

| Boundary | Trust decision |
|---|---|
| Public MCP transport | Bearer authentication is mandatory |
| Connection | Explicit least-privilege scopes |
| OAuth authorization consent | Private Console plus fresh WebAuthn after passkey enrollment |
| Sensitive scope addition | Fresh owner passkey |
| Sensitive tool effect | Content-bound per-action approval or delegated policy |
| Console | Private-network reachability plus owner session |
| Passkey mutation | Existing-passkey step-up after bootstrap |
| Inspector | Separate non-sliding 15-minute passkey window |
| Insights pattern ledger | Aggregate-only disclosure; immutable run evidence is separate from canonical candidate authority |
| Provider credentials | Encrypted, write-only-by-default store; redirect-safe host changes; sole stored-Beeper-token copy exception requires a fresh passkey and origin-bound one-use delivery |
| Vault originals | Dedicated AES-256-GCM key and single-vendor egress |

No single bearer, browser session, or network location is treated as universal authority.

## Layer 1: bearer identity

Every <code>/mcp</code> request requires:

- an OAuth access token, or
- a service token.

Auth validates issuer/audience/resource and normalizes the principal for Anubis.
There is no IP-based bypass.

OAuth uses authorization code + PKCE S256 and rotating refresh tokens. The public
authorization endpoint validates and stores a short-lived opaque request, then
redirects to the private Console for consent; it does not mint codes directly.
Refresh tokens remain hash-only. Reuse of the immediately previous token is
rejected without revoking its successor during a short retry window; replay after
that window revokes the full family. Protocol-only refresh capabilities never
become MCP tool authority.
Service tokens are named, scoped, and revocable.

## Layer 2: deny-by-default scopes

- Consent starts with no scopes selected.
- A fresh passkey-authenticated OAuth consent may grant sensitive scopes in the
  reviewed initial scope set.
- The zero-passkey owner-password bootstrap cannot grant sensitive scopes;
  sensitive scopes added later require a fresh passkey-approved connection change.
- Every Parqet, Scalable, Alpaca, Bank, and aggregate Finance scope is sensitive
  to add. Existing grants remain effective when that classification changes;
  Direct-tier calls do not gain a per-action approval merely because their scope
  required step-up.
- Both <code>insights:read</code> and <code>insights:write</code> are sensitive to
  add because they disclose or update a federated aggregate ledger that can
  include Mood-derived evidence. Queuing discovery is a local direct-tier write,
  not a delegated external effect.
- Anubis filters tool discovery and denies tool calls.
- <code>Mcp.Registry</code> refuses to boot with a scopeless registered tool.
- Declared scopes must come from the supported vocabulary.
- Sensitive aggregate scopes inherit sensitivity from upstream contexts.

See [Authentication and Scopes](Authentication-and-Scopes).

## Layer 3: approval-gated effects

These effects require approval in addition to a scoped bearer:

- Alpaca place/cancel/close
- Email send
- Calendar update/delete
- Contact update/delete
- Cron schedule create/update/delete/run-now
- Trigger rule create/update/delete/fire-now

CalDAV VTODO sync uses <code>todo:write</code> to queue work directly.
It requires a complete remote read and checks local revisions and CalDAV
preconditions before pushing remote changes.

Scalable Capital is read-only at the local boundary. The hosted server's 11
published mutation/order names are not registered as local tools and are rejected
by a fixed allowlist even when remote metadata advertises them. The
<code>scalable:write</code> scope exposes only an owner-bound OAuth connection URL;
it is not upstream portfolio or trading authority. No Scalable trade surface may
be added until fixed schemas and the provider's fresh confirmation semantics can
be represented as content-bound, approval-gated effects without a generic
passthrough.

The tool resolves a canonical effect, persists the effect and its hash, and
returns a pending request. A fresh WebAuthn assertion approves the persisted
effect; execution does not rebuild a different effect from mutable request args.

Console-originated automation proposals open an in-place dialog. MCP proposals
that require fresh manual approval use the global Approvals inbox;
delegated-authorized calls may auto-execute within whatever bounds their
reviewed grant sets. Approve later
moves no authority: it leaves the same row recoverable in that inbox. Both
manual presentations use the same persisted row, review floor, row-derived
challenge, fresh passkey, single-use transition, executor, and drift checks.

Approval text is directionally isolated, and invisible Unicode direction or
control characters are rendered as visible escapes without changing the stored
effect. Inline ceremonies have a bounded timeout; request id plus ceremony nonce
make any late browser response inert.

Drift or replay fails closed.

Cron and Trigger effects bind both stable rule identity and a non-secret
fingerprint of the selected action kind/specification. Approving an enabled
recurring definition intentionally grants standing authority for future ticks or
matching events without another passkey per fire. A delegated daily count covers
the management call, not those later fires. An action-registry or endpoint
remapping disables the old rule instead of redirecting it.

Their delegated-policy targets are type-prefixed SHA-256 tokens over
domain-separated, byte-length-prefixed identity/action fields and compare
exactly. This prevents case folding or delimiters inside agent, schedule, or
rule names from making distinct automation authority share a target. Human
policy targets such as symbols and recipients retain case-insensitive matching.
Legacy or malformed entries in an exact automation allow/deny list fail closed
to manual approval; constrained policies must be re-granted with canonical
tokens after this format change.

Cron run-now approval enqueues the exact staged effect. The durable worker
revalidates definition and action binding immediately before firing, so a
multi-minute command or agent wake never blocks the passkey LiveView request.
Ordinary due Cron runs likewise carry the enqueue-time canonical definition and
action fingerprint; the worker discards the queued run if either has drifted
before execution. Legacy id-only queue entries fail closed.

Queued Trigger event fires carry the canonical rule that matched and the exact
rendered action effect. The worker discards the fire if the rule was edited,
disabled, deleted, or rebound before execution; legacy id-only entries fail
closed. Event workers atomically recheck cooldown and once-per-subject state
while taking a durable per-trigger execution lease. Competing jobs snooze, then
observe the committed suppression state or recover an expired orphaned lease,
so distinct subjects cannot race through one cooldown window. Condition rules
atomically claim a false-to-true edge before invoking the action, and
evaluation-job uniqueness outlasts the longest synchronous action budget,
preventing overlapping polls from executing one edge twice.

During the action-binding upgrade, all pre-gate schedules/rules are disabled
before they can fire (and Cron next-run timestamps are cleared). One fresh
approved update is required to resume each existing automation.

Bank and Mood illustrate the distinction between grant sensitivity and action
sensitivity: their scopes are passkey-sensitive to add, but their local writes
do not use the per-action gate.

## Layer 4: delegated auto-execution

The owner can grant a connection standing authority for an auto-grantable
sensitive tool.

A delegated-policy grant staged from Console opens an in-place passkey dialog
over the same persisted row. The existing policy remains effective until the
approved row executes, and the grant itself is never auto-eligible.

Optional constraints:

- per-action notional cap,
- daily action-count cap,
- daily notional cap,
- target allowlist,
- target denylist,
- expiry.

Applicability is declared per tool in the Registry policy. Dollar limits are
accepted only for tools with a USD amount function; allow/deny lists are accepted
only for tools with a target function. Daily count and expiry are universal and
optional. The Console renders the same capability model, and server validation
rejects unknown, malformed, or inapplicable fields before any policy is replaced.
Multi-tool grants validate first and replace policies in one transaction.

Contact update/delete lists match an
individual vCard UID case-sensitively, falling back to the pinned full contact
href only if the card has no UID; they never grant an address book wholesale.

If a configured bound cannot be evaluated, the system falls back to manual
approval. Daily reservations are serialized in an immediate SQLite transaction
and include in-flight approved actions so concurrent calls cannot race past a cap.
Daily usage uses a fixed UTC calendar-day boundary, independent of
<code>LOCAL_TZ</code>, so a runtime timezone change cannot reset or shift cap
accounting.

Constraints are currently optional. A grant with no expiry/caps remains active
until revoked. A configured expiry is capped at 90 days. Treat an unconstrained
grant as exceptional authority, review it visibly, and revoke it when no longer needed.

Every auto-execution is audited and notified through the configured notification
channel or logs.

Email adds an independent global recipient boundary before delegated evaluation.
An empty global Settings list allows all syntactically valid recipients; a
non-empty list restricts exact addresses and whole <code>@domain</code> values.
Delegated recipient constraints may narrow auto-execution inside that boundary
but cannot widen it. The global boundary is checked again at execution so a
newly restrictive list turns a stale pending send into drift. Malformed
non-empty configuration fails closed.

For recurring automation, auto-policy caps constrain create/update/delete/run or
fire-now management calls only. They are not per-fire budgets for the enabled
rule created by that call.

## Layer 5: Console separation

The Console:

- is a separate Phoenix endpoint and cookie,
- binds to loopback,
- requires an owner session for normal operator pages,
- completes staged OAuth authorization requests,
- applies CSP and secure response controls.

Two further properties are deployment requirements that the application cannot
enforce by itself: the Console must be served only through a private-network
access layer, and the public reverse proxy must not route to it.

Possessing a Console session is not approval authority.

Console Task schedules and Triggers use the same canonical approval effects and
executors as MCP writes for create/update/toggle/delete/run-now/fire-now. The
owner session can stage or reject them, but cannot execute them without a fresh
passkey.

Every Console-originated create, update, enable, disable, delete, run-now, or
fire-now proposal opens an in-place dialog over its exact staged row. Final
enabled state is not a presentation eligibility test.
<code>Approve later</code> retains the same pending row in the global inbox;
<code>Discard request</code> denies it. MCP proposals requiring fresh manual
approval use the inbox, while delegated-authorized calls may auto-execute.
Effective state does not change before execution, and completion notices are
concise and payload-free. These routing and presentation choices confer no
additional authority.

## Passkey model

### Login

The owner can use password/passkey login to establish an ordinary Console session.
Passkey login challenges live in a short-lived server-side store keyed by a
random Console-session binding. Verification atomically consumes the challenge
before checking the assertion, so a copied old pre-authentication cookie cannot
restore or replay it. Password login, passkey login, logout, and Console-session
rotation invalidate any outstanding challenge for the old binding. Public login
challenges have an independent bounded capacity and one live expiry timer per
binding; when full, passkey sign-in is temporarily unavailable while password
login remains available. Inspector and approval challenges do not consume this
capacity.

### OAuth authorization consent

OAuth consent happens inside the private Console after the public endpoint stages
a short-lived single-use request. Consent displays the exact client, redirect
URI, and available scopes. Once any passkey is enrolled, a fresh user-verified
WebAuthn assertion is mandatory and owner-password fallback is forbidden. The
same row-bound ceremony may grant the complete reviewed set, including sensitive
scopes. With zero passkeys, the owner password is the bootstrap path and
sensitive scopes are removed server-side. This dedicated route does not treat an
existing Console session as approval authority; the fresh factor authenticates
the authorization transaction itself. The factor requirement is monotonic per
staged request, preventing credential removal from downgrading an in-flight
passkey ceremony to password.

Approval and denial do not relax the Console's same-origin form policy. The
server derives the final callback only from the staged, validated request and
returns a no-store completion page that performs a nonce-authorized top-level
navigation, with a plain continuation link as fallback. The browser never
submits client-controlled OAuth authority through that handoff page, and replay
of the consumed request remains unavailable.

The hash-chained Console audit retains successful authorization, factor, client,
redirect URI, requested/granted scopes, and passkey credential id where
applicable; it never records the owner password or issued authorization code.
Factorless denial is not falsely attributed to the owner or retained in the
permanent chain.

### Enrollment

- The first passkey bootstraps from the owner password while the approval tier is inert.
- Once a passkey exists, adding/removing a passkey requires a step-up from an existing key.
- Enroll a platform key and a roaming backup.

The final first-passkey enrollment write is serialized with every
zero-passkey-only Settings mutation. Whichever operation commits first defines
the authority boundary: after enrollment commits, save, clear, and environment
import paths that require step-up can only stage a passkey approval. Registration
mode is bound when the ceremony starts; a stale bootstrap ceremony is rejected
if a different first passkey commits before it completes.

### Sensitive action approval

Each staged sensitive action uses a fresh passkey ceremony bound to that action's
persisted payload. It is separate from login.

### Inspector

Inspector uses another fresh passkey ceremony:

- absolute 15-minute deadline,
- non-sliding,
- bound to the Console session id,
- bound to the credential that opened it,
- credential removal revokes it,
- no password fallback.

Inspector queries use curated catalogs and OS-enforced read-only SQLite access.
There is no arbitrary SQL, mutation, export, or physical-path browser.

## Secrets and redirect safety

<code>secrets.db</code> is an encrypted runtime override layer.

- Sensitive values are write-only by default.
- Stored rows override environment configuration live.
- Values are encrypted with AES-256-GCM.
- Startup is ordered and fail-closed: repositories and migrations finish, the
  supervised Settings barrier applies overrides, and only then may outbound
  processes, Oban automation, or MCP serving start. Read/decryption failure
  aborts boot instead of falling back to stale environment values.
- Host/endpoint changes are passkey-gated because they choose where credentials
  will be transmitted.
- Passwords/tokens are not placed in pending approval payloads.

The sole recovery exception is the encrypted-store
<code>beeper.ingest_token</code>. No other credential is eligible, including an
environment-only Beeper token and the per-Mac Beeper Desktop Approved Connection
token. An environment fallback must first use the existing exact-value import
path so the reviewed revision belongs to an encrypted stored row.

Every copy attempt stages <code>console.reveal_secret</code> as a value-free
PendingAction. Its effect carries only the catalog context/key, display label,
vault-keyed expected stored revision, and Console provenance. The revision is a
domain-separated HMAC derived from the vault key, so pre-passkey approval
metadata is not an offline verifier for candidate token values. The action
cannot be delegated. The ordinary owner session is not enough: execution
requires a fresh user-verified passkey and server-side context for the same
Console session. Approval verifies that the original Settings LiveView is still
connected and the exact reviewed revision still exists; mutation, clear,
logout/session rotation, origin disconnect, expiry, or process restart fails
closed.

Approval creates only an opaque, one-use, short-lived grant. After the durable
resolution, the grant registry authenticates the actual calling process and
allows only the recorded origin LiveView to claim a fresh 256-bit redemption
capability. The raw capability is returned once, only over that LiveView socket;
the registry retains only its domain-bound digest. The original Settings
tab—not the Approvals page—submits it with the request id in the single
CSRF-protected POST. The route requires Console authentication, disables Phoenix
route logging, returns a private no-store response, and atomically verifies the
request, session, live origin, expiry, and capability before consuming the grant
and decrypting the exact revision. Missing or wrong capabilities do not consume
the valid grant.

The browser sets wall-clock and monotonic 30-second copy deadlines, checks them
before copy and whenever the page resumes, and writes bytes to the clipboard
only after a separate owner click. Dismissal, navigation, hook destruction, or
active-page expiry clears the in-memory bytes. JavaScript cannot guarantee the
instant of heap erasure while the browser is suspended; the resume check fails
closed before another copy.

The operating-system clipboard, cross-device clipboard synchronization, and
clipboard managers are outside that JavaScript-memory guarantee; copying is an
intentional owner-authorized transfer and may be retained there.

Plaintext is absent from the PendingAction payload, approval outcome, audit,
URL, LiveView assigns and events, rendered HTML, DOM attributes, browser storage,
and failure responses. The durable outcome records only ephemeral-delivery
metadata, and the redemption audit names only the setting. Approve later can be
completed only from the same Console session while the originating Settings tab
remains open; the inbox itself never becomes a secret display. Recovery neither
rotates the shared CRM bearer nor changes another Mac. If compromise is
suspected, rotate the bearer and update its consumers instead.

Redirect-sensitive fields:

- SMTP relay
- IMAP host
- CalDAV base URL
- CardDAV base URL
- external automation wake endpoint URL

### Hex audit exceptions

The root <code>mix.exs</code> <code>hex: [ignore_advisories: ...]</code> list
acknowledges exactly two unfixed Cloak advisories. Every other advisory and
retirement still fails <code>mix hex.audit</code>.

| Advisory | Package | Why it does not apply |
| --- | --- | --- |
| CVE-2026-95105 (EEF-CVE-2026-95105, HIGH) | <code>cloak</code> 1.1.4, AES-CTR has no ciphertext authentication | <code>Mcp.Vault.init/1</code> replaces the cipher list with one AES-256-GCM cipher. CTR ciphertext has no matching cipher, and altered GCM ciphertext fails authentication. |
| CVE-2026-94206 (EEF-CVE-2026-94206, MEDIUM) | <code>cloak_ecto</code> 1.3.0, PBKDF2 field ignores the iteration count | The only Cloak Ecto type is <code>Mcp.Encrypted.Binary</code> (<code>Cloak.Ecto.Binary</code>). No PBKDF2 field exists. |

<code>apps/mcp/test/mcp/vault_cipher_test.exs</code> exercises the GCM-only
vault, tampered-ciphertext rejection, and CTR-ciphertext rejection.

Remove an entry when a patched <code>cloak</code> or <code>cloak_ecto</code>
release is locked. Remove both entries if Cloak is replaced. Re-evaluate before
adding any non-GCM cipher to <code>Mcp.Vault</code> or any
<code>Cloak.Ecto.PBKDF2</code> field.

## Vault security

- Original documents are encrypted at rest with a dedicated key.
- The original volume and metadata database are separate.
- Download is Console-only and decrypts on demand.
- OCR/classification egress is pinned to Mistral first-party.
- Provider file uploads are deleted after OCR.
- Vault content never routes through OpenRouter.
- Knowledge requires <code>vault:read</code> before searching OCR text.
- Timeline exposes bounded metadata only.

## Email security

Sending:

- sensitive scope addition,
- per-message approval/delegation,
- recipient allowlist,
- daily cap,
- full recipient-union target evaluation,
- durable pre-transport claims that block automatic retry after an unknown
  outcome,
- exact one-shot attempt ownership that keeps a live SMTP call ineligible for
  reconciliation and promotes only an abandoned claim,
- positive Sent-folder Message-ID evidence or a fresh passkey-bound owner
  decision before an unknown claim becomes terminal.

Reconciliation never retransmits the staged message. A no-match result is not
treated as proof of non-delivery, manual resolution is revision-bound and
nondelegatable, and any intentional resend is a separately staged action with a
new idempotency key. The configured Sent folder is itself evidence authority, so
changing, clearing, or importing that setting requires content-bound passkey
step-up after enrollment.

Reading:

- optional mailbox subtree sandbox,
- server-LIST-validated folder identity,
- failure closed on folder lookup,
- OTP/auth-link redaction applied separately.

The read sandbox reduces blast radius but does not change the meaning of
<code>email:read</code>; clearing it widens reads again.

## Ingress tokens

Document upload, food-photo intake, location ingest, Apple Health companion
ingest, and CRM chat-metadata ingest use independent application tokens. Each
route returns 503 while its token is absent. These tokens are not OAuth scopes
and should not be reused as MCP service tokens.

The food-photo token authorizes only <code>POST /food-photo</code>. That route
stores the image, creates or reuses a Food entry, and queues analysis, but grants
no Food read access.

The Apple Health token authorizes only three routes:
<code>POST /health/apple/batches</code>, the static
<code>PUT /health/apple/series/chunks</code>, and
<code>POST /health/apple/scan-status</code>. All three also require a valid stable
installation UUID header, which the server treats only as a pseudonymous
transport reference. All installations use one server-owned logical Apple
connection; the installation is not treated as producer or device identity. The
batch route accepts only bounded version-1, version-2, or version-3 schemas and
returns receipt metadata rather than submitted Health values or source
identifiers. Object acknowledgements and predecessor-conflict hints are keyed
only by input ordinal and never disclose the object UUID or Health value. Its job
payload carries only the opaque receipt id. The version-3 chunk route receives
its HealthKit UUID, index, and offset only in the authenticated closed JSON body;
its static URL avoids leaking identifiers through access paths. The scan-status
route carries no Health values and retains only the companion's bounded,
explicitly unverified per-lane claim; it changes no anchor, outbox, or batch state
and can never raise a completeness statement.
The token grants no MCP scope or Health read access. Keep the production token
random, independent, at least 32 bytes, and inside the RFC 6750 bearer-token
character set, but leave it unset until the trusted companion demonstrates its
atomically separated captured/acknowledged per-query-lane HealthKit anchors in a
real on-device fixture plus controlled companion canary outside production. The
native client owns that durable outbox discipline in code, but the signed exact
build still requires the physical-device gate. Its shared static
bearer has no pairing or per-installation revocation, and accepted receipts are
not polled for projection completion, so the current build remains manual-canary
only. The initial nil-anchor query after explicit activation may export the
complete accessible history.
Fresh and legacy client states fail closed with transfer inactive. Local
credential-free authorization and credential storage do not enable background
delivery, capture, or upload. Only the explicit activation action persists the
enabled flag and begins import; observer, launch/foreground, and manual paths
require both activation and a credential. Pausing disables those attempts while
retaining credentials and synchronization state for an explicit resume; it also
prevents a multi-request series upload from starting another chunk or parent
request after the current request boundary.
The first configuration binds protected synchronization state to an opaque
fingerprint of the canonical final intake endpoint. Replacing the bearer rotates
only the token for that endpoint; it cannot redirect an existing outbox. A
destination mismatch fails closed, and changing destination requires a reset
that is refused until every lane outbox and accepted-series cleanup intent is
empty. Reset removes orphaned local spool evidence before clearing state; any
cleanup failure preserves the binding. It therefore cannot discard pending,
quarantined, or not-yet-cleaned Health evidence. Manual requeue of a corrected permanent
failure clears only retry state and preserves the exact batch id, payload, and
FIFO position. It excludes composite conflicts: making unchanged local content a
server successor requires the separate user-confirmed action, a fresh HealthKit
reread, the server's expected base, and another confirmation after any further
409.

Wire versions 2 and 3 store the bounded original HealthKit metadata timezone as
<code>raw_time_zone</code> evidence even when it is unknown or non-IANA. Only the
separate canonical <code>time_zone</code> controls projection; retaining the raw
label grants no authority and does not make the sample projectable. The
cross-version evidence enrichment leaves source identity unchanged.

Version 3 stores condensed quantity points in a checksummed protected local
spool before upload. Its explicit implementation bounds—240 MB or 19,000 chunks
per series, 480 MB total, and 100 stored or active series—fail before the
HealthKit anchor or outbox advances. The server applies separate incomplete
staging admission reservations and seven-day cleanup only to stale unbound
staging or validated data. Accepted/completed and tombstoned evidence is excluded.
A static-route
409 requests exact prefix replay, 413 signals a per-series staging bound, and
retryable 429 signals aggregate source pressure; none authorizes truncation or
invented values. Accepted or tombstoned parents persist a client cleanup intent
before local spool deletion.

Store-local device identifiers and raw UDI values are discarded; a UDI may
contribute only a one-way identity hash, separately from the fact that a device
object was present. Arbitrary HealthKit sync identifiers and bounded
<code>ExternalUUID</code> strings are likewise retained only as domain-separated
one-way hashes for exact lineage. These hashes do not authorize fuzzy
cross-provider matching or reveal the original identifiers.

All three Apple routes disable Phoenix parameter logging, and the Health repository
disables SQL query logging so a temporary debug level cannot print submitted
records or persisted Health query parameters. Timing and aggregate telemetry
remain available without values.

The Beeper token authorizes only
<code>POST /crm/chat-activity/batches</code>, the non-mutating
<code>POST /crm/chat-activity/preflight</code>, and
<code>POST /crm/chat-activity/writer-lease</code>. It is an independent
<code>BEEPER_INGEST_TOKEN</code> bearer—not an MCP credential and not the
Beeper Desktop local-read credential—and must be random, RFC 6750-compatible,
and at least 32 bytes. All three routes also require
<code>X-Beeper-Installation-ID</code> as transport lineage, not authority. An
unset or invalid token keeps all three routes and its Data Source disabled. Preflight
has a closed three-field request, a 4,096-byte raw-body ceiling, and its own
64-request/minute per-IP budget for the maximum 32-lane recovery path; it
returns no input identifier and does not
create or advance server state. Its expected sequence is advisory and cannot
authorize changing an already durable outbox.

Writer-lease coordination accepts only a closed acquire/renew/release shape and
has a separate 4,096-byte raw-body ceiling and 30-request/minute per-IP limit. A
compatible Companion generates a random durable grant; the server stores only
domain-separated HMACs of that grant and the installation and returns neither.
It returns only active/standby/released state, a monotonic writer epoch,
server-derived lease timestamps, and a bounded renewal interval. The first
acquisition activates fenced mode permanently for that destination. Every new
batch then needs the exact installation/grant/epoch combination for the current,
unexpired five-minute lease. The shared bearer remains route authentication;
the grant and epoch provide writer fencing, not a separately revocable
per-device credential or proof of a Mac's identity. A token alone, an
installation header alone, or a stale grant cannot admit a new batch.

Lease transition and nonduplicate batch admission use immediate CRM
transactions and database time. A takeover after expiry or release increments
the writer epoch, and a lower epoch cannot replace a day already written by a
higher one. Retained exact duplicates are recognized before fence validation so
a committed legacy or prior-epoch batch whose response was lost can receive its
original receipt without gaining authority to mutate anything. Older clients
therefore work until the first compatible acquisition, then fail inertly for
nonduplicate writes. Console can release a currently held lease only through a
revision-bound, nondelegatable, fresh-passkey action. The pending action contains
no bearer, grant, installation identifier, or derived owner value. Execution
fails closed if the ownership revision changes or the lease is no longer held;
a same-owner heartbeat is not ownership drift.

The accepted schema is closed, bounded, direct-chat-only, and daily: exact UTC
first/last timestamps, local date/timezone, inbound/outbound counts, explicit
deleted-day markers, and bounded identity matching hints. Unknown and missing
fields fail the batch, and there is no dedicated field for message bodies,
titles, attachments, reactions, group membership, or arbitrary source JSON.
Allowed display-name/username strings cannot be semantically classified, so the
trusted bridge must source them only from profile metadata. Route parameter
logging is disabled. Installation, account, batch, account/network-scoped peer
identifiers, and the canonical payload digest use domain-separated HMAC before
persistence; raw installation, account, batch, and peer ids are never returned.
Candidates remain outside CRM reads until explicit owner confirmation against
complete CardDAV data, and ambiguous evidence produces no suggestion. Automatic
review uses exact phone, email, or service-qualified username only; a display
name is never evidence. The table holds selection state, current revisions,
manual-result choices, and provider targets server-side. Bulk local confirmation
or ignore accepts at most 100 current rows, validates the complete selection, and
commits every selected decision or none in one immediate transaction.
Confirmation changes the local CRM link only. An optional subsequent CardDAV
enrichment is a separate Console-only sensitive action requiring one fresh
passkey for at most 25 identities and 25 unique contacts. It accepts only
code-owned WhatsApp, Signal, or Telegram profile hints from the metadata
allowlist, groups same-contact additions into one ETag-bound card, appends
service-labelled contact points without replacing existing fields, binds every
meaningful confirmed-link state and current CardDAV ETag, and never writes a
Beeper account, peer, installation identifier, or hash to the vCard. The approval
presentation omits raw CardDAV locators, internal UIDs, identity fingerprints,
and full contact cards. CardDAV provides no transaction across contacts, so the
executor distinguishes possibly partial and outcome-uncertain failures rather
than claiming rollback. Cancellation, failure, or partial execution leaves all
local links intact. Any remote write invalidates the evidence snapshot, but the
Console does not start an eager rematch; remaining suggestions are marked stale
until explicit refresh.
Even a valid ingest bearer cannot allocate rows indefinitely: code-owned global
and per-account ceilings bound source lanes, external identities, and activity
days, while each source lane retains only its newest 512 idempotency receipts.
Crossing a ceiling rolls the whole batch back without advancing its sequence.
The durable identity key is the account/network/peer tuple, while the
installation id scopes only receipt sequencing. This preserves confirmed,
ignored, and forgotten decisions across a bridge reinstall without storing
any raw identifier.

The repository's fixture-capable Swift bridge core and native macOS 14+ Xcode
menu-bar app implement the source filter and host lifecycle. The app offers
write-only secure credential replacement, canonical destination configuration,
a primary enabled switch with a fresh loopback-risk acknowledgement, serialized
scheduling, aggregate status, confirmed reset, and desired-versus-actual
launch-at-login reconciliation. A manual release workflow can create a Developer-ID-signed and
notarized draft, but a workflow run or a draft is not publication, and no
release is authorized for production activation until the exact-artifact gates
pass. Beeper's content-bearing
response bytes necessarily enter process memory transiently. The bridge never
intentionally models, logs, persists, displays, or uploads message text, titles,
attachments, reactions, or other content fields. The exact empty incremental
anomaly may repeat the same bounded List Messages request once. If the first page
repeats it, the bridge performs one unanchored List Messages rebase from the
configured 365-day <code>historyStart</code>. A repeated anomaly on a later
continuation retains the latest validated checkpoint and proceeds to normal
rolling reconciliation. The equivalent initial-history or backward-reconciliation anomaly may
also repeat its exact request once, either at the initial nil-cursor,
nil-direction page or at a later bounded-cursor <code>before</code> continuation.
If that retry repeats the shape, the bridge discards only that chat's provisional projection,
retains its previously committed state and checkpoint, and retries it on a later run while
healthy chats continue. These requests can bring additional content-bearing
List response bytes into transient bounded memory, but they use neither message
Search nor a new disclosure surface and preserve the same metadata-only
projection. Retry and rebase share the existing 500-page and 50,000-message
per-chat budget. A thrown failure does not persist that account's in-progress
crawl, new aggregates or checkpoint, and does not create or submit its new CRM
batch. A deferred chat does not persist its provisional mutations, although
completed chats for unrelated peers in the same account can become durable. All
aggregate days for the deferred peer remain dirty and unpublished, preventing a
partial same-peer/day row from replacing a fuller row written by another Mac. A
pre-existing outbox
may already have been accepted before source crawling, and earlier accounts in
the run may already be durable. Its encrypted local state does
contain the random writer grant, its last owned epoch, exact pending and
superseded payload bytes with their frozen fences, raw provider identifiers,
bounded profile hints, and a bounded reconciliation index. The UI never receives or renders a
saved bearer in whole or in part. When aggregate <code>status.configured</code>
is true, both credential rows may show the same fixed-length mask and
<strong>Stored</strong> label as a pair-level indicator. It derives only from the
aggregate status, performs no individual Keychain-slot query, cannot assert one
slot's state separately, and reveals neither token fragments nor token length.
Replacement secure fields remain empty until the owner enters a new pair.
Beeper and CRM credentials, the state-encryption key, installation UUID, and
initialized-state witness occupy separate non-synchronizing data-protection
Keychain slots, available only after first unlock and only on that device. A
separate non-secret Keychain witness brackets credential-pair replacement and
clearing. Startup and activation refuse a surviving witness, so a crash between
the two bearer writes cannot silently accept a mixed pair after relaunch; the
owner must save a fresh verified pair or clear both credentials. The
app declares exactly one default access group using
<code>$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)</code>; Xcode expands
it and the exact signed provisioning profile must authorize it. Bare, ad-hoc,
and signing-disabled artifacts do not establish this authority. A release must
inspect the effective signed group and pass a synthetic add/read/update/delete
canary without <code>errSecMissingEntitlement</code> (<code>-34018</code>), then
remove the synthetic item without touching or printing bridge credentials. Local
HTTP is fixed to Beeper Desktop's plain IPv4 loopback address on port 23373 and
the CRM destination is bound to one canonical HTTPS origin with redirects
refused. The fixed address, empty proxy configuration, and redirect refusal
prevent remote rerouting; they do not cryptographically authenticate the
listening process. A same-user process that wins or swaps the local port can
capture the Beeper bearer and impersonate the source. Code-signature or
point-in-time port-owner inspection cannot eliminate that bind/swap race. Client
construction therefore requires the explicit
<code>.acceptUnauthenticatedLoopbackSource</code> trust assumption, and the app
requires the owner to acknowledge it at every activation. The Bridge Enabled
switch mirrors the host's actual enabled state and cannot turn on until the
fresh loopback-risk acknowledgement is checked and activation succeeds; server
active/standby coordination is mandatory rather than another opt-out checkbox.
Saving or rotating credentials disables it. This records an accepted residual threat;
it does not mitigate the listener race. The bridge
encrypts state with AES-256-GCM and authenticated context, refuses symbolic-link
state/lock files, applies owner-only directory/file permissions, excludes them
from backup, bounds every
read and decoded collection, and exposes a nonblocking exclusive process-lock
primitive. The public engine derives its canonical Application Support lock
internally and refuses a second live engine; only internal test initializers can
omit or replace that path. The app acquires the canonical application lease
before reading configuration, keeps one engine lifecycle, and disables controls
when another process owns the state. A
missing state file while its Keychain key or initialization witness survives
fails closed instead of silently creating empty state. A key-derived state
binding also rejects a mismatched state-encryption key—and therefore its derived
index key—before any Beeper or CRM access. Empty-outbox reset persists the
replacement-key binding in the new encrypted state and requires engine
recreation. This source-side responsibility complements rather than replaces
the server's strict unknown-key and shape validation. Multiple updated
installations can remain enabled because the server admits only the current
destination-wide fenced writer and preserves higher-epoch day rows. Standby
Companions do not read Beeper or upload batches and automatically compete after
lease expiry; the Console reports only lease lifecycle and never infers that a
holder is online. This is deliberately compatible with a shared bearer and is
not full per-device credential pairing. An old non-lease client must be updated
before it can write again once fenced mode has been activated.

Release authority is separated from ordinary web/MCP CI. The independent,
path-scoped, secretless <strong>Beeper Bridge CI</strong> workflow allocates its
macOS job only for bridge package, app-host, implementation, test, Xcode
project, or native-workflow changes and skips documentation, server, and iOS-only changes. The
manual native-tools release workflow accepts only a repository-owner
<code>workflow_dispatch</code> from <code>main</code> for a reviewed
<code>beeper-bridge-vX.Y.Z</code> tag on trusted <code>main</code>. Both the
original run actor and current triggering actor must be the repository owner;
this prevents a non-owner from starting or rerunning a release. The workflow
refuses a new release without successful main Beeper Bridge CI for that tag or
application-code inputs changed since the prior valid bridge tag. A core
<code>main</code> ruleset has no bypass and always requires a pull request,
resolved review threads, and the existing strict CI status gate. Its
required-approval count is zero so the sole maintainer can merge an
owner-authored green pull request. A separate protected-path ruleset requires
the owner's Code Owner approval for <code>CODEOWNERS</code>,
the entire <code>.github/workflows/</code> directory, and
<code>clients/beeper_bridge/scripts/validate-release-version.sh</code>. Any
workflow can reference the release environment, and the release workflow
executes that validator before resolving the reviewed tag. The owner's
pull-request-only bypass applies
only to that second rule to avoid self-review deadlock; an owner-authored change
remains subject to the core PR, resolved-thread, and CI gates. The
namespaced tags are immutable after creation, repository release immutability is
enabled before publication so published releases cannot be changed, and the
release environment admits deployments from <code>main</code> only. A required
reviewer on that environment is an additional gate the operator should
configure; the workflow does not check for it, and with one maintainer it is a
second confirmation by the same person, not an independent approval. The
owner-only dispatch check, main-only environment, Code Owner/main review and
status protection, and immutable tag are the combined authority boundary. The
rulesets, the environment, and its secrets are repository settings, not tracked
files: a new repository or a fork has none of them until an operator provisions
them, and the workflow cannot verify that they exist. Because the repository is
public, pull requests can come from forks. The release workflow has no
pull-request trigger, GitHub gives a fork's <code>pull_request</code> run a
read-only token and no repository or environment secrets, and a pull-request ref
is not <code>main</code>, so the main-only environment rule refuses it. A
changed workflow gains release authority only after it is merged behind the
Code Owner rule. The release workflow builds and tests the
universal unsigned archive before any credential is available and rejects
links, special entries, duplicate paths, excess expansion, or an unexpected app
manifest at the job boundary. A separate application-source-free job scoped to
the main-only <code>beeper-bridge-release</code> environment receives only the
Developer ID Application credential, the Developer ID distribution profile
authorizing the Keychain group, and the signing team's Apple ID plus an Apple
app-specific password for notarization. The Apple Account password is never stored. It
does not check out application source, but it executes the reviewed inline
commands from the protected workflow file. It verifies the transferred archive, effective entitlements, signature, profile,
notarization, stapling, Gatekeeper assessment, DMG, and checksum. A third job
receives no Apple credentials and its checked-in command creates a draft GitHub
Release; its <code>contents: write</code> token is technically broader, so
repository protection is part of the authority boundary. This
uses no Fastlane or Ruby release dependency. A draft release is visible only to
accounts with write access, but that does not keep the signed build
confidential: the run also stores the unsigned archive and notarization
evidence as workflow artifacts for 30 days and the signed DMG for 7 days, and
any signed-in GitHub user can download a public repository's artifacts until
they expire or are deleted. Delete them after the draft exists if the unreviewed
build must not remain obtainable, and treat only a published release whose
digest equals the retained canaried digest as authorized. Publication requires
the retained canaried digest to match a fresh draft download, followed by GitHub
release and asset-attestation verification. Published tags/assets are never
rewritten; rollback is a higher-version, state-compatible forward fix.

The app's privacy manifest currently declares no tracking or collected-data
categories and omits required-reason API declarations because the present code
uses no listed required-reason API. The empty collection declaration is a
project inference, not an Apple determination: it is defensible only while the
self-hosted CRM is wholly user-controlled, no developer or partner can access
the metadata, and no telemetry, message log, backup, or support-export path
makes it available to a third party. Before the first publication, archive the
Xcode privacy report for the exact Release build and obtain explicit policy
clarification; if uncertainty remains, declare conservative contact, user-id,
and communications metadata categories. Neither ordinary CI nor a signed and
notarized draft replaces that classification, effective-entitlement review, or
the controlled signed content-canary gate. Publishing the unchanged draft also
does not configure or enable <code>BEEPER_INGEST_TOKEN</code>.

The ephemeral HTTP session has no cache, cookies, URL credential store, inherited
proxy configuration, or redirects. It streams into a bounded in-memory buffer:
2,000,000 bytes for accounts and one complete-chat response, 8,000,000 bytes for
chat search or messages, and 64,000 bytes for a CRM response. A declared or
actual overrun fails before decoding; these bounds limit transient content
exposure but do not turn Beeper's response into a metadata-only upstream API.

Local cursor diagnostics are failure-only and shape-only. Exactly one OSLog
record is written when message pagination throws
<code>message_cursor_missing</code>, <code>message_cursor_capacity</code>, or
<code>message_cursor_stalled</code>; success and other failures do not use this
path. A successful compatibility retry, a deferred history or reconciliation, or a
successful history rebase produces no failure record. Deferral is surfaced only
as an aggregate count and the static <code>message_history_deferred</code> host
diagnostic; no affected identifier or cursor reaches the UI. If the automatic
rebase ultimately throws a cursor failure, exactly one record describes that
final failure with <code>pass=initial_history</code>. Its
fixed subsystem <code>dev.umbrella.beeper-bridge</code> and category
<code>sync-diagnostics</code> expose only the failure code, closed pass and site
labels, page/item counts, <code>has_more</code>, and closed shape states for the
request, response, and boundary sort-key cursors. Raw cursor values, IDs,
tokens, URLs, message content, and response payloads are forbidden from the
diagnostic message, which also never interpolates provider or message
timestamps. OSLog may add its normal system timestamp and process metadata. The
record itself does not initiate recovery or change the thrown failure, retry
classification, or state transition; the bounded compatibility recovery occurs
before a final failure is emitted.

Body-bearing MCP routes authenticate before multipart or JSON parsing. The
body-bearing intake routes additionally charge their route-specific rate limit,
and OAuth POST routes charge their existing endpoint limit, before parsing.
All of these routes reject an oversized declared body early. Streamed parser
limits remain the authoritative cap when the length is absent or understated.
Rate-limit identity uses the socket peer unless a deployment explicitly trusts
the right-most hop supplied by its sole reverse proxy.
Browser-rendered routes emit the application's per-request nonce CSP in addition
to the proxy's response controls.

Location and Apple Health source payloads are sensitive and must not be copied
into general logs.

## LLM boundary

- Internal-only; no <code>llm.*</code> MCP tools.
- API keys only.
- No subscription OAuth.
- Model selection comes from an allowlist.
- Costs are ledgered.
- Only bounded short labels reach terminology normalization.
- Notes/transcripts do not enter symptom/mood normalization.
- Vault routes remain Mistral-only.

## Audit and observability

- Health symptom tools return only a code-owned public field allowlist. The
  public contract deliberately retains source and recorder/reviewer identity as
  provenance, but omits the separate storage-only <code>connection_id</code>
  column and raw <code>source_event_id</code> field name. The owner-only MCP
  request ledger can still contain complete tool arguments and results as
  described below.
- MCP tool calls enter a non-blocking request log in <code>audit.db</code>. This
  owner-only diagnostic ledger intentionally stores tool arguments and results
  as plaintext JSON (up to 64 KiB per body); it is not redacted field-by-field
  and may therefore contain PII or secrets supplied to a tool.
- Request rows are limited to the newest 2,000 and 30 days. Physical pruning
  runs on writer startup, hourly, and opportunistically after writes. Keep the
  database, backups, and Console inside the private trust boundary; do not
  publish/copy request rows into issues, fixtures, logs, or documentation.
- <code>console.reveal_secret</code> is not an MCP tool. Its one-use redemption
  route is excluded from Phoenix request logging and never enters the MCP Request
  Log; only value-free approval transitions and a setting-name redemption event
  are audited.
- Approval transitions and Console security mutations are audited.
- Stored-Beeper-token copy approval and redemption are audited without the
  plaintext token. The pending effect is value-free, the outcome contains only
  ephemeral-delivery metadata, and the redemption event names only the setting.
- Sensitive audit records are hash-chained.
- A daily worker verifies the chains.
- Pending approvals expire durably.
- Auto-execution produces audit and notification records.
- Periodic remote workers persist only failed/partial diagnostic runs in a
  separate bounded ledger. Central sanitization removes URL queries, credential
  fields, authorization values, and obvious email addresses; structured details
  use an allowlist and exclude provider bodies/payloads.
- A connection holding the sensitive <code>diagnostics:read</code> scope may read
  only curated provider lifecycle fields and those sanitized Sync Diagnostics
  rows. It cannot read <code>audit.db</code> Request Log bodies, runtime Logger
  output, raw provider records, payloads, credentials, account labels, storage
  paths, or query strings. Each diagnostic tool call is itself recorded by the
  normal request-audit wrapper. The disclosure path re-applies its allowlist and
  redaction to retained rows before that audit write. Source discovery marks
  failure history unavailable when the diagnostics store cannot be read;
  snapshot, history, and detail calls return <code>diagnostics_unavailable</code>
  rather than a false empty/not-found result.
- Anubis transport failures retain the event and coarse failure category, but
  full session-call detail is replaced before Logger handlers see it. This keeps
  timeout diagnosis without persisting request context, authorization headers,
  cookies, tool arguments, or image references.

The intentional owner-only MCP request ledger is distinct from general
application logs. Do not treat general logs as a safe place for secrets or
provider payloads.

## Threats and controls

| Threat | Primary controls |
|---|---|
| Stolen MCP token | Least-privilege scopes; per-action approval |
| Stolen Console cookie | Private-network access; fresh passkey for sensitive actions/host changes |
| Stale approval overwrites new state | Content hash and compare-and-set execution |
| Action name remapped after automation approval | Persisted action kind/spec fingerprint; fail-closed disable |
| Ordinary Console session mutates automation | Same staged effect and fresh-passkey gate as MCP |
| Long run-now action blocks passkey request | Content-bound durable queue; revalidate in worker |
| Queued event uses an edited Trigger rule | Enqueue-time definition and rendered effect; worker revalidation |
| Burst events race through Trigger cooldown | Atomic durable execution lease plus worker-boundary cooldown check |
| Overlapping condition polls duplicate one edge | Atomic edge claim; execution-aware job uniqueness |
| Concurrent auto-policy cap race | Immediate transaction and in-flight reservation accounting |
| Credential redirection | Passkey-gated endpoint/host changes |
| Stolen Console cookie copies the stored Beeper bearer | Sole-key allowlist; fresh passkey; vault-keyed exact revision; same-session/live-origin binding; origin-only 256-bit capability; one-use no-log/no-store delivery; resume-aware 30-second copy deadline |
| Secret leaks through approval or rendering | Value-free PendingAction and outcome; opaque LiveView event; no plaintext in audit, URL, HTML, DOM attributes, or browser storage |
| Scope-less tool accidentally public | Boot-time registry assertion |
| Diagnostic scope becomes raw-log access | Explicit response allowlists; Sync Diagnostics only; Request Log and runtime logs excluded |
| Non-authoritative Pattern evidence changes owner-visible truth | Canonical/diagnostic lane separation; ready/source-complete authority gate; immutable per-run decisions; neutral non-evaluable source/coverage failures |
| Pattern run leaks private source data | Bounded aggregate coverage/rejection/source summaries; allowlisted failure codes; no daily series, raw notes, labels, coordinates, or provider payloads |
| Vault disclosure through aggregate search | Separate <code>vault:read</code> intersection |
| Email folder escape | Single EXAMINE chokepoint and byte-exact LIST validation |
| Lost all passkeys | Host-only break-glass reset plus policy revocation |
| Data volume theft | Encrypted settings and Vault originals; keys stored separately |
| Provider outage | Local persistence and source-isolated federation |
| Prompt/template exfiltration | Code-owned catalogs and bounded scalar interpolation |

## Security review checklist

- New tool has a declared supported scope.
- Scope sensitivity accounts for aggregate upstream sources.
- External mutation has <code>policy/0</code> and an executor clause.
- Effect payload is complete and immutable enough to execute later.
- Recurring automation review states the standing authority and distinguishes
  management-call caps from future fires.
- Automation identity and action fingerprint are both policy targets, and a
  remapped action fails closed.
- Auto-policy amount/target functions fail safely.
- New credentials use flat application keys and encrypted Settings where appropriate.
- Credentials remain write-only unless an explicitly reviewed catalog exception
  has value-free staging, fresh-passkey step-up, exact-revision/session/origin
  binding, one-use no-log delivery, bounded client-memory lifetime, and
  plaintext-absence tests for every persistence, audit, URL, LiveView, and HTML
  surface.
- Endpoint changes and authority-widening Email recipient-boundary changes
  require step-up.
- New cross-domain surface documents disclosure and missing/source-failure semantics.
- Tests cover unauthorized, staged, drift, replay, and execution paths.
