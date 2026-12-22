# Health Ingestion Architecture

## Status

The provider-neutral Health foundation is implemented as an additive internal
layer. WHOOP and Withings are normalized-first providers: their cloud records
enter the foundation before the established activity, biometric, body, and
vital rows are updated as transactional compatibility projections. Apple Health
has a versioned, write-only intake plus a native iOS 17+ companion that writes
only this normalized foundation. The server retains version-2/version-3 raw sleep
samples and inline or chunk-manifest quantity series as evidence. Four explicit
public resolver tools expose the controlled catalog, current daily projections,
resolved days, and projected sessions.

Five further public reads expose the underlying evidence under bounded
pagination: individual normalized measurements, Apple quantity-series headers
and their points, sleep sessions composed from raw HealthKit sleep samples, and
the versioned intake and coverage status. Apple quantity series remain
evidence-only and are still never expanded into typed observations. Composed
sleep is reported through its own read and emits no sleep metric, so the
aggregate resolver answers are unchanged.

Established compatibility-shaped reads and downstream consumers remain
unchanged; no cross-domain consumer reads the provider-neutral foundation yet.
Broader consumer migration, production pairing/receipt-status UX, and a separate
one-time XML bootstrap remain follow-up changes.

## Why this layer exists

Provider APIs and aggregators describe the same person through different
transports, devices, methods, clocks, revisions, and proprietary scores. A row
received through Apple Health may have been produced by a Garmin device. A
direct Garmin import and its HealthKit mirror are therefore two pieces of
lineage, not automatically two measurements to sum or one record to merge.

The Health database needs to retain that evidence before any consumer chooses a
source. It also needs to accept corrections and deletions without making an
unvalidated revision visible.

## Foundation model

The internal pipeline has five layers:

1. **Source instances** identify one connector connection through an opaque
   reference. Provider adapters bind that identity to a stable pseudonymous
   account identifier rather than a mutable credential slot. The delivery
   transport belongs to each batch, so an initial cloud pull and later webhook
   can share the same source instance.
2. **Ingest batches** are versioned receipts. Acceptance persists bounded source
   evidence; projection is a separate state transition.
3. **Source objects** are immutable revisions identified within one source
   instance. They retain the provider revision, canonical content hash,
   operation, source-evidence hash, mapping version, original producer/device
   lineage, and an optional raw envelope.
4. **Typed facts** contain cataloged observations, sessions and segments, and
   namespaced provider assessments. Unknown metric keys are rejected rather
   than stored as arbitrary attributes.
5. **Daily projections and the resolver** expose versioned, provenance-bearing
   candidates with explicit completeness, bounded input metadata, and conflicts.
   They do not apply a global provider ranking.

The raw envelope remains owned by Health and is not returned by the resolver.
Operational errors use bounded, privacy-safe codes rather than payload content.

## Metric and score semantics

The code-owned metric catalog fixes each supported metric's value type, unit,
method, aggregation, range, and allowed time basis. Adding a metric is a code and
test change, not an unreviewed data-shape change.

Method identity is part of the meaning. Apple HRV SDNN and Whoop or Oura HRV
RMSSD remain distinct metrics and cannot substitute for one another. Proprietary
assessments are namespaced as provider concepts, including Whoop Recovery, Oura
Readiness, Garmin Body Battery, and Withings Sleep Score. There is no universal
<code>readiness</code> or <code>recovery</code> score.

Sessions, segment kinds, sleep stages, and workout types are controlled by the
same catalog boundary. Provider-specific detail that has no canonical meaning
stays in its namespaced source evidence until the catalog deliberately adopts
it.

## Revision and deletion contract

Explicit ingestion supplies a normalized, monotonically increasing integer
source revision for each external object. Code-owned provider adapters may ask
the core to allocate that revision from the source-evidence hash while holding
an immediate write transaction. Opaque provider revisions are retained
separately; the core never compares provider revision strings lexically. The
source-evidence hash excludes derived facts but may include explicit code-owned
dependency anchors, such as the WHOOP sleep identity and end time used for cycle
wake-day mapping. A higher code-owned mapping version may therefore correct
derived facts for the same unchanged source revision, while the same mapping
version producing different facts fails as nondeterministic.

- Replaying the same idempotency key and identical batch content returns the
  existing receipt.
- Reusing an idempotency key or object revision with different content fails.
- A lower object revision is stale and cannot replace current evidence.
- A higher revision becomes current only after the complete batch validates and
  projects successfully.
- A failed correction leaves the last valid projection visible.
- Deletion requires an explicit tombstone. Omission from any batch is not
  deletion; complete-snapshot reconciliation is not part of this foundation.
- Tombstones remove the affected fact from current projections while preserving
  the immutable revision history.

Batch acceptance therefore does not mean that a value is queryable. Consumers
see only projected evidence.

## Time, completeness, and conflicts

The model keeps six time semantics distinct:

- <code>instant</code> for a timestamped point measurement,
- <code>interval</code> for an explicitly bounded measurement interval,
- <code>calendar_day</code> for civil-day facts,
- <code>sleep_day</code> for the wake day assigned to a sleep,
- <code>session</code> for interval-bound activity or sleep,
- <code>physiological_cycle</code> for provider cycles that span civil days.

A value of zero is observed data; it is never synthesized for a missing value.
Daily projections report bounded completeness such as complete, partial,
unknown, or stale together with an input count, hash, transport set, and hashed
lineage groups. Completeness describes available evidence, not medical validity.

The resolver returns all eligible candidates unless a caller applies an exact
source policy. It selects a value only when that policy leaves exactly one
resolved candidate. Duplicate same-origin claims inside one projection cohort
produce a value-less lineage conflict; the inputs are not summed. Direct imports
and aggregator mirrors retain matching hashed lineage groups, but the foundation
neither fuzzily deduplicates them nor chooses a winner.

## Compatibility boundary

This foundation does not change the response shape or source-selection behavior
of existing Health tools, Timeline, Insights, Food activity adjustment, or the
curated Inspector. The existing WHOOP and Withings trigger topics and payloads
also remain compatible, but exact source replays no longer rewrite a legacy
timestamp or emit another event. In particular, the legacy
<code>recovery_score</code> column remains a compatibility field and is not a
canonical metric.

Keeping those readers unchanged avoids silently changing activity totals,
calorie targets, or persisted insight fingerprints before source-policy parity
is measurable.

The separate public normalized slice consists of
<code>health.get_metric_catalog</code>, <code>health.get_metric_series</code>,
<code>health.get_resolved_day</code>, and <code>health.get_sessions</code>.
Series and session ranges contain at most 366 inclusive dates. Results expose
opaque source, device, and evidence references rather than external or raw
device ids. Exact filters distinguish delivery <code>connector</code> from
original <code>producer</code>; there is no legacy <code>source</code> alias.
Query caps use one extra row to detect overflow and return
<code>result_too_large</code> rather than truncate a conflict into a false
selection. Accepted, projected, resolver-visible, and visible through an
established compatibility read remain distinct states.

### Bounded evidence reads

Five paginated reads expose retained evidence without ever returning an
unbounded response. They share one cursor contract: a bounded page size, an
opaque <code>next_cursor</code> that is <code>null</code> on the last page, and a
cursor bound to a fingerprint of every filter that defines the result set, so a
cursor replayed against changed filters is rejected rather than silently
reinterpreted. Cursors are opaque by convention, not authenticated; they encode
only values the caller already supplied or already received.

<code>health.get_observations</code> pages individual
<code>health_observations</code> rows for exactly one catalog metric. Ordering
and the keyset both use the measurement instant normalized to a numeric epoch
rather than the stored ISO 8601 text, because fractional-second precision varies
by producer and text collation is therefore not chronological. A page is
additionally bounded by a watermark captured on the first page, so rows projected
during a traversal are excluded from that traversal and cannot duplicate or
displace an unread page boundary. <code>revision_scope</code> is mutually
exclusive: <code>current</code> returns current heads, <code>superseded</code>
returns replaced revisions marked as such, and neither ever returns an
accepted-but-unprojected object. A superseded revision whose logical object has
since been tombstoned is excluded from both, so a deletion cannot be undone
through the history view. Delete objects carry no typed children by construction,
so a tombstone can never appear as a measurement. Absence of a row means absence
of evidence and never zero, while a stored zero remains a real measurement.

<code>health.list_quantity_series</code> and
<code>health.get_quantity_series_points</code> read retained Apple quantity
series. Only a series bound to a source object is individually addressable;
still-uploading or otherwise unbound series appear solely as counts so they stay
visible without being readable as finished measurements. A deletion supersedes
the object that bound the series, so tombstone state is read from the series row
and the logical object's current head rather than from the bound revision, and a
deleted series keeps its header with <code>points_available=false</code> instead
of disappearing. Every point page re-verifies the stored chunk digest against the
stored bytes and re-checks the series point-count and chunk-contiguity
invariants, failing closed with <code>series_integrity_failed</code> or
<code>series_incomplete</code> rather than serving partial data as whole. The
points cursor is bound to the series content hash, so a revised series
invalidates it. Chunk transport records, header hashes, raw envelopes, and
HealthKit identifiers are never returned.

<code>health.get_sleep_sessions</code> reads the derived sleep sessions described
below.

#### Quantity series remain evidence

Condensed Apple quantity series are deliberately **not** projected into typed
observations. A single 5,000-point series would create 5,000 unweighted
observations for one physiological interval; the catalog aggregates
<code>heart_rate.sample</code> by average, so one dense workout would dominate
the day. The projection input query is also unbounded, which makes expansion a
memory hazard rather than a matter of taste, and per-point observation keys would
be exactly the arbitrary attribute store the typed-fact layer exists to prevent.
Apple's own guidance prefers statistical queries over point enumeration for these
samples. The established rule that only <code>count = 1</code> becomes a mapped
observation is therefore unchanged. A future duration-weighted aggregate would be
a separate, explicitly versioned change that writes exactly one observation per
parent object and requires the projector-version rebuild described below.

### Import and coverage status

<code>health.get_intake_status</code> reports a versioned status document derived
from the ingest tables at read time. No counter is denormalized, so no counter
can drift from the data it describes. Above a configurable scan budget the
object-level aggregates are omitted with <code>counts_state=too_large</code>
rather than approximated.

The document keeps three kinds of statement apart. <code>server_observed</code>
blocks are exact and carry <code>claim_basis=server_authoritative</code>: batch
counts by accepted/projected/failed with a bounded, privacy-safe failure-code
histogram, objects still awaiting projection, current/superseded/tombstoned
revision counts, unmapped evidence, quantity-series counts by staging state,
earliest and latest observed date per supported type and metric, and how many
observations, sessions, segments, assessments, and daily projections are actually
readable. <code>device_scan</code> is an unverified client claim, is labelled
<code>unverified</code>, and never contributes to a server count.
<code>completeness_claims</code> are the only places completeness is asserted.

<code>projection.state</code> is the single stage that may say
<code>complete</code>, and its definition is closed: for that source instance no
batch is <code>accepted</code>, no batch is <code>failed</code>, and no source
object is still <code>accepted</code>. It states that the server finished
processing what it received, never that a history is complete. Because a
projection job cancels on any non-storage error, a failed batch is terminal and
is reported with <code>terminal_failures</code> so it needs an explicit operator
action rather than a retry.

<code>device_scan.state</code> has no <code>complete</code> value at all, and
<code>history_coverage</code> is permanently <code>not_provable</code>. Apple's
reference documentation states that an app cannot determine whether a user
granted read permission and that a denial is indistinguishable from an absence of
data; deletion records are explicitly temporary; and the API that reports a
limited authorized history window covers only limited-access types and is
unavailable on the companion's deployment target. A successful HealthKit
authorization request therefore proves nothing about which types were released.
Every reported date range is an <code>observed_range_only</code> claim.

A resource kind that is retained but produces no typed fact carries an explicit
<code>projection_note</code>, so a deliberate gap is visible rather than silently
absent.

The companion may post per-lane scan progress to a separate write-only
<code>POST /health/apple/scan-status</code> route under the same bearer and
installation header, bounded to a small body and a closed field set. Reports are
idempotent, are ordered by the client's own reported timestamp so an out-of-order
delivery cannot rewrite newer state, and are stored per installation transport
and lane. Because the intake bearer is shared across installations with no
pairing or individual revocation, a report is attributable to an installation
pseudonym rather than authenticated to one; that is exactly why it stays in its
own labelled block and can never raise a completeness claim. A failure on this
channel never influences an anchor, an outbox entry, or a batch.

Because that channel is untrusted and shared, it is bounded on both sides. Only
the most recently reporting installations are retained, the route has its own
request budget so a flood there cannot starve real ingest, and the status read
drops surplus reports with <code>truncated=true</code> instead of failing. An
unverified side channel must never be able to take down the operator's only view
of the pipeline.

### Derived Apple sleep sessions

A versioned projector composes retained
<code>apple_health.sleep_sample</code> evidence into derived sessions and
segments. These live in their own tables rather than in
<code>health_sessions</code>, because a composed session is built from many
independent source objects while that table requires exactly one owning object,
and because writing there would change existing WHOOP and Withings answers. The
projector carries its own version, independent of the daily projector version, so
composing sleep never forces the full rebuild of current daily projections that a
daily projector-version bump would require.

Samples are grouped strictly by source instance, producer, and device.
Independent sources are never merged, so two devices that recorded the same night
remain two sessions. Within a group an in-bed sample anchors a session and every
stage it contains joins it; stages without an anchor cluster only while
consecutive gaps stay inside the versioned merge gap, which the read reports.
Sessions from different lineages that overlap in time are marked
<code>lineage_conflict</code> with a group count, so no consumer can treat them
as additive.

The wake day is the local date of the session end in the capture timezone.
Durations are elapsed instants, so a daylight-saving change cannot inflate or
shrink them while the calendar assignment still uses local time. When no
contributing sample carried a canonical timezone, projector version 2 falls back
to the hourly location timeline and then to the declared home place, recording
which basis applied in <code>dating_state</code>; see “Derived sleep dates”
below. A session is readable either way — the range read filters on
<code>window_date</code>, which always exists — so what the fallback buys is the
correct local wake day rather than visibility.

Apple documents that detailed stage samples overlap the in-bed sample but not
each other, and that Apple Watch emits an awake sample only between two sleep
samples, so a stage partition need not reach the beginning or the end of an
in-bed interval. Partial coverage is therefore an expected outcome reported as
<code>anchored_partial</code>, not an error. Overlapping anchors, overlapping
stages, and unknown categories set the corresponding conflict state and suppress
the derived durations, which are then absent rather than zero or invented. No
efficiency is derived. Segments keep their real intervals and are never trimmed
to fit.

Reprojection runs inside the same ingest transaction that activates a batch, over
a padded time window around every touched logical object including its earlier
revisions, so a correction or an explicit tombstone reshapes or removes the
affected session instead of leaving it standing. A rebuild is a full recompute
from current evidence, so repeated projection is idempotent and the recorded
input hash proves it. Batches without a sleep sample take a zero-cost branch, so
provider syncs are unaffected. The recompute window grows until both edges are
free of samples within one merge gap, so a chain longer than the fixed pad is
still recomposed whole rather than truncated at the edge; if one group exceeds
the projector's sample ceiling the projection fails closed with a bounded code
instead of rebuilding sessions from a partial set.

The projector writes no <code>health_observations</code> and no
<code>health_daily_projections</code> row. Sleep metrics stay unemitted, so
composed Apple sleep cannot double count against WHOOP or Withings sleep and
<code>health.get_metric_series</code> and <code>health.get_resolved_day</code>
are unchanged.

### Apple Health companion intake

<code>POST /health/apple/batches</code> accepts non-empty version-1, version-2,
and version-3 JSON batches. The repository includes an iOS 17+ HealthKit
companion that emits version 3 while retaining exact transport compatibility for
version-1/version-2 batches already persisted in its protected outbox. Condensed
version-3 quantity series are staged first through the static
<code>PUT /health/apple/series/chunks</code> route. Both routes are write-only and
require an
independent bearer in <code>APPLE_HEALTH_INGEST_TOKEN</code> and a stable
installation UUID in <code>X-Apple-Health-Installation-ID</code>. The UUID is
supplied outside the payload and becomes an installation-scoped pseudonymous
<code>transport_ref</code> on every batch or chunk. All installations write through one
server-owned logical Apple connection. This keeps HealthKit object identity
continuous across a reinstall or second companion while retaining which
installation transported each batch. A batch contains at most 500 records;
the native client rejects an individual encoded record above 800 KB and targets
a 7 MB parent-batch body below the HTTP edge's 8 MB request ceiling. The edge
decodes a batch with a raised JSON memory limit, so a dense batch of that size is
not answered with 413. A series
chunk request has a separate 1 MB edge ceiling and contains at most 2,000 points
and 512,000 normalized point bytes. The normalized core
independently rejects a record envelope above 1 MB. Unknown fields, unsupported
schema versions, invalid identifiers, and invalid time or unit semantics fail
the complete batch. The same resource kind and HealthKit UUID may occur only
once in a batch. If an anchored result contains both an added and deleted
representation of one UUID, the companion must reconcile that lane to the
deletion before submitting it; the server never guesses ordering inside
HealthKit's separate added/deleted result arrays. The chunk URL is deliberately
static: the HealthKit UUID and chunk index occur only in the authenticated JSON
body and are excluded from path and parameter logs.

The current authentication flow is intentionally limited to a controlled manual
canary. Every installation uses the same static ingest bearer; there is no
pairing, installation-specific credential, or individual revocation yet. The
app stores the HTTPS endpoint and bearer in Keychain and stores only the
pseudonymous installation id, durable activation flag, per-lane anchors,
mutable-composite revision and terminal-object state, destination binding, and
pending batches in its protected local state file. The file is written
atomically and excluded from device backup.

Condensed quantity points live in a separate checksummed, file-backed spool with
the same protection and backup exclusion. HealthKit's finite series sequence is
streamed into bounded chunk files instead of first becoming one unbounded
in-memory array. The complete spool manifest is promoted only after its point
total equals the HealthKit parent <code>count</code>; changed replay, missing
bytes, and digest mismatch fail closed. There is no semantic limit inferred from
HealthKit. The implementation instead fails closed at explicit local resource
bounds: 240 MB or 19,000 chunks per series, 480 MB total, and 100 stored or active
series. Reaching capacity neither advances the HealthKit anchor nor creates an
outbox entry, so clearing accepted/orphaned spool evidence permits an exact later
reread.

The first saved configuration binds that protected state to an opaque fingerprint
of the canonical final intake endpoint. Capture and upload fail closed when the
Keychain credential does not match the binding. Replacing a bearer rotates only
the token for the already bound endpoint and preserves the installation id,
anchors, mutable-composite revisions and terminal state, and outbox. A
destination change requires reset; reset is allowed only while every lane outbox
and every accepted-series cleanup intent are empty. It removes all remaining
local staging/completed series evidence before clearing the local state and
credential and creating a new installation id. Cleanup failure preserves the old
binding and state, so reset cannot discard pending, quarantined, or not-yet-cleaned
evidence.

A fresh or legacy state is fail-closed with synchronization disabled. Before a
credential is stored, a local authorization check may request HealthKit read
permission; it does not enable background delivery, run an anchored data query,
advance an anchor, create an outbox batch, or contact the server. Saving the
endpoint and bearer likewise does not activate capture/upload or automatic
launch/foreground synchronization. Only the explicitly labeled activation
action requests read authorization, enables background delivery, persists
synchronization as enabled, and begins the first anchored import. Pausing
persists the disabled state while retaining the credential, anchors,
mutable-composite revisions and terminal objects, and pending outbox; explicit
activation resumes them without reset.

A technically permanent batch remains quarantined at its original FIFO position
and blocks later batches in that lane. After the cause is corrected, the
explicit technical requeue action clears only its permanent retry state while
preserving the exact batch id, payload, and order. It does not release a
composite conflict; that has the separate user-confirmed successor flow described
below.

For each completed local series, a durable upload cursor advances only after the
static chunk route returns a matching accepted or duplicate receipt. A relaunch
therefore resumes with the first unacknowledged chunk. The server requires a new
installation transport to prove the complete already-stored prefix through
identical retries before it may append. HTTP 409
<code>series_prefix_missing</code> from the chunk route or
<code>series_incomplete</code> from the parent route tells the client to reset its
cursor and replay from chunk zero; it never guesses which prefix survived. Other
series conflicts remain fail-closed quarantines.

Incomplete server staging is separately bounded by bytes, chunks, and concurrent
series. The hard ceilings are 20,000 chunks or 256 MB per series and 100 open
series or 512 MB for the logical Apple source; application configuration can only
lower them. Admission of a first chunk reserves the complete effective
per-series byte ceiling. With the defaults, the source-byte ceiling therefore
admits at most two simultaneously incomplete series even though the separate
count ceiling is 100. A valid final chunk is synchronously hashed and marked
validated before its successful PUT receipt, releasing that reservation; only
the later parent POST binds the Health source object and batch receipt. This lets
a large parent page progress series by series instead of retaining one staging
reservation per completely uploaded series. A per-series breach is HTTP 413 <code>series_too_large</code>.
Aggregate source pressure is retryable HTTP 429
<code>series_source_capacity</code> with <code>Retry-After: 60</code>. A daily
bounded worker removes only unbound staging or validated series with no progress
for seven days; each new chunk also runs bounded committed cleanup before the
capacity check and retries admission once if cleanup freed room.
Accepted/completed and tombstoned series are never selected. If a prefix expired, the explicit 409 replay handshake reconstructs it
from the protected client spool.

The HTTP request transactionally accepts the complete source batch, returns a
bounded receipt, and queues projection with only the opaque receipt id. Accepted
does not mean projected: normalized facts become resolver-visible only after the
worker successfully projects the receipt. Retrying an identical batch id and
content is idempotent and repairs a lost queue handoff; changing content under
the same already accepted batch id fails closed. Successful 202/200 responses
and retryable 503 responses include bounded
<code>object_revisions</code> acknowledgements keyed only by input
<code>ordinal</code>. Each acknowledgement contains the server
<code>revision</code> and <code>disposition=head</code> or
<code>historical</code>; it contains no HealthKit UUID, source identifier, or
Health value. No Apple batch writes the established activity, biometric, body,
or vital compatibility tables, emits their trigger topics, or changes current
compatibility-shaped MCP, Timeline, Insights, Food, or Inspector results. After
the asynchronous worker projects a batch, the explicit provider-neutral reads
may expose its mapped daily projection or projected session.

The companion treats an accepted receipt with a usable queue acknowledgement as
delivery acknowledgement. It does not poll the receipt for later projection
completion, so accepted, queued, projected, resolver-visible, and visible in an
established public read remain distinct states.

For a version-3 series, acceptance or a tombstoned disposition adds a durable
UUID-scoped local cleanup intent before the parent leaves the outbox. Completed
and duplicate staging directories are then removed idempotently; a failure keeps
the intent and a privacy-safe status code for relaunch retry. An explicit
quantity deletion also removes otherwise orphaned spool evidence once no parent
for that UUID remains pending. Server-side evidence remains governed by Health
persistence; this cleanup concerns only the companion's transport spool.

If Oban cannot accept the projection job, the endpoint returns a retryable
<code>503</code> together with the durable accepted receipt and
<code>queue_state=deferred</code>. The companion must resend the exact same batch
id and content and must not advance its HealthKit anchor until the response says
<code>queued</code>, <code>already_queued</code>, or <code>not_needed</code>.

The record shapes are closed rather than extensible maps:

| <code>kind</code> | Versions | Required fields | Optional nullable fields |
| --- | --- | --- | --- |
| <code>quantity</code> | 1, 2, 3 | <code>uuid</code>, <code>type</code>, <code>value</code>, <code>unit</code>, <code>count</code>, <code>start_at</code>, <code>end_at</code>, <code>source</code>; version 2 also requires a complete inline <code>series</code> when <code>count&gt;1</code>; version 3 instead requires <code>series_ref.protocol=chunked-v1</code> after the matching chunks were staged | <code>device</code>, <code>metadata</code>; the version-specific series field may be absent or null when <code>count=1</code> |
| <code>workout</code> | 1, 2, 3 | <code>uuid</code>, <code>base_revision</code>, <code>activity_type</code>, <code>start_at</code>, <code>end_at</code>, <code>source</code>, <code>statistics_source</code>, <code>activities</code> | <code>device</code>, <code>metadata</code>, <code>total_energy</code>, <code>total_distance</code> |
| <code>sleep_session</code> | 1, 2, 3 | <code>uuid</code>, <code>base_revision</code>, <code>anchor_value</code>, <code>start_at</code>, <code>end_at</code>, <code>timezone</code>, <code>source</code>, <code>segments</code> | <code>device</code>, <code>metadata</code> |
| <code>sleep_sample</code> | 2, 3 | <code>uuid</code>, <code>value</code>, <code>start_at</code>, <code>end_at</code>, <code>source</code> | <code>device</code>, <code>metadata</code> |
| <code>deleted</code> | 1, 2, 3 | <code>uuid</code>, <code>object_kind</code> | none; <code>sleep_sample</code> is a valid object kind only in versions 2 and 3 |

Every non-deletion source requires <code>bundle_id</code> and may include
<code>version</code>, <code>product_type</code>, and <code>os_version</code>.
Device objects may contain HealthKit's structured manufacturer, model, and
version fields plus local or UDI identifiers. A populated device object records
<code>device_present</code>. A UDI may additionally become a one-way identity
hash; a store-local identifier is discarded and never defines stable device
identity. Neither identifier is retained raw. Metadata is limited to
<code>sync_identifier</code>,
<code>sync_version</code>, <code>external_uuid</code>,
<code>was_user_entered</code>, and <code>time_zone</code>; versions 2 and 3 additionally
allows <code>raw_time_zone</code>. Timestamps are ISO 8601 instants with an
explicit UTC designator or numeric offset; equivalent
<code>Z</code> and offset representations normalize to the same instant. Workout
totals are <code>{"value": number, "unit": string}</code>; sleep segments require
their own UUID, stage value, start, end, source, and device fields.

Versions 2 and 3 preserve the original non-empty HealthKit metadata timezone, bounded
to 80 UTF-8 bytes, as <code>raw_time_zone</code> evidence. Canonical
<code>time_zone</code> is <code>Etc/UTC</code> or a known slash-form IANA
identifier and is absent when the raw value is unknown or non-IANA. Only that
canonical field controls whether time-aware observations or sessions can be
projected; <code>raw_time_zone</code> alone never makes a sample projectable.
Version 1 does not accept <code>raw_time_zone</code>. The primary
<code>timezone</code> required by a composed <code>sleep_session</code> remains
strict.

Quantity <code>count</code> is a positive integer. Versions 1 and 2 bound it at
2,147,483,647; version 3 admits the SQLite signed-64-bit range so its transport
does not preserve the old inline-series cap. Metadata <code>sync_version</code>
remains a non-negative integer bounded at 2,147,483,647. Oversized JSON integers
fail validation.

All three wire versions accept exact HealthKit object UUIDs and separate the Apple
Health transport from the original source bundle and device. Apple bundle
ids map to the <code>apple</code> producer namespace; other bundle ids become a
stable opaque HealthKit producer rather than an inferred Garmin, Oura, or other
provider identity. Raw local device identifiers are discarded; UDI values may
contribute only the one-way identity hash described above. Optional HealthKit
sync identifier/version metadata must arrive as a pair and supplies exact
lineage. The arbitrary source-controlled sync identifier is retained only as a
domain-separated one-way hash; its numeric version remains available as provider
revision. HealthKit
<code>ExternalUUID</code> is treated as a bounded string, not assumed to have UUID
syntax, and is retained only as a one-way hash used for exact lineage. Equal
lineage claims surface a conflict instead of being silently averaged. None of
these fields enables fuzzy cross-provider deduplication.

Controlled quantity mappings are currently limited to heart rate
(<code>count/min</code> to <code>heart_rate.sample</code>), body mass
(<code>kg</code> to <code>body.weight</code>), and HealthKit HRV SDNN
(<code>ms</code> to <code>hrv.sdnn</code>). SDNN is never projected as RMSSD.
Every quantity declares a positive <code>count</code>. Version 1 retains a
condensed <code>count&gt;1</code> parent without its component series. Version 2
requires the complete ordered series inline and retains its compatibility-only
5,000-point/body limits. Version 3 replaces that inline array with
<code>series_ref.protocol=chunked-v1</code>. A valid final PUT reconstructs a
compact manifest from the separately staged chunks and marks it validated; the
parent POST then binds that manifest to the source object and receipt. The server
requires exact point count, contiguous chunk indices and offsets, globally
ordered finite intervals contained in the parent, non-negative values for mapped
quantities, identical chunk retries, and an exact whole-series hash. The final
hash is read in bounded pages outside the short compare-and-finalize write
transaction. The exact series remains one evidence object and is not expanded
into unweighted observations. Only <code>count=1</code> can become a mapped
observation; absence or null of the version-specific series field for that case
is equivalent under all three versions.

A previously accepted version-1 object may be enriched with the bounded
<code>raw_time_zone</code> evidence and, for a condensed quantity, either its
complete version-2 inline series or version-3 series manifest. Those enrichments
are versioned independently and excluded from source
identity, so the source hash and immutable source revision remain unchanged;
they are versioned in the evidence envelope and batch identity instead. An exact
enrichment is idempotent, while a different series for the same UUID fails as
nondeterministic evidence. Unknown quantity types likewise remain evidence and
increment the receipt's unmapped count without creating an arbitrary metric.
When canonical capture timezone is absent, the normalized object keeps a stable
UTC evidence date but creates no mapped observation or daily claim. Product type
alone does not establish device provenance: automated heart-rate or body-mass
facts require a populated device object, while an explicitly user-entered sample
is marked manual.

Quantity objects are immutable at their HealthKit UUID and have one internal
revision. Replaying the exact object is idempotent; presenting different content
for the same UUID fails closed instead of silently correcting the sample. The
versioned evidence enrichment described above is the only permitted addition at
that source revision.

Workouts are mutable composites and carry no client-selected next revision. For
each record, the required <code>base_revision</code> from zero through
2,147,483,646 is the last server revision that the companion observed, not the
revision it wants to create. It is zero on first delivery. A previously unseen
content hash advances
only when that predecessor equals the current server head; the server then
allocates and returns the actual next revision. An already current hash resolves
to that head. A historical non-head hash with a stale or otherwise unconfirmed
predecessor fails with HTTP 409 <code>stale_base_revision</code>; it is not a
historical no-op. The same historical content paired with
<code>base_revision</code> equal to the current head is an explicit, causally
ordered reversion: the server allocates a new head revision for it. Consequently
A→B→A creates revision 3 only when the final A names B as its predecessor; a
stale retry of A cannot replace B. The wire contract allows
<code>statistics_source=not_collected</code> when totals were not collected,
<code>all_statistics</code> for <code>HKWorkout.allStatistics</code>, or
<code>statistics_for_quantity_type</code> when
<code>HKWorkout.statistics(for:)</code> was evaluated separately for each
relevant <code>HKQuantityType</code>. The old
<code>statistics_for_type</code> spelling is invalid because it could be confused
with the workout activity type. The companion also supplies a non-empty
partition of uniquely identified activities. Activities must stay inside the
parent interval and cannot overlap; gaps are allowed, and at most 3,000
activities are accepted. A partition whose activity labels all equal the parent
label may use the controlled activity map, while
heterogeneous, future, or ambiguous labels map to canonical
<code>other</code> and never invent intensity or modality. Exact finite
active-energy (<code>kcal</code>) and distance (<code>m</code>) totals can become
session observations only when capture timezone is known; otherwise the workout
remains evidence.

The current native canary deliberately does not request Active Energy or
Distance read permission, therefore leaves both optional workout totals absent,
and declares
<code>statistics_source=not_collected</code>. An associated quantity sample can
arrive after the workout without changing the workout anchor, so enabling those
permissions without separate reconciliation could make the composite silently
stale. Additional anchored quantity lanes plus an explicit reconciliation rule
are follow-up work before those totals are enabled in the app.

The native version-3 companion exports every HealthKit sleep-analysis category
as an independent immutable <code>sleep_sample</code>. Its exact category label,
interval, source, device, and bounded metadata remain normalized evidence; a
known label may receive a controlled evidence label, but no sleep session,
segment, duration, efficiency, wake day, or compatibility row is inferred from
these independent records. An explicit deleted object tombstones the raw sample.
This avoids inventing a parent or source/device reconciliation policy from
synthetic assumptions. Raw sleep therefore does not yet change any public MCP
answer.

The still-supported version-1/version-2/version-3 <code>sleep_session</code> shape is a
mutable companion-composed object anchored to the
exact in-bed HealthKit UUID,
<code>anchor_value=HKCategoryValueSleepAnalysisInBed</code>. It uses the same
required <code>base_revision</code> predecessor handshake as a workout: zero on
first delivery, then the last acknowledged server head. The field never asks
the server to create a particular revision. The session requires an IANA
timezone. Detailed stages must be syntactically valid, contained in the session,
and non-overlapping. Known stage values map to controlled labels. A syntactically
valid future stage is retained with canonical label <code>unmapped</code> and
increments <code>unmapped_count</code>; it is never guessed to be asleep. The
in-bed value remains invalid as a pseudo-segment because it is represented only
by the parent. Every segment's full source metadata and normalized device
identity must match the in-bed anchor exactly; mixed-source sessions fail closed
instead of misattributing segment lineage. Durations use elapsed instants across
daylight-saving changes, and the local date is the wake-day. In-bed duration is
retained for a valid parent, but sleep duration and efficiency are derived only
when controlled known stages cover the complete parent interval without gaps.
A gap or an unmapped stage therefore keeps both derived values missing rather
than becoming zero or an invented efficiency; in-bed duration remains available
and completeness stays partial.

Individual sleep-stage tombstones are not accepted. When a stage disappears, the
companion sends the recomposed complete parent sleep session; the changed content
hash receives the next server-owned revision. A deleted parent is an explicit
parent tombstone without a client revision. The server remembers every
historically seen content hash for a mutable composite. Historical content with
an unconfirmed predecessor returns <code>stale_base_revision</code>; only an
explicit <code>base_revision</code> matching the current head can create a new
head reversion. A tombstone is terminal for that logical object, so every later
upsert for the same object fails closed, whether its content is old or novel. The
same explicit-tombstone rule applies to other objects:
omission from a batch never deletes evidence. Retrying the exact batch id and
identical content remains idempotent, including a tombstone batch.

The current native companion deliberately emits raw <code>sleep_sample</code>
records rather than composing <code>sleep_session</code>. A legacy pending
<code>sleep_session</code> remains decodable, but the current HealthKit reread
path refreshes workouts only; a stale legacy sleep composite is quarantined
instead of being guessed or retried in a loop.

A novel composite with the wrong predecessor returns HTTP 409
<code>stale_base_revision</code>. Its bounded <code>revision_hints</code> identify
only the input <code>ordinal</code>, <code>expected_base_revision</code>, and
<code>disposition=reread_and_retry</code>. The companion first rereads the
relevant HealthKit object and its associated inputs using the expected base. If
the local composite has changed, that fresh content may replace the
still-unaccepted record and retry under the same batch id. If it is unchanged,
making it the new server head is an intentional local-successor decision: the
batch becomes a dedicated composite conflict and generic technical requeue must
ignore it. The separate user action rereads HealthKit again, requires content to
remain identical, applies the expected base, and records a fresh confirmation
before retry is allowed. A further 409 invalidates that attempt and requires a
new reread and confirmation; an earlier confirmation is never reusable across a
new server race. No path advances the HealthKit query anchor first. Because the
rejected batch was never accepted, this recovery does not violate accepted-batch
idempotency. A terminal object instead returns HTTP 409
<code>source_object_tombstoned</code> with an
ordinal-only <code>disposition=tombstoned</code> hint and cannot be recovered by
changing the predecessor. An exact retry of an old accepted batch id remains a
duplicate even after deletion, but a new batch that attempts the same old or new
upsert is blocked by the tombstone.

#### HealthKit evidence and conservative assumptions

The wire contract follows Apple's current primary documentation while keeping
server policy stricter where HealthKit does not provide the needed guarantee:

- Apple's HealthKit reference pages for <code>HKObject</code> and
  <code>HKSample</code> document them as immutable. Quantity UUIDs therefore
  remain immutable server objects.
- Apple's <code>HKWorkout</code> reference describes workouts as mostly immutable,
  while the “Adding samples to a workout” guide allows associated samples to be
  added later and distinguishes those samples from the workout's own fixed
  properties. The server contract therefore permits a revisioned exported
  composite, but the current canary includes only the workout and its activity
  partitions. Associated quantities and statistics remain disabled until
  separate anchored reconciliation exists; this is not a claim that the
  underlying <code>HKWorkout</code> itself mutates.
- Apple's <code>HKDeletedObject</code> and <code>HKDeletedObject.uuid</code>
  references say deletion records are temporary and provide the UUID so an
  external copy can remove the deleted object. The companion must therefore
  consume deletions through durable anchored queries instead of expecting a
  later full reread to reproduce them.
- Apple's <code>HKAnchoredObjectQuery</code> reference defines an anchor as the
  opaque result of a previous anchored query, whose type, predicate, or
  descriptors select the matching stream. The companion must conservatively
  persist anchors separately for each HealthKit store and exact query lane; it
  must never interchange them between sample types, predicates, or descriptor
  sets.
- Apple's HealthKit authorization guide says read denial is intentionally
  indistinguishable from no matching data and that a person may grant only a
  recent time window. The companion must therefore treat absent or older data
  as unknown, never zero or complete, and respect the earliest authorized date
  returned for each sample type when HealthKit provides one.
- Apple's privacy guide and <code>errorDatabaseInaccessible</code> reference say
  reads can fail while the device is locked. Such a query failure is not an
  empty successful delta: the companion must retain the prior anchor and retry
  after HealthKit becomes readable.
- Requiring the sleep in-bed parent and every stage to have identical normalized
  source and device lineage is a conservative server-side integrity rule, not a
  behavior Apple guarantees. It may reject legitimate mixed-source HealthKit
  sleep and must be revisited only with explicit policy and real on-device
  fixtures rather than relaxed from synthetic assumptions.

The companion implements five separately persisted query lanes: heart rate,
body mass, HRV SDNN, workouts, and raw sleep samples. Each lane separates its
opaque <code>captured</code> anchor from its <code>acknowledged</code> anchor. A
captured anchor moves atomically with all outbox parts for that HealthKit page;
the acknowledged anchor moves only after the ordered outbox has received usable
server acknowledgements. HealthKit observer queries register during application
launch, but background delivery is requested only by explicit activation.
Observer callbacks read and upload only when both durable activation and a
credential are present; otherwise they call Apple's completion handler without
capturing. A successful allowed callback drains every page currently available
for that lane into durable local state before completion, then performs network
synchronization separately so transport latency cannot hold the callback open.
Locked-device and query failures preserve the last unstaged anchor.

The outbox, anchors, mutable-composite server revisions and terminal-object set,
destination binding, accepted-series cleanup intents, and series-upload cursor
share actor-serialized durable state protected until first device unlock and
excluded from backup. Concurrent lanes and an observer capture during
an in-flight upload merge through atomic state mutations rather than replacing a
stale whole-state snapshot. Retries use bounded persisted backoff and occur on a
subsequent launch, foreground activation, manual synchronization, protected-data
notification, or HealthKit observer event only while activation and credentials
are both present. A pause retains pending work and cancels the multi-request
continuation before it starts another chunk or parent request. An HTTP request
already in flight may still return and have its exact receipt committed; no
further request starts while paused. The manual-canary build does not yet own a separate scheduled
background task solely for network retry.

The server does not own or reconstruct the companion's HealthKit query anchor.
If that anchor is lost, a replacement query cannot infer deletions or complete
coverage from absence. The companion may upload the evidence it can retrieve and
only explicit deletion objects it actually received; the server makes no
completeness claim. The first query after explicit activation has no time
predicate and can therefore read the complete accessible history for its lane.
Keep <code>APPLE_HEALTH_INGEST_TOKEN</code> unset until the signed client and
exact release build pass a real on-device HealthKit fixture plus controlled
non-production canary. That gate must cover the durable anchor discipline,
background observer delivery, multi-chunk quantity series and cursor replay,
local spool capacity without anchor/outbox advancement, raw sleep, real
deletions and local cleanup, workout predecessor recovery, queue failure,
relaunch, and locked-device recovery. The shared bearer, absence of installation pairing/revocation, and
absence of receipt polling keep the present app manual-canary only.

Apple's manual XML export is not accepted by this live contract. It does not
provide the same stable object identity and deletion stream needed for safe
incremental correction. A future XML bootstrap therefore needs a separately
versioned identity/reconciliation policy and must not silently share the live
device-push idempotency lane.

#### Declared mirror origins and provider authority

A provider that syncs directly and whose app also writes into HealthKit delivers
the same measurement twice: once under its own connector, once under an opaque
<code>healthkit.&lt;digest&gt;</code> producer. The normalizer deliberately refuses to
*infer* that a foreign bundle id means Withings or WHOOP, because an inferred
provider identity is a global ranking in disguise. The two copies therefore
appear as separate daily projections, and the resolver reports a conflict rather
than summing or silently choosing.

A **declared** mapping is a different thing from an inferred one. An origin map
names exact bundle ids that were verified to produce a recorded digest, so the
server can recognise a mirror *as* a mirror. Because the digest is a
deterministic function of the full bundle id, attribution needs no migration, no
stored column, and no reprojection; it is a lookup on the producer string the
projection already carries. Entries may also be declared through application
configuration, which is an owner statement rather than an inference. An
undeclared bundle id stays opaque and keeps the ordinary
<code>multiple_candidates</code> conflict.

Discovery does not require guesswork, because the raw bundle id is retained in
the source envelope. <code>health.get_intake_status</code> therefore lists every
HealthKit producer that actually wrote evidence, together with that bundle id and
whether it is already declared. Showing it to the owner is a different act from
inferring during ingest: the ingest path still refuses to conclude that a foreign
bundle id means a particular provider, and nothing is attributed until the owner
declares it. A bundle id is a public application identifier, not a credential, a
device identifier, or a measurement.

Once a pair is declared, the conflict is reported as
<code>mirrored_origin</code>. An owner may additionally enable a precedence
policy, per request or as a configured default, under which the direct record
wins that specific pair. The suppressed mirror is returned under
<code>suppressed_candidates</code> with the connector it mirrors, never dropped
silently. The policy applies only to declared pairs that are both present in the
same cohort; it is not a ranking between unrelated providers, and it never
suppresses Apple's own producer, because an Apple Watch measurement has no direct
counterpart to defer to. The code default is off, so enabling it is a visible
decision rather than a silent change to answers that already exist.

Two bundle ids ship declared, each verified by recomputing its digest from the
exact bundle id rather than by recognising a vendor name:
<code>com.withings.wiScaleNG</code> and <code>com.whoop.iphone</code>. Both are
public application identifiers and the digest is a deterministic function of the
bundle id, so the pair is the same for every installation and carries no
account, device, or measurement identity. A regression test pins both digests,
so a change to the hashing scheme fails loudly instead of quietly de-attributing
a mirror back to an opaque third producer.

A declaration alone changes no answer. It only lets the conflict be named
<code>mirrored_origin</code>, and it does nothing at all for a provider whose
direct connector and HealthKit mirror contribute disjoint metrics — declaring
such a pair is worth doing anyway, so that the pair is already named if that ever
stops being true.

Enabling the precedence policy is the part that changes answers, and it is worth
understanding why it can matter so much. Where a provider mirrors *every*
measurement of a metric, the undeclared or unresolved state is not a partial
degradation: each day carries two candidates, the resolver refuses to choose, and
the metric reads as an unbroken run of conflicts with no values at all. The
mirrored copy is additionally the weaker record — float32-truncated, no
<code>device_ref</code>, <code>completeness=unknown</code> against the direct
record's <code>complete</code>. That combination is what justifies deferring to
the direct origin, and it is checkable per installation rather than assumed.

What the policy deliberately does not do is equally observable: a disagreement
between two of one provider's own devices is not a mirror, so it stays a
<code>multiple_candidates</code> conflict and the resolver still declines to pick
a winner.

#### Backfilling already-stored sleep evidence

The sleep projector runs inside ingest, so it only ever sees samples a batch is
delivering or correcting. Evidence accepted before the projector existed would
otherwise stay uncomposed while sitting in the store, and the derived read would
look broken. A scheduled backfill therefore composes stored raw sleep in bounded
steps, each its own short write transaction, so a large history is worked through
without holding a long lock or blocking ingest.

Progress is a monotonic cursor over the sample start instant. A run is resumable,
a crash replays at most one bounded step, and the cursor never moves past work
that did not complete. Because a window rebuild is a full recompute from current
evidence, an overlapping replay is idempotent rather than additive. The backfill
state is reported by <code>health.get_intake_status</code>, so an operator can
tell "not composed yet" apart from "nothing to compose".

#### What a complete Apple Health history means here

"Complete" is always scoped to the supported data paths and to a pipeline stage
that the server can prove. It never means every HealthKit datum.

The companion reads five anchored query lanes: heart rate, body mass, HRV SDNN,
workouts, and raw sleep-analysis samples. For those lanes the first query after
activation carries no time predicate, so it can read the whole accessible
history, and that history is readable through the bounded reads above:
individual measurements for the three mapped quantity metrics, quantity-series
points for condensed samples, workout sessions, and derived sleep sessions.

The following remain deliberately unsupported, and their absence is never
evidence that the data does not exist:

- Every HealthKit quantity type outside heart rate, body mass, and HRV SDNN,
  including steps, distance, active and basal energy, respiratory rate, blood
  oxygen, blood pressure, blood glucose, body temperature, and VO2 max. Such a
  sample is retained as evidence and raises the unmapped count instead of
  becoming an arbitrary metric.
- Workout active-energy and distance totals. The companion deliberately does not
  request those read permissions, so both totals stay absent and the workout
  declares <code>statistics_source=not_collected</code>. Enabling them needs a
  separate anchored reconciliation rule first, because an associated quantity
  sample can arrive after the workout without changing its anchor.
- ECG, medication records, HealthKit workout routes, clinical records, and every
  category type other than sleep analysis.
- Any HealthKit write. Authorization is read-only with an empty share set.
- Apple's manual XML export, which lacks the stable object identity and deletion
  stream that safe incremental correction requires.

Three limits apply to even the supported lanes and are the reason
<code>history_coverage</code> stays <code>not_provable</code>. A denied read
permission is indistinguishable from an absence of data. Deletion records are
temporary, so a lost query anchor cannot be repaired by a later full reread and
absence never proves deletion. A person may grant only a recent window of their
history, and the API that would report that window is unavailable on the
supported client target.

#### The capture-timezone gate dominates Apple projection

The rule that an absent canonical capture timezone yields evidence but no mapped
observation is stated above as a principle. In practice it is usually the single
dominant reason a large Apple store contributes so little typed data, which is
worth stating plainly rather than leaving to be rediscovered per installation.

<code>HKMetadataKeyTimeZone</code> is optional and many producers never set it. A
supported quantity sample of a mapped type is therefore dropped from projection
for that reason alone, independent of type support, and the effect compounds over
a long history written mostly by third-party apps. The gate is one clause in an
ordered sequence — unsupported type, then condensed <code>count &gt; 1</code>,
then unknown timezone, then automated sample without device provenance — so a
sample already dropped for its type never reaches it. Composed sleep is the one
projection that no longer stops there: from projector version 2 it falls back to
the location timeline and then to the declared home place, recording the basis
in <code>dating_state</code>. Typed observations and daily projections still
obey the gate unchanged.

Any installation can measure its own exposure rather than infer it:
<code>health.get_intake_status</code> reports
<code>evidence_only.timezone_unknown_objects</code> against the per-type object
counts and the readable observation counts in the same document. A large gap
between retained objects and readable observations, with a comparably large
timezone-unknown count, is this gate and not a fault.

That count covers two situations worth separating before concluding anything.
Most producers set no <code>HKMetadataKeyTimeZone</code> at all, leaving nothing
to work with. Some set a value that is not a known IANA identifier — an
abbreviation, a UTC offset — which the companion retains verbatim as
<code>raw_time_zone</code> while declining to treat it as canonical.
<code>evidence_only.timezone_unknown_with_raw_zone</code> is that second subset.
Where it is near zero the producers genuinely recorded nothing and no amount of
parsing would help; where it is large the evidence exists and is merely
unparsed, which is a different question from the one this gate settles. Note
that <code>mapping_version</code> cannot stand in for this: it is also bumped
for quantity-series and manifest evidence, so it does not identify a retained
timezone on its own.

For typed observations and daily projections the decision stands: Apple Health
remains predominantly an evidence source, and is not made to produce daily
claims it cannot honestly date. Deriving a capture timezone there would
manufacture a local date the evidence never carried, and would be wrong exactly
when it matters most, for measurements recorded while travelling.

##### Derived sleep dates, and why that projector went the other way

Derived sleep sessions are the one place this was revisited, deliberately and on
the terms this document set for it: a projector-version bump (1 to 2) and a full
recomposition of every retained sample.

What it buys is worth stating precisely, because the tempting overstatement is
wrong. An undated session was never invisible: <code>health.get_sleep_sessions</code>
ranges on <code>window_date</code>, which always exists, so the session was
always returned. What it lacked was a correct local wake day. A night ending at
00:30 in a zone two hours ahead of UTC is 22:30 UTC the previous evening, so an
undated session binned by its UTC date lands on the wrong day, and
<code>sleep_day: null</code> left no way to group by the right one. Where most
samples were written by apps that record no timezone, nearly all undatable
objects lack a retained timezone of any kind, sleep samples included, so that
mis-binning can cover an entire sleep history.

Sessions are therefore dated from the best available basis, and
<code>dating_state</code> names which one applied, so a derived date is never
indistinguishable from an evidenced one:

<code>wake_day</code> — a contributing sample carried a canonical capture
timezone. The evidence dates itself and nothing is inferred.

<code>inferred_from_location</code> — the hourly location timeline covers the
wake instant, so the zone comes from recorded evidence about where the owner
actually was. The environment context answers this through
<code>Mcp.Environment.capture_timezone_at/1</code>, a question rather than a
table another context reads.

<code>assumed_home_zone</code> — neither applied and the declared home place's
zone is assumed. This is a guess. It is wrong exactly for a night spent in
another zone, which over a long history means travel, and it is labelled so that
a reader can refuse it.

<code>timezone_unknown</code> — not even a home place is declared, and the
session stays undated as before.

Three things keep the guess reversible, which is what made it acceptable at all.
The <code>dating_state</code> filter on <code>health.get_sleep_sessions</code>
excludes any basis immediately, with nothing rebuilt. Setting
<code>:health_assume_home_timezone</code> to false and rebuilding returns those
sessions to <code>timezone_unknown</code>. And <code>health_source_objects</code>
is never modified by any of this, so the evidence underneath is exactly what it
was and no later decision is foreclosed. Version 1 sessions also remain in the
table, unread, rather than being deleted.

A location timeline usually starts much later than a sleep history, so in
practice <code>inferred_from_location</code> applies going forward and
<code>assumed_home_zone</code> carries the older history. That asymmetry is
visible in the data rather than hidden: counting sessions by
<code>dating_state</code> says exactly how much of a reading rests on a guess.

#### Cross-domain consumers remain unmigrated

No cross-domain consumer reads the provider-neutral foundation yet, and this
change deliberately migrates none of them. Timeline, Insights, pattern feature
extraction, Food activity adjustment, <code>Mcp.Body</code>, the two Health
trigger metrics, and the curated Inspector all continue to read the established
compatibility tables, and their results are unchanged.

The blocking condition is concrete. Apple currently contributes exactly three
projectable metrics: point heart rate, body mass, and HRV SDNN. It contributes no
activity energy, no steps, and no distance, and composed sleep emits no metric,
so migrating an activity or biometric consumer would gain no Apple data while
changing established numbers. Body mass is the one real overlap: a scale whose
value arrives both directly from its provider and mirrored through HealthKit is
exactly the direct-versus-aggregator case the foundation refuses to deduplicate
automatically, so migrating weight reads today would risk double counting in
insight factors and in the weight trigger. The remaining obstacle is that each
legacy consumer carries its own source-selection heuristic over a schema with no
conflict model, while the resolver deliberately reports a conflict instead of
silently choosing a winner.

A later migration therefore needs an explicit owner-reviewed source policy per
metric, consumers reading the resolver with an exact source policy so it returns
a selection rather than a conflict, no consumer unioning legacy and normalized
rows, and a parity run on a credential-scrubbed production snapshot before
rollout. The normalized foundation tables also stay hidden from the curated
Inspector, as every provider-neutral table already does;
<code>health.get_intake_status</code> is the controlled operator surface for that
state instead.

### WHOOP normalized-first slice

Each WHOOP sync resolves a stable pseudonymous account identity before accepting
provider records. Source instances can distinguish accounts, but the established
single-account compatibility lane admits only the identity to which its first
backfill is bound.

The versioned WHOOP compatibility lane is permanently bound to the pseudonymous
account identity that starts its first backfill, including when that backfill
fails or finds no legacy rows. A later profile mismatch stops before collection
fetches, pending projection, or compatibility writes. Switching the connected
WHOOP account therefore requires a separate owner-reviewed migration path; the
sync never mixes two accounts under the legacy <code>whoop</code> source.

Workouts, physiological cycles, recoveries, and sleeps are retained as separate
source objects. Cycle projection resolves the provided group and its current
canonical recovery/sleep dependencies inside the same transaction, so typed
facts, daily projections, and the legacy daily biometric row commit or roll back
together. Omission from a successful sliding-window response preserves current
evidence and wake-day dating; only an explicit tombstone removes a dependency
and reprojects its compatibility row. A failed recovery or sleep collection
fetch skips the whole cycle lane for that run.

Pending and unscorable provider records remain source evidence with explicit
assessment state, but only SCORED workouts and cycles materialize the established
compatibility rows. A SCORED recovery reported while the user is calibrating
retains both its numeric score and the namespaced <code>calibrating</code> state.
Naps and sleeps unrelated to the recovery never drive cycle wake-day dating.

Before the first normalized live write, a versioned backfill normalizes existing
WHOOP compatibility rows. It adopts a row only when its complete semantic hash
matches the planned compatibility projection. Adoption does not update the
legacy row timestamp and does not emit triggers. A missing raw payload, manual
drift, ownership collision, or partial semantic mismatch records a bounded
failure and blocks live cutover; the backfill never guesses or overwrites.
After completion, ordinary syncs enforce the account binding and validate every
compatibility row they actually touch. They do not rescan and re-hash the entire
WHOOP history every 15 minutes. A bounded, explicitly invoked full-history
integrity audit with privacy-safe progress reporting remains follow-up work.

Live biometric compatibility changes emit the existing
<code>health.biometric.recorded</code> event only after the Health transaction
commits. Initial recovery/backfill and explicit reprojection modes are eventless.
The trigger handoff is currently best-effort after commit, as it was for the
legacy path: a process failure in the narrow post-commit window can omit an
event, but it cannot create a ghost trigger for a rolled-back Health write. A
durable cross-database outbox remains follow-up work.

### Withings normalized-first slice

Withings OAuth stores the provider's stable user identifier only as a
provider-separated pseudonymous connection id. Every resource request and token
refresh verifies that binding before network I/O or persistence. An adopted
installation whose historical authorization predates the binding must re-link
the same Withings account before sync; the system never derives account identity
from a token, device id, or measurement group.

Measure groups and sleep summaries become separate immutable source objects.
The transport connector remains Withings, while explicit provider metadata can
identify a manual entry or an Apple Health, Google, Samsung, Huawei, or other
upstream producer. Only a provider-supplied hashed device id enters normalized
device lineage. Imported records without an exact cross-provider lineage key
remain independent candidates and are never fuzzily deduplicated.

The controlled mapping covers body composition, blood pressure, point heart
rate, temperature, oxygen saturation, sleep duration, time in bed, efficiency,
and average heart rate. Height and unknown measure types stay in the raw source
envelope and increase the unmapped count instead of creating arbitrary metrics.
Ambiguous attribution is partial, manual attribution retains a manual method,
missing values remain absent, and a measured zero remains a value. An invalid
sleep interval fails closed; an absent or unknown provider completion flag stays
unknown rather than becoming complete. Withings
Sleep Score is the namespaced <code>withings.sleep_score</code> assessment. Its
legacy copy in <code>recovery_score</code> exists only for compatibility; no
Withings HRV field is currently normalized, so it cannot be confused with SDNN
or RMSSD.

One measure group may own many compatibility rows. Body, blood pressure,
temperature, oxygen saturation, heart rate, unknown legacy buckets, normalized
facts, daily projections, and ownership changes share one Health transaction.
A correction authoritatively reconciles that owned target set; a removed child
is deleted only if its current row still matches the recorded ownership hash.
Manual drift or an ownership collision rolls the complete correction back and
leaves the previous visible revision intact. Explicit tombstones use the same
drift protection and are idempotent. Omission from a page or polling window is
never interpreted as deletion. Numeric provider <code>modified</code> revisions
are monotonic: stale upserts and tombstones, or conflicting live payloads with
the same provider revision, fail closed.

Existing Withings rows are normalized and adopted by a versioned, eventless
backfill before the first live write. All rows derived from one measure group
must have the same canonical raw payload, measurement time, and local date, and
every expected compatibility target must match exactly. A conflict blocks live
cutover rather than selecting or overwriting one variant. A completed backfill
continues to audit for newly unowned, missing, or drifted compatibility rows;
exact new legacy rows can be adopted eventlessly, while drift blocks live sync.
The one-time transition from a legacy envelope to its first live provider
representation may retain the same provider revision, but the first live replay
anchors subsequent equal-revision conflict detection.

Separate durable cursors for measures and sleep use Withings
<code>lastupdate</code> semantics. Because the retired direct path was
measurement-date-windowed, an installation with adopted legacy evidence first
runs a complete, eventless <code>lastupdate=0</code> correction sweep. A new
installation without stored evidence may bootstrap from its configured occurrence window.
A cursor advances to the largest provider <code>modified</code> timestamp only
after every page and every returned object for that resource projects
successfully; malformed or cyclic pagination fails the whole fetch. A crash
before cursor persistence therefore causes an idempotent replay, and a failed
item cannot move the cursor past it. This captures corrections whose measurement
date is outside the ordinary lookback. The pull path does not infer provider
deletions from absence; wiring a future explicit provider deletion signal
remains separate work.

Live body and sleep compatibility changes emit the established
<code>health.body.measured</code> and
<code>health.biometric.recorded</code> events only after commit. Vital rows have
no legacy event. Historical backfill, recovery backfill, reprojection, and exact
replay are eventless.

The generic legacy Health upsert and delete tools treat the <code>whoop</code>
and <code>withings</code> source namespaces as provider-managed and read-only.
Only normalized compatibility projection and its explicit internal migration
path may materialize those rows; manual data must use a different source label.

## Ephemeral production-copy replay

The first consumer-migration gate is an offline replay against a
credential-scrubbed production snapshot. It has two entry points: a
developer-only command accepts an explicitly prepared local snapshot, while a
default-inactive production Compose profile creates and consumes the snapshot
entirely inside the production boundary. Both contain only Health plus the
bounded stores required to reconstruct current Health consumers: Food, Mood,
Music, Environment, and Triggers. Copying a live main file while a WAL exists is
never a valid snapshot.

The production profile is a separate one-shot image rather than an execution in
the live application container. The live application keeps running, but its
data volume is mounted read-only and the replay job has no provider credentials,
external network, application dependency, or persistent writable filesystem.
It runs non-root with a read-only root filesystem and places the complete
snapshot, Mix and SQLite temporary state, and exactly one baseline or candidate
working copy in a private size-bounded tmpfs. The baseline is captured and
removed before the candidate directory is created. Mount flags and capacity,
loopback-only network, no-swap evidence, and the expected candidate revision are
verified before any database is opened.

Each source database is materialized with <code>VACUUM INTO</code> over a normal
read-only connection so committed WAL records are included. The resulting six
databases are individually consistent but do not form one atomic
cross-repository instant. Baseline and candidate consume the same captured set,
so the gate proves migration parity for that set rather than global snapshot
atomicity.

The local replay command rejects provider credentials, sidecars, symlinks, and
malformed SQLite files; verifies that the supplied snapshot is byte-identical
before and after the run; and creates its two private temporary copies
sequentially. The baseline copy is read through the current compatibility
surfaces and removed before the candidate exists. The candidate copy receives
the additive Health migrations and both legacy backfills, then repeats the
backfills twice more to prove their permanent no-op state. The production gate
accepts at most 3 GiB of final snapshot databases: snapshot plus one working copy
may consume 6 GiB, while 2 GiB of its verified 8-GiB tmpfs remains reserved for
SQLite journals, index and temporary state, Mix state, and candidate growth.

Credential rows are deleted only from an isolated scratch Health copy inside
the production boundary. That copy is rewritten into a new transfer database
with <code>VACUUM INTO</code>, and the five credential tables are verified empty
there so token bytes cannot remain in SQLite free pages. The completed snapshot
directory is frozen before replay; the live <code>/data</code> directory is never
valid replay input.

The comparison covers the curated Health Inspector collections, the Health
portion of Timeline, the complete 365-day Insights feature/discovery window,
and enabled Health condition triggers evaluated against a fixed clock. Trigger
events emitted during historical work cross only a catalog-bounded capture
seam: no Triggers row, Oban job, action, approval, or external request can be
created. Compatibility rows, the normalized foundation, foreign keys, accepted
versus materialized state, captured event counts, and SQLite integrity are also
checked independently.

Both sides run the same candidate code, so the comparison validates existing
consumer behavior across the migration rather than serving as an old-code
golden oracle. The semantic audit verifies catalog types, units, methods, ranges,
producer namespaces, and sleep-day boundaries; it cannot prove that every raw
provider field was mapped to the intended catalog metric. Operators review the
reported unmapped-field counts separately. Before Apple-scale sample histories,
the table digests and Inspector capture need a streaming implementation.

Only aggregate counts, code-owned source/topic names, and pass/fail outcomes
leave the replay process. Dataset rows, payloads, paths, dates, account or device
identities, and raw file/content hashes do not. The temporary copies are removed
on both success and failure.

This is deliberately an ephemeral staging environment rather than a persistent
clone of personal Health data. The production profile is built from a clean,
reviewed candidate revision; its operator wrapper rejects a dirty or changing
worktree and verifies both the image label and in-container revision. The
profile remains inert during ordinary Compose startup.
A pass is evidence for one concrete snapshot and the migration code under test;
it does not prove live provider behavior, cross-repository snapshot atomicity,
durable post-commit event delivery, or the semantics of a later
canonical-consumer migration.

## Migration sequence

Further changes should proceed in independently reviewable steps:

1. Run the privacy-safe full-history replay before rollout. Add a separately
   invoked, in-place bounded integrity audit for ongoing operations, plus the
   durable trigger outbox and any explicit Withings provider-deletion signal.
2. The explicit provider-neutral resolver reads and the five bounded evidence
   reads are public. Migrate established compatibility-shaped Health reads only
   with explicit parity tests and source policy.
3. Decide an owner-reviewed source policy for <code>body.weight</code>, then
   migrate Timeline, then Food activity adjustment, then Insights with a feature
   version increment. Add canonical trigger topics only after projection. Treat
   the concrete blocking conditions recorded above as the entry criteria.
4. Consider a separately versioned duration-weighted quantity-series aggregate
   that writes exactly one observation per parent object, and consider emitting
   composed sleep metrics, only after step 3 establishes source policy. Both are
   consumer-visible semantic changes.
5. Complete the native iOS companion release gate: signed real-device fixtures,
   a controlled full-history canary, installation pairing/revocation, and a
   projection-status surface. Add any manual XML bootstrap as a separate
   versioned import with an explicit identity/reconciliation policy. Follow with
   direct Garmin and Oura adapters using the provider-neutral foundation rather
   than assuming their HealthKit mirrors are duplicates.

A projector-version change also requires an explicit full rebuild of current
mapped facts before that version can become authoritative. Automating that
operational rebuild is follow-up work; a version bump must not ship ahead of it.

Every stage must preserve raw-data ownership, run additive migrations, and prove
idempotency, correction, tombstone, time-boundary, completeness, and legacy-read
behavior before release.
