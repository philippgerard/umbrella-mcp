# Umbrella Health Companion

`UmbrellaHealthCompanion` is the native, read-only iPhone exporter for the
Umbrella Apple Health intake. It targets iOS 17 or newer, uses only Apple
frameworks, and sends schema-version 3 batches to
`POST /health/apple/batches` over HTTPS. Condensed quantity-series chunks go to
the static `PUT /health/apple/series/chunks` route first. The app does not write
HealthKit data.

This client is currently a **manual canary**, not a generally deployable
pairing flow. The server and app share one static ingest bearer, there is no
per-installation enrollment or revocation, and the app does not poll accepted
receipts until projection completes. It is not ready for general use: treat any
build as a canary for your own server, and do not enable the production token
broadly until those boundaries are replaced or explicitly accepted.

The code and artwork in this directory are covered by the repository
[LICENSE](../../LICENSE). Apple, Apple Health, HealthKit, and iPhone are
trademarks of Apple Inc.; this project is independent and is not affiliated
with or endorsed by Apple.

No build of this app is distributed by the project. To run it, build it in
Xcode with your own development team and a bundle identifier in a namespace
you control; the default `app.mcpumbrella.healthcompanion` identifier is the
maintainer's.

The privacy manifest declares Health, Fitness, and Device ID data as collected
and linked for app functionality, although the data goes only to the server you
configure. The macOS Beeper bridge in this repository currently declares no
collected data for the same self-hosted pattern, so the two manifests disagree;
that is an open policy question, recorded in the bridge README.

## Captured data

The app requests read access for five independent query lanes:

- heart-rate quantity samples,
- body-mass quantity samples,
- HealthKit HRV SDNN quantity samples,
- workouts and their activity partitions, without Active Energy or Distance
  quantity permissions or totals, and
- raw sleep-analysis category samples.

The app does not request routes, ECG, medication, or HealthKit write access.
It also deliberately does not request Active Energy or Distance read access:
those associated samples can arrive after a workout without changing the workout
anchor. Additional query lanes and an explicit reconciliation policy are needed
before optional workout totals can be enabled safely. Current workout records
therefore keep both totals `nil` (absent on the wire) and declare
`statistics_source=not_collected`.

Apple deliberately does not reveal whether a person denied an individual read
type, so an empty lane means unknown coverage, not zero or completeness.

The first query for a lane has no time predicate. After explicit activation, the
first synchronization can therefore export the complete accessible history that
HealthKit makes available for that type, page by page. Point the first activated
real-device canary at a controlled non-production destination unless a full
import into the intended server has been consciously approved.

### Activation safety boundary

A fresh state has `syncEnabled == false`; a state written by an older client
without that field also decodes to false. The UI keeps four actions separate:

1. **Check HealthKit authorization locally** (**HealthKit-Berechtigung lokal prüfen**)
   is available before credentials are
   stored. It requests read authorization only. It does not enable background
   delivery, capture a query page, advance an anchor, create an outbox batch, or
   contact the server.
2. **Save securely** (**Geschützt speichern**) puts the HTTPS endpoint and bearer in Keychain. It
   does not activate capture/upload and does not cause launch or foreground
   synchronization.
3. **Request read access and enable transfer**
   (**Leserechte anfragen und Übertragung aktivieren**) is the only activation
   action. It requests read authorization, enables HealthKit background
   delivery, durably sets `syncEnabled == true`, and then begins the unbounded
   initial anchored import. A configured state with no prior transfer activity
   remains visibly inactive and keeps this first-activation wording.
4. **Pause transfer** (**Übertragung pausieren**) durably sets
   `syncEnabled == false`. It retains the
   credential, installation id, captured/acknowledged anchors, mutable-composite
   server revisions and terminal-object set, and pending outbox. Resuming uses
   the explicit **Resume transfer** (**Übertragung fortsetzen**) action and
   continues from that durable state.

The status UI derives prior transfer activity from durable transfer evidence,
not merely from a saved destination. A fresh configured state is therefore not
mislabelled as paused. Submitting an explicit iOS continued-processing request
is shown as queued; it becomes running only when the synchronization engine is
actually active.

Observer queries are registered at app launch, but their callbacks complete
without reading HealthKit unless both durable activation and a credential are
present. Launch, foreground, protected-data, and manual synchronization paths
use the same two-part gate. Activation persists across relaunch until explicitly
paused. Run the credential-free local authorization check first and do not
activate until the endpoint and potential full-history import have been
deliberately approved. Pausing prevents new capture and upload attempts; it does
not discard already captured evidence or reset synchronization history, and it
does not cancel a capture or HTTP request that was already in flight.

### Wire versions and quantity-series transport

The server accepts the closed version-1, version-2, and version-3 contracts. New
HealthKit capture emits version 3. A protected outbox written by an older build
may still contain a version-1 or version-2 batch; the current transport can send
that exact persisted batch without rewriting its schema or identity.

- A quantity with `count == 1`, no series, and no `raw_time_zone` evidence
  normalizes identically under all three versions.
- Version 2 retains a complete condensed `count > 1` series inline and keeps its
  compatibility-only 5,000-point bound. Version 3 instead puts only
  `series_ref={"protocol":"chunked-v1"}` on the parent. It has no invented
  HealthKit point-count policy: points are streamed to a protected file-backed
  spool in ordered chunks of at most 2,000 points and 512,000 encoded bytes,
  subject to the explicit fail-closed local resource budget below.
- Each chunk is a closed version-3 JSON object containing `schema_version`,
  `chunk_index`, `point_offset`, the complete parent, and `points`. It is sent to
  the static `PUT /health/apple/series/chunks` path; neither the HealthKit UUID
  nor the index appears in the URL. Only after all chunks have acknowledgements
  does the client send the parent batch to `POST /health/apple/batches`.
- Chunk PUTs and parent-batch POSTs share one process-wide transport pacer capped
  at 100 requests per minute. Retry-After handling remains authoritative after a
  server response, while cancellation before a pacing permit starts no request.
- After a synchronization pass the app may post per-lane scan progress to
  `POST /health/apple/scan-status`, derived from the same canonical intake
  endpoint. The body is a closed field set bounded to 16 KB and carries counters
  only, never a health value. It is sent only when the counters changed, and the
  server treats it as an explicitly unverified claim that can never assert a
  complete history: HealthKit makes a denied read indistinguishable from missing
  data. This channel is best effort by contract — a failure never advances or
  rolls back a HealthKit anchor, never touches the outbox, and never affects a
  batch.
- The server requires contiguous indices and offsets, the exact parent count,
  globally ordered and contained point intervals, identical retries, and an
  exact full-series hash. It then binds a compact `chunked-v1` manifest to the
  single evidence object. Series points remain evidence-only and are never
  expanded into an unweighted set of observations.
- Versions 2 and 3 add raw `sleep_sample` records and matching tombstones. They
  retain exact HealthKit category evidence; the current client does not compose
  the version-1 `sleep_session` shape.
- Versions 2 and 3 preserve the original HealthKit metadata timezone, bounded to
  80 UTF-8 bytes, as `raw_time_zone`, including an unknown or non-IANA value.
  Only `time_zone` is canonical: the app sets it to `Etc/UTC` or a known
  slash-form IANA identifier, otherwise it is absent. `raw_time_zone` is evidence
  only and never makes a sample projection-eligible; version 1 rejects it.
- Existing version-1 evidence can gain the versioned raw timezone or exact
  series evidence without changing its immutable source identity or source
  revision. An exact enrichment is idempotent; divergent evidence for the same
  UUID fails closed.

A workout contains at most 3,000 activities. The client splits pages into at
most 500 parent records, rejects an individual encoded parent or chunk request
above 800 KB, and targets a 7 MB parent-batch body. The HTTP edge enforces an
8 MB parent-batch ceiling and a 1 MB chunk-request ceiling; the series store
independently enforces the 2,000-point/512,000-byte chunk bounds. After transport
decoding, each normalized core record envelope is independently capped at 1 MB.
These transport and storage bounds are not a claim about how many points a
HealthKit quantity series may contain.

The local spool is deliberately finite: at most 240 MB or 19,000 chunks per
series, 480 MB total, and 100 stored or active series. These are device-storage
and liveness safeguards, not HealthKit semantics. If a capture cannot fit, it
fails before the candidate anchor advances and before an outbox batch is created.
Accepted or orphaned spool evidence must be cleaned before an exact later reread
can consume that capacity.

The corresponding status warning is lossless and actionable: it states that
capture stopped before anchor advancement, keeps already queued evidence intact,
and directs the user to resume so the durable queue drains before capture
continues. Do not reset, uninstall, or delete the app while pending batches or
series evidence remain. Human-facing warnings omit machine codes; the exact code
remains available only in the collapsed technical details.

Raw sleep samples and condensed quantity series are currently evidence-only.
They are not yet projected into all MCP Health reads, Timeline, Insights, Food
activity adjustment, Inspector collections, or Health triggers. Single-sample
controlled quantities and server-supported workout facts can enter the
normalized resolver when their time and lineage semantics are sufficient, but
the current app omits the optional workout totals described above and established
public consumers still read compatibility tables. An accepted HTTP receipt is
therefore not proof that a value is projected or publicly queryable.

## Durable synchronization

Each query lane owns two opaque HealthKit anchors:

- `capturedAnchor` advances only when the returned page and every generated
  batch part have been atomically persisted to the local outbox.
- `acknowledgedAnchor` advances only after the lane's ordered outbox has been
  accepted by the server with a usable queue acknowledgement.

The distinction prevents a successful HealthKit read followed by an interrupted
network upload from losing data. State mutations are serialized by the local
actor and written atomically with complete file protection until first user
authentication; the file is excluded from device backups. The HTTPS endpoint
and bearer are stored in Keychain. Health values and credentials must not be
copied into logs or repository fixtures.

For a condensed quantity, the same protected application storage contains a
checksummed chunk spool. HealthKit results stream into it without first building
the complete series in memory. Its manifest is committed only when the exact
parent `count` has been written; an incomplete, changed, or corrupt replay fails
closed. A durable upload cursor advances only after a matching accepted or
duplicate chunk receipt. Relaunch therefore resumes at the first unacknowledged
chunk instead of replaying every acknowledged chunk indefinitely.

The server can deliberately ask for a full prefix replay. HTTP 409
`series_prefix_missing` from the chunk route or `series_incomplete` from the
parent route resets the durable upload cursor to zero; the next attempt proves
the identical prefix from chunk zero. Other series conflicts remain permanent
and quarantined. HTTP 413 `series_too_large` means the configured or hard
per-series incomplete-staging quota was reached. HTTP 429
`series_source_capacity` means aggregate incomplete staging is temporarily full;
the client honors `Retry-After` and retries without advancing the anchor. These
are operational storage controls, not inferred HealthKit point limits.

On the server, a first chunk reserves the effective full-series byte ceiling. A
valid final chunk is hashed and marked validated before its successful PUT
receipt, which releases that reservation; the later parent POST alone binds the
Health source object and batch receipt. Unbound staging or validated rows with no
progress for seven days may be pruned. The resulting explicit 409 makes the
client replay its still-protected local prefix.

Observer queries are registered during application launch. Only explicit
activation requests background delivery for every lane and opens the capture
gate. A successful allowed observer callback drains the anchored query through
repeated bounded windows. Each returned page is atomically staged. Reaching the
200-page scheduling boundary is not an acknowledgement boundary: the callback
yields, conditionally performs a bounded receipt-gated flush to free local
capacity, and continues until the anchored query reports no changes. Ordinary
delivery still begins only after that completion; a capacity flush is the
deliberate exception needed to make more durable staging space while the callback
remains open. Explicit Pause also completes the callback after closing the
capture gate. A blocked, cancelled, or otherwise incomplete active callback is
not falsely acknowledged, so HealthKit can redeliver its change signal. A
callback while inactive or unconfigured only calls the completion handler.
Locked-device or query failures keep the last unstaged anchor.

Anchor persistence uses a compare-and-set boundary. If a concurrent same-lane
capture advances the durable anchor while an observer read is still in flight,
that observer result is `superseded`, not `noChanges` and not a completion
signal. The observer reads again from the newly persisted anchor and completes
only after the later anchored page has been staged and a subsequent read is
empty.

The same flush-first rule handles local spool and outbox backpressure. A capture
that cannot fit advances neither its anchor nor its progress counters and creates
no outbox item. The scheduler first drains already durable evidence, including
capacity owned by another lane, runs receipt-gated cleanup, and then retries the
unchanged anchor. Retry-After deadlines stay on the exact FIFO head. While the
process can run, the earliest persisted deadline arms an automatic wake; launch,
foreground, observer, and continued-processing opportunities rehydrate it after
suspension or relaunch. Pausing cancels the wake, and an authentication failure
waits for explicit token rotation instead of retrying automatically. If a fired
wake leaves the same already-due descriptor unchanged, for example after a local
state-store failure, the process schedules one short follow-up attempt and then
marks only that exact lane/batch/deadline descriptor exhausted. Other eligible
lanes can still arm their own wake, and a later lifecycle opportunity may retry
the exhausted work; the client does not enter a one-second battery or network
loop. A transient state-load failure during revalidation does not invalidate an
already validated and armed wake.

If the server has already accepted a batch but the corresponding atomic local
receipt commit fails, the process retains that remote result and schedules one
short, local-only replay even when the pending batch has no `retryNotBefore`.
That automatic replay does not send a second HTTP request; a persistent local
failure stops after the bounded attempt. Only accepted, deferred, and tombstoned
remote results are eligible for this in-process cache. Unauthorized and other
non-committable results are never cached: after bearer rotation, the pending
batch is sent again with the new credential. The retained result is intentionally
not a second durable store; after a process restart the existing idempotent batch
protocol remains the recovery boundary.

On iOS 26 or newer, the explicit activation and **Synchronize now** actions
submit a queued `BGContinuedProcessingTask`. It carries localized, system-visible
title, status, and monotonic progress and may continue while the app is in the
background. At session start, the app fixes the exact pending positive-record and
batch counts already in the local outbox as a recovery baseline. Draining that
fixed queue advances the system task monotonically; later HealthKit discoveries
cannot move it backwards or become an invented total-history denominator. A
session that starts with no local queue stays at the minimal in-progress value
until the complete HealthKit catch-up baseline makes a determinate fraction
truthful. This is progress for the current processing opportunity, not a claim
about total readable HealthKit coverage. The system task also advances one real
subunit only after a durable checkpoint succeeds: an anchored query page or
no-change boundary, a locally committed intake receipt or tombstone, or a
newly persisted local quantity-series capture chunk or upload cursor. It emits
no synthetic heartbeat. The
`1_000_000`-unit `Progress` scale is only internal resolution for combining those
checkpoints with the conservative queue/lane signal; it is not a HealthKit record
count or a known total-history denominator. Observer and lifecycle callbacks do not
submit additional continued tasks. If the OS version does not support the API or
the system rejects the request, the same durable scheduler runs in the foreground.
An accepted queued request also has a bounded 30-second in-process launch guard.
If iOS has not started that request by then while the app is still executing, the
client cancels the pending system request and runs the same durable synchronization
in the foreground. If iOS suspends the process first, no foreground promise is
invented: persisted anchors, queue, series cursor, and retry deadlines resume at
the next system or lifecycle opportunity. A timely system launch cancels the
in-process guard without cancelling the now-running continued task.
Expiration cancels future work at safe suspension points; an already accepted
in-flight receipt can still be committed, while every unfinished anchor, outbox
item, and series cursor remains available for the next opportunity. Pause cancels
a queued request and closes the activation gate without deleting state; the
explicit activation action resumes it. Cancellation of one continued-processing
operation does not discard a persisted future retry deadline already armed for
another lane. Only the explicit Pause action disables synchronization and cancels
those wakes. This is user-initiated continued processing, not a periodic background
schedule or a guarantee that iOS will launch work at an arbitrary later time.

Mutable workout composites carry the last acknowledged server revision as
`base_revision`. A stale-predecessor response first causes an exact HealthKit
reread using the server's expected base. If the local composite has genuinely
changed, that fresh value may replace the still-unaccepted record and retry. If
it is unchanged, advancing it would intentionally make the local version the
server head: the batch is quarantined as a composite conflict and cannot be
released by generic requeue. The separate user-confirmed local-successor action
rereads HealthKit again, requires identical content, applies the expected base,
and records a fresh confirmation. Another 409 invalidates that attempt and
requires another reread and confirmation; confirmation is never reused across a
new server race.

Only mutable composites accumulate local server revision and terminal-object
state; immutable quantities and raw sleep samples do not. Replaying the current
content is idempotent. A historical content hash with a stale or unconfirmed
predecessor returns `stale_base_revision`; pairing that historical content with
the current head is an intentional reversion and creates a new head. Thus
A→B→A is a new revision only when A names B as its predecessor, never a
historical no-op. Explicit HealthKit deletions become terminal tombstones;
omission never deletes. The local installation UUID identifies only the batch
transport and is not a credential, producer, or device identity.

After a series parent is accepted or declared tombstoned, the client first adds
an exact cleanup intent to its main protected state and only then removes the
outbox item. Cleanup deletes the UUID-scoped completed and staging spool
directories idempotently; a failure remains durable and is retried on launch.
An explicit quantity deletion also cleans otherwise orphaned local series
evidence once no parent for that UUID remains pending.

### Status and recovery UI

The Status section receives in-process progress notifications for explicit and
observer-driven synchronization. HealthKit does not expose an upfront total, so
an active first scan remains indeterminate while each lane pages from its own
anchor. Only after every lane has returned one successful no-change page is the
discovered-record denominator complete enough to show a percentage. That
percentage describes delivery resolution over those discovered records, not
HealthKit read-permission coverage or projection into MCP reads. A later page
reopens the catch-up state and returns the display to indeterminate until the lane
again reaches no changes.

Each lane durably counts positive records staged with its candidate anchor,
records confirmed by a usable server receipt, and records that are still known
open. Deletion notices and changes filtered locally before staging do not become
positive records. A deferred projection-queue receipt is recorded once even
though its batch remains pending; a duplicate or later accepted replay cannot
double-count it. Server confirmation means accepted for intake, not projected
into MCP reads.

States written before durable progress counters remain readable, but their
historical baseline is deliberately reported as unavailable. Those fields never
become invented exact totals: discovered and known-open remain a dash, while
intake-accepted shows a dash without durable evidence and an explicit **at least**
lower bound once legacy state contains confirmed positive records. Independently,
the app reconstructs the exact positive-record and batch counts currently present
in a readable local outbox; deletion notices and unanchored series artifacts are
not misrepresented as those records. If protected state is temporarily unavailable,
the current queue also shows a dash rather than a false zero. Pause, relaunch, and
resume preserve the available counters together with the anchors and outbox.

The primary status keeps that local queue and the appropriate start/resume action
visible. Destination binding, the detailed version-3 scope, count semantics, and
raw machine codes are collapsed under **Advanced details**. Short warnings remain
full-width and human-readable. English and German resources cover these states;
semantic labels, combined frequently updating status values, and layouts without
fixed text-height assumptions support VoiceOver and Dynamic Type.

### Destination binding and recovery

The first saved configuration binds protected synchronization state to an
opaque fingerprint of the canonical final intake endpoint. Capture and upload
fail closed if the Keychain credential no longer matches that binding, so a
queued Health batch cannot be redirected by changing an endpoint in place.

Replacing the bearer rotates only the token for the already bound endpoint and
preserves the installation id, anchors, mutable-composite revision state, and
outbox. Changing destination requires a local reset. Reset is allowed only when
every lane's outbox and every accepted-series cleanup intent are empty. It then
removes all remaining completed or staging series evidence, clears the credential
and synchronization state, and creates a new installation id. Any cleanup
failure leaves the old binding and state intact. Reset never discards pending or
quarantined Health evidence.

A technically permanent batch remains quarantined in its original FIFO position
and blocks later batches in that lane. After correcting the cause, use the
explicit technical requeue action. It clears only the permanent retry state and
preserves the exact batch id, payload, and order. It deliberately ignores
composite conflicts; those require the user-confirmed local-successor flow above.
Do not edit the state file, mutate the payload, or mint a replacement id.

## Build and simulator tests

Open `UmbrellaHealthCompanion.xcodeproj` in a current Xcode containing the iOS 26
SDK. The deployment target remains iOS 17, and continued processing is guarded
by runtime availability. The project uses Swift 6 strict concurrency and has no
third-party dependencies.

From this directory, list available destinations, build without signing, and
run the unit tests on an installed simulator:

```bash
xcodebuild -project UmbrellaHealthCompanion.xcodeproj \
  -scheme UmbrellaHealthCompanion -showdestinations

xcodebuild -project UmbrellaHealthCompanion.xcodeproj \
  -scheme UmbrellaHealthCompanion \
  -configuration Debug \
  -destination 'generic/platform=iOS Simulator' build

xcodebuild -project UmbrellaHealthCompanion.xcodeproj \
  -scheme UmbrellaHealthCompanion \
  -destination 'platform=iOS Simulator,name=<installed-simulator-name>' test

xcodebuild -project UmbrellaHealthCompanion.xcodeproj \
  -scheme UmbrellaHealthCompanion \
  -destination 'platform=iOS Simulator,name=<installed-simulator-name>' \
  -testLanguage en test

xcodebuild -project UmbrellaHealthCompanion.xcodeproj \
  -scheme UmbrellaHealthCompanion \
  -destination 'platform=iOS Simulator,name=<installed-simulator-name>' \
  -testLanguage de test
```

For a focused synchronization, recovery, and background-scheduling gate, run the
complete `SyncEngineTests` class before the two localized full suites:

```bash
xcodebuild -project UmbrellaHealthCompanion.xcodeproj \
  -scheme UmbrellaHealthCompanion \
  -destination 'platform=iOS Simulator,name=<installed-simulator-name>' \
  -testLanguage en \
  -only-testing:UmbrellaHealthCompanionTests/SyncEngineTests test
```

The app ships one bundle with native English and German resources. iOS selects
the language from the user's per-app or system language preference; English is
the development language and fallback. HealthKit purpose text is localized in
the same two bundles. Do not add user-visible literals directly in Swift: add a
typed key and both translations, then extend `LocalizationTests`.

The test target covers the closed version-3 contract, persisted version-1 and
version-2 transport compatibility, cross-version equivalence and evidence
enrichment, activity/record bounds, bounded raw
metadata timezone preservation with canonical-only projection, credential and
receipt validation, destination binding and
token rotation, English/German resource completeness and fallback, reset's
empty-outbox guard, bounded HTTP transport, fail-closed
legacy/default activation state, credential-free local authorization, observer
gating with repeated bounded durable anchored-query windows, no completion at
the 200-page boundary, conditional receipt-gated capacity flushes, and completion
only at no changes or explicit pause, same-lane capture supersession that resumes
from the winning durable anchor, activation ordering after background setup,
safe pause with retained synchronization state, continued-processing submission,
visible monotonic progress, cancellation that preserves unrelated retry wakes,
expiration, durable state, concurrent lane/capture updates, FIFO outbox behavior,
technical quarantine requeue,
anchor acknowledgement, persisted automatic retry wakes with a single bounded
unchanged-due follow-up, per-descriptor exhaustion that cannot mask later lanes,
revalidation-load-failure preservation, one in-process accepted-result local
replay without payload resubmission or `retryNotBefore`, and unauthorized
re-request after token rotation, retry/deferred receipts, tombstones, mutable-only
local revision state, and stale-composite recovery. Series tests cover
1,999/2,000/2,001
point boundaries, a 100,001-point spool without a contract point cap, checksums,
crash recovery, fail-closed local capacity without anchor/outbox advancement, a
durable upload cursor across relaunch, a 121-chunk interrupted
upload, prefix replay, incomplete-parent reset, accepted/tombstoned cleanup,
orphan deletion, and fail-closed destination reset cleanup. They distinguish technical requeue
from the user-confirmed local-successor flow, including a fresh reread, changed
local content, and renewed confirmation after another 409. Simulator tests
compile the HealthKit bridge but do not prove real HealthKit authorization,
observer wakeups, locked-device behavior, quantity series expansion, or
background delivery. The incident-shaped capacity regression fills all 100 spool
slots with 96 series referenced by seven durable 100-record batches plus four
complete, unanchored replay series. It proves flush-before-capture, receipt-gated
cleanup, reuse of those four series, allocation after capacity is reclaimed, and
exact 700-to-800 progress accounting without duplicate confirmation. Those
remain synthetic assertions; actual HealthKit and continued-processing behavior
remain real-device gates.

Focused status coverage additionally pins exact pending positive-record and batch
counts for legacy outboxes without inventing a historical baseline, distinguishes
a fresh configured state from actual transfer activity, renders an unavailable
state's current queue as unknown rather than zero, and renders durable legacy
confirmations as an explicit lower bound rather than an exact total. Localization
tests cover complete EN/DE
keys, singular/plural record-and-batch summaries, queued-versus-running and
paused labels, intake-accepted wording, privacy-safe system-visible background
text, human error summaries without raw codes, and the lossless capacity-recovery
copy while retaining raw codes for optional technical diagnosis.

A separate 201-page observer regression proves that page 200 does not complete
the callback: a bounded accepted flush creates capacity, page 201 is durably
staged, the following no-change read finishes the drain, and only then is the
observer acknowledged.

The deterministic
`testObserverRetriesSupersededCaptureBeforeCompleting` regression lets a
competing same-lane capture win anchor 1 while the observer's earlier read is in
flight. The observer treats that read as superseded, fetches and stages anchor 2
from the winning anchor, and calls completion only after the next empty page.

## Signed real-device canary

Before selecting **Run** for a connected iPhone:

1. Let Xcode finish preparing the device, unlock and trust it, and enable
   Developer Mode if iOS requests it.
2. In **Signing & Capabilities**, select your own development team and set a
   bundle identifier in a namespace you control. Do not use the default
   `app.mcpumbrella.healthcompanion` identifier, which is the maintainer's. Keep
   HealthKit and HealthKit background delivery enabled.
3. Confirm the privacy manifest and read-only Health usage description match the
   data types above. Do not add HealthKit sharing entitlements or write types.
4. Install and launch the fresh app without a credential. Select
   **HealthKit-Berechtigung lokal prüfen**, review the read-only prompt, and
   verify that transfer remains inactive with zero pending batches and no server
   request. This local-only action is hidden after credentials are stored.
5. Use a controlled HTTPS base URL and an independent random ingest bearer of at
   least 32 valid RFC 6750 bytes. Configure the same bearer on the server through
   its protected Settings/environment path; never put it in the Xcode project,
   source control, build logs, or screenshots.
6. Decide explicitly whether the destination may receive the complete accessible
   history. The initial nil anchors are not a bounded recent-history import.
7. Save the canary configuration and confirm the status still says transfer is
   inactive and uses the initial activation wording rather than claiming a
   paused transfer. Relaunch and foreground the app once to prove that stored
   credentials alone neither capture nor upload.
8. Only then select **Leserechte anfragen und Übertragung aktivieren** while the
   app is attached to Xcode. This action persists activation and begins the
   initial import.
9. Verify only privacy-safe outcomes: no crash or value-bearing log output, live
   synchronization activity, records discovered so far, intake-accepted and
   known-open record counts, a decreasing/zero local pending-record and batch
   count, a bounded
   last-success timestamp, and server receipt/projection counts. HealthKit has no
   upfront total: progress must remain indeterminate until every lane reaches a
   no-change page, then use the discovered total as the delivery-resolution
   denominator. Do not paste Health payloads
   into issues or test fixtures.
10. Exercise relaunch, foregrounding after protected data becomes available,
   background observer delivery, temporary network failure, an unchanged retry,
   a multi-chunk quantity series, and a real deletion. Confirm the captured anchor
   never moves past an unstaged page and one observer callback keeps draining
   repeated bounded windows until a no-change read. With a controlled 201-page
   fixture, confirm page 200 does not complete the callback, a bounded
   receipt-gated flush creates capacity, page 201 becomes durable, and only the
   following no-change read completes it. A blocked or incomplete callback must
   remain unacknowledged. Outside those capacity flushes, network delivery begins
   only after completion, and the acknowledged anchor never moves past a pending
   batch. Also race a same-lane capture against an observer read: the competing
   capture must win anchor 1, the observer must continue from it and durably stage
   anchor 2, and completion may occur only after the following empty page. With a
   controlled local-state fault, verify a fresh accepted result
   whose commit fails gets exactly one short local replay without
   `retryNotBefore`, while the HTTP submission count remains one. Interrupt
   a large series after an acknowledged chunk, relaunch, and verify upload resumes
   at the durable cursor; force the controlled server fixture to forget its
   prefix and verify the client replays from chunk zero.
11. On iOS 26 or newer, start synchronization explicitly, background the app,
    and verify the system continued-processing activity and the app's counters
    advance without keeping the app foregrounded. Confirm the app reports the
    request as queued before iOS starts it and as running only after engine work
    begins. Confirm foreground/lifecycle
    events do not submit duplicate continued tasks. If iOS expires the task,
    verify accepted in-flight work is committed at most once while unfinished
    work resumes from durable state and an unrelated future retry wake remains
    armed. In a controlled two-lane retry fixture, exhaust one unchanged due
    descriptor and confirm the later lane still wakes; a transient revalidation
    load failure must not cancel an already validated wake. Deterministic
    expiration remains covered by the simulator test seam.
12. Pause transfer with pending or acknowledged state, confirm the queued
    continued task is cancelled and observer and foreground activity creates no
    new capture/upload attempt, then use **Resume transfer** and confirm the
    retained outbox/anchors continue without reset.
13. When validating a capacity-recovery build over an existing installation,
    install it in place with the same bundle identifier; never uninstall, reset,
    or delete the protected app container. Begin paused, confirm the pending
    outbox and spool remain intact and that the visible warning gives the same
    lossless recovery direction without exposing a raw code. Then resume and
    verify durable batches flush before another page is captured. Series storage
    may be reclaimed only after
    usable receipts, and an unstaged capacity-blocked page must be reread from the
    unchanged anchor.
14. Rotate the bearer while keeping the endpoint fixed and confirm anchors,
    installation id, mutable-composite revisions, and queued work are preserved.
    Under a controlled unauthorized-persistence fault, confirm the unauthorized
    result is not cached and the batch makes a fresh HTTP request with the new
    bearer after rotation.
    Confirm a destination mismatch fails closed. Verify reset is refused while
    any batch, quarantine, or series-cleanup intent remains and succeeds only
    after every outbox and cleanup intent is empty and the local spool is removed.
15. Exercise a composite predecessor conflict with unchanged local content.
    Confirm technical requeue does not release it. Use the separate local-version
    confirmation, verify it rereads HealthKit and applies the server's expected
    base only while content remains identical, and require a new confirmation if
    another 409 arrives. A changed local reread must refuse the confirmation.
    Confirm A→B→A creates a new head only from B and immutable records do not grow
    local revision state.
16. With a controlled fixture, provoke a technically permanent failure, correct
    its cause, and use the technical requeue action. Confirm the same batch id
    and bytes retain their FIFO position. A queue-deferred canary requires a
    controlled test seam; never disrupt the production queue merely to provoke
    it.
17. Treat the canary as failed if it needs state-file editing, payload mutation,
    anchor deletion, or direct database repair. Preserve the device state for
    diagnosis and keep production activation blocked.

Before broader use, replace the shared bearer with an installation pairing and
revocation design, decide how projection completion is polled or surfaced, and
repeat the real-device gate against the exact release build.
