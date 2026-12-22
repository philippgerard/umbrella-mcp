# Contacts and CRM

## Contacts

Scopes:

- <code>contacts:read</code>
- <code>contacts:write</code>

Provider: CardDAV over Finch.

### Reads

- List address books
- List/search/get contacts
- Upcoming birthdays
- Parse service-qualified chat identities from standard <code>IMPP</code> and
  <code>SOCIALPROFILE</code> properties, including the common Apple
  <code>X-SOCIALPROFILE</code> form

Birthday logic treats BDAY values as year-agnostic when appropriate.

### Messaging identity fields

Contact reads expose parsed <code>impps</code> and
<code>social_profiles</code> endpoint lists. For portable vCard 4 data, keep a
known phone separately in <code>TEL</code>, use <code>IMPP</code> for a concrete
messaging endpoint, and use <code>SOCIALPROFILE</code> for a service-qualified
profile or handle. The parser understands the standard
<code>SERVICE-TYPE</code> and <code>USERNAME</code> parameters, for example:

<pre><code>TEL;VALUE=uri:tel:+12025550100
IMPP;SERVICE-TYPE="Telegram";USERNAME=alice:https://mcp.example/chat/alice
SOCIALPROFILE;SERVICE-TYPE="Signal";VALUE=text:alice.42</code></pre>

Apple Contacts commonly serializes these through a vCard 3 private dialect.
The parser also accepts grouped <code>itemN.IMPP</code> rows with
<code>X-SERVICE-TYPE</code> or a paired <code>itemN.X-ABLabel</code>, plus
<code>X-SOCIALPROFILE</code> parameters such as <code>TYPE</code>,
<code>X-USER</code>, and <code>X-USERID</code>. Stable Beeper/network participant
IDs never belong in a vCard; CRM stores only their HMAC-pseudonymized mapping.

The general contact create/update tools do not add or replace messaging
endpoints. Manage them in the contact client that owns the card. The one narrow
exception is the explicit, passkey-reviewed CRM Identity matching enrichment
described below, which can append a supported service-labelled endpoint after
the local identity link is confirmed. Unrelated CRM contact updates preserve
existing unmodeled vCard lines, including these properties, but a provider or
another client may transform them. Verify one create/read/edit round trip
against the actual Apple Contacts/CardDAV path before relying on either dialect.

### Create

Create executes directly but uses create-only
<code>If-None-Match: *</code>. It cannot overwrite an existing remote contact.

### Update and delete

Update/delete are approval-gated and ETag-bound.

Their delegated allow/deny target is one case-sensitive vCard UID returned by a
Contacts read. Copy that UID exactly. Only a UID-less card uses its full pinned
contact href instead; an address-book name or URL never grants authority over the
whole address book.

Update is a surgical vCard patch:

- modeled fields change,
- unmodeled properties survive,
- remote drift fails closed,
- the approved effect is the effect executed.

### Provider boundary

CardDAV host changes are security-sensitive because they determine where stored
credentials are sent. Console → Settings stages <code>CARDDAV_BASE_URL</code>
changes for passkey approval. Username/password changes do not place plaintext in
pending approval rows.

## CRM

Scopes:

- <code>crm:read</code>
- <code>crm:write</code>

Persistence: <code>crm.db</code>.

CRM is the local relationship layer. CardDAV remains the source of contact
identity; CRM keys records by CardDAV UID.

### Records and features

- Interaction history
- Per-contact notes
- Pinned notes
- Tags
- Keep-in-touch cadence
- Overdue nudges
- Search over notes and interaction summaries
- Orphan/relink/forget reconciliation
- Owner-confirmed daily direct-chat metadata from Signal, Telegram, and WhatsApp

All CRM writes are local-tier and execute directly after scope authorization.

### Console workspace

The private Console exposes CRM as a dedicated workspace. Its numbered
<code>/crm</code> Contacts root is a bounded master-detail view rather than a
CardDAV editor or a Data Sources status page. The directory accepts three
server-side source memberships before search, count, and paging: All is the
bounded merged union, CRM is every locally tracked relationship, and CardDAV is
every contact present in CardDAV. A shared contact therefore belongs to both CRM
and CardDAV filtered views. The default is CRM: opening <code>/crm</code> renders
at most 100 local relationship summaries and starts no CardDAV directory read.
All and CardDAV are explicit source choices; selecting either performs the
strict all-or-error CardDAV fetch. The provider operation still fetches and
parses the full strict snapshot; only after that does the Contacts API return at
most 5,001 rows to the workspace,
where the 5,001st row signals that the source crossed the bound. The provider
fetch itself is therefore not cardinality-bounded. A supervised, success-only
snapshot keeps at most those 5,001 contacts after projecting only the allowlisted
identity and contact-point fields. Its default TTL is five minutes; ordinary
directory and detail reads, identity suggestions, manual identity search, and
confirmation share one single-flight load and may reuse its success. The same
private cache generation retains a bounded UID-to-href multimap solely for
resolving one unique current write target; hrefs never enter the public snapshot
projection. <code>fresh: true</code> bypasses the cache for manual Console refresh
or an explicit transient-suggestion retry, and successful CardDAV writes
invalidate it. Provider errors and unsuccessful projections are never cached.
The supervised provider task has a configurable deadline whose default is 60
seconds. The workspace projects
the first 5,000 CardDAV rows and first 5,000 of up to 5,001 local rows, then caps
the All merge at 5,000 contacts. Choosing a source immediately requests that
membership with the current submitted search, and results are paged 100 at a time.
The submitted query and selected source remain in the LiveView's page and refresh
requests; choosing a new source resets offset and selected contact. Text search
still runs only on explicit submit.
<code>total</code> is exact only when the selected source and its required
projection or merge are complete; otherwise <code>total</code> is absent and
<code>total_lower_bound</code> plus <code>bounded_truncated</code> make the
5,000-contact safety-bound state explicit. A CardDAV failure leaves the
CardDAV-only result unknown rather than exactly empty. All may return bounded
local fallback rows, but its global total remains unknown. CRM-only remains a
local result and records CardDAV as not requested.

The bounded directory projection retains identity-summary fields and local
relationship counts, not contact-point values. Submitted search can inspect
allowlisted CardDAV contact-point fields for a match without retaining those
values in the directory row. Selecting one contact renders its detail shell
immediately and starts independent, generation-guarded reads for CardDAV contact
points and the local relationship profile. Editors and relationship histories
remain withheld until that local profile read is authoritative, and a late result
cannot overwrite a newer selection. If a selected UID is missing while the strict source is capped at
5,001, <code>contact_directory_bounded</code> means availability is unknown
outside the current safety bound; it is not <code>contact_not_found</code>.
CardDAV remains authoritative for the internal UID and contact-card fields, but
raw UIDs are converted to per-session opaque selection
keys and never rendered or submitted as form parameters. Each email, phone,
<code>IMPP</code>, and social-profile list exposes at most 20 unique displayable
allowlisted values. The strict snapshot first takes at most 32 source locator
entries per category, then validates and deduplicates the bounded input. Each
<code>*_count</code> is the exact count of unique displayable values retained by
that bounded projection, not a raw vCard-property count.
<code>*_incomplete</code> is true when the source category has more than 32
entries, has an invalid shape, or contains an invalid or oversized locator in
the examined input; the raw source total is then unavailable to the projection.
<code>*_truncated</code> independently means more retained values exist than the
20-value display permits. The two flags may both be true. The aggregate
projection reports shortened and incomplete category state separately. Tags
expose at most 50 values with their exact count. The selected relationship view
loads the newest 20 interactions, 20 notes, and 20 confirmed chat days, each with
an exact total and truncation flag. The Console renders the confirmed chat list
inside native details closed by default, but this presentation choice does not
defer, reduce, or otherwise change the domain read or persistence.
Interaction summaries and note bodies are bounded at 2,000 and 8,000 characters
respectively on write and on the Console projection; a longer legacy value is
marked when shortened for display.

The selected relationship is read-first. Its bounded contact points,
relationship summary, notes, interactions, and confirmed chat-day metadata are
loaded independently of editor visibility. The Console defaults to no open
editor and exposes one compact action bar; choosing interaction, note, tag, or
cadence reveals only that editor and replaces any other open editor. This is
presentation-level progressive disclosure; selecting the active action again or
cancelling closes it, and no editor transition defers or repeats the existing
reads. Contact points, relationship summary, actions, notes, interactions, and
chat activity use distinct labelled regions with consistent padding and
wrap-safe entry headers. Action buttons expose the controlled editor through
native expanded semantics, and closing the selected detail restores focus to its
opaque directory row.

The index does not eagerly render contact points or load local relationship
histories for every contact. When CardDAV is unavailable, All falls back to the
bounded local index with an unknown global total, CardDAV-only remains unknown,
and CRM-only remains a local read that did not request CardDAV. None becomes an
authoritative missing contact. If the asynchronous refresh fails before returning
a valid directory result, it
preserves the previous directory as stale instead of
clearing it. If the local relationship detail fails, contact points may remain
visible but local write forms are withheld. Console mutations change only local
CRM state and do not add, edit, or delete vCards. Confirmed chat
history is a metadata-only projection of network, local date, inbound count, and
outbound count; it includes no message content, raw provider peer identifier, or
raw chat account identifier.

Identity matching has its own canonical route at
<code>/crm/identities</code>. The former
<code>/data-sources/contact-identities</code> route remains only as a
compatibility alias. Data Sources owns only chat-intake configuration and durable
lifecycle. CRM owns identity-review discovery, counts, status, and actions.

### Chat metadata intake

<code>POST /crm/chat-activity/batches</code> is a strict, write-only, non-MCP
route. It requires <code>Authorization: Bearer &lt;BEEPER_INGEST_TOKEN&gt;</code>
and an <code>X-Beeper-Installation-ID</code> header. The installation header is
transport lineage, not another credential. Successful responses return only
<code>accepted</code>, <code>receipt_id</code>, <code>operation</code>,
<code>sequence</code>, <code>identity_count</code>, and
<code>activity_day_count</code>; it never returns identities or activity values.

Before reading Beeper or uploading a new batch, a compatible Companion uses
<code>POST /crm/chat-activity/writer-lease</code>. The route has the same bearer
and installation header and coordinates one writer across the whole CRM
destination, not one writer per Beeper account. Its closed acquire request has
exactly <code>schema_version</code>, <code>source</code>,
<code>operation="acquire"</code>, and a 32–128-character client-generated
<code>grant_id</code> containing only ASCII letters, digits, underscore, and
hyphen. Renew and release add the positive writer
<code>epoch</code> returned by acquire. The server HMACs both installation and
grant values before persistence and never echoes either. A response contains
only schema/source, <code>status</code> (<code>active</code>,
<code>standby</code>, or <code>released</code>), epoch, lease expiry, server time,
and the response-driven renewal or polling interval. The five-minute lease uses
server/database time; an active Companion normally renews after 75 seconds.

The first successful acquire permanently enables fenced protocol mode for that
destination. A new batch must then include the current positive
<code>X-Beeper-Writer-Epoch</code> and exact
<code>X-Beeper-Writer-Grant</code>, bound to the same installation header, and
the lease must still be held. Missing, malformed, expired, released, or
superseded fences fail without applying the batch. Exact idempotent retries from
the retained 512-receipt window are looked up first and still receive their
original acknowledgment; this lets an older durable outbox clear a committed
batch whose response was lost without granting it authority for a new write.
Lease transitions and nonduplicate batch admission use immediate CRM
transactions. A different installation can acquire only after release or
expiry, which increments the writer epoch; delayed rows from a lower epoch
cannot replace rows already accepted from a higher epoch. Reacquisition by the
same unchanged installation/grant after natural expiry keeps its epoch when no
other installation intervened.

The bridge uses <code>POST /crm/chat-activity/preflight</code> for setup and
recovery. It has the same bearer and installation header, but is non-mutating:
it neither creates a source lane nor advances a sequence or writes a receipt.
Its closed request contains exactly:

~~~json
{
  "schema_version": 1,
  "source": "beeper",
  "account_id": "beeper-account-v1-0000000000000000000000000000000000000000000000000000000000000000"
}
~~~

A successful response has exactly this shape, with the deployment's configured
timezone and the lane's current advisory sequence:

~~~json
{
  "schema_version": 1,
  "source": "beeper",
  "timezone": "Etc/UTC",
  "expected_sequence": 1,
  "limits": {
    "max_batch_bytes": 512000,
    "max_identities": 200,
    "max_activity_days": 500,
    "max_daily_count": 100000,
    "max_coverage_days": 7305
  }
}
~~~

The response never echoes the installation or account identifier. The
<code>expected_sequence</code> value is setup/recovery advice only: it must not
cause a bridge to renumber, edit, or discard an existing durable outbox. A 409
from the batch POST remains the authoritative conflict for that queued payload.
Preflight accepts at most 4,096 raw JSON bytes and has a separate per-IP limit of
64 requests per minute, covering two probes for each of the bridge's 32
supported account lanes during destination recovery; batch intake keeps its
independent 120-per-minute budget.
Writer-lease coordination also accepts at most 4,096 raw JSON bytes and has an
independent limit of 30 requests per minute per IP.

The version-1 JSON contract is closed:

| Object | Fields |
|---|---|
| Batch, all required | <code>schema_version</code>, <code>source</code>, <code>account_id</code>, <code>batch_id</code>, <code>sequence</code>, <code>timezone</code>, <code>coverage</code>, <code>identities</code>, <code>activity_days</code> |
| Coverage, all required | <code>from_utc</code>, <code>to_utc</code>, <code>complete</code> |
| Identity | Required <code>network</code> and <code>peer_id</code>; optional <code>display_name</code>, <code>phone_e164</code>, <code>email</code>, and <code>username</code> matching hints |
| Active day, all required | <code>network</code>, <code>peer_id</code>, <code>chat_type</code>, <code>local_date</code>, <code>first_at_utc</code>, <code>last_at_utc</code>, <code>inbound_count</code>, <code>outbound_count</code> |
| Deleted day, all required | <code>network</code>, <code>peer_id</code>, <code>chat_type</code>, <code>local_date</code>, <code>deleted</code> (exactly <code>true</code>) |

<code>source</code> is exactly <code>beeper</code>; <code>network</code> is
<code>signal</code>, <code>telegram</code>, or <code>whatsapp</code>; and
<code>chat_type</code> is exactly <code>direct</code>. The timezone must equal
the configured <code>LOCAL_TZ</code>, and each local date and timestamp must fit
the declared coverage. Version 1 derives stable <code>account_id</code> from the
normalized Beeper <code>bridge.type</code> and the account's stable self
<code>User.id</code>:
<code>beeper-account-v1-</code> followed by lowercase hexadecimal SHA-256 of
<code>umbrella-beeper-account:v1</code>, a NUL separator, the lowercased bridge
type, another NUL, and the exact self-user id.
Beeper's routing <code>accountID</code> is transient API routing data and is not
the CRM identity namespace. The derivation must remain unchanged across bridge
reinstalls; changing it creates a distinct account lane and can duplicate
identities. The installation header identifies only the receipt/sequence lane.
Counts are non-negative and an active row cannot be empty. A deleted-day row carries no
timestamps or counts and is the only way to retract a previously accepted day;
mere omission never deletes data. Requests are JSON-only and capped at 512,000
raw request-body bytes, 200 identities, and
500 activity-day rows; coverage spans at most 7,305 local days and each
direction count is capped at 100,000. Unknown or
missing fields fail the whole batch, so message text, bodies,
titles, attachments, reactions, group membership, and arbitrary source payloads
have no contract field and are rejected when supplied as extra fields. Allowed
display-name and username strings cannot be semantically proven to be metadata;
the trusted bridge must source them only from Beeper profile/participant
metadata. The identity list and activity rows must describe exactly the same
network/peer lanes.

Admission also has hard cumulative storage ceilings: 32 source lanes globally
and 8 per account, 10,000 identities globally and 5,000 per account, and
250,000 activity-day rows globally and 100,000 per account. A deployment may
lower but cannot raise these ceilings. Crossing one rejects and rolls back the
entire batch, including source-lane creation and sequence progress. Each source
lane retains only its newest 512 ingest receipts; within that window an exact
retry returns the original receipt, while a pruned old retry fails the current
sequence check instead of being accepted again. Capacity rejection returns HTTP
507 with a bounded machine-readable error code.

Each source installation/account lane is ordered by a contiguous sequence, and
accepted batches and day rows also carry the destination-wide writer epoch.
Daily rows are absolute snapshots rather than increments: a newer source
sequence replaces the earlier value for that identity/day lane only within the
same writer epoch; a higher epoch always wins and a lower epoch can never replace
it. A newer
<code>deleted: true</code> row replaces it with a non-readable ordering tombstone,
so an erroneous outbound count no longer advances cadence. Within the retained
receipt window, retrying the same batch id with the same canonical payload
returns the original receipt, while reusing it with different data fails with a
conflict. Skipping or replaying an unexpected sequence always fails with a
conflict. Acceptance of the source progress, identity observations, daily rows,
and receipt is atomic.

Installation, account, batch, and account/network-scoped provider peer identifiers are transformed to
domain-separated HMAC values before persistence; the canonical-payload
idempotency digest is keyed as well. Raw provider identifiers are
not retained or disclosed; the HMAC values are not exposed by the intake or MCP
read. Durable identity decisions use the HMAC account/network/peer tuple,
independently of the installation-specific sequence, so confirmation, ignore,
and forget suppression survive a bridge reinstall. Owner and MCP reads expose
only a separately derived stable <code>account_ref</code> so multiple Beeper
accounts remain distinguishable without exposing the raw account id or full
stored hash. The bounded display name,
phone, email, and username
hints are retained only as review/link metadata and are cleared by ignore or
forget; they are not message content.

The repository includes a fixture-capable Swift bridge core and native macOS
Xcode menu-bar app for selecting and filtering Beeper data into this exact
metadata-only payload. The app has write-only credential/configuration UI,
explicit activation and disable controls, serialized scheduling, aggregate
status, reset, and launch-at-login reconciliation. It is not yet
Developer-ID-signed, notarized, or distributed, and production transfer must
remain disabled. Beeper's documented APIs
return content-bearing objects, so source response
bytes necessarily enter the bridge process memory. Message text, attachments,
reactions, titles, and other content fields are never intentionally modeled,
logged, persisted, or uploaded. The encrypted local bridge state does contain
the exact durable outbox, raw provider identifiers, bounded profile matching
hints, and a bounded metadata index needed for reconciliation. Server-side
strict validation independently rejects unknown keys and provides no dedicated
content field, but it cannot infer whether arbitrary text placed in an allowed
display-name or username value really came from profile metadata.

The Beeper bearer is sent over Beeper Desktop's fixed plain-HTTP IPv4 loopback
port. Fixed routing plus proxy and redirect refusal do not cryptographically
authenticate the listening process. A same-user process that wins or swaps that
port can capture the bearer and impersonate the source. Client construction
therefore requires the explicit
<code>.acceptUnauthenticatedLoopbackSource</code> trust assumption; it is an
explicit caller acknowledgment of this residual threat, not a mitigation.
Production still requires the owner's separate acceptance or an authenticated
Beeper transport.

#### Native bridge core and host

The Swift library implements bounded primitives plus an actor synchronization
engine. It can:

- select connected self accounts for the three supported
  <code>bridge.type</code> values and derive their stable account lane without
  using Beeper's routing <code>accountID</code> as CRM identity; two routing
  accounts that collapse to one stable lane make that lane ambiguous and are
  both skipped;
- request only <code>type=single</code> chat search results, refetch the complete
  participant set, and accept exactly one unambiguous non-self peer from a
  two-person chat while rejecting incomplete, pending, bot, or inconsistent
  participant state by skipping that chat. One explicit
  <code>isSelf=true</code> participant can prove the self side when Beeper's
  participant ID format differs from the account-level self ID; multiple self
  flags, duplicate participant IDs, or an account self ID that identifies the
  proven peer remain conflicts;
- expand merged chats through their explicit <code>merge.chatIDs</code> members,
  retaining each underlying direct chat's own account and counting it once even
  when search also returns it separately. The merged parent is never read for
  message history. Malformed, self-referencing, nested, or inconsistent
  parent/member links fail closed with <code>unexpected_response</code>;
- decode only bounded participant profile fields and message id, sender,
  timestamp, type, direction, hidden/deleted state, and send status from the
  content-bearing response;
- count text, image, video, voice, audio, file, sticker, and location messages;
  accept <code>isSender=true</code> as outbound only when the sender is not the
  proven peer, accept <code>isSender=false</code> as inbound only for that exact
  peer, and without the flag use only exact account-self or peer IDs;
  skip outbound records whose available send status is not <code>SUCCESS</code>;
  never count hidden/deleted records; and rebuild affected days when an indexed
  message is re-observed with a changed valid timestamp/direction or as
  hidden/deleted. Content-only edits and now-invalid refreshes preserve the
  prior count;
- persist an HMAC message fingerprint with only day, direction, and timestamp,
  aggregate absolute local-day rows, and create a deterministic, limits-aware
  exact-byte outbox batch with <code>coverage.complete=false</code>;
- persist a random installation-local writer grant in the encrypted envelope,
  acquire or renew the server lease before any Beeper read, freeze its exact
  grant and epoch beside each pending batch, and remain on standby without
  reading or uploading while another compatible installation holds the lease;
- pin the server timezone, require exact preflight sequence agreement, flush the
  durable outbox before new source reads, paginate chat/message results, use a
  per-chat newest cursor for later incremental runs, and independently rescan
  newest-to-older across a rolling reconciliation window (30 days by default);
- run bounded crawls with a development-default 365-day initial horizon and
  at most 50 chat pages per account per run, 500 message pages per chat per run,
  5,000 distinct candidate chat IDs per account per run, and 50,000 messages per
  chat. The candidate limit includes search results, merged parents, and their
  members; merged-chat expansion preserves the original search pagination.
  Incremental and reconciliation passes, the exact compatibility retry below,
  and any resulting
  history rebase share both the 500-page and 50,000-message per-chat budgets.
  Exhausted page budgets report <code>chat_page_capacity</code> or
  <code>message_page_capacity</code>. Continuation cursors remain opaque: any
  non-empty string is accepted without character-set or content inspection up to
  4 KiB after UTF-8 encoding. Message traversal supports both Beeper page
  contracts: a non-empty explicit <code>oldestCursor</code> or
  <code>newestCursor</code> is authoritative, while an absent or empty required
  field falls back to provider-order <code>message.sortKey</code>. The first item
  supplies a fresh initial newest checkpoint; the last item supplies page
  continuation and the newest checkpoint of an <code>after</code> page. Pages are
  not reordered, and neither cursor form is parsed. An empty page normally has
  no fallback. Forward and backward passes have bounded compatibility recovery
  when <code>items=[]</code>, <code>hasMore=true</code>, and both response cursors
  are absent or empty. Any <code>incremental_after</code> request with a
  bounded cursor is repeated once. If the first page repeats that shape, the bridge
  abandons the anchored pass and performs one unanchored List Messages rebase
  from the configured <code>historyStart</code>, 365 days by default. A later
  continuation that repeats the anomaly retains the latest validated checkpoint
  and proceeds to normal reconciliation: Beeper can derive <code>hasMore</code>
  from older-history availability even when no newer messages are currently available locally. Any
  <code>initial_history</code> or <code>reconciliation_before</code> page is also repeated once when the request is
  either the initial nil-cursor/nil-direction shape or a bounded-cursor
  <code>before</code> continuation. If its retry repeats the anomaly, only that chat is deferred: the bridge discards the
  chat's provisional mutations, persists no fabricated locator or checkpoint,
  retains any previously committed state and checkpoint, and continues with healthy
  chats. A later scheduled run retries its usual incremental and reconciliation
  passes, or starts unanchored when there is no saved checkpoint.
  Writer reconciliation remains required, and a lane with
  a deferred peer cannot publish any of that peer's aggregate days until its
  history completes; unrelated peers in the account can still publish. Recovery
  never uses message Search. Retry and rebase remain inside
  the shared per-chat budgets. A thrown recovery error does not persist that
  account's in-progress crawl, new aggregates or checkpoint, and does not create
  or submit its new CRM batch. A pre-existing outbox may already have been
  accepted before source crawling, and earlier accounts in the run may already
  be durable. Empty pages outside those exact shapes still have no fallback, and an explicit cursor
  over the bound fails rather than falling back. Explicit cursors and fallback
  sort keys share the 4 KiB UTF-8 bound and exact-byte cycle protection. An
  absent or empty required
  chat cursor, or a message cursor with no usable explicit or fallback value,
  reports <code>chat_cursor_missing</code>
  or <code>message_cursor_missing</code>; an over-bound value reports
  <code>chat_cursor_capacity</code> or <code>message_cursor_capacity</code>.
  Cursor-cycle detection compares exact UTF-8 bytes without parsing or
  normalization; reuse reports <code>chat_cursor_stalled</code> or
  <code>message_cursor_stalled</code>. Fixed source-volume bounds report
  <code>chat_count_capacity</code>,
  <code>message_count_capacity</code>, or <code>message_index_capacity</code>.
  This closed eleven-code family fails closed without persisting the crawl or
  aggregation in progress for the failing account; earlier accounts in the same
  run may already be durable. The generic <code>state_capacity</code> remains
  reserved for other durable-state, batch, and file bounds;
- persist after queue and acknowledgement transitions, preserve changes that
  race an in-flight day snapshot by revision, and retain exact pending bytes;
- persist retry timing with exponential backoff from five seconds to one hour,
  honoring a bounded <code>Retry-After</code>. The host schedules the due retry.

Preflight may initialize a genuinely empty new lane only when the server also
expects sequence one. An explicit recovery API can adopt the remote sequence
only while that account has no days, message index, chat locators, outbox, or
prior preflight establishment; it cannot rewrite durable work.

The native host instantiates one engine lifecycle, stays disabled on a fresh or
merely configured installation, and requires fresh acknowledgement of the
unauthenticated loopback risk on activation. Server coordination is mandatory,
not a claim that this is the only installation. The status menu and Settings
render <strong>Standby</strong> when another compatible Companion holds the
lease. A response-driven maintenance timer renews an owned lease or polls a
standby lease independently of the 15-minute synchronization schedule; winning
ownership from standby triggers a synchronization automatically. The host
serializes startup, periodic, manual, wake, restored-network, and bounded-retry
triggers; overlapping requests produce at most one follow-up run.
An exact deferred history or reconciliation leaves the host <strong>Active</strong>, keeps
that schedule running, and exposes only an aggregate
<strong>Deferred histories</strong> count plus the static
<strong>Message History Deferred</strong> diagnostic. A clean later run clears
both values, and standby, failure, or disabled states clear the stale pair
atomically. <strong>Last completed sync</strong> may describe a completed partial
run. The status never identifies the affected account, chat, cursor, or message.
Credential saves quiesce and disable first. A destination change is a confirmed
state reset and fails while any exact-byte outbox item is pending. These host
controls do not satisfy the remaining release gates; the 365-day development
default is not approval for a production backfill.

Correction is intentionally bounded. An edit or deletion is reflected only when
Beeper returns the changed record explicitly during the incremental pass or the
rolling reconciliation window. The automatic compatibility rebase can re-observe
records only within its configured 365-day history horizon; it cannot recover
provider history that is unavailable or older than <code>historyStart</code>.
Omission is not deletion, and a historical mutation outside the active scan
horizon is not guaranteed to be discovered.

Multiple updated Companion installations may remain enabled for one
destination. Exactly one holds the server writer lease; the rest stay on standby
and take over after expiry or explicit release. Account and peer IDs remain
installation-independent, so the same Beeper accounts on two Macs
map to the same CRM identity/day lanes even though their receipt sequences and
local crawl state remain installation-specific. A Companion that loses an epoch
keeps immutable prior bytes only for exact duplicate acknowledgment, then
reconciles current metadata under the new epoch before publishing replacements.

This coordination is fencing, not separate per-device authentication: all
installations still present the configured shared CRM ingest bearer. The random
grant is bound to one installation and epoch but is not independently revocable
as a device credential. After fenced mode has been activated, an older Companion
that does not implement writer leases is safely refused for every nonduplicate
batch until it is updated. The Console exposes privacy-safe held/expired/released
lifecycle only and offers a revision-bound, fresh-passkey release action; it
does not identify a Mac, declare it online, or choose which standby installation
acquires next.

Console may recover only the encrypted-store shared CRM bearer for setup on an
additional Mac. That fresh-passkey, one-copy path does not rotate the value and
is not device pairing, device authentication, or writer fencing. It changes
neither installation identity, receipt sequence, local crawl/outbox state,
writer grant/epoch, nor lease ownership. The per-Mac Beeper Desktop Approved
Connection token remains write-only and cannot be recovered through Console.

The native app acquires its canonical Application Support lease before reading
configuration, keeps one engine lifecycle, and disables controls if another
process owns the state. Only internal test initializers may omit or replace the
lock path.

### Identity matching and owner review

New identities start as <code>candidate</code> and never appear in CRM activity
or cadence until the owner confirms them at
<code>/crm/identities</code>. Suggestions use a strict all-or-error current
CardDAV view and only conservative exact evidence:

- an E.164 phone number,
- an exact email address,
- an exact service-qualified username parsed from <code>IMPP</code>,
  <code>SOCIALPROFILE</code>, or <code>X-SOCIALPROFILE</code> and its service
  parameters/labels.

A display name is never matching evidence. If the same exact evidence points to
multiple contacts, no suggestion is made. Suggestions are never applied
automatically: the owner confirms one, searches for and selects another current
CardDAV contact, or ignores the identity. Suggestions, manual search, and
confirmation use the supervised <code>Mcp.Crm.DirectorySnapshot</code> described
above. The page renders a compact table of the newest 100 identities for the
selected lifecycle state while reporting its full total. Columns keep identity,
bridge-supplied profile hints, suggested or linked contact, exact evidence basis,
activity, and review action distinct. One exact-evidence index is built from the
retained contacts and reused across those visible identities. Automatic
suggestions fail closed globally when the strict source reaches the 5,001-contact
capacity. Incomplete retained locator evidence suppresses only an identity that
supplies that relevant phone, email, or service-username category; its card says
the suggestion was not checked while unrelated identities remain eligible.
Source-bound and incomplete states are calm warnings with manual review still
available. Transient provider unavailability alone receives explicit retry
wording; that retry requests a fresh snapshot.

Candidate checkboxes select one row, all shown rows, all current exact
suggestions, or the current exact suggestions that also have a supported
Contacts addition. Selection intent stays in LiveView state; current revisions,
manual-search result choices, CardDAV UIDs, and private write targets remain
server-held. The bulk bar offers <strong>link only</strong>, <strong>link + add to
Contacts</strong>, and <strong>ignore</strong>. The local link and ignore APIs each
accept at most 100 unique current id/revision rows, validate the complete
selection, and commit all selected changes or none in one immediate transaction.
Bulk link requires a current unique exact-evidence suggestion for every selected
identity. A display name remains context only and can never make a row eligible.

Manual search is an explicit owner action, returns at most 20 results, and is
not automatic matching evidence. It normalizes formatted phone input and
multi-token names for lookup, but never auto-links on either. The LiveView keeps
result UIDs server-side and confirmation identifies the selected row by a
server-held result index; raw UIDs are not browser input. Picker loading and
results stay row-local, so searching does not rerender or disable unrelated
identity rows. The search UI has a
12-second wait deadline and can be cancelled or closed. Detaching that waiter
does not cancel the snapshot's shared single-flight provider task, which may
finish and populate the success cache; a result delivered after cancellation,
closure, timeout, or a newer search generation is ignored.

Confirmation is non-cancellable once submitted. It revalidates the server-held
UID against the current snapshot and performs a strict refetch if the earlier
success expired or was invalidated. A UID found in a capped snapshot is known
and may be linked. A missing UID in a capped snapshot remains unknown outside
the safety bound and causes no write; an uncapped current snapshot is required
to classify it as missing. Confirmation first creates only the local CRM link.

For confirmed WhatsApp, Signal, or Telegram identities with compatible
bridge-supplied phones or usernames, the owner can separately add those endpoints
to their CardDAV contacts. The plural operation accepts at most 25 identities and
25 unique contacts in one bounded Console-only sensitive effect. The server
resolves each unique safe href from the current uncapped snapshot generation,
performs one current-card GET and ETag check per contact instead of repeating the
full directory crawl, folds every same-contact addition into one staged vCard,
and appends only missing service-labelled
<code>IMPP</code>/<code>X-ABLabel</code> row. A phone-backed messaging handle
produces that one endpoint. A separate service-labelled <code>TEL</code> row is
added only when the messaging handle is a genuinely distinct username and its
E.164 phone is otherwise absent. Exact plus-prefixed E.164 normalization
deduplicates equivalent URI-escaped, ASCII-spaced, Unicode-spaced, and Unicode-dash
forms across the supported endpoint and labelled-phone representations. A
phone-shaped username matching the phone hint collapses to one canonical
endpoint; conflicting phone-shaped username and phone hints fail closed for
Signal and Telegram. Existing phone, messaging, custom, photo, address, and note
fields are preserved; an
equivalent endpoint is a no-op. One fresh passkey approves the exact staged
plural effect, and ETag or meaningful identity-link drift consumes the request without
changing CardDAV. The href, ETag, and other raw provider target data remain
absent from the public projection, UI, and logs. The bounded UID remains a
server-side join key and never becomes browser input or rendered copy. No Beeper
account, peer, installation id, or hash enters the vCard.

The local and remote effects are deliberately not presented as atomic. Every
selected local link commits before the plural CardDAV action is staged. CardDAV
also provides no transaction across distinct contacts: execution can report a
possibly partial outcome when at least one card changed, or an uncertain outcome
when no success can be proven. Cancelling, denying, expiring, drifting, failing,
or partially applying the CardDAV approval leaves every valid local CRM link in
place, and a confirmed identity can prepare the missing enrichment again after
checking current Contacts state. Reconsidering the local link later does not
silently remove a contact point already written to CardDAV; that remains an
ordinary explicit Contacts edit.

Local confirmation, ignore, and reconsider update only the affected table rows
and counts; they do not reload or rematch the other identities. A CardDAV write
invalidates the shared snapshot, but the page keeps the remaining rows, marks
their suggestions stale, and disables suggestion-based linking until the owner
explicitly refreshes. The passkey completion therefore never triggers an eager
whole-table rematch.

The lifecycle is explicit:

- <code>candidate → confirmed</code> links future and retained daily metadata to
  one CardDAV UID.
- <code>candidate → ignored</code> clears matching hints and stored activity but
  retains an ignored marker so a replay cannot repopulate it.
- <code>confirmed</code> or <code>ignored → candidate</code> reopens owner review;
  it does not reconstruct activity already purged by ignore.
- CRM relink moves confirmed external-identity links to the new contact UID.
- Forget deletes the linked identities and activity and writes minimal HMAC
  account/network/peer tombstones, preventing later replay—including from a new
  bridge installation—from resurrecting the forgotten link.

### Chat activity reads and cadence

<code>crm.list_chat_activity</code> is a read-only MCP tool under
<code>crm:read</code>. It returns confirmed daily aggregates only: CardDAV UID and
contact name, network, privacy-safe stable account reference, local date/timezone, first and last UTC timestamps, and
inbound/outbound counts. It accepts optional contact UID, network, and inclusive
local-date bounds, with a maximum of 500 rows. <code>count</code> is the returned
row count and <code>truncated</code> says whether older matching rows exist. It never returns candidate or
ignored identities, raw provider identifiers, chat titles, or message content.

Keep-in-touch cadence uses the latest <strong>confirmed outbound</strong> chat
activity. Inbound-only days remain visible through the read tool but do not reset
the contact's last-contacted timestamp or overdue state.

### Upstream drift

If a CardDAV contact disappears or identity changes, the local relationship
history is not silently discarded. The orphan surface lets the owner:

- inspect unmatched CRM records,
- relink to a current contact,
- intentionally forget the local relationship record.

### Cross-domain behavior

- Knowledge searches CRM notes and interaction summaries.
- Timeline includes compact dated interactions.
- Condition triggers can poll overdue cadence count.
- <code>mcp_get_context</code> can include bounded CRM context when authorized.

## Configuration

Contacts requires:

- <code>CARDDAV_BASE_URL</code>
- <code>CARDDAV_USERNAME</code>
- <code>CARDDAV_PASSWORD</code>

Optional tuning:

- request timeout,
- per-response byte ceiling,
- per-value XML and isolated parser-heap ceilings,
- multiget batch size,
- read-cache TTL.

CardDAV response bodies are byte-bounded while Finch streams them. Multistatus
XML uses a bounded SAX extractor in an unlinked heap-limited worker; it accepts
UTF-8 only and rejects DTD/entity declarations, excessive depth/event counts,
and oversized individual values. Concurrent DAV reads are capped at four.

List/search multiget requests filter address-data to VERSION, UID, FN, N, EMAIL,
TEL, IMPP, SOCIALPROFILE, X-SOCIALPROFILE, X-ABLABEL, ORG, NOTE, and BDAY,
asking compliant providers to omit unmodeled inline PHOTO payloads from these
responses. The byte and parser ceilings still contain a provider that ignores
the property filter. The single-card GET used to stage an update remains
unfiltered so unknown fields and media survive write-back. If many ordinary
cards exceed the total response limit, lower the multiget batch. A legitimate
single NOTE above the XML value limit requires a deliberate increase of both the
value and parser-heap ceilings.

The test environment disables the contact cache so provider seams remain
deterministic.
