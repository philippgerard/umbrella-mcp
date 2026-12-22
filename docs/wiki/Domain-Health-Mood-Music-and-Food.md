# Health, Mood, Music, and Food

These contexts hold the main personal wellbeing record. They are separate
databases and separate authorization domains even when Insights later derives
aggregate features across them.

## Health

Scopes:

- <code>health:read</code>
- <code>health:log</code>
- <code>health:write</code>

Persistence: <code>health.db</code>. An installation can adopt a store that
predates this project; see
[Persistence and Data Lifecycle](Persistence-and-Data-Lifecycle#adopted-legacy-databases).
Ecto uses <code>ecto_schema_migrations</code> so it does not interpret the
legacy migration ledger.

Health also owns an additive provider-neutral evidence pipeline for Apple
Health, Garmin, Oura, Whoop, and Withings ingestion. It separates the
transport source from the original producer/device, keeps immutable source
revisions and tombstones, validates typed facts against a code-owned catalog,
and builds versioned projections with explicit completeness. WHOOP and Withings
writes are normalized first and atomically project their existing compatibility
rows. Apple Health companion batches are normalized-only and deliberately do
not update those compatibility rows. Four explicit public resolver reads expose
the catalog, current daily projections, resolved days, and projected sessions
without changing established compatibility-shaped reads. They separate
transport <code>connector</code> from original <code>producer</code>, preserve
conflicts, and never expand raw Apple quantity-series or raw sleep evidence.

Five further reads expose the underlying evidence under bounded cursor
pagination: <code>health.get_observations</code> for individual normalized
measurements of one catalog metric, <code>health.list_quantity_series</code> and
<code>health.get_quantity_series_points</code> for retained Apple series, which
stay evidence and are never projected into typed observations,
<code>health.get_sleep_sessions</code> for sleep composed from raw HealthKit
sleep samples and reported separately from provider-composed sessions, and
<code>health.get_intake_status</code> for the versioned pipeline status. The
status separates server-authoritative counts from an explicitly unverified client
claim and may call only the projection stage complete; HealthKit history coverage
is permanently reported as not provable.

Existing downstream consumers remain on their prior model while migration
parity is measured. See [Health Ingestion Architecture](Health-Ingestion-Architecture).

### Records

- Activity events
- Daily biometrics
- Body composition
- Vital measurements
- Blood panels and markers
- Medication episodes
- Supplement episodes
- Symptoms
- Whoop Journal cycles, localized behavior questions, and explicit boolean responses
- Provider connection/sync metadata
- Provider-neutral source instances, batch receipts, immutable source-object
  revisions, typed facts, and versioned daily projections

Regimen records use one episode per row. Starting, stopping, and restarting an
item remains reconstructable instead of overwriting history. An active-duplicate
guard prevents overlapping duplicates.

### Apple Health companion intake

The write-only <code>POST /health/apple/batches</code> route accepts bounded
version-1, version-2, and version-3 device-push batches. The repository includes
a native iOS 17+ companion that emits version 3 while transporting already
persisted version-1/version-2 outbox batches unchanged. Condensed version-3
quantities first use the static write-only
<code>PUT /health/apple/series/chunks</code> route. These two evidence-ingest routes
use a dedicated bearer and a stable installation UUID header. A separate bounded
write-only <code>POST /health/apple/scan-status</code> route uses the same boundary
to retain the companion's explicitly unverified per-lane progress claim without
Health values; it never raises a completeness statement. None of the three routes
grants Health read access.
All installations share one server-owned logical Apple connection, while each
batch retains a pseudonymous installation <code>transport_ref</code>. This keeps
HealthKit UUID corrections continuous without treating the uploader as the
original producer or device.

Acceptance persists an idempotent batch receipt before an asynchronous worker
projects its normalized evidence, so <code>accepted</code> and
<code>projected</code> remain distinct states. A failed queue handoff returns a
retryable 503 with the durable receipt; the companion resends the identical
batch before advancing its HealthKit anchor. Success and retryable 503 receipts
disclose revision acknowledgements only by input ordinal, server revision, and
<code>head</code>/<code>historical</code> disposition, never by UUID or Health
value.

The controlled mapping currently covers single-sample heart rate, body mass,
HealthKit HRV SDNN, revised workout composites with optional active-energy and
distance totals, and the still-supported companion-composed sleep-session shape
with wake-day semantics. Versions 2 and 3 additionally retain independent raw
sleep categories. Version 2 retains a compatibility-only bounded inline series;
version 3 binds an exact <code>chunked-v1</code> manifest to separately stored
ordered chunks. The native app emits raw
sleep samples rather than composing sessions. Condensed series and raw sleep are
evidence-only; unknown types and quantities or workouts without capture timezone
also remain evidence rather than becoming observations. Equivalent UTC and
offset timestamps normalize to the same instant.
The current native canary deliberately does not request Active Energy or
Distance read permission, leaves both optional totals absent, and declares
<code>statistics_source=not_collected</code>. Associated quantity samples can
change without moving the workout anchor, so additional anchored query lanes and
an explicit reconciliation policy are required before enabling totals.
Quantity counts and HealthKit sync versions are bounded integers. A syntactically
valid future sleep stage remains an <code>unmapped</code> segment and blocks sleep
duration/efficiency without blocking in-bed duration; an in-bed pseudo-segment
is invalid because the in-bed sample is the parent.

A version-2 or version-3 quantity with <code>count=1</code> and neither series nor
<code>raw_time_zone</code> evidence is equivalent to its version-1 representation.
Versions 2 and 3 may enrich a version-1 object with bounded
<code>raw_time_zone</code> evidence. Version 2 may add the exact inline series at
mapping version 2; version 3 may add its separately versioned exact series
manifest. Neither changes source identity or source revision 1, and divergent
series evidence fails closed. For version 2 <code>count&gt;1</code>, the
inline series count must match, every point stays inside the parent interval,
and the compatibility bound is 5,000 points. Version 3 instead carries
<code>series_ref.protocol=chunked-v1</code> and streams every reported point in
contiguous chunks of at most 2,000 points and 512,000 normalized bytes; it has no
invented HealthKit point-count policy. The protected local spool is nevertheless
fail-closed at 240 MB or 19,000 chunks per series, 480 MB total, and 100 stored
or active series; capacity failure advances neither anchor nor outbox. The server
verifies exact total count, global ordering/containment, identical retries, and the final series hash before
binding one evidence object. A workout contains at most 3,000 activities. The
native client rejects an encoded record above 800 KB and targets a 7 MB body;
the HTTP edge caps requests at 8 MB and the normalized core independently caps
each record envelope at 1 MB. Series points are not expanded into unweighted
observations. Optional Apple metadata timezones that are unknown or non-IANA are
preserved in wire versions 2 and 3 as bounded <code>raw_time_zone</code> evidence. Only
canonical <code>time_zone</code> controls projection; it stays absent for those
raw values. Wire version 1 rejects <code>raw_time_zone</code>, and a composed sleep
session's required primary timezone remains strict.

The companion advances a durable series-upload cursor only after a matching
chunk acknowledgement. A 409 <code>series_prefix_missing</code> from the static
chunk route or <code>series_incomplete</code> from the parent route resets that
cursor and causes an exact replay from chunk zero. Per-series incomplete-staging
quota returns 413; aggregate source staging pressure returns retryable 429 with
<code>Retry-After</code>. The first chunk reserves a full effective per-series byte
ceiling; a valid final chunk hashes/validates and releases the reservation before
its success receipt, while only the parent POST binds a source object and batch
receipt. Stale unbound staging or validated-but-unbound evidence expires after
seven days, but accepted/completed and tombstoned evidence does not. The app keeps a
durable cleanup intent before removing an accepted/tombstoned parent from its
outbox, retries local spool deletion after failure, and refuses destination reset
until outboxes and cleanup intents are empty.

Source bundle, producer, device presence, optional UDI hash, and installation
transport remain separate; local device identifiers are discarded. A bounded
HealthKit <code>ExternalUUID</code> string is one-way hashed for exact lineage,
never fuzzy merging. Workout activity partitions may contain gaps but cannot
overlap; heterogeneous or uncertain labels map to <code>other</code>. Sleep
requires an in-bed parent, and duration or efficiency is derived only from
gapless stage coverage. Quantity objects are immutable. Workout and sleep
composites require <code>base_revision=0</code> on first delivery and thereafter
the last server head observed by the companion; this is a predecessor, not a
requested new revision. The server assigns internal revisions to new content
hashes. Historical non-head content with a stale or unconfirmed predecessor
returns 409 instead of becoming a historical no-op; pairing it with the current
head explicitly requests a causally ordered reversion and creates a new head
revision. Therefore A→B→A creates a new third revision only when the final A
names B as predecessor. A 409
<code>stale_base_revision</code> returns an ordinal-only expected predecessor and
requires a HealthKit reread. If unchanged local content would become the new
head, generic requeue cannot release it: the user must use the separate
local-successor action, which rereads again, requires identical content, applies
the expected base, and requires another confirmation after any further 409.
Stage removal sends the recomposed parent; parent deletion uses an explicit terminal
tombstone. A 409 <code>source_object_tombstoned</code> cannot be retried as a new
upsert. Absence from a batch never deletes, while an exact accepted batch-id
retry remains idempotent even after that object is deleted.

Apple batches currently have no legacy activity, biometric, body, or vital
projection. They therefore do not change existing Health MCP answers, Timeline,
Insights, Food activity adjustment, Inspector collections, or established
Health triggers. Apple's manual XML export is also not accepted by this live
contract; a future one-time bootstrap requires separate versioned identity and
deletion/reconciliation rules. The server cannot reconstruct a lost HealthKit
anchor and makes no completeness claim from a replacement query. Keep the intake
token unset until the signed companion and exact release build pass a real
on-device fixture plus controlled non-production canary. The app atomically
separates captured from acknowledged anchors and durably stages every page before
acknowledgement. Fresh and legacy states are inactive: a credential-free local
authorization check and saving the Keychain credential neither capture nor
upload. Only the explicit activation action enables background delivery,
persists synchronization, and begins the first nil-anchor import, which can
export the complete accessible history. Observer, foreground, and manual retry
paths require both activation and a credential. Pausing retains credentials,
anchors, mutable-composite revisions and terminal objects, and pending batches
for explicit resume. A successful observer callback durably drains every page
currently available in its lane before completion; network upload follows
separately.

The first saved endpoint binds protected synchronization state to an opaque
canonical-destination fingerprint. Token replacement rotates only the bearer for
that endpoint and preserves state. Destination mismatch fails closed; changing
destination requires reset, and reset is allowed only when every outbox is empty.
A technically permanent batch remains quarantined in FIFO order until its cause
is corrected and the owner explicitly requeues the unchanged batch. That requeue
does not release a composite conflict; only the user-confirmed local-successor
flow above can do so. Reset never discards pending or quarantined evidence.
The shared bearer still has no installation pairing/revocation, and the app does
not poll accepted receipts for later projection; these limits keep it a manual
canary. The requirement that a sleep parent and all stages share normalized
source/device lineage is a conservative server rule, not an Apple guarantee.

### Whoop and Withings

- Owner connects providers from Console → Data Sources.
- Client id/secret and adapter enable flags are separate configuration.
- Whoop sync runs every 15 minutes when enabled and connected, at minutes
  <code>:08/:23/:38/:53</code> so rotating-token refreshes stay off the shared
  quarter-hour boundaries.
- Withings sync runs hourly when enabled and connected.
- Manual force-sync tools use the same persisted domain.
- Reads use the local database, not a live provider call.

Completing a fresh Whoop or Withings authorization increments a durable
credential generation and enqueues an immediate recovery/backfill through the
existing provider worker. Generation-specific work is distinct from a cron job,
so an already-running pre-authorization job cannot consume the follow-up; stale
generations exit without provider I/O or changing current health. Sync-state and
generation completion commit atomically. Queue failure never rolls back valid
tokens because the authorization code is single-use; the normal schedule is the
fallback. Disabled adapters keep the connection but do not enqueue or claim a
sync.

Whoop validates its token once at the start of each serialized sync. A locally
unexpired access token remains in use; refresh begins only after local expiry or
an actual provider 401. The refresh request follows Whoop's rotating-token
contract and sends the refresh-only <code>offline</code> scope. Refresh,
reconnect callbacks, and disconnects share one token-mutation lock, and refresh
re-reads the stored token after acquiring it. The shared Finch client also
discards WHOOP-origin HTTP/1 connections that have sat idle between scheduled
runs, instead of risking a rotating-token request on a silently stale socket.

Before network I/O, Health durably records the exact refresh-token fingerprint
and a random attempt id. Successful token replacement and removal of that
attempt commit atomically, with compare-and-swap checks on both rows. A process
death, timeout, connection loss, malformed or non-rotating success response,
bare HTTP 500 response, or storage failure can occur after WHOOP has consumed
the one-use token, so those outcomes are quarantined and never automatically
replay the old token. A recent in-flight marker is treated as a live request
during deployment overlap; only after its two-minute lease expires is it treated
as an unknown abandoned outcome.

HTTP 408/429, explicit OAuth <code>server_error</code> or
<code>temporarily_unavailable</code>, and status-only 5xx responses other than
500 release the attempt for the worker's bounded retry. A gateway status does
not prove that WHOOP left the token untouched: if the provider rotated before
losing the response, the retry is rejected and fresh owner authorization is
still required. The off-boundary schedule reduces exposure to the observed
top-of-hour failure clustering while retaining automatic recovery when the
original request was not applied. <code>invalid_request</code> and
<code>invalid_grant</code> require a fresh owner authorization; client/scope
configuration errors remain terminal diagnostics.

A quarantined connection self-gates later cron ticks, reports that reconnect is
required, and preserves the most recent successful timestamp without adding the
same failure every 15 minutes. Fresh authorization atomically replaces the
tokens and clears the quarantine. Failed runs retain one provider-safe OAuth
diagnostic, including only allowlisted OAuth or internal rotation-state codes,
instead of reporting the same refresh failure against every Whoop resource.

Withings syncs and token refreshes use equivalent provider-scoped locks.
Refresh reloads tokens after acquiring the lock and compare-and-swaps the
expected refresh token, so an older in-flight refresh cannot overwrite a newer
authorization. A 401/601 retry may reuse only a newer unexpired access token,
never the same token the provider just rejected. Transport, HTTP 408/429/5xx,
refresh-lock, and token-race failures retry the worker up to three executions
with the same bounded backoff; permanent provider and ordinary 4xx failures do
not retry. The OAuth <code>userid</code> is retained only as a pseudonymous
account binding and is checked on every refresh and resource preflight. Legacy
connections without that binding must re-link the same account before sync.

Withings measure groups and sleep summaries enter the provider-neutral pipeline
before body, vital, and biometric compatibility rows change. A versioned first
run adopts exact existing rows without rewriting timestamps or emitting events.
One measure group may own multiple compatibility rows; corrections reconcile
the full owned set atomically, while drift and collisions leave the previous
revision visible. Provider response timezone determines point-measurement civil
days, and the provider date remains the sleep wake-day. Withings Sleep Score is
namespaced in normalized evidence and occupies the legacy recovery column only
for read compatibility. Invalid sleep intervals fail closed, and unknown
completion state remains unknown. No Withings HRV value is currently mapped.

Measures and sleep keep separate durable <code>lastupdate</code> cursors. Each
legacy cutover starts with a one-time complete, eventless correction sweep
because the old path was only measurement-date-windowed. A cursor advances only after every
page and returned object for that resource project; malformed pagination,
stale/equal-conflicting provider revisions, and failed writes leave it in place.
Completed backfill state also re-audits unowned and drifted compatibility rows.
Empty or partial responses never imply deletion. Live body and sleep events run
only after commit; vital writes and all backfill, replay, or reprojection paths
are eventless.

Generic Health upsert/delete tools cannot mutate rows under the provider-managed
<code>whoop</code> or <code>withings</code> source labels. Those compatibility
namespaces are written only by normalized projection; manual records use their
own source label.

The public Whoop API does not expose Journal responses. Console → Data Sources
therefore offers a provider-scoped manual Journal CSV import. It deliberately
ignores the export's workouts, sleeps, cycles, and recovery files because the API
sync owns those records already. Imports are overlap-safe: existing responses are
updated in place, unchanged rows remain unchanged, and omission from a later
partial export never deletes or synthesizes a response.

Whoop exports localized question text and an explicit true/false answer, but no
quantity or timing value. Health retains the exact source question and maps known
localized aliases to a language-neutral behavior key. Unknown questions remain
importable under a deterministic unmapped key. The export repeats its one
free-text note on every question in a physiological cycle; Health stores that note
once on the cycle rather than attributing or duplicating it across behaviors.
The active cycle may have no end time yet; its start instant remains the stable
identity, and a later export fills the end without creating a second cycle.

Whoop daily biometrics are wake-day dated. The date resolves from sleep end,
then cycle end/start with the domain's noon rule. Dating by cycle start would
misfile pre-midnight sleep and create duplicate/missing days.

WHOOP sync resolves a pseudonymous provider-account identity before accepting
data, then stores workouts, cycles, recoveries, and sleeps as separate immutable
source objects. The first normalized run performs a versioned, eventless
backfill of existing WHOOP rows. Exact rows are adopted without changing their
timestamps; missing source payload, semantic drift, or ownership collision
blocks live cutover instead of overwriting data. The compatibility lane remains
bound to the pseudonymous account that starts this backfill, even after a failed
or empty run; another account is rejected before collection fetches or writes so
legacy <code>whoop</code> rows cannot mix accounts. Only SCORED records appear in
the established activity/biometric tables, while pending or unscorable records
remain explicit normalized evidence. A calibrating SCORED recovery retains its
numeric score under a namespaced calibration state. Sliding-window omission
preserves current cycle dependencies; only an explicit tombstone removes one and
reprojects the compatibility row. Cycle dependencies and that row share one
Health transaction. Live biometric trigger evaluation starts only after the
transaction commits.

### Symptom evidence

Evidence state and terminology state are independent:

- Explicit self-reports are confirmed.
- Agent observations carry confidence and start unconfirmed.
- Unconfirmed observations stay out of summaries and Timeline.
- Raw user wording is always retained.
- Canonical terminology can be selected from a current taxonomy.
- Hints select an existing canonical value; they do not create vocabulary.
- Only unresolved short labels reach the internal LLM gateway.
- Notes and transcripts never enter normalization prompts.
- Owner review is the only path that can add a new canonical symptom.
- Public symptom responses use a code-owned field allowlist. They retain the
  source, recorder/reviewer identity, and client retry id needed for provenance,
  review, and idempotency. They do not expose the separate storage-only
  <code>connection_id</code> column or raw <code>source_event_id</code> field
  name.

Normalization uses deterministic canonical/alias lookup, validated caller hints,
a versioned cache, and then the internal gateway. Writes save the raw evidence
and return its ID immediately. When the gateway is configured, an unresolved
short label starts with <code>normalization_status=pending</code>. An Oban job receives
the observation ID and kind, reads the pending label in its owning store, and
updates terminology after the gateway returns. A five-minute sweep recovers
pending work after an interrupted enqueue. Owner reviews take precedence over
in-flight decisions. Rejecting evidence pauses its pending terminology and exposes
<code>paused</code> in its receipt and list results. Confirming it again requeues
only unresolved work. Gateway failures retain the existing review and cooldown
behavior. Read the updated state with <code>health.get_symptoms</code>.

## Mood

Scopes:

- <code>mood:read</code> — sensitive grant
- <code>mood:write</code> — sensitive grant

Persistence: <code>mood.db</code>.

Mood records can contain valence, arousal, stress, energy, labels, evidence kind,
confidence, and review state.

The same evidence/terminology separation applies:

- Self-reports are confirmed immediately.
- Inferred observations require confidence and owner review.
- Unconfirmed rows stay out of daily aggregates and federated Timeline/Insights inputs.
- Raw labels remain intact even when canonical labels are accepted.
- As with symptoms, writes return the saved observation ID and mark only labels
  awaiting gateway enrichment as <code>pending</code>. Locally resolved labels are
  available immediately. As with symptoms, rejecting the evidence pauses pending
  labels and confirming it again resumes enrichment. Read updated label mappings with <code>mood.list</code>.
- Agents can fetch the current taxonomy and provide exact catalog hints.
- Accepted aliases are cached by normalized raw label, normalizer version, and
  catalog revision.
- Uncertain decisions are reconsidered after version/catalog changes.

Mood scopes are sensitive at grant time even though their writes do not create an
external side effect.

## Music

Scope: <code>music:read</code>.

Persistence: <code>music.db</code>.

The context stores a read-only Last.fm scrobble archive:

- completed plays only,
- currently-playing rows ignored,
- hourly recent-window sync,
- overlapping refresh for late corrections,
- checkpointed full-history backfill,
- bounded/rate-limited pages,
- durable sync and backfill status.

Required configuration:

- <code>LASTFM_USERNAME</code>
- <code>LASTFM_API_KEY</code>

No Last.fm session key or shared secret is used. The archive binds itself to the
first synchronized username and fails closed if configuration later names a
different account. Restore the original username or provision a new
<code>music.db</code>; do not mix two histories.

Console → Data Sources distinguishes durable import progress from proof that a
worker is executing at this instant.

Last.fm retry and snooze failures share one diagnostic row per background job
and resource. The row shows the latest failure, the cumulative component error
count, and up to 20 recent error details. A later successful attempt leaves that
failure history available. Each failed run counts once toward retention.

Since 2026-12-01 Last.fm answers every read with error 33 unless the account that
owns the API key has an active Pro subscription. The sync records that as
<code>pro_required</code> with a fixed message, and the hourly worker then skips
its ticks for 24 hours after each failed probe. Sync resumes on its own within a
day of Pro becoming active.

## Food

Scopes:

- <code>food:read</code>
- <code>food:write</code>

Persistence: <code>foodlog.db</code>. A store that predates this project can be
adopted in place, with its legacy migration ledger isolated from Ecto's.

### Capabilities

- Log food from text, barcode, or photo-derived analysis
- Log water and weight
- Correct/confirm/reanalyze entries and individual items
- Manage goals and user profile
- Query history and adherence
- Analyze caffeine
- Compute and recalibrate target goals
- Export spreadsheet-safe CSV
- Lookup CIQUAL/USDA/Open Food Facts data

The CIQUAL table is created empty and this repository ships no importer for it.
On a fresh installation a CIQUAL lookup finds nothing and resolution continues
with USDA (when <code>USDA_API_KEY</code> is set), Open Food Facts, and finally
a low-confidence model estimate.

Food timestamps are Unix milliseconds. <code>local_date</code> uses
<code>LOCAL_TZ</code>.

Printed or explicitly stated nutrition is authoritative per nutrient. A complete
label can price the item directly; a valid partial claim is applied after normal
resolution, preserving the difference between an absent value and an explicit
zero and scaling its stated per-100g, per-serving, or consumed-total basis.
Every accepted quantity must also be finite, non-negative, and within the
supported physical and operational range for its unit. Invalid model-transcribed
fields are treated as absent before scaling; an invalid manual item edit is
rejected before the item, its revision history, entry totals, review state, or
food memory can change.
Mass-versus-volume units are retained for per-100 and per-serving claims, so
liquid labels scale by their stated millilitres without treating volume as mass.
Exact barcodes and owner-confirmed food-memory mappings remain authoritative identity
sources. Food-memory labels use Unicode-canonical exact matching, including
canonically equivalent accented and non-Latin labels, and every retrieved row is
bound back to that canonical label before it can short-circuit verification.
Confirmation and any eligible complete manual correction update the item and its
learned mapping atomically. Every fuzzy database identity match is sent for semantic verification;
the verifier can retain a plausible database vector or replace a rejected match
with one complete corrected vector, but its verdict does not provide owner
authority. First-time fuzzy matches and verifier corrections therefore remain
review-required even when the verdict is complete and confident. Owner
confirmation can establish an exact food-memory mapping for later uses and closes
the entry's review state once no other item remains review-required; it does not
erase partial or failed pipeline outcomes. Editing one nutrient confirms only
that field: untouched values in a first-time provider or model vector remain
review-required and are not learned as food memory until the populated vector is
fully owner-supplied or explicitly confirmed. Rejecting
a match replaces its complete supported nutrient vector rather than retaining
individual values from the rejected food, and calorie coherence checks both
directions between stated and nutrient-implied energy while retaining an
incomplete-data exemption for near-zero known energy-bearing nutrients.

Reanalysis without <code>force</code> keeps manually corrected items authoritative
and reconciles regenerated candidates against them so the same underlying item is
not appended twice. If multiple items cannot be reconciled unambiguously, the
attempt fails without changing the entry; forced reanalysis continues to replace
manual items.

CSV exports neutralize text cells beginning with spreadsheet formula triggers
before applying ordinary CSV quoting. Numeric values, including negative
numbers, remain numeric, while commas, quotes, newlines, and Unicode remain
RFC-compatible.

### Photos

Photo ingestion can use:

- the token-gated direct food-log endpoint (<code>POST /food-photo</code>),
- a public SSRF-guarded image URL in the MCP workflow,
- small inline base64 image bytes in the MCP workflow.

Every accepted photo is turned upright, bounded in size, and re-encoded as JPEG
without its EXIF, XMP, and IPTC metadata, so the stored copy, the archived copy,
and the copy sent to the vision model carry no camera, time, or GPS fields.

Logging is durable before model inference begins, for text and photos alike.
<code>food_log_food</code> never analyses inside the request: it stores the entry
and returns an acceptance receipt carrying <code>accepted</code>, the permanent
entry id, the caller's request id echoed back, and
<code>analysis.state=queued</code>. A small background queue then performs
identification and macro estimation. A non-terminal state is an acceptance, not
an error.

Text analysis was originally synchronous. It could not stay that way: a
multi-item description costs one identification model call plus a per-item
nutrition-database probe plus a macro-estimation model call for each unresolved
item, which routinely outran the MCP transport's request deadline. The caller
then received a transport error for a write that had in fact succeeded, and
retried it into a duplicate whose macros differed, because the pipeline is not
deterministic. The transport deadline is a backstop for tools that cannot be
made fast; it is not a substitute for a receipt.

The same photo SHA-256 deduplicates direct-upload transport retries by default.
MCP callers should always send an explicit request id and retry with the same
value; they may use a distinct request id when the same meal should be logged
more than once.

Temporary OpenRouter credit exhaustion, rate limiting, provider failures, and
transport timeouts retry the same entry with bounded backoff. Partial and failed
runs enter the shared redacted failure history. A terminal result emits a bounded
event containing only the entry id, status, date, and modality. The seeded
follow-up is disabled on fresh installs. Its channel-neutral example fetches
<code>food_get_entry</code> and returns a concise summary as the automation
result. An operator must review and explicitly customize any external delivery
before enabling it. Duplicate handling for the same entry/status remains
available, while a later recovery from failed to analyzed may run again.

The local image store retains photos until optional S3 archival. Orphan GC runs
hourly. Archival runs every six hours and self-disables when S3 is not configured.
The archive threshold is configurable. The archiver removes a local copy after
verifying the S3 object and confirming that no other entry references the same
local file.

When the store is accessible, a missing file or a path of the wrong type
quarantines that entry's photo from subsequent archive batches. The entry keeps
its original image metadata for recovery. Store outages, permission errors and
other I/O errors remain retryable. Read failures report the numeric food entry
ID and filesystem error code without exposing image locators or contents. See
[Troubleshooting and Recovery](Troubleshooting-and-Recovery#food-photo-archive-reports-a-local-read-failure).

### External providers

- USDA lookup requires <code>USDA_API_KEY</code>.
- Open Food Facts uses a descriptive user agent and optional locale.
- LLM-based identification uses the internal gateway and an allowlisted model route.
- Provider/network calls are never required for ordinary reads of already
  persisted entries.

## Cross-domain use

Insights derives numeric features and aggregate outcomes from these contexts.
Timeline includes compact confirmed summaries. Neither surface moves raw free text
or provider payloads into <code>insights.db</code>.

See [Insights and Pattern Discovery](Insights-and-Pattern-Discovery) and
[Cross-Domain Surfaces](Cross-Domain-Surfaces).
