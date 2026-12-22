# Testing and Contributing

## Standard commands

Run from the umbrella root unless a targeted app command is required:

~~~bash
mix test
mix coveralls
mix precommit
~~~

<code>mix precommit</code> runs:

- compile with warnings as errors,
- unused dependency lock check,
- format,
- tests.

Current documented baseline:

- domain tests in <code>apps/mcp</code>,
- web/edge tests in <code>apps/mcp_web</code>,
- a CI-enforced domain coverage floor.

Treat the current test and coverage output as authoritative after new changes.

## Test isolation

Every stateful context uses an <code>Ecto.Adapters.SQL.Sandbox</code> test repo.
Tests check out only the repositories they need.

Start processes with <code>start_supervised!/1</code>. Avoid sleeps:

- monitor completion with <code>Process.monitor/1</code>,
- use <code>:sys.get_state/1</code> to synchronize message processing.

Oban uses manual testing mode.

## Provider seams

Tests must not call external networks. Provider integrations expose a bounded
application-env function or behaviour with the real Finch implementation as the
default. Tests replace it and restore configuration in <code>on_exit</code>.

This proves:

- request shaping,
- response normalization,
- error handling,
- retry classification,
- context behavior,

without asserting a remote sandbox's current state.

## Tool tests

Use the shared tool helper to execute wrapper components with realistic JSON
arguments. Cover:

- schema coercion, including integer-or-float numeric fields,
- valid result shape,
- missing/invalid parameters,
- provider unavailable/error paths,
- pagination and limits,
- scope declaration,
- sensitive staging result where applicable.

Tool module documentation is client-facing behavior; update its tests when the
contract changes.

## Approval tests

For a sensitive effect, test:

- initial call stages and does not mutate,
- effect payload is complete and content-bound,
- valid assertion approves,
- wrong challenge/origin/signature is rejected,
- replay is rejected,
- expired request is rejected,
- provider/local drift fails,
- executor performs the staged bytes,
- auto-policy constraints and daily reservations,
- audit/notification events.

Scope-edit tests also cover compare-and-set behavior so stale approvals cannot
clobber newer authority.

## LiveView tests

Use stable DOM ids and outcome assertions through
<code>Phoenix.LiveViewTest</code>/<code>LazyHTML</code>.

Do not assert raw HTML strings. Prefer:

- <code>has_element?</code>,
- <code>element</code>,
- <code>render_change</code>,
- <code>render_submit</code>.

Lists use streams where appropriate. A LiveView that reloads on high-fanout
PubSub must coalesce reloads.

### Upload harness caveat

LiveViewTest uses one UploadClient for a multi-entry selection. Consuming the
first entry can close sibling channels, unlike real browsers. Verify:

- selection preflight cap,
- first-entry consume-on-progress,
- browser behavior for full batch draining.

Do not redesign the production uploader around this test-harness limitation.

## Insights tests

Use injected feature sources to provide deterministic bounded matrices.

Cover:

- declared factor/outcome directions and lags,
- wake-day alignment,
- missing values not becoming zero,
- minimum full/training/holdout pair and binary-group counts,
- temporal spread, cardinality, and source-identity readiness,
- rank/calendar adjustment and AR(1) prewhitening,
- deterministic circular-shift maximum-statistic family-wise inference,
- training selection versus newest-91-day holdout confirmation,
- explicit hit/comparable-miss/contradiction/not-evaluable decisions and rejection
  funnels,
- deterministic IID, AR(0.9), random-walk, common-trend, annual-seasonality,
  planted-effect, and multi-hypothesis calibration gates,
- canonical/diagnostic and authoritative/non-authoritative persistence isolation,
- durable receipt coalescing, retry reconciliation, and privacy-safe failures,
- 91-day robust confirmation, two 28-day-separated comparable misses, pending
  direction contradiction, and legacy-v1 adoption,
- owner preference/evidence separation and optimistic stale-write refusal,
- aggregate-only Trust Ledger rendering, truthful empty/error/receipt states,
  revision-aware paging, and Undo,
- worker enqueue instead of synchronous LiveView scans.

The bounded CI calibration uses deterministic acceptance criteria and can be
expanded with <code>PATTERNS_V2_CALIBRATION_TRIALS</code> for release probes. It
is a regression suite over named synthetic nulls, not a claim that all
real-world confounding is eliminated.

## Full-history Health migration tests

Provider-neutral Health changes use a deterministic offline replay across the
allowlisted Health, Food, Mood, Music, Environment, and Triggers stores. It
compares the existing Inspector, Timeline, Insights, and condition-trigger
surfaces before and after additive migration, runs WHOOP and Withings backfills
three times, and independently checks normalized integrity, catalog semantics,
event suppression, and compatibility hashes.

The production-shaped variant is a default-inactive, networkless Compose job.
Tests pin its read-only source mount, private tmpfs, non-root/capability boundary,
fixed database allowlist, WAL-aware SQLite snapshot, physical credential
scrubbing, source byte stability, static failure codes, proved tmpfs capacity,
and phase-local cleanup while baseline and candidate copies are processed
sequentially. Its operator wrapper also rejects dirty candidate trees and binds the
built image label, internal provenance stamp, and expected revision. Only
aggregate reports may leave the job. A replay pass applies to the captured
database set and exact candidate revision; it is not proof of provider network
behavior or cross-repository atomic snapshot timing.

## Beeper CRM bridge tests

Synthetic server fixtures pin the closed chat-batch, preflight, and writer-lease
schemas. Preflight domain and HTTP tests cover exact contract disclosure, new-
and known-lane sequence lookup without state creation, no identifier echo,
HMAC/storage failure, authentication before parsing, alternate methods, the
4,096-byte raw-body ceiling, and its independent 64-request/minute per-IP budget
for two probes across all 32 supported lanes. Writer-lease tests cover first
claim, renew, release, same-holder natural-expiry recovery, different-holder
takeover with a higher epoch, old-client compatibility before fencing, inert
legacy writes afterward, exact duplicate acknowledgment before fence validation,
lower-epoch overwrite refusal, and the independent 4,096-byte and
30-request/minute limits. Batch tests retain their 512,000-byte raw-body and
120-request/minute limits, atomic sequencing, exact replay, cumulative capacity,
and content-canary rejection. Console coverage keeps all three HTTP routes
outside the MCP Registry, labels preflight as non-mutating rather than
write-only, and pins the privacy-safe lease status plus revision-bound
fresh-passkey release path.

Stored-token recovery tests pin <code>beeper.ingest_token</code> as the sole
recoverable catalog key. Core coverage excludes environment fallbacks until
exact-value import, proves the PendingAction and durable outcome are value-free,
requires trusted fresh-passkey execution context, and exercises exact-revision
drift, wrong session, disconnected origin, expiry, capacity, restart, replay, and
atomic one-use redemption. Console coverage distinguishes stored, env-only, and
unset rows; rejects zero-passkey and forged nonrecoverable events; keeps the
token out of HTML, LiveView events, pending rows, outcomes, audits, flashes, URLs,
and uniform failure bodies; and verifies authenticated CSRF-protected POST-only
redemption, disabled route logging, and no-store headers. A manual browser smoke
pass should cover same-session Approve later with the original Settings tab still
open, origin-only capability delivery, explicit clipboard action, the
resume-aware 30-second copy deadline, clipboard-failure retry before expiry, and
cleanup after copy, dismissal, navigation, or hook destruction. Browser-suspend
heap erasure remains a documented best-effort boundary. Native Swift tests
continue to prove that neither saved Keychain credential is rehydrated into the
app UI.

Preflight sequence results are advisory. No fixture may normalize away a
conflict by renumbering, editing, or discarding an existing durable outbox.

The macOS 14+ client includes a Swift 6 package and a real Xcode application
target. From the repository root, run:

<pre><code>swift build --package-path clients/beeper_bridge -Xswiftc -warnings-as-errors
swift test --package-path clients/beeper_bridge -Xswiftc -warnings-as-errors

export BEEPER_DERIVED_DATA="$(mktemp -d "${TMPDIR:-/tmp}/beeper-bridge-derived.XXXXXX")"
xcodebuild \
  -project clients/beeper_bridge/UmbrellaBeeperBridgeApp.xcodeproj \
  -scheme UmbrellaBeeperBridgeMacApp \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -derivedDataPath "$BEEPER_DERIVED_DATA" \
  CODE_SIGNING_ALLOWED=NO \
  CONFIGURATION_BUILD_DIR="$BEEPER_DERIVED_DATA/Build/Products/Release" \
  build
</code></pre>

The Xcode target emits <code>UmbrellaBeeperBridgeApp.app</code> with its property
list and privacy manifest. CI checks the exact file set, declared entitlements,
Release settings, and that the <code>CODE_SIGNING_ALLOWED=NO</code> artifact has
only a linker-generated ad-hoc signature, no Developer ID team, no sealed
resources, and no effective entitlements. This is not signing, notarization,
installation, distribution, or production-activation evidence; those checks
apply to the exact signed release artifact and controlled canary. The umbrella
precommit does not invoke Swift or Xcode, so run all three commands locally for
bridge changes. The independent <strong>Beeper Bridge CI</strong> workflow runs
them in its macOS 15 <code>beeper_bridge</code> job. Web/MCP validation, Wiki
publication, and deployment remain separate and do not allocate a macOS runner
for an unrelated change.

That unsigned gate checks the literal single Keychain access-group declaration
<code>$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)</code>. It cannot prove
the build-setting expansion or provisioning-profile authorization. The exact
signed release must expose exactly one expanded default group in its effective
entitlements and pass a synthetic data-protection Keychain
add/read/update/delete canary without <code>errSecMissingEntitlement</code>
(<code>-34018</code>). The canary must delete its item and must never use or print
either bridge bearer.

The Swift fixtures prove content-shaped chat/message fields are not re-encoded;
stable account derivation refuses ambiguous routing accounts; direct-peer proof
requires a complete two-person participant set, accepts one explicit self flag
when account and participant self-ID formats differ, and rejects conflicting
self/peer evidence; sender direction uses the explicit flag only when consistent
with the proven peer and otherwise falls back to exact IDs; replay, deletion,
revision races, exact outbox bytes, frozen writer fences, immutable superseded
bytes with split replacement coverage, coverage and daylight-saving behavior fail
closed; and retry/origin parsing remains bounded. Transport fixtures directly
cover a streamed overrun without declared length, redirect refusal, reserved
path/cursor encoding, opaque cursor acceptance without character-set inspection,
the shared 4 KiB UTF-8 cursor bound, fail-closed CRM status classification, JSON
content type, receipt-status agreement, exact writer-lease request/response, and
frozen writer-fence headers. Security
fixtures cover the build-bound single default Keychain access-group declaration,
device-only Keychain query attributes, authenticated encryption, tamper and
missing-key recovery, initialized-state evidence, pre-decryption size bounds,
installation-before-state and unused-key startup cases, HMAC-keyed chat
locators, version-1 to version-2 migration that preserves legacy pending bytes
without inventing a fence, empty-outbox-only key rotation with its replacement-key binding across
both reset crash windows, retained installation identity, private file modes,
backup exclusion, and the single-process lock.

<code>ApplicationHostTests</code> pins the application coordinator: fresh and
configured state stay disabled without the one explicit loopback-risk consent;
server writer coordination is mandatory; credential rotation
quiesces and requires re-enablement; a destination reset cannot discard a
pending exact-byte outbox; overlapping runtime triggers coalesce; unauthorized
failures stop periodic scheduling and publish only a sanitized code; credential
validation names the rejected Beeper or CRM field (including a trailing line
feed) before any credential write; pair rotation rolls both values back after a
second-write or exact-readback failure and fails closed if rollback cannot be
verified; a durable pending-update witness blocks restart and activation until a
fresh pair or complete clear is verified; and monotonic revisions prevent
delayed status updates from regressing the UI. The native host observes startup,
a response-driven writer-lease heartbeat independent of the 15-minute cadence,
standby without synchronization, takeover-triggered synchronization, wake,
restored network, manual runs, and bounded retries;
reconciles desired and actual <code>SMAppService</code> state; acquires the
application lease before configuration; never rehydrates credential fields; and
renders only aggregate status. A deferred-history report remains
<strong>Active</strong>, exposes only an aggregate count and static diagnostic,
keeps automatic scheduling enabled, and clears both values after a clean run or
a standby, failure, or disable transition. The timestamp is labeled
<strong>Last completed sync</strong>, including for a completed partial run.
<code>BridgeAppViewStateTests</code> pins all seven
human phase labels including Standby, readable error labels, and menu status
presentation; proves the primary Bridge Enabled switch reflects
<code>status.enabled</code>, requires the fresh loopback acknowledgement before
enabling, and can disable without it; and proves failed saves retain both credential drafts for correction while
Settings remains open,
successful saves clear them, and dismissal clears any remaining drafts. The
fixed credential-pair mask used by both rows takes only aggregate
<code>status.configured</code>, and its <strong>Stored</strong> representation is
independent of synthetic bearer contents and length. The presentation layer
never inspects individual Keychain slots or receives saved bearer bytes;
replacement fields remain empty until a new draft is entered. The newest
operation error still takes presentation precedence without hiding the separate
sync diagnostic. Dismissal also resets the loopback-risk acknowledgement.

Sync-engine fixtures drive one complete account/chat/message through writer
lease, preflight, exact fenced batch, receipt, and encrypted-state reload. They
prove lease acquisition precedes source reads; standby performs no source read
or upload; deactivation attempts release; a new epoch forces bounded full
reconciliation; and legacy pending bytes are either duplicate-acknowledged
unchanged or quarantined immutably until all current-epoch replacement coverage
is accepted. Raw-JSON source canaries are
also proven absent from the narrow DTO projection, decrypted and encrypted
state, durable outbox, captured CRM request, and local status. The suite pins
byte-identical retry before new source capture, due-time gating, an explicitly re-observed
deletion within the rolling newest-to-older reconciliation pass, timezone-drift
refusal without state change, and destination mismatch before any preflight
disclosure. The default overlap is 30
days and shares the per-chat message cap. It is not evidence that omissions or
older historical mutations are discoverable.

It also proves a mismatched state key fails before source or CRM access and
that a stale pre-reset engine fails before either boundary while a replacement
engine activates, and that two engines cannot acquire the canonical lock file.
The standard policy fixture traverses 101 message pages successfully and pins
500 as both the default and maximum per-chat run budget. A separate small-budget
regression proves incremental, reconciliation, the exact compatibility retry,
and a resulting history rebase share that one 500-page and 50,000-message
per-chat budget. Exhausted chat/message page budgets, absent or empty required
continuation cursors without a usable message-sort-key fallback, over-4-KiB
cursors, and exact-byte cursor cycles assert the exact static
<code>chat_page_capacity</code>/<code>message_page_capacity</code>,
<code>chat_cursor_missing</code>/<code>message_cursor_missing</code>,
<code>chat_cursor_capacity</code>/<code>message_cursor_capacity</code>, and
<code>chat_cursor_stalled</code>/<code>message_cursor_stalled</code> codes
without persisting the failing account's in-progress crawl or aggregation.
Dual-contract fixtures prove that a non-empty explicit directional cursor is
preferred, while an absent or empty message cursor falls back to provider-order
<code>message.sortKey</code>: the first item for a fresh initial newest
checkpoint, and the last item for continuation or the newest checkpoint of an
<code>after</code> page. Empty pages outside the exact compatibility shapes below
that still require a checkpoint or continuation report
<code>message_cursor_missing</code>. Dedicated fixtures pin both recovery
families. Any page of <code>incremental_after</code> with a bounded request
cursor, empty <code>items</code>, <code>hasMore=true</code>, and both response
cursors absent or empty repeats the identical List Messages request once. A
progressing retry continues normally. A repeated first-page anomaly starts one
unanchored List Messages rebase at the 365-day <code>historyStart</code>, never
message Search. A repeated later-continuation anomaly retains the latest validated
checkpoint and proceeds to rolling reconciliation. Fixtures prove that earlier
messages survive, reconciliation does not duplicate counts or expand to full
history, and exhausted shared budgets prevent partial persistence or uploads.
Any page of unanchored <code>initial_history</code> or
<code>reconciliation_before</code> with the same
response shape repeats its exact request once: page zero requires nil cursor and
direction, while later pages require a bounded cursor and <code>before</code>
direction. If the retry also has the anomaly, only that chat is deferred without
a new or fabricated locator, checkpoint, aggregate mutation, or new batch;
healthy chats continue. The next run retries from the previously committed state,
starting unanchored only when there is no saved checkpoint. Fixtures prove
recovery on the next run is duplicate-free, an existing locator survives a
deferred history rebase, writer reconciliation remains required, and a partial
same-peer/day aggregate cannot be published while that peer has a deferred chat;
unrelated peers still publish. A terminal empty rebase retains
the stored newest cursor. With no pre-existing outbox, page-budget and final
rebase cursor failure fixtures prove that the in-progress crawl, new
aggregates/checkpoint, and new CRM batch are neither persisted nor submitted.
An explicit over-4-KiB cursor reports
<code>message_cursor_capacity</code> instead of falling back. Explicit cursors
and fallback sort keys share the 4 KiB UTF-8 bound and exact-byte cycle
protection. Fixtures also prove that source cursors are neither rejected nor
normalized because of their character set. A count-bound fixture separately asserts
<code>message_count_capacity</code>; the closed source-crawl code family also
includes <code>chat_count_capacity</code> and
<code>message_index_capacity</code>, while <code>state_capacity</code> remains the
generic durable-state/batch/file code. An ambiguous bot chat is skipped without
aborting a valid chat in the same account.

<code>CursorDiagnosticsTests</code> owns the failure-only cursor diagnostic contract.
Each thrown <code>message_cursor_missing</code>,
<code>message_cursor_capacity</code>, or <code>message_cursor_stalled</code> must
produce exactly one record with <code>event=message_cursor_failure</code>; the
closed <code>pass</code> values <code>initial_history</code>,
<code>incremental_after</code>, and <code>reconciliation_before</code>; the
closed <code>site</code> values <code>checkpoint</code> and
<code>continuation</code>; zero-based <code>page_index</code>;
<code>item_count</code>; boolean <code>has_more</code>; and five cursor-shape
fields.
The <code>request_cursor</code>, <code>oldest_cursor</code>,
<code>newest_cursor</code>, <code>first_sort_key</code>, and
<code>last_sort_key</code> values must each be exactly <code>missing</code>,
<code>empty</code>, <code>present_bounded</code>, or
<code>over_capacity</code>. Successful cursor handling, a successful
compatibility retry, a deferred history or reconciliation, and a successful history
rebase produce no record through this path. If that automatic rebase ends in a
cursor failure, exactly one record
describes the final failure with <code>pass=initial_history</code>; the fixture
also proves that the failed recovery's new state and CRM batch remain
uncommitted. Unrelated failures remain silent. Hostile synthetic fixtures prove
that the diagnostic message contains
no raw cursor, ID, token, URL, content canary, payload fragment, or
provider/message timestamp canary. The production OSLog sink remains fixed to
subsystem
<code>dev.umbrella.beeper-bridge</code> and category
<code>sync-diagnostics</code>.

## Apple Health companion intake tests

Apple intake uses synthetic version-1, version-2, and version-3 companion batches; personal
HealthKit data and Apple XML exports are not repository fixtures. Focused domain
tests pin one logical Apple connection versus pseudonymous installation transport
lineage, device presence versus UDI hashing and discarded local ids, and hashed
bounded <code>ExternalUUID</code> lineage conflicts. Quantity cases cover required
counts, missing-timezone evidence dates, equivalent UTC and offset timestamps,
bounded count and sync-version integers, controlled mappings, and SDNN versus
RMSSD.

Version-2 cases pin exact ordered condensed quantity series, containment in the
parent interval, count equality, its compatibility-only 5,000-point bound, the 3,000-activity workout
bound, the client's 800 KB encoded-record ceiling, and the normalized core's
independent 1 MB envelope ceiling. They also cover raw sleep-category evidence
and raw-sleep tombstones. A single-sample version-2 quantity with neither series
nor <code>raw_time_zone</code> evidence normalizes identically to version 1. A
version-1 condensed quantity may be
enriched once with its version-2 series at mapping version 2 without changing
the immutable source revision; divergent series evidence fails closed. More
generally, a version-1 object can gain version-2 evidence while retaining its
source identity and immutable source revision. Unknown or non-IANA optional
Apple metadata timezones remain bounded 80-byte <code>raw_time_zone</code>
evidence in wire versions 2 and 3 while canonical <code>time_zone</code> stays absent and
alone controls projection. Wire version 1 rejects <code>raw_time_zone</code>; a
composed sleep session's required primary timezone remains strict.

Version-3 cases replace inline condensed series with a
<code>chunked-v1</code> reference and the static authenticated
<code>PUT /health/apple/series/chunks</code> path. Focused tests ingest 5,001
points without a semantic point cap and pin 2,000-point/512,000-byte chunks,
contiguous offsets and indices, global ordering and containment, whole-series
hashing, idempotent retries, transport-prefix proof, tombstones, and evidence-only
normalization. They also pin atomic 413 per-series staging quota, retryable 429
source capacity with <code>Retry-After</code>, explicit 409 cursor-reset signals,
whole-series admission reservation, final-chunk validation before successful PUT,
multi-lane progress through bounded capacity, seven-day bounded pruning of stale
unbound staging or validated evidence, and hashing outside the short
compare-and-finalize write transaction. Version-1/version-2 accepted rows
and persisted companion batches remain compatibility cases rather than being
rewritten.

Workout tests pin required predecessor <code>base_revision</code> (zero on first
delivery), server-owned content-hash revision allocation, stale-predecessor
recovery, a 409 for historical content with a stale or unconfirmed predecessor,
and intentional A→B→A reversion as a newly allocated head only when A names the
current B head as predecessor. They also pin
<code>not_collected</code> for absent totals,
<code>all_statistics</code>, and per-<code>HKQuantityType</code>
<code>statistics_for_quantity_type</code> provenance (with the ambiguous old
spelling rejected), finite totals, contained non-overlapping activity partitions
with allowed gaps,
heterogeneous <code>other</code> mapping, and refusal to invent ambiguous labels.
Sleep tests pin the same predecessor handshake, the in-bed parent, server-owned
recomposition, gap-aware duration and efficiency, lineage, wake-day,
daylight-saving, and overlap semantics. They also pin that a syntactically valid
future stage remains <code>unmapped</code> evidence and blocks duration/efficiency
while preserving in-bed duration, whereas an in-bed pseudo-segment is invalid.
Adapter coverage also checks immutable quantities, terminal parent tombstones,
rejection of every new later upsert,
exact accepted-batch retry after deletion, omission without deletion,
accepted-versus-projected receipts, queue-handoff repair, no fuzzy deduplication,
and no legacy-table writes. Edge tests cover the bearer, installation header,
pre-parser authentication, ordinal-only revision acknowledgements and conflict
hints without UUIDs or Health values, retryable 503 receipts with the same
bounded acknowledgement shape, parameter-log suppression, conflicts, and the
disabled route, the static series path without identifiers, and stable
409/413/429 status mapping. Release wiring tests keep the token optional and out of the
isolated replay job.

The native iOS target has separate contract, credential, bounded HTTP transport,
durable state, and sync-engine tests. From
<code>clients/apple_health_companion</code>:

<pre><code>xcodebuild -project UmbrellaHealthCompanion.xcodeproj \
  -scheme UmbrellaHealthCompanion \
  -configuration Debug \
  -destination 'generic/platform=iOS Simulator' build

xcodebuild -project UmbrellaHealthCompanion.xcodeproj \
  -scheme UmbrellaHealthCompanion \
  -destination 'platform=iOS Simulator,name=&lt;installed-simulator-name&gt;' test
</code></pre>

The Swift suite pins version-3 encoding, persisted version-1/version-2 transport
compatibility, fail-closed false activation for fresh/legacy state, local
authorization without capture/upload, background setup before explicit
activation, observer gating on activation plus credential, durable multi-page
drain before observer completion, destination canonicalization and protected
state binding, same-endpoint token rotation, reset refusal while any outbox is
nonempty, safe pause with retained synchronization state, atomic concurrent
lane/capture updates, FIFO outbox parts, manual requeue of an unchanged
technically permanent batch, captured versus acknowledged anchors, deferred and
retryable receipts, tombstones, mutable-composite-only local revision state, and
stale workout rereads. File-spool and transport cases cover
1,999/2,000/2,001 and 100,001 points, checksums, changed/crash replay, protected
local capacity (240 MB or 19,000 chunks per series, 480 MB total, 100 series), no
anchor/outbox advance on capacity failure, a durable cursor across relaunch, a
121-chunk rate-limit resume, 409 prefix/parent reset, pause between requests,
accepted/tombstoned and orphan-deletion cleanup, and fail-closed destination
reset cleanup. Composite conflicts are separate: generic requeue cannot
release them; the user-confirmed local-successor flow rereads HealthKit, requires
unchanged content, applies the expected base, and requires a fresh confirmation
after another 409. It compiles the HealthKit bridge but does not prove real
authorization, observer wakeups, protected-data recovery, quantity-series
expansion, or background delivery. Those remain signed physical iPhone gates.

The token stays unset until an on-device fixture and controlled companion canary
exercise per-store/query-lane anchors, workout activity partitions, quantity
series and raw sleep, temporary deletions, predecessor recovery including
A→B→A, multi-page observer drain, destination binding, token rotation,
empty-outbox-and-cleanup-only reset, separate technical requeue and confirmed
composite-successor handling, queue-failure retry, and app/device lifecycle. The
first nil-anchor query after explicit
activation has no time predicate and can export the complete accessible history,
so use a controlled non-production destination unless that import has been
explicitly approved. The shared bearer has no pairing or per-installation
revocation, and the app does not poll accepted receipts for later projection
completion; the build is therefore manual-canary only.

The physical-device gate first runs the local authorization action without a
credential and proves no page or request is produced. Saving the credential must
leave transfer inactive across relaunch/foreground. Only the labeled activation
action may enable background delivery and begin the full-history import. Pause
must suppress observer and automatic attempts while preserving credentials,
anchors, mutable-composite revisions, terminal objects, and pending batches for
explicit resume. The signed-device gate also proves that observer completion
follows durable capture of every page currently available, token rotation
preserves the bound destination and state, destination mismatch fails closed,
reset cannot discard pending, quarantined, or not-yet-cleaned series evidence, and manual requeue
preserves exact batch identity and FIFO order for technical failures. Composite
conflicts must remain blocked until the separate user action rereads unchanged
HealthKit content and confirms it against the expected base; another 409 requires
another confirmation. It also confirms the canary requests neither Active Energy
nor Distance read permission and emits no optional workout totals; its records
use <code>statistics_source=not_collected</code>. Totals require follow-up
anchored query lanes and reconciliation.

## Security CI

CI also runs:

- <code>mix assets.deploy</code>, which runs the configured Tailwind and esbuild
  minification and Phoenix digest generation,
- <code>mix hex.audit</code> against Hex's current advisory data,
- a check that the packages, licences, and scopes in
  <code>THIRD_PARTY_LICENSES.md</code> match the locked dependencies and that
  every licence is on the reviewed list,
- Sobelow with a reviewed baseline,
- a coverage floor parsed from the umbrella report,
- a release image build on amd64 and arm64 that boots the container and probes its
  health and Console liveness paths,
- a parallel macOS 15 warnings-as-errors build and test of the Beeper Swift
  package plus an unsigned Xcode Release bundle build and policy inspection.

The production asset gate catches build and digest failures, not browser
behavior. The repository's <code>TESTING.md</code> remains authoritative for
detailed test and CI implementation.

After the test and Tailscale jobs succeed on a push to <code>main</code>, a dedicated
main-only job publishes the exact <code>docs/wiki/</code> revision to the GitHub
Wiki. The job alone receives <code>contents: write</code> and uses GitHub's
short-lived repository token; pull-request jobs remain read-only and never
publish. The production deployment is a sibling job that also waits for the
release image job, so a Wiki failure is visible in CI without granting
deployment authority or requiring a long-lived owner token.

The floor is enforced explicitly because umbrella aggregation does not reliably
honor ExCoveralls' built-in minimum setting.

The domain suite also scans the complete Git-tracked publication tree plus
nonignored untracked candidate files for high-confidence private-data
indicators: non-reserved email addresses, absolute user paths, private-network
hostnames, long credential-shaped literals, non-reserved phone numbers,
street/postal addresses, precise coordinate pairs, owner-like OwnTracks topics,
and sensitive artifact types. Protocol and geospatial tests that require
precise public fixture values are allowed only through the path-specific list in
<code>publication_privacy_test.exs</code>. Add a narrow rationale there rather
than weakening a repository-wide pattern.

## Publishing a public snapshot

The public repository receives file snapshots of reviewed commits. It shares no
history with the repository in which development happens, because that history,
its pull requests, and its workflow logs predate the publication privacy rules.

<code>scripts/export-public-snapshot</code> writes one commit into a new
directory as a single root commit under a chosen public identity and verifies
that the exported tree equals the tree of that commit. It never pushes. The
complete suite, including the publication privacy test, then runs inside the
export before it is pushed to a new, empty repository.

The maintainer procedure, including the repository settings that a push does
not create, is in <code>docs/wiki/README.md</code> in the repository. That file
is not part of the published Wiki.

## Adding a context

1. Add a bounded context module.
2. For state, add a dedicated Ecto repo and generated additive migration.
3. Wire config, runtime path, test sandbox, supervision, and migration priv path.
4. Add tool modules with non-empty supported scopes.
5. Register tools in <code>Mcp.Registry</code> and <code>Mcp.Server</code>.
6. Add new supported scopes to auth metadata.
7. Put outbound HTTP behind a Finch-backed test seam.
8. If sensitive, declare <code>policy/0</code>, submit the effect, and add an
   executor clause.
9. Add domain, tool, scope-gate, and web tests.
10. Update this Wiki's Scope Reference, domain page, Configuration, Persistence,
    and scheduled jobs as applicable.

## Commit discipline

- Use conventional commits.
- Do not mention AI tooling in commits, pull requests, or comments. The project
  is developed with coding agents, and the repository's agent instruction files
  are checked in; this rule concerns commit, pull-request, and comment metadata,
  not those files.
- Do not add tool/session trailers.
- Keep diffs small and reviewable.
- Do not add dependencies unless the change genuinely requires and reviews them.
