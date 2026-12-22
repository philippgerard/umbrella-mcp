# Testing

How the umbrella is tested, how to run it, and what the CI coverage floor does (and
deliberately doesn't) guard. For the architecture itself see [README.md](README.md) and
[AGENTS.md](AGENTS.md). The public contributor summary lives in
[docs/wiki/Testing-and-Contributing.md](docs/wiki/Testing-and-Contributing.md); this file
remains authoritative for repository-level test implementation details.

## TL;DR

```bash
mix test                       # both apps (mcp + mcp_web), SQL-sandboxed
mix coveralls                  # same, with the domain line-coverage report
mix coveralls.html             # writes cover/excoveralls.html
mix precommit                  # compile --warnings-as-errors + deps.unlock --unused + format + test
```

To target one app, file, or test, enter `apps/mcp` first:

```bash
cd apps/mcp
mix test                                      # just apps/mcp
mix test test/mcp/caldav_http_test.exs
mix test test/mcp/caldav_http_test.exs:50     # one test by line
mix test --only foo                           # by tag
```

## Coverage policy

`apps/mcp` is the domain (contexts, tools, auth, approvals, secrets); `apps/mcp_web` is the
HTTP edge (OAuth + `/mcp`) and the Console. CI enforces an 85% domain line-coverage floor.
Treat current test and coverage output as authoritative; do not maintain snapshot counts in
documentation.

## Layout

```
apps/mcp/test/
  mcp/*_test.exs            # one or more files per context + cross-cutting concerns
  mcp/health_whoop_journal_import_test.exs # localized CSV + overlap-safe import
  mcp/tailscale_watchdog_test.exs # Compose wiring + recovery-log classification
  mcp/insights_*_test.exs   # feature matrix, statistics, persistence/lifecycle, tools/worker
  mcp/inspector_*_test.exs  # catalog/query/asset fail-closed and integrity behavior
  support/tool_helpers.ex   # Mcp.ToolHelpers — call a tool's execute/2 directly
  test_helper.exs           # puts every Ecto repo's SQL sandbox in :manual mode

apps/mcp_web/test/
  mcp_web/                  # OAuth, /mcp, Inspector access/content, Console LiveViews
  support/conn_case.ex      # McpWeb.ConnCase — checks out the sandbox, builds a conn
  support/webauthn_support.ex # real test credential + signed WebAuthn assertions
  test_helper.exs

clients/beeper_bridge/
  Sources/                  # Swift 6 bridge core + native macOS menu-bar app
  Tests/                    # pure privacy, contract, aggregation, outbox, state fixtures
```

Every context DB is a separate SQLite repo (`Mcp.Repos.*`). Tests never touch a production
DB file: `test_helper.exs` registers each repo with `Ecto.Adapters.SQL.Sandbox` in `:manual`
mode and each test (or case template) checks out an owner that is rolled back on exit. The
Inspector query tests additionally create isolated temporary SQLite files so they can prove
that Exqlite's `mode: :readonly` rejects writes and that schema drift/unknown identifiers fail
closed at the same boundary used for adopted stores. The SQLite contention test starts two
independent one-connection repos against another temporary WAL database: one holds an
`IMMEDIATE` transaction while the other reaches a terminal `SQLITE_BUSY` under a short
test-only timeout before the writer releases its lock. The test captures the resulting real
Ecto query Telemetry event and checks its error metadata. A separate connection-configuration
probe proves the production five-second timeout reaches a WAL connection without sleeping for
five seconds, while configuration assertions pin every application repo to that timeout and
the shared query Telemetry prefix.

Versioned Zettel document writes are tested at two levels. The sandboxed context test covers
every write guard and reason code, and uses a temporary SQLite trigger to make the real
`(key, version)` unique index refuse an insert, which proves that a lost race for a version
number becomes `version_conflict` rather than an exception. It also pins what the guards
deliberately do not catch (gradual shrinkage, replaced lines, a resend that only copies the
reported version), and that a near miss of the state key cannot be created while a document
that already exists under such a key stays an ordinary writable one. Because the sandbox rewrites
nested transactions to savepoints on one connection, a separate test starts a real Zettel repo
over a temporary WAL file with a four-connection pool: contending writers on separate
connections get exactly one winner per version, and a writer lock held past the retry budget
is reported as `storage_busy`.

Memory upkeep is tested without any integration seam, because the server side is deterministic
SQL and string matching only. `logbook_upkeep_test.exs` covers each worklist category with every
inclusion and exclusion rule, ordering, batch caps and remaining counts, the state cursor
including the first-run window, both lexicon languages with negative examples, agent isolation,
every report reason code, idempotent reviews and the overview. Entries are immutable through
the API, so a test moves one back in time with a direct `UPDATE` on `created_at`; the
2000-entry scan bound is proven by inserting filler rows with one recursive SQL statement.
The lexicon tests also pin what must stay quiet (negated markers, purpose clauses, look-alike
abbreviations) and time a 200,000-character whitespace run after each marker word, because
entries have no length cap and two adjacent whitespace quantifiers backtrack quadratically.
The cursor tests pin that one report advances the cursor by at most one batch, and the overview
test inserts agent values that are not canonical slugs directly, as an adopted store could hold
them.
The size bounds have their own groups. One agent with sixty entries of about 5,000 characters and
a full-size state document must get a worklist whose JSON encoding stays under 60,000 bytes with
every pending kind present, and a loop that reports each handed-out batch must drain that agent
in exactly thirty rounds without ever seeing the same batch twice. The excerpt tests place the
lexicon wording at the start, in the middle and at the end of a long entry, put umlauts, a
combining mark and a four-byte symbol before it, and pin the exact window, `content_chars` and
`content_from_char`, an entry of exactly the excerpt length, and candidates computed from the
whole entry. The state budget tests cover a batch that stops before the budget, one that fills
it exactly, an oversized first entry (cut, continued with `logbook.get`, batch of one), and
`cursor_beyond_batch` for the first id past the size-limited batch. Two entries pin the SQL
measure: one that holds a NUL character, which SQLite's `length()` would count only up to that
character, and one of combining characters, which SQLite counts higher than `String.length/1`.
The byte bound has its own group: a state entry of 14,000 joined symbols that fits the character
budget but not its bytes is cut by bytes and read on through `next_from_char`, an entry whose
last character carries 100,000 combining marks is cut on all three lists and still drained by
one report, a cut state entry that starts with such a character states `omitted_bytes`,
many-byte entries count with their bytes towards the budgets, an excerpt whose bytes run out
before the wording starts at the wording, and a candidate snippet and an inlined state document
stay within the same bytes per character.
Test text that needs a multi-byte symbol writes it as an escape sequence, so the source files
hold no such literal.
The `logbook.get` size tests in `logbook_test.exs` cover the budget with `not_returned`, the
continuation call, an oversized multi-byte entry read to the end through `from_char` and
`next_from_char` and joined back to the stored content, every `invalid_from_char` case, an
offset past the end, another agent's long entry staying `missing` without changing the result,
and the unchanged shape of a small request. The byte bound tests read an entry of many-byte
characters in parts of at most 96,000 bytes, leave out an entry that fits the character budget
but not the byte budget, and read past a single character of 200,001 bytes, which is shortened
and marked with `omitted_bytes`. The helper tests pin `text_size/1`, `text_part/3` and
`cut_content/4` directly.
The `logbook.search` size tests sit in the `search_bounded/3` group of `logbook_test.exs`. They
cover long hits returned as excerpts around the query term with the exact window, `content_chars`
and `content_from_char`; hits that fit whole before the excerpts begin; short hits staying whole
and unmarked, including one of exactly the excerpt length next to one that is a character longer;
twenty long hits that fill the budget exactly; `not_returned` past the twentieth hit, its absence
with the default limit, and a short hit still returned behind one that was left out. Three
tests pin the edges of the rule itself: a lone hit of exactly 24,000 characters is whole and one
of 24,001 is an excerpt; a twenty-first hit of 700 characters is left out when 500 are left; and
with one long hit ahead of 99 short ones, room is held back for nineteen of them only, so the
long hit is whole. Rank order is compared with `Logbook.search/3`, and where a test needs a
fixed order it writes entries of equal word count, which rank by the number of term occurrences
alone. A mixed-length test checks
the properties as a whole: every hit is returned or named, none of the first twenty is left out,
and the returned text stays within both bounds. The excerpt position tests cover a query that
only matches through stemming or ignored diacritics (excerpt from 0), a term inside another
word, a term too long to compile into an expression, queries made of regular-expression
metacharacters, upper-case umlauts after multi-byte text, and an underscore term. They also pin
how the terms are derived: a term of underscores only is ignored, a seventeenth term neither
places the excerpt nor is required by the search, and of an underscore term only the first eight
parts are looked for. A term of thousands of parts over repetitive text still returns its hit as an
excerpt; the group has no timing assertion. A query of `AND`, `OR` or `NOT` is checked against
`search/3`, `search_bounded/3`, `search_all/2` and the tool: the words are searched as words and
nothing raises. The byte tests
use entries of joined symbols that fit the character budget but not 96,000 bytes. Further tests
pin the limit cap of 100, the link flags on excerpts, and that `search/3` and `search_all/2`
still return full text for in-process callers such as `Mcp.Knowledge`.
`logbook_tools_test.exs` runs the search tool over thirty entries of 30,000 characters and
requires the JSON result to stay under 30,000 bytes, then reads an excerpt and a left-out match
whole through `logbook.get`.
`logbook_upkeep_tools_test.exs` covers the wrappers, including the `zettel:read` gate on
document content, and the two trigger metrics are tested in `triggers_metrics2_test.exs`. Both
upkeep test files check out the Logbook and Zettel sandboxes, because the worklist reads the
current-state document.

Web telemetry tests pin the exact terminal-busy classifier, the configured-repository
cardinality bound, cumulative absolute-count updates, current dashboard-history snapshots,
and clean handler detachment across supervised restart.

## Offline full-history Health replay

`mcp.health.replay` is the developer-only gate for testing a Health migration
against a scrubbed snapshot without starting the umbrella application. Run it
inside `apps/mcp`:

```bash
MIX_ENV=dev mix mcp.health.replay \
  --input ./tmp/health-replay-snapshot \
  --as-of 2026-08-01T12:00:00Z \
  --timezone Etc/UTC
```

The input directory contains self-contained SQLite backups named `health.db`,
`foodlog.db`, `mood.db`, `music.db`, `environment.db`, and `triggers.db`. Create
each backup with SQLite's online backup mechanism. Inside the production
boundary, remove the Health OAuth token, OAuth-state, and refresh-state rows
from a disposable scratch copy, then rewrite that copy into a new transfer file
with `VACUUM INTO`. A SQL `DELETE` alone is insufficient because credential
bytes can remain in SQLite free pages or slack space. Verify the five credential
tables are empty in the rewritten file, freeze the completed snapshot directory,
and transfer only that directory. Copying a live main database file without its
WAL is not a valid snapshot, and the live `/data` directory must never be used as
replay input. Never put a snapshot in the repository.

The command rejects symlinks, SQLite sidecars, malformed databases, and retained
Health provider credentials. It hashes the input before and after the run,
captures and removes a private baseline copy before creating the private
candidate copy, migrates only the candidate, runs both provider backfills three
times, and removes each temporary copy on every handled terminal path. An
uncatchable kill or OOM instead relies on removal of the one-shot container and
its private tmpfs. Provider adapters, HTTP seams, Oban, trigger actions, and the
MCP application stay stopped. Emitted
Health events are captured only through their
code-owned topic disclosures and are never queued or executed.

The bounded JSON result reports schema/integrity checks, backfill outcomes,
event counts, and parity for the existing Inspector, Timeline, Insights, and
Health-backed condition-trigger reads. It contains no paths, row values,
external ids, account ids, raw hashes, dates from the dataset, or provider
payloads. A passing replay proves deterministic migration/backfill behavior and
compatibility for that snapshot under the same candidate code before and after
its additive migration. It is not an old-code-versus-new-code golden test, and
the catalog audit proves typed validity rather than that every raw provider field
selected the intended catalog metric. Review the reported unmapped-field counts
separately. It does not simulate provider networks, concurrent production
writers, a process failure in the post-commit trigger window, or a future
canonical-consumer cutover. The current implementation materializes bounded
consumer windows and normalized tables in memory; use streaming digests and an
incremental Inspector capture before applying it to Apple-scale sample history.

Prefer this ephemeral, one-run environment over a long-lived staging database:
it gives every risky data migration a production-shaped rehearsal without
creating another durable copy of personal Health data. Snapshot acquisition and
destruction remain explicit operator steps; the replay task never reaches into
production itself.

### Isolated production-volume replay

The default-inactive Compose profile `health-replay` performs the same gate
inside the production infrastructure without transferring a database copy. It
is a separate Mix-capable image target, not an `exec` in the running umbrella
container. Build it from an exact clean, reviewed candidate revision and invoke
it from the existing Compose project context so `umbrella-data` resolves to the
already deployed volume. The operator wrapper refuses dirty or changing
worktrees, builds the revision-tagged image, verifies its revision label, and
passes the same expected revision to the in-container guard:

```bash
scripts/run-health-replay \
  --project-name <compose-project> \
  --as-of 2026-08-01T12:00:00Z \
  --timezone Etc/UTC
```

`--project-name` is mandatory and must be the exact existing deployment
platform Compose project name. The wrapper passes it to every Compose command;
it never relies on the checkout directory or an ambient default to resolve the
production volume.

The profile has no dependency on, and never restarts, the live application. Its
production volume is mounted at `/source` read-only. It has no network namespace
beyond loopback, receives no service credentials, runs non-root with every
capability dropped and a read-only root filesystem, and can write only to an
8-GiB private `/work` tmpfs. The runtime guard proves that mount's size as well
as its hardened flags. `HOME`, Mix, Hex, SQLite temporary state, and Erlang crash
output are also confined there or discarded. The job refuses to start if the
exact mounts, network interfaces, empty host swap table, or expected image
revision cannot be proven. A fixed two-hour wall-clock limit terminates a stuck
snapshot so it cannot pin production WAL growth indefinitely.

Each of the six allowlisted live databases is materialized with `VACUUM INTO`
through a normal read-only SQLite connection, which includes committed WAL
state without marking a changing database immutable. Health is copied first to
private scratch space, its five credential tables are deleted transactionally,
and a second `VACUUM INTO` produces the credential-free final file. Table
emptiness, byte-level credential-canary tests, `quick_check`, sidecar absence,
and frozen file modes guard that boundary before the ordinary replay sees it.
Only the aggregate replay JSON leaves the container. Baseline and candidate are
materialized sequentially, never coexist, and are removed phase by phase; the
captured snapshot and any remaining working copy disappear with the tmpfs on
success, failure, or container removal.

The fixed capacity gate currently accepts at most 3 GiB of combined final
snapshot database bytes. Snapshot plus one sequential replay copy may therefore
use at most 6 GiB, reserving 2 GiB in the 8-GiB tmpfs for SQLite journals, index
and temporary state, Mix state, and candidate growth under the 10-GiB container
memory limit. The one-shot job carries the highest OOM adjustment so host-wide
memory pressure prefers terminating replay over the live application. A capacity
failure is a hard stop, not permission to spill to disk.
The six SQLite backups are individually
consistent but are acquired sequentially, so they do not represent one atomic
cross-repository instant. Baseline and candidate use the same captured set,
which is sufficient for migration parity; cross-store temporal consistency is
not independently proven.

This job is a manual pre-deploy gate; the current CI deployment workflow does
not invoke or attest it automatically. Do not push the candidate to `main`
merely to make the runner available, because the normal CI path may deploy and
migrate that revision first. If the deployment platform cannot launch one-shot
Compose services, use an explicitly authorized operator terminal in the
existing project context or a separately isolated temporary job wired to the
existing volume read-only. Until that run returns a passing report for the exact
candidate image, rollout remains blocked.

The passing report attests one exact Git revision. Release that same commit by
fast-forwarding an unchanged `main` with a lease; do not squash, rebase, amend,
or merge another commit after the replay. Any different final revision requires
another production-volume replay before deployment.

## Beeper CRM bridge

Server fixtures use only reserved synthetic participant identifiers and
unmistakable content canaries. `crm_chat_preflight_test.exs` pins the exact
closed request/response contract, new- versus known-lane sequence lookup,
non-mutation, no identifier echo, and fail-closed HMAC/storage behavior.
`crm_chat_activity_test.exs` additionally pins destination-wide lease acquire,
renew, release, expiry takeover, same-holder recovery, monotonic epochs, legacy
compatibility before first claim, fence enforcement afterward, exact duplicate
acknowledgment before fence validation, and lower-epoch overwrite refusal.
`beeper_writer_approval_test.exs` binds forced release to the reviewed revision
through its dedicated executor. The web controller suite drives all three
Beeper routes through the real endpoint. It proves that the shared bearer is
checked before JSON parsing and the controller then requires exactly one
installation header, that preflight and writer
lease reject unknown/content-shaped keys, that alternate methods fail before
parsing, and that preflight's 4,096-byte raw-body and 64-request/minute per-IP
budget covers two probes for each of 32 supported account lanes while remaining
independent from the batch route's 512,000-byte and 120-request/minute limits and
the writer-lease route's 4,096-byte and 30-request/minute limits.
Console coverage pins the Router-owned unique nine-route HTTP Intake catalog,
keeps it outside MCP counts and search, and verifies that compact endpoint rows
start closed and reveal their bounded purpose on demand. It also keeps the
write-only versus non-mutating distinction visible and labels Apple scan status
as an unverified claim carrying no Health values. Focused Data Sources and
approval-component tests keep lease status privacy-safe, stage no installation
or grant identifier, preserve the exact pending row through Approve later, and
fail release closed on revision drift.

The dedicated CRM Console workspace has focused context and LiveView coverage.
`crm_workspace_test.exs` pins the strict all-or-error CardDAV boundary, the
success-only snapshot reuse across directory and detail reads, explicit
fresh-read bypass, successful CardDAV-write invalidation,
single-flight misses, generation-safe invalidation, failure non-caching, and the
configurable provider deadline failing every waiter, rejecting a late result,
and permitting a clean retry. It also pins the private unique UID-to-href target
resolver against the same cache generation, including uncapped-source, duplicate,
unsafe-locator, configuration-rollover, invalidation, forced-read, and
public-projection privacy boundaries. It pins the maximum 5,001-contact
allowlisted in-memory snapshot, the unknown-not-absent detail result beyond that capacity,
the 5,000-row directory
source-bound lower-bound state, exact total versus lower-bound reporting,
100-row maximum pages, submitted search beyond the first page, and the
server-side All/CRM/CardDAV source selection before search and paging. Its source
fixtures prove that a contact present in both sources appears in both filtered
views, CRM-only avoids the CardDAV provider, CardDAV-only failure is unknown
rather than exact zero, All failure is a lower-bound local fallback, and invalid
source values fail closed. The suite also covers neutral nameless-contact
projection. Contact-field coverage checks
the allowlist, exact unique displayable counts, 20-value display truncation, and
the separate incomplete-source flag when an invalid or oversized locator is
omitted and no exact raw source total can be claimed. The same suite checks exact
history totals with bounded list/truncation flags, the 50-tag projection, the
8,000-character note-body display bound, and exact overdue counts.
`crm_test.exs` separately pins the 2,000-character interaction-summary and
8,000-character note-body write limits, including their multibyte boundaries.
`crm_chat_activity_test.exs` proves that review suggestions, manual search, and
confirmation reuse one warm strict snapshot; that a capped source disables
automatic suggestions while allowing a known UID and rejecting an unknown one
without a write; that an explicit fresh review bypasses the warm snapshot; and
that incomplete locator evidence suppresses only identities carrying the
relevant phone, email, or service-username category. Phone-backed
service-labelled IMPP values remain exact phone evidence after enrichment, while
phone-shaped conflicts and malformed controls fail closed. The suite also proves
that manual search normalizes formatted phones and the outer terms of longer
human names, pins the 20-result maximum, and reports omitted contact-point
evidence independently of source truncation. Bulk-review coverage pins the
100-row maximum, one exact-evidence index for the shown rows, and the rule that a
display name is never confirmation evidence. It proves that bulk confirmation
and bulk ignore accept only unique current id/revision selections, reject more
than 100 rows, validate the complete set before mutation, and commit every
selected local decision or none of them in one immediate transaction.
`crm_contact_enrichment_test.exs` owns the optional post-link CardDAV boundary.
It proves that preparation requires an already-confirmed identity with a
supported portable hint, binds the exact contact link, confirmation instance,
network, phone, username, current ETag, and staged vCard bytes, and deliberately
reuses the strict snapshot's private target so Contacts performs one current-card
GET without another directory scan. Reconsider-and-reconfirm, contact,
or hint drift fails before CardDAV is called. Provider failures are reduced to
closed error atoms, while persisted success outcomes contain no locator, UID, or
vCard bytes. The Contacts HTTP and vCard suites separately pin strict unique-UID
resolution, required ETag, raw-card UID revalidation, additive Apple-compatible
service labels, and byte-exact no-op behavior. The vCard suite owns exact
plus-prefixed E.164 deduplication across URI-escaped and Unicode-spaced endpoint
forms, one service-labelled IMPP for a phone-backed handle, the separate labelled
TEL only for a genuinely distinct username whose phone is absent, and fail-closed
conflicting Signal/Telegram phone-shaped username and phone hints. It also
proves preservation of unrelated vCard properties.

Batch-enrichment coverage additionally pins the 25-identity and 25-contact
limits, the bounded staged-payload ceiling, one current-card fetch and one
composed ETag-bound vCard per unique contact, and same-contact endpoint
deduplication. It verifies that all identity fingerprints are revalidated before
the first remote write, distinct cards execute under bounded concurrency, and a
multi-card provider has no false atomicity claim: zero-certain-success failures
remain outcome-uncertain, while mixed success/failure is reported as possibly
partial. Success outcomes disclose counts only. The local confirmation
transaction precedes staging, so approval cancellation, denial, expiry, drift,
preparation failure, remote failure, or partial/uncertain execution never undoes
the valid local links.

`console_crm_live_test.exs` pins `[9]` to the canonical `/crm` Contacts root,
keeps LLM in the utility area at `[l]`, and exercises the default In CRM source
with no CardDAV directory request, explicit-submit search, 100-row paging, and
immediate All/CardDAV membership switches with
offset-zero requests, selected-detail clearing, and current submitted-query
reuse, CardDAV-only
unknown/unavailable copy, master-detail
selection, CardDAV unavailable/empty/truncated states, stale
contact-point cancellation, manual refresh with a fresh directory read,
outside-safety-bound selection, invalid-locator incomplete-source copy,
local-detail failure with write editors withheld, and one local note write
without an approval. The selected detail coverage additionally pins the
read-first default with no editor, native action-button
`aria-expanded`/`aria-controls` state, one visible editor at a time,
cancellation, invalid-write retention, and absence of contact-UID fields
from every form. It proves that contact selection uses opaque session
keys and that raw CardDAV UIDs do not enter the rendered page or form
parameters, and also asserts the directory loading/warning notice variants,
the canonical directory status region, and a native chat disclosure closed by
default while exactly 20 of 25 loaded days remain present in the DOM.
`console_crm_identities_live_test.exs` owns
the canonical `/crm/identities` route and compatibility-only
`/data-sources/contact-identities` alias, plus candidate/confirmed/ignored,
exact owner confirmation, ambiguous/no-match, and no-message-content boundaries.
It also pins that Data Sources exposes only chat-intake lifecycle and Settings
management, without an identity-review count, status, callout, or action.
It also pins the newest-100 review window, full total, calm bounded/incomplete
warning states, transient-only fresh retry, per-card not-checked copy, and
row-local picker loading that leaves unrelated identity actions available. Table
coverage asserts semantic headers, per-row profile-hint versus suggested-contact
separation, exact phone/email/service-username basis labels, name-only exclusion,
server-held target choices, checkbox selection, all-shown/exact/addable shortcuts,
selection counts, and disabled bulk actions when any selected row is ineligible.
It pins bulk link-only and ignore success plus all-or-none conflict behavior, the
25-identity Contacts limit before local confirmation, and local row removal
without an implicit suggestion reload. It also pins the explicit `link only`
versus `link + add to Contacts` choices,
local-first confirmation, preparation failure and approval discard preserving
the local link, already-present no-op behavior, confirmed-row retry, and the
shared in-place CardDAV approval. After remote execution that can change the
directory, the remaining table keeps its rows, marks suggestions stale, disables
suggestion-based actions, and waits for explicit Refresh instead of rematching
automatically. The dedicated approval-component tests prove
that raw CardDAV UID, href, ETag, vCard bytes, identity fingerprint, and Beeper
account alias never enter the singular or plural rendered review or completion
copy. Plural review coverage pins bounded contact/addition rows, one passkey
ceremony, same-contact grouping, count-only success, and explicit partial or
uncertain failure copy. Its
manual-picker coverage pins
the structured-hint default, asynchronous explicit-submit search, server-held
result indexes without rendered UIDs, cancellable search with no identity
mutation, retry after the configurable UI wait deadline, and truthful
source-bound result and empty copy. Because LiveViewTest does not
execute the global JavaScript key handler or validate responsive CSS, a manual
browser smoke remains required for the `[9]`/`[l]` shortcuts and desktop/mobile
master-detail spacing, wrap-safe entry headers, action-bar/source-segment/notice/
disclosure layout, reflowed identity table, bulk-control target size, and visual
contrast; do not record those as covered by the automated suite.

The sequence returned by preflight is advisory setup/recovery evidence. Tests
must never encode a client behavior that renumbers, rewrites, or discards an
existing durable outbox to match it; exact batch bytes and sequence remain fixed
until a receipt resolves that item.

The macOS 14+ client includes a Swift 6 package and a real Xcode application
target. From the repository root, build and test the package, then build the
same unsigned Release bundle shape used by CI:

```bash
swift build --package-path clients/beeper_bridge -Xswiftc -warnings-as-errors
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
```

The app target bundles its property list, Finder icon, and privacy manifest and
declares App Sandbox, outbound network access, and hardened runtime. GitHub
Actions also asserts its exact file set, declared entitlements, and Release
settings. Because CI passes `CODE_SIGNING_ALLOWED=NO`, the inspected app has
only the linker's ad-hoc signature, no Developer ID team, no sealed resources, and no effective
entitlements. It is deliberately not signing, notarization, installation,
distribution, or production-activation evidence. The exact signed-build canary
in the release documentation remains a separate gate. The umbrella's
`mix precommit` does not invoke Swift or Xcode, so run all three commands locally
for every bridge change. The independent **Beeper Bridge CI** workflow uses a
cheap Ubuntu change detector and starts the macOS 15 `beeper_bridge` job only
when the diff includes the bridge package manifest,
app host, implementation sources, tests, Xcode project, or either native
workflow. Bridge README/Wiki,
server, and iOS-only changes skip that runner. Web/MCP CI, Wiki publication, and
server deployment do not wait for an unrelated native-app workflow.

`BridgeCoreTests` uses content canaries to prove ignored message/chat fields are
not re-encoded, pins the stable network/self-user account lane and ambiguous
routing-account refusal, requires a complete two-person participant proof,
accepts one explicit participant-level self flag across differing self-ID
formats while rejecting identity conflicts, and checks exact/fail-closed
direction evidence, replay, scoped deletion, exact outbox bytes, frozen writer
fences, immutable superseded bytes, split replacement-coverage retirement,
in-flight revision races, coverage bounds, DST-aware future-day deferral,
bounded `Retry-After`, and HTTPS-origin validation. `TransportTests` exercises
the bounded URL-loading seam directly: streamed overruns without a declared
length, redirect refusal, reserved path/cursor encoding, opaque cursor acceptance
without character-set inspection, the shared 4 KiB UTF-8 cursor bound,
fail-closed CRM status classification, JSON content type, and receipt-status
agreement. It also pins the exact writer-lease path/body, frozen epoch/grant
batch headers, closed response validation including release interval zero, and
distinct fence-required/superseded/invalid-fence classification.
`SecurityStoreTests` pins the build-bound single default Keychain
access-group declaration, independent device-only Keychain queries, AES-GCM
round trips, tamper/missing-key failure, initialized-state recovery refusal,
pre-decryption byte bounds, installation-before-state and unused-key startup
cases, HMAC-keyed chat locators, version-1 to version-2 state migration that
preserves legacy pending body bytes and invents no fence or writer grant,
empty-outbox-only key rotation with its replacement-key binding, both reset
crash windows, retained installation identity, owner-only filesystem modes,
backup exclusion, and the nonblocking process lock.

`SyncEngineTests` drives one complete connected account/chat/message → writer
lease → preflight → exact fenced batch → receipt flow through encrypted-state
reload. It proves lease acquisition precedes source reads, standby performs no
Beeper read or batch upload, deactivation attempts release, and a new epoch
forces bounded full reconciliation. Legacy pending bytes are first submitted
unchanged with no invented fence: an exact duplicate drains them, while a fence
failure quarantines them immutably, adopts the current sequence, and clears
reconciliation only after all replacement-day coverage is accepted. It also proves a
raw-JSON source canaries reach neither narrow DTO projections, decrypted or
encrypted state, durable outbox bytes, the CRM request, nor local status. A retry
preserves identical head bytes, blocks new source capture until its due time,
then drains first; a rolling
newest-to-older reconciliation pass emits an explicitly re-observed deletion;
timezone drift leaves the prior state untouched; and a destination mismatch
prevents even a preflight disclosure. The overlap has a default 30-day cutoff
and shares the per-chat message cap; tests must not imply that an omission or an
older historical mutation is discoverable.

The suite also proves a mismatched state key fails before either source or
CRM access, that a stale pre-reset engine fails before either boundary while a
replacement-key engine can activate, and that two engines cannot acquire the
same canonical lock file. The standard policy fixture traverses 101 message
pages successfully and pins 500 as both the default and maximum per-chat run
budget. Separate small-budget regressions prove incremental, reconciliation,
the exact compatibility retry, and a resulting history rebase share that one
500-page and 50,000-message per-chat budget. Exhausted chat/message page budgets,
absent or empty required continuation cursors without a usable message-sort-key
fallback, over-4-KiB cursors, and exact-byte cursor cycles assert the exact static
`chat_page_capacity`/`message_page_capacity`,
`chat_cursor_missing`/`message_cursor_missing`,
`chat_cursor_capacity`/`message_cursor_capacity`, and
`chat_cursor_stalled`/`message_cursor_stalled` codes without persisting the
failing account's in-progress crawl or aggregation. Dual-contract fixtures prove
that a non-empty explicit directional cursor is preferred, while an absent or
empty message cursor falls back to provider-order `message.sortKey`: the first
item for a fresh initial newest checkpoint, and the last item for continuation
or the newest checkpoint of an `after` page. Empty pages outside the exact
compatibility shapes below that still require a checkpoint or continuation
report `message_cursor_missing`. Dedicated fixtures pin both recovery families.
Any page of `incremental_after` with a bounded request cursor, empty `items`,
`hasMore=true`, and both response cursors absent or empty repeats the identical
List Messages request once. A progressing retry continues normally. A repeated
first-page anomaly starts one unanchored List Messages rebase at the 365-day
`historyStart`, never message Search. A repeated later-continuation anomaly
retains the latest validated checkpoint and proceeds to rolling reconciliation.
Fixtures prove that earlier messages survive, reconciliation does not duplicate
counts or expand to full history, and exhausted shared budgets prevent partial
persistence or uploads. Any page of `initial_history` or
`reconciliation_before` with the same response shape repeats its exact request
once: page zero requires nil cursor and direction, while later pages require a
bounded cursor and `before` direction. If that retry also has the anomaly, only
that chat is deferred without a new or fabricated locator, checkpoint, aggregate
mutation, or new batch; healthy chats continue. The next run retries from the
previously committed state, starting unanchored only when there is no saved
checkpoint. Fixtures prove recovery on the next run is
duplicate-free, an existing locator survives a deferred history rebase, writer
reconciliation stays required, and a lane
cannot publish a partial same-peer/day aggregate while that peer has a deferred
chat; unrelated peers still publish. A terminal empty rebase retains the stored
newest cursor. With no
pre-existing outbox, page-budget and final rebase cursor failure fixtures prove
that the in-progress crawl, new aggregates/checkpoint, and new CRM batch are
neither persisted nor submitted.
An explicit over-4-KiB cursor reports `message_cursor_capacity` instead of
falling back, and explicit and fallback cursors share the 4 KiB UTF-8 bound and
exact-byte cycle detection. Source cursors are not rejected or normalized
because of their character set. A count-bound fixture separately asserts
`message_count_capacity`; the closed source-crawl code family also includes
`chat_count_capacity` and `message_index_capacity`, while `state_capacity`
remains the generic durable-state/batch/file code. One ambiguous bot chat is
skipped without aborting a valid chat in the same account.

`CursorDiagnosticsTests` owns the failure-only cursor diagnostic contract. For
each thrown `message_cursor_missing`, `message_cursor_capacity`, and
`message_cursor_stalled`, capture exactly one record with
`event=message_cursor_failure`; the closed `pass` values
`initial_history`/`incremental_after`/`reconciliation_before`; the closed `site`
values `checkpoint`/`continuation`; zero-based `page_index`; `item_count`;
boolean `has_more`; and the five `request_cursor`/`oldest_cursor`/`newest_cursor`/
`first_sort_key`/`last_sort_key` shape fields. Every shape must be exactly
`missing`, `empty`, `present_bounded`, or `over_capacity`. Successful cursor
handling, a successful compatibility retry, a deferred history or reconciliation,
and a successful history rebase must emit no record through this path. If that
automatic rebase ends in a cursor failure, it must emit exactly one record for
the final failure with `pass=initial_history`; the fixture also proves that the
failed recovery's new state and CRM batch remain uncommitted.
Unrelated failures remain silent. Synthetic hostile values prove the captured
diagnostic message contains no raw cursor, ID, token, URL, content canary,
payload fragment, or provider/message timestamp canary. The production OSLog
sink is fixed to subsystem
`dev.umbrella.beeper-bridge` and category `sync-diagnostics`.

`ApplicationHostTests` pins the production coordinator rather than only the
core: a fresh install remains disabled, complete credentials and one explicit
loopback-risk acknowledgement are required, server writer coordination is
mandatory, credential rotation quiesces and
requires re-enablement, destination reset refuses a pending exact-byte outbox,
overlapping wake/network/manual triggers coalesce into one follow-up run,
unauthorized failures stop periodic scheduling and expose only a sanitized code,
field-specific credential validation (including trailing-line-feed rejection)
fails before any credential write; pair replacement rolls both values back on a
second-write or exact-readback failure and suspends in attention when rollback
cannot be verified; a durable pending-update witness blocks restart/activation
until a fresh pair or complete clear is verified; and delayed status
publications cannot regress the UI. The host also observes wake and
restored-network events, schedules a response-driven writer-lease heartbeat
independently of the 15-minute enabled cadence, keeps standby from starting a
sync, triggers one after takeover, schedules bounded retries, and reconciles
`SMAppService` desired versus actual launch-at-login state, and uses the
application lease before any configuration read. A deferred-history report
remains **Active**, exposes only an aggregate count and static diagnostic, keeps
automatic scheduling enabled, and clears both values after a clean run or a
standby, failure, or disable transition. The UI labels its timestamp **Last
completed sync**, including when a completed run was partial.
`BridgeAppViewStateTests`
pins the seven human phase labels including Standby, readable error labels, and menu status
presentation; proves that the primary Bridge Enabled switch reflects
`status.enabled`, cannot enable without the fresh loopback acknowledgement, and
can disable without it; and proves a
failed save retains both credential drafts for correction while Settings stays
open, a successful save clears them, and dismissal clears any remaining drafts
and the loopback acknowledgement. It also pins the fixed credential-pair mask
used by both rows: its only input is aggregate `status.configured`, and the
**Stored** representation is independent of synthetic bearer contents and
length. The presentation layer never inspects an individual Keychain slot or
receives a saved bearer; replacement fields stay empty until the owner enters a
new draft. The newest operation error still takes presentation precedence
without hiding the separate sync diagnostic, and status contains aggregate
metadata only.

The signing-disabled Xcode check validates the literal build-setting-safe
Keychain group declaration, not its effective expansion or provisioning-profile
authorization. Before release, inspect the exact signed app's effective
entitlements and run a synthetic add/read/update/delete operation through the
data-protection Keychain. The canary must clean up its item, must not use or print
either bridge bearer, and must fail the release if Security returns
`errSecMissingEntitlement` (`-34018`).

`beeper_bridge_ci_scope_test.exs` executes the change detector against temporary
Git histories and pins the allowed implementation/project/test paths, the
secretless cheap job, independent web/MCP workflow, and main/PR cancellation
semantics. The separate
`beeper_bridge_release_workflow_test.exs` pins a manual, repository-owner-only
`workflow_dispatch` from `main` for a `beeper-bridge-vX.Y.Z` release, requiring
both the original actor and current triggering actor to be the owner so a
non-owner rerun fails. It also pins owner `CODEOWNERS` coverage for the entire
`.github/workflows/` directory, the executed release-version validator, and
`CODEOWNERS` itself, increasing versions, the
requirement for an app change since the prior valid bridge tag, successful main
Beeper Bridge CI for the exact tag commit, immutable action pins, rename-out
detection, and strict
separation between the secretless unsigned archive, protected
application-source-free
signing job, and draft-only release writer. It also requires a Developer ID
Application identity and distribution profile, exact effective entitlements,
type-safe bounded archive transfer, universal architecture, accepted
notarization without issues, stapling, Gatekeeper assessment, DMG verification,
and checksums. The archive regression executes the production handoff against a
valid fixture and rejects symlink, hardlink, FIFO, and duplicate members. The
release path uses native Apple/GitHub tools and intentionally adds no Fastlane
or Ruby dependency.

These repository tests pin the owner-only dispatch/rerun checks and checked-in
path ownership; they cannot inspect live rulesets. Repository-setting verification
must separately confirm the no-bypass core `main` PR/resolved-thread/strict-CI
rule with a zero required-approval count, and the owner pull-request-only bypass
on only the protected-path Code Owner rule. This preserves a solo-maintainer
merge path without exempting owner-authored changes from the core PR and CI
gates.

## Apple Health companion intake

Apple Health intake tests use only synthetic version-1, version-2, and version-3
companion payloads; personal HealthKit data and Apple XML exports never become
fixtures.

The bounded evidence reads are covered by four focused suites.
`health_observations_read_test.exs` pins gapless, duplicate-free pagination
across identical timestamps and across mixed fractional-second precision, the
traversal watermark that excludes rows projected mid-traversal, cursor rejection
when a filter changes, `current` versus `superseded` revision scope, the rule
that a tombstoned object hides its own history, SDNN/RMSSD separation, and that a
missing day yields no row while a stored zero remains a value.
`health_intake_status_test.exs` pins the separation of pipeline stages and
asserts that the literal string `complete` appears nowhere in the document except
as a projection state. `health_apple_health_quantity_series_read_test.exs` pins
chunk-digest verification, count invariants, tombstoned series remaining readable
as headers with no points, and cursor invalidation on content change.
`health_apple_health_sleep_projector_test.exs` pins wake-day dating across
midnight, elapsed-instant durations across both daylight-saving transitions,
partial stage coverage, overlap conflicts that suppress derived durations,
unknown categories, per-device lineage separation, absent-timezone sessions
making no day claim, idempotent reprojection after correction and deletion, a
sample chain longer than the fixed rebuild window still being recomposed whole,
a group above the projector ceiling failing closed instead of truncating, and
that composed sleep emits no metric. `health_mirror_origin_test.exs` pins that a
declared HealthKit bundle id attributes to its connector while Apple's own
producer and undeclared apps never do, that a declared mirror pair is reported as
`mirrored_origin` and never summed, that the owner policy defers to the direct
record while keeping the mirror as a suppressed candidate, and that an Apple
Watch measurement is never suppressed.
`health_apple_health_sleep_backfill_test.exs` pins bounded, resumable, idempotent
composition of already-stored sleep evidence and its visibility in the intake
status. `health_consumer_parity_test.exs` pins that
Apple evidence reaches no compatibility table and changes no legacy consumer
answer, which is what rules out double counting, and that the intake status keeps
two connections' evidence separate. The MCP transport suite additionally drives
all five reads end to end over real JSON-RPC, including a rejected cursor. The domain normalizer suite covers one logical Apple connection versus
pseudonymous installation transport lineage, producer/device separation, device
presence versus UDI hashing and discarded local ids, exact units, controlled
metrics, required quantity counts, missing-timezone UTC evidence dates,
equivalent UTC/offset timestamps, hashed bounded `ExternalUUID` and
sync-identifier lineage, sync identifier/version pairs, 32-bit-compatible upper
bounds for count and sync version, duplicate logical-object rejection within a
batch, and SDNN/RMSSD separation.

Version-2 coverage pins exact, ordered, contained condensed quantity series,
its compatibility-only 5,000-point bound, mandatory count equality, the 3,000-activity workout
bound, an 800 KB encoded client-record ceiling, and the normalized core's
independent 1 MB envelope ceiling. It also covers raw sleep-category evidence
and tombstones. A single-sample version-2 quantity with neither series nor
`raw_time_zone` evidence is semantically identical to version 1. A version-1
condensed quantity can be enriched once with
version-2 series evidence at mapping version 2 without changing its immutable
source revision; a divergent series or reuse of the same batch id with different
series fails closed. More generally, a version-1 object can gain version-2
evidence while retaining its source identity and immutable source revision.
Condensed series points and raw sleep samples remain evidence-only and do not
create arbitrary facts. Unknown or non-IANA optional Apple metadata timezones
remain bounded 80-byte `raw_time_zone` evidence in wire versions 2 and 3 while canonical
`time_zone` stays absent and alone controls projection. Wire version 1 rejects
`raw_time_zone`; the required primary timezone of a composed sleep session
remains strict.

Version-3 coverage replaces inline condensed series with a `chunked-v1`
reference and the static authenticated `PUT /health/apple/series/chunks` path.
Focused tests ingest 5,001 points without a semantic point cap and pin 2,000-point
and 512,000-byte chunk bounds, contiguous indices and offsets, contained/global
ordering, exact parent count, whole-series hashing, idempotent chunk retries,
cross-installation prefix proof, tombstones, and evidence-only normalization.
They also pin atomic 413 `series_too_large` per-series quotas, retryable 429
`series_source_capacity` with `Retry-After`, explicit 409 prefix/incomplete reset
signals, whole-series admission reservation, final-chunk validation before the
successful PUT returns, multi-lane progress through bounded capacity, and
seven-day bounded pruning of stale unbound staging or validated evidence.
Finalization hashing runs outside the short compare-and-finalize write transaction. Version-1 and
version-2 accepted data and persisted client batches remain compatibility cases;
their older wire shapes are not rewritten into version 3.

Workout coverage pins required predecessor `base_revision` (`0` on first
delivery), server-owned content-hash revision allocation, stale-predecessor
recovery, a 409 for historical content with a stale or unconfirmed predecessor,
and intentional A→B→A reversion as a newly allocated head only when A names the
current B head as predecessor. It also pins
`not_collected` for absent totals, `all_statistics`, and per-`HKQuantityType`
`statistics_for_quantity_type` provenance (with the ambiguous old spelling
rejected), finite totals, contained non-overlapping
activity partitions with permitted gaps,
heterogeneous `other` mapping, and ambiguous-label refusal. Sleep coverage pins
the same predecessor handshake, the in-bed anchor, gap-aware
duration/efficiency, server-owned recomposition, mixed-lineage rejection,
wake-day dating, and elapsed durations across both daylight-saving transitions.
Unknown syntactically valid sleep stages remain `unmapped` evidence and block
duration/efficiency while preserving in-bed duration; an in-bed pseudo-segment
remains invalid. The suite also covers immutable quantities, terminal parent
tombstones, rejection of every new later upsert, exact accepted-batch retry after
deletion, omission without deletion, and bounded all-or-nothing batches.

The adapter suite checks accepted-versus-projected state, idempotent receipts,
batch-id and immutable-object conflicts, repair after a failed Oban handoff,
unknown evidence without EAV projection, direct-provider versus HealthKit-mirror
candidate separation, bounded worker errors, and the absence of Apple writes in
legacy activity, biometric, body, and vital tables. Web tests exercise the real
JSON routes, installation header, receipt-only response, ordinal
`object_revisions` with `head`/`historical` disposition, ordinal-only 409
`revision_hints`, the `stale_base_revision` reread-and-retry handshake,
terminal `source_object_tombstoned`, 202/409 behavior, retryable 503 queue
receipts carrying the same bounded acknowledgement shape, independent bearer,
disabled endpoint, malformed payloads, parameter-log suppression, static series
path without UUID/index identifiers, stable 409/413/429 status mapping, and
authentication before JSON parsing.
Secrets and HTTP-boundary tests prove the bearer remains encrypted, requires at
least 32 valid RFC 6750 token bytes, rejects whitespace/control characters, and
is applied through the existing live Settings boundary. Static release wiring coverage keeps the bearer
optional in runtime/Compose and excludes it from the isolated replay job.

The native target lives under `clients/apple_health_companion`. From that
directory, compile the app and run its pure contract/state/transport/sync tests:

```bash
xcodebuild -project UmbrellaHealthCompanion.xcodeproj \
  -scheme UmbrellaHealthCompanion \
  -configuration Debug \
  -destination 'generic/platform=iOS Simulator' build

xcodebuild -project UmbrellaHealthCompanion.xcodeproj \
  -scheme UmbrellaHealthCompanion \
  -destination 'platform=iOS Simulator,name=<installed-simulator-name>' \
  -testLanguage en test

xcodebuild -project UmbrellaHealthCompanion.xcodeproj \
  -scheme UmbrellaHealthCompanion \
  -destination 'platform=iOS Simulator,name=<installed-simulator-name>' \
  -testLanguage de test
```

The focused synchronization, incident-recovery, and continued-processing gate
runs the full native sync-engine class against the iOS 26 SDK before the two
localized full suites. `LocalizationTests` is the focused UI-copy/resource gate:

```bash
xcodebuild -project UmbrellaHealthCompanion.xcodeproj \
  -scheme UmbrellaHealthCompanion \
  -destination 'platform=iOS Simulator,name=<installed-simulator-name>' \
  -testLanguage en \
  -only-testing:UmbrellaHealthCompanionTests/SyncEngineTests test

xcodebuild -project UmbrellaHealthCompanion.xcodeproj \
  -scheme UmbrellaHealthCompanion \
  -destination 'platform=iOS Simulator,name=<installed-simulator-name>' \
  -only-testing:UmbrellaHealthCompanionTests/LocalizationTests test
```

Those tests pin version-3 encoding plus exact persisted version-1/version-2
transport compatibility, credential/receipt validation, response-size
bounds, destination canonicalization and protected-state binding, same-endpoint
token rotation, complete English/German resources with English fallback, reset
refusal while any outbox is nonempty, fail-closed false
activation for fresh and legacy state, a local authorization path with no
capture/upload, exact pending positive-record and batch counts reconstructed from
a legacy outbox without an invented historical baseline, an explicit lower bound
for durable legacy intake confirmations, an unknown current queue while protected
state is unavailable, fresh configuration
distinguished from actual transfer activity, background setup before explicit
activation, observer gating on
activation plus credential, repeated bounded anchored-query windows that do not
complete at page 200, a 201-page regression with conditional bounded
receipt-gated capacity flushing, and completion only at no changes or explicit
pause while blocked/incomplete work remains unacknowledged, safe pause with
retained anchors, same-lane compare-and-set supersession that resumes from the
winning durable anchor, `BGContinuedProcessingTask` submission only from explicit user actions,
fixed-baseline monotonic recovery progress from exact local pending record/batch
drain without inventing a HealthKit-history denominator, empty-queue fail-closed
progress, and real continued-task subunits emitted only after durable anchored-page,
no-change, local receipt/tombstone, newly persisted quantity-series capture-chunk,
or upload-cursor checkpoints. They also prove that a system request which iOS
accepts but does not launch falls back after the bounded guard to the same durable
foreground scheduler, while a system launch or explicit pause fences that fallback.
The
normalized million-unit system scale is not a record total, and no synthetic
heartbeat is emitted. Coverage also includes pending-task cancellation that preserves unrelated
future retry wakes, durable expiration recovery, mutable-composite revisions,
terminal objects and outbox, atomic state updates, concurrent lane capture, FIFO page parts,
manual requeue of an unchanged technically permanent batch, captured versus
acknowledged anchors, persisted automatic retry wakes, deferred/retry behavior,
tombstones, mutable-only local revision state, and stale workout rereads.
File-spool and transport tests cover
1,999/2,000/2,001 and 100,001 points, bounded memory, checksums, incomplete and
changed replay, crash-window promotion, fail-closed local capacity at 240 MB or
19,000 chunks per series, 480 MB total, and 100 stored/active series, no
anchor/outbox advance on capacity failure, a durable upload cursor across relaunch,
a 121-chunk rate-limit resume, duplicate chunk/parent replay after lost responses,
flush-before-capture capacity recovery across lanes without retry spin,
an incident-shaped 100-slot fixture containing 96 series referenced by seven
durable 100-record batches plus four complete unanchored replay series,
receipt-gated cleanup followed by exact replay/allocation and 700-to-800 progress,
reset/capture fencing, 409 prefix and parent reset, pause between chunks,
accepted/tombstoned and orphan-deletion cleanup, and fail-closed destination
reset cleanup. Transport pacing tests exercise one process-wide 100-request/minute
budget shared by chunk PUTs and parent POSTs, actor reentrancy after a common
oversleep wakeup, multiple transport instances, and cancellation before any
request is emitted. Durable progress tests cover legacy-state decoding without an
invented baseline, positive durable legacy confirmations exposed only as a lower
bound, protected-state unavailability kept distinct from zero for both historical
values and the current local queue, atomic staging and anchor changes,
positive-record filtering,
deferred and duplicate receipt idempotency across engine recreation, per-lane
catch-up completion, indeterminate discovery until every lane returns no changes,
blocked reads, remaining-count math, and pause/resume persistence. Retry-scheduler
tests cover persisted future and overdue deadlines, stale-timer fencing,
one short unchanged-due re-arm after a local failure followed by a hard stop that
prevents a one-second loop, per-descriptor exhaustion that still selects later
lanes, preservation of an already validated wake across transient revalidation
load failure, and one bounded in-process replay of a fresh accepted result's local
commit without `retryNotBefore` or a second HTTP request. They also prove the
cache admits only accepted/deferred/tombstoned effects, unauthorized persistence
failure is not cached and re-requests after token rotation, pause cancels wakes,
authentication failures do not auto-retry, continued-task cancellation preserves
another lane's wake, and relaunch restores persisted deadlines. Composite
conflicts are separately
covered: generic requeue cannot release them; the user-confirmed local-successor
flow rereads HealthKit, requires unchanged content, applies the expected base,
and requires a fresh confirmation after another 409. They compile the HealthKit
bridge against the SDK but do not prove real authorization, observer wakeups,
protected-data recovery, quantity series expansion, or actual background
continued processing. Apple's observer and background behavior must be tested on
a signed physical iPhone.

Localization coverage pins EN/DE completeness and fallback, singular/plural
pending-record and batch summaries, inactive/paused and queued/running wording,
the explicit Resume CTA, exact-versus-lower-bound intake-accepted terminology,
unknown protected-state queue semantics, and privacy-safe
system-visible continued-processing text. It also proves the default warning
surface omits every known and unknown machine code while optional technical
details retain diagnostic codes, and that the capacity warning states the
lossless anchor/queue recovery path. SwiftUI compilation covers the semantic
VoiceOver labels and Dynamic Type-compatible layout; VoiceOver announcements,
large-text rendering, and disclosure interaction remain signed-device checks.

Enabling the bearer additionally requires a real on-device fixture and a
controlled companion canary that exercise per-store/query-lane anchors,
workout activity partitions, quantity-series and raw-sleep evidence, temporary
deletion delivery, predecessor recovery including A→B→A, repeated bounded
observer windows with conditional receipt-gated capacity flushes and no premature
completion, destination binding, token rotation, empty-outbox-and-cleanup-only
reset, quarantine
recovery with separate technical requeue and confirmed composite-successor
handling, queue-failure retry, and app/device lifecycle without advancing an
acknowledged anchor past pending evidence. The first nil-anchor query after
explicit activation has no time predicate and can
read the complete accessible history, so the initial canary belongs on a
controlled non-production destination unless that full import has been
explicitly approved. The current shared static bearer, absence of
pairing/per-installation revocation, and lack of receipt polling keep the client
manual-canary only.

The real-device gate first exercises the local authorization action without a
credential and proves that no query page or request is produced. Saving the
credential must still leave transfer inactive across relaunch and foreground,
with no running spinner and no false paused-transfer state. Only the labeled
activation action may enable background delivery and start the full-history
import. A pause/resume fixture proves pausing suppresses automatic
and observer attempts, cancels a queued continued-processing request, and
preserves all synchronization state for the explicit Resume action. On iOS 26 or
newer, the signed-device gate starts synchronization from the explicit action,
confirms a submitted continued task is labelled queued rather than running until
engine work starts, backgrounds the app, observes system-visible monotonic
progress, and proves that
expiration leaves unfinished anchors, outbox items, and series cursors durable
without discarding an unrelated future retry wake, while explicit pause disables
and cancels those wakes. The same gate confirms that discovery stays
indeterminate until all lanes return no changes and only then displays a
delivery-resolution percentage over the discovered denominator. A legacy state
without a complete progress baseline shows dashes for discovered and known-open
history, exposes a positive durable intake-accepted value only as an explicit
lower bound, and still shows its exact current local record and batch queue. When
protected state cannot be read, both historical values and that queue show dashes
instead of false zeros. A fresh configured state shows neither a false historical
zero nor an active discovery spinner. Validate the same compact status, Advanced-details
disclosures, full-width recovery warning, VoiceOver reading order, and largest
Dynamic Type sizes in both English and German. A controlled 201-page regression
proves the callback remains open at page
200, performs only the bounded accepted flush needed for capacity, durably stages
page 201, and completes on the following no-change read. A blocked or incomplete
callback is never reported complete; ordinary upload remains after completion.
The deterministic `testObserverRetriesSupersededCaptureBeforeCompleting`
same-lane CAS regression lets a competing capture win anchor 1, requires the
superseded observer read to continue from that durable anchor and stage anchor 2,
and permits completion only after the following empty page.
Token rotation preserves the bound destination and state, destination mismatch
fails closed, reset cannot
discard pending, quarantined, or not-yet-cleaned series evidence, and manual requeue preserves exact
batch identity and FIFO order for technical failures. Composite conflicts must
remain blocked until the separate user action rereads unchanged HealthKit
content and confirms it against the expected base; another 409 requires another
confirmation. It also confirms the canary requests neither Active Energy nor
Distance read permission and emits no optional workout totals; its records use
`statistics_source=not_collected`. Totals require follow-up anchored query lanes
and reconciliation.

WHOOP Journal importer tests use small synthetic localized CSV strings. Personal exports are
never copied into repository fixtures; a real export may be used only for a local rollback-only
smoke check that reports aggregate counters rather than source questions or notes.

WHOOP OAuth tests include the real Finch form-encoding boundary plus adversarial rotating-token
cases: direct token-lock concurrency, deployment-overlap leases, successive rotations,
lost, malformed, or non-rotating responses, process death before persistence, terminal replay
suppression, and fresh-authorization recovery.

`publication_privacy_test.exs` scans every Git-tracked path plus nonignored untracked
publication candidates, not only Wiki Markdown, for high-confidence publication hazards:
non-reserved email addresses and phone numbers, street/postal addresses, absolute user
paths, private-network hostnames, credential-shaped literals, precise coordinate pairs,
owner-like OwnTracks topics, and sensitive artifact extensions. Its path-specific fixture allowances are limited to
deterministic protocol/geospatial tests using public or unmistakably synthetic data; new
exceptions require a documented rationale in that test. The scan reads every line of the
tree, so it gets slower as the repository grows; it carries a five-minute timeout because it
has run into the default 60 seconds on CI.

## The patterns

### 1. SQL sandbox per test

A test that hits the DB checks out a sandbox owner in `setup`; everything it writes is
reverted when the test ends. Shared mode (`shared: true` / `shared: not async`) lets a
GenServer or LiveView process on another PID see the same connection.

```elixir
setup do
  pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Mcp.Repos.Audit, shared: true)
  on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)
  :ok
end
```

`McpWeb.ConnCase` does the same for the repos the web layer touches and hands back a
`conn`. Async is opt-in (`use McpWeb.ConnCase, async: true`) and only safe for tests that
don't share a connection across processes.

### 2. Tool-wrapper unit tests — `Mcp.ToolHelpers`

A tool is an anubis component whose `execute/2` takes an **atom-keyed** params map + a
`Frame` and replies `{:reply, %Anubis.Server.Response{}, frame}`. `Mcp.ToolHelpers.call_tool/2`
calls it with a throwaway frame and decodes the reply so a test can assert on the result
without standing up the MCP server:

```elixir
import Mcp.ToolHelpers

assert {:ok, %{"events" => evs}} = call_tool(Mcp.Tools.Caldav.GetUpcoming, %{count: 3})
assert {:error, msg} = call_tool(Mcp.Tools.Alpaca.PlaceStockOrder, %{})   # err/1 envelope
```

`call_tool/2` returns `{:ok, decoded}` (JSON body), `{:text, string}` (non-JSON text), or
`{:error, message}` (an `isError` reply). The request-log wrapper that `use Mcp.Tool` adds
around `execute/2` is a best-effort GenServer cast that never raises, so the throwaway frame
is fine. Use this layer for arg coercion, branching, error envelopes, and result shaping;
use full context tests (below) for the business logic underneath.

### 3. Integration seam injection (no network in tests)

Every outbound integration calls through a **function or client-module seam** read from
application config, defaulting to the real implementation — so production runs the real path
and tests swap a stub. Most HTTP seams default to a Finch call; larger integrations such as
Last.fm inject the client module instead. The default is genuine, so the seam adds no prod
branch:

```elixir
# in lib (illustrative shape)
defp request(method, url, headers, body) do
  fun = Application.get_env(:mcp, :caldav_request, &default_request/4)
  fun.(method, url, headers, body)
end
```

A test sets the seam to a function that returns canned `%Finch.Response{}` values:

```elixir
Application.put_env(:mcp, :caldav_request, fn
  "PROPFIND", _url, _headers, body -> {:ok, %Finch.Response{status: 207, body: xml(body)}}
  :put,       _url, headers, _body -> {:ok, %Finch.Response{status: 201, headers: headers}}
end)
on_exit(fn -> Application.delete_env(:mcp, :caldav_request) end)
```

The seam config keys, one per integration:

| Key | Integration |
|---|---|
| `:caldav_request` | CalDAV (PROPFIND/REPORT/GET/PUT/DELETE) |
| `:carddav_request` | CardDAV (PROPFIND/REPORT/GET) — the contacts context |
| `:alpaca_request` | Alpaca brokerage REST |
| `:parqet_api_request` | Parqet push-sync API |
| `:kagi_request` | Kagi search + extract |
| `:off_request` | OpenFoodFacts lookups |
| `:usda_request` | USDA FoodData Central |
| `:llm_request` | LLM gateway chat/vision call |
| `:llm_models_request` | LLM model-catalog fetch |
| `:openrouter_request` | OpenRouter provider transport |
| `:lastfm_client_module` | Last.fm API client used by history backfill and overlapping sync; tests use a bounded in-memory client |
| `:lastfm_request_delay_ms` | Last.fm request pacing; production defaults to 5 seconds and tests set it to zero unless pacing itself is under test |
| `:cron_agent_request` | the optional external agent wake endpoint (the built-in cron `prompt` action) |
| `:http_request` | the shared SSRF-guarded remote-fetch helper (`Mcp.Providers.Http`) |
| `:crm_live_contacts` | live CardDAV contact listing for the CRM orphan check (a 0-arity fun seam, not HTTP — the default calls `Mcp.Contacts.list_contacts/1`) |
| `:mistral_request` | Mistral Document AI — the vault's OCR call (`/v1/ocr` + the Files API round-trip for large originals) |
| `:mistral_chat_request` | Mistral first-party chat — the vault classification route (single-vendor by owner decision) |
| `:food_s3_requester` | ExAws request seam used to prove archived Inspector image outcomes and bounded proxy behavior without S3 |
| `:food_storage` | archived-food storage adapter seam; production uses `Mcp.Food.Storage`, Inspector asset tests use a bounded stub |
| `:inspector_asset_verifier` | the one key on **`:mcp_web`** used to drive LiveView async success, mismatch, task-exit, and stale-result cases |
| `:document_store_path` | not a request seam but the vault's on-disk root — store-touching tests point it at a per-test tmp dir (put_env + on_exit) so encrypted blobs never collide across tests; `vault_ingest`'s `document_url` fetch path shares `:http_request` and is covered only for its error envelope |
| `:trigger_emits` | not HTTP either — `Mcp.Triggers.emit/2` no-ops when `:disabled` (the test default), so the many context tests that write through emitting chokepoints (health upserts, food logs, approvals transitions, zettel posts, vault pipeline, Insights evidence transitions) don't each need Triggers-repo sandbox ownership; trigger/emit tests use `:enabled` and assert FireJobs, while the isolated Health replay uses `{:capture, pid, reference}` to receive catalog-bounded snapshots without touching Triggers or Oban |
| `:documents_reload_debounce_ms` | the one key on **`:mcp_web`**, not `:mcp` (set in `config/test.exs`, default 300) — the documents LiveView coalesces its PubSub-driven reloads, and `0` makes it `send/2` instead of `Process.send_after/3` so the reload lands in the mailbox ahead of the next `render/1`. Without it every upload test would need a sleep and would race |

Mood/symptom normalization shares the `:llm_request` seam and also asserts LLM-ledger call
counts, so deterministic aliases, taxonomy hints, and cached decisions prove they bypass the
gateway rather than merely returning the right canonical value.

This keeps the suite hermetic and fast (the normal test suite runs in ~4s) and lets tests assert
on exactly what bytes/headers a tool would have sent (e.g. `If-Match` on a CalDAV update,
`If-None-Match: *` on a create) by `send(self(), ...)` from inside the stub.

`mcp/tls_key_exchange_test.exs` deliberately bypasses those seams, because a stub cannot show
which key exchange a real handshake picks. It starts a TLS 1.3 server on 127.0.0.1 inside the
test, lets an `:ssl`, a Mint, and a Finch client connect with the options the application uses,
and asserts that each negotiated the post-quantum hybrid group X25519MLKEM768. No client sets
its own key-exchange groups, so all of them inherit that preference from the runtime; the test
also fails if application code or config starts setting them. It still opens no connection
beyond loopback.

### 4. Sensitive effects + the approval gate

Sensitive tools (including trade, email send, calendar/contact update or deletion,
remote Todo synchronization, Cron schedule management, and Trigger rule management)
never execute inline — they stage a content-bound action that a passkey confirms.
Tests assert the **staging** path: a sensitive call returns
`status: "pending_approval"` with a stable request id and the staged bytes, and
drift after staging is a hard fail. Cron and Trigger tests also pin complete
before/after definitions, versioned exact-match automation targets, action
implementation fingerprints, standing-authority review copy, and fail-closed
legacy or stale queued work. `cron_due_binding_test.exs` and the tool tests execute
`Mcp.Cron.RunJob.perform/1`; Trigger tests execute `FireJob`/`EvalJob`, including
cooldown/dedup races and orphaned execution-lease recovery.

An in-place Console review does not create a second approval path. The same
content-bound row remains authoritative when any Console-originated Task/Trigger
create, update, enable, disable, delete, run-now, or fire-now proposal—or a
delegated Automation policy grant—opens its origin-local dialog. Approve later
closes the dialog but preserves that row for the global Approvals inbox; Discard
denies it. MCP actions that require fresh manual approval use the inbox directly,
while delegated-authorized calls may auto-execute. No effective Task, Trigger,
or delegated-policy card changes until the row executes.

Console LiveView tests pin that source-based routing and the complete inline ceremony:

- every supported Console automation mutation opens the modal regardless of the
  proposed final enabled state;
- the dialog request id, reviewed payload, row-derived challenge, Approve later
  inbox entry, and eventual execution all refer to the same stored row;
- the human-review hold prevents early confirmation, and a fresh ceremony nonce
  plus request id rejects cancellation or completion callbacks from an older
  ceremony;
- failed, cancelled, or timed-out WebAuthn remains retryable; a nonce-bound
  watchdog releases the modal and late browser callbacks are ignored; Discard
  changes no effective authority, and drift leaves the effective card unchanged;
- a genuine signed assertion executes the effect once, refreshes the effective
  card only afterwards, and emits a concise action-specific success notice whose
  flash contains no payload, rendered prompt, target list, or generic executor map;
- signed enable and disable completions close the modal, refresh the effective
  state, and emit their exact payload-free notices; delete, run-now, and fire-now
  retain their bounded return and fallback focus targets.

Approval rendering tests also pin display-only escaping and bidirectional
isolation for invisible Unicode direction/control characters in names, payloads,
and connection identities. Stored bytes remain unchanged. Inbox history derives
its success/failure presentation from the persisted execution outcome rather
than treating every consumed `executed` row as successful.

The delegated Automation policy LiveView receives the same row-continuity,
review-hold, nonce/stale-callback, Approve later, Discard, inbox-fallback, and
payload-free-success coverage. Markup assertions pin a labelled `aria-modal`,
polite hold/busy status, alert errors, stable return/fallback focus selectors, and
controls disabled while WebAuthn is active. Browser smoke verification covers
focus entry/trapping/restoration, Escape only while idle, global-shortcut
suppression, body-scroll restoration, narrow-screen action stacking, and bounded
scrolling for exact definitions, targets, and payload review.

Console-only approval effects otherwise use the same substrate. Settings tests prove
high-impact values apply directly only during zero-passkey bootstrap; after enrollment,
every Settings-originated set, clear, or import stages once and opens the exact same row
in the inline modal; a bulk import with multiple step-up destinations presents the
staged rows sequentially without applying or duplicating them. They also pin Approve
later continuity with the global inbox, signed completion, revision and clear-fallback
binding, unchanged effective values
before execution, and the rule that password plaintext is never staged. Secrets tests
pin typed envelopes, privacy-safe defaults, native runtime values, and the supervised
boot barrier: stored overrides load after migrations but before outbound/automation/MCP
consumers, and load/decrypt failure aborts startup. Environment Settings LiveView tests
cover the six-hourly data-sync explanation, the bounded travel-calendar checkbox
picker (including empty, checked, refresh-preserved draft, and accessible status
states), shared save/rotate geometry, and the non-mutating Home preview followed by
an explicit canonical candidate selection with responsive list semantics. Todos
Settings coverage discovers only VTODO-capable calendars, displays their names, saves
the selected canonical URL, and preserves the current value when discovery fails.

Stored Beeper ingest-token recovery has its own cross-layer coverage.
`secrets_test.exs` pins `beeper.ingest_token` as the sole recoverable catalog
entry, excludes environment fallbacks until exact-value import, and rejects stale
revisions. It also locks the vault-keyed, domain-separated HMAC and rejects the
legacy unkeyed verifier or an unavailable vault key. `secret_reveal_grants_test.exs`
pins monotonic prepared/authorized lifetimes, actual-caller originating-process
claim, 256-bit request-bound capabilities, capacity, disconnect and restart
failure, bad-attempt non-consumption, atomic one-use redemption, expiry, and
replay. Approval executor tests prove trusted server context is mandatory and
the durable outcome contains only ephemeral-delivery metadata.

`console_settings_secret_reveal_test.exs` covers stored/env/unset presentation,
the disabled zero-passkey state, forged nonrecoverable events, a value-free
`console.reveal_secret` payload, shared review, same-session approval, opaque
origin-only LiveView capability delivery, alternate-tab denial, revision drift,
disconnected origin, controller authentication and CSRF, POST-only routing with
`log: false`, no-store headers, missing/wrong capability non-consumption, uniform
empty failures, single-use redemption, and token-free rows, outcomes, audits,
events, and rendered HTML. Static hook coverage pins the capability-bearing POST,
copy lock, in-flight dismissal lockout, socket-disconnect cleanup, focus restoration,
dual absolute deadlines, and resume listeners. A manual browser smoke pass should
additionally cover the explicit `copy now` action, focus and keyboard behavior,
clipboard-failure retry before expiry, timer suspension/resume, and cleanup on copy,
dismissal, navigation, and hook destruction. Browser heap
erasure during suspension and operating-system clipboard clearing are not hard
guarantees; clipboard managers and synchronization remain outside the Console
boundary.

The web suite (`oauth_mcp_flow_test.exs`) drives the OAuth handshake and scope gate
end-to-end: public authorization staging, private Console consent, single-use/expired
pending requests, sensitive-scope grants bound to fresh WebAuthn after passkey
enrollment, sensitive-scope stripping on the zero-passkey password path, challenge
rotation that preserves the exact reviewed grant, and rejection of a tool requiring
`alpaca:trade` for a connection granted only `alpaca:read`. The OAuth edge matrix also
pins null-free optional DCR metadata, separates protocol-only `offline_access`
discovery from MCP tool authority, and proves that concurrent refresh attempts cannot
revoke the valid successor while a replay outside the bounded grace window still
revokes the family. Consent-preset coverage keeps bulk selection presentation-only,
classifies read versus write/effect scopes, leaves disabled sensitive controls
untouched, and reasserts server-side factor-aware canonicalization even when every
tool scope or forged preset fields are submitted.

`oauth_authorization_handoff_test.exs` covers the browser boundary after consent. Approval
and denial must return a same-origin `200` no-store page whose nonce-bearing script performs
the top-level callback navigation and whose fallback link carries the same server-derived
target. The assertions keep CSP `form-action 'self'`, exercise both HTTPS and dynamic-port
loopback callbacks, prohibit an external form or OAuth-input leakage, exchange the issued
code, and prove a repeated passkey submission remains `410`.

### 5. WebAuthn assertions

`webauthn_assertion_test.exs` forges a valid assertion with a test EC key to exercise the
real verification path (challenge binding, signature check) and the cloned-authenticator /
sign-count regression, rather than mocking the verifier. Console LiveView tests use
`McpWeb.WebauthnSupport` for the same real-signature boundary; they do not bypass approval
by editing a staged row directly when testing an in-place ceremony.

### 6. Owner-only Inspector boundary

Inspector tests treat access, records, and assets as one fail-closed boundary. Domain tests
prove the static catalog cannot reach excluded or unknown identifiers, generated SQL binds
all user values, keyset cursors remain stable, raw values are not silently interpreted, and
document/S3 reads stop at byte limits before hashing or authenticated decryption. A real,
locally served signed S3 GET also proves archived photo bytes, object locators, credentials,
and authorization data stay out of ExAws/Finch telemetry and transport-failure logs. Web tests
drive a real WebAuthn assertion through `/inspector/unlock`, then cover the absolute 15-minute
grant, single-use/wrong-session/expired challenges, credential removal, reconnect and
post-expiry LiveView events, expiry during an in-flight asset read, CSRF, unsafe return paths,
and both the LiveView and every logical
asset content route for unauthenticated and merely Console-authenticated sessions. Stored
HTML/JSON is asserted through normal escaped HEEx output, never raw rendering.

### 7. Persisted Insights lifecycle

Insights tests are split by boundary so statistical quality and persistence semantics do not
collapse into one synthetic end-to-end fixture:

- `insights_features_test.exs` proves source-derived daily features preserve missingness,
  source provenance, wake-day dating, and the privacy boundary for location/music fields.
- `insights_discovery_test.exs` retains compatibility coverage for the model-v1 scanner; it is
  not evidence for v2 readiness or lifecycle behavior.
- `insights_statistics_test.exs` and `insights_readiness_test.exs` cover rank/calendar
  adjustment, AR(1) prewhitening, arithmetic-safe factor/outcome/travel bounds, missingness,
  temporal spread, binary balance, source-purity, literal same-source comparability, and
  effective readiness-threshold snapshots.
- `insights_discovery_v2_test.exs` locks the aggregate scanner contract: a held-out hit is
  recurring but never first-scan robust; training-only hits remain tentative; stable provider
  switches and arithmetic-unsafe hypotheses are explicitly non-evaluable; one poisoned
  hypothesis does not stop the family; and prior evidence yields literal hit, comparable-miss,
  or contradiction decisions plus rejection-funnel counts. Per-run readiness thresholds and
  rejected-comparison measurements remain aggregate, immutable inspection data.
- `insights_discovery_v2_calibration_test.exs` uses deterministic IID, AR(0.9), random-walk,
  common-trend, common-annual-seasonality, strong planted-effect, and nine-hypothesis
  scan-family fixtures. CI defaults to 12 trials per design and accepts at most
  `max(2, ceil(8%))` surfaced nulls, at most `max(1, ceil(3%))` recurring nulls, and at least
  90% recurring planted effects; the first scan must never be robust. Set
  `PATTERNS_V2_CALIBRATION_TRIALS` for a larger release probe without making ordinary CI
  unbounded.
- `insights_pattern_ledger_test.exs` locks immutable diagnostic evidence, the canonical-only
  projection, 91-day robust confirmation, two 28-day-separated comparable misses, pending then
  confirmed direction reversal, unambiguous legacy adoption, and revision-bound Console
  paging.
- HTTP compatibility tests cover the session-era handshakes and stateless discovery,
  scoped skill reads, native task opt-in, and signed URL elicitation retries. The
  skill manifest's digest and size are checked against the exact local-install file.
  Model selection and interpretation of a skill require a separate client evaluation.

- `insights_scan_requests_test.exs` proves canonical request coalescing, durable receipt/Oban
  crash-window repair, stable-id retry reconciliation, terminal run attachment, and
  privacy-safe public failure summaries.
- `insights_pattern_discovery_test.exs` covers authoritative/partial/non-ready/diagnostic/
  truncated orchestration, source/run disclosure, and bounded lifecycle events.
- `insights_pattern_tools_test.exs` verifies the queued `insights:write` discovery contract,
  the five persisted-pattern/run `insights:read` tools, diagnostic isolation, Registry
  annotations, and the scheduled worker's durable receipt.
- `insights_patterns_test.exs` remains the model-v1 SQLite compatibility suite for existing
  candidates and owner preferences.
- `console_patterns_live_test.exs` proves canonical-run truth, distinct never-run/empty/error
  states, semantic v2 detail, legacy caveats, filters/sorts, revision-stale paging, explicit
  comparable-miss/training-only caveats, plain-language eligibility blockers and source
  availability, the incomplete-scan caveat on partial runs with skipped sources, lazy 25-comparison run-evidence pages, saved-threshold inspection with truthful
  missing historical values, durable refresh state, optimistic owner choices, and one-level
  undo without changing evidence.

These tests use an injected `:insights_feature_source`/explicit feature-source function for
bounded deterministic scans. Production keeps the real local SQLite feature extractor; no
network or raw source payload enters the scanner test seam. Calibration controls are regression
guards over declared synthetic families, not proof that every real-world confounder has been
removed.

## Coverage floor & CI

`.github/workflows/ci.yml` runs on every push to `main` and every PR:

1. `mix hex.audit` against Hex's current retirement and security-advisory data.
   The root `mix.exs` ignores only CVE-2026-95105 (Cloak AES-CTR) and
   CVE-2026-94206 (Cloak Ecto PBKDF2). `apps/mcp/test/mcp/vault_cipher_test.exs`
   proves the vault stays GCM-only and rejects tampered and CTR ciphertext.
   Scope and removal conditions live in `docs/wiki/Security-Model.md`.
2. `node scripts/third-party-licenses.mjs --check --notices=warn` — fail when
   the packages, licences, or scopes in `THIRD_PARTY_LICENSES.md` no longer
   match the locked dependencies, or a package uses a licence outside the
   reviewed list. A copyright notice that a version update reworded, such as
   a new year, only prints a warning, so a Dependabot update is not blocked by
   it; the publication procedure runs the strict `--check`. To fix either,
   run `mix deps.get` and the script without `--check`, and commit the
   result. On a Dependabot pull request, push that commit to its branch.
3. `mix compile --warnings-as-errors`
4. `mix assets.deploy` — run the configured Tailwind/esbuild production
   minification and Phoenix digest generation. Command failure catches installer,
   bundling, minification, and digest-manifest regressions.
5. `mix format --check-formatted`
6. `mix deps.unlock --check-unused`
7. Sobelow against the web app with the reviewed baseline.
8. Run `mix coveralls | tee coverage.txt` under Bash with `pipefail`, so `tee`
   cannot mask a failed test/coverage process. On CI (`CI` is set) each app's run ends
   with its ten slowest tests, printed by `Mcp.SlowTestFormatter` from `apps/mcp/test/support`
   (the `apps/mcp` test helper adds it, and the umbrella run keeps it for `apps/mcp_web`), so
   a test that nears its time limit is visible in the log. `mix test --slowest` is not used
   for this: it turns on trace mode, which runs one test at a time and removes every test
   timeout.
9. **Enforce domain coverage floor** — parse the `[TOTAL] N%` line and fail if `N < 85`.

The independent **Beeper Bridge CI** workflow runs a cheap detector on every
`main` push and pull request. When it finds a bridge package, app-host,
implementation, test, Xcode-project, or native-workflow change, the macOS 15 `beeper_bridge` job builds and tests the
Swift package, builds the unsigned Xcode Release app with warnings as errors,
and inspects the bundle file set, linker-only ad-hoc signature, absence of
effective entitlements, property list, bundled Finder icon and privacy manifest,
declared entitlement file, and Release settings. Documentation, server, and iOS-only
changes skip that macOS allocation. Main pushes use per-commit concurrency, so
an unrelated later push cannot cancel required bridge validation; PR updates may
cancel only their own superseded run. The web/MCP workflow remains separate. Its
deploy job is limited to pushes and exact-revision dispatches on `main` and
requires application, Tailscale, and release image validation. The image job
(`.github/workflows/image-build.yml`, called by `ci.yml`) builds the Dockerfile on
amd64 and arm64, boots the release with placeholder values, and probes its health
and Console liveness paths. The deploy job runs only where the
repository opts in through the `DEPLOY_ENABLED` variable (a configured
`DOKPLOY_COMPOSE_ID` variable also counts), so a fork or a copy without
deployment configuration skips it; where it runs, it fails if the rest of the
deployment configuration is absent. The daily Tailscale audit and the workflow
that merges a validated Tailscale image pull request follow the same opt-in. Each deployment target is read from a secret
first and a variable second, because variables are printed in run logs.
Independent webhook auto-deploy remains
disabled. A green push is therefore not, by itself, evidence that production
changed. Use the terminal deployment state and the post-deploy checks in
`docs/wiki/Deployment.md` as the release evidence.

The Tailscale lifecycle has executable Node tests in `scripts/tailscale/*.test.mjs`.
Run `node --test scripts/tailscale/*.test.mjs` for dependency adoption, registry,
deployment receipt, exact-SHA promotion without force, host-lock and
lease queuing, superseded-revision skips, audit deferral and schedule isolation,
readiness and stopped-runtime recovery, state preservation, rollback and private
HTTPS behavior. The
separate `node scripts/tailscale/ci.mjs validate` check invokes Docker Compose,
checks the immutable manifest against the registry, runs the image's binary, and
starts its daemon without network access or production credentials. Daily audits
exercise the deployed private path under the same opt-in as the deploy job;
hermetic tests do not prove live tailnet ACLs.

The Wiki publication job is the web/MCP validation job's other `main`-only
consumer. It checks out the exact successful revision, grants `contents: write`
only to that job, and runs `scripts/publish-wiki --publish` with GitHub's
short-lived repository token and an ephemeral bot commit identity. Pull-request
jobs remain read-only and never publish. The job is skipped where the
repository's Wiki feature is turned off.
Wiki publication and production deployment are independent siblings after validation:
an unavailable Wiki makes the CI run fail visibly without turning Wiki availability into
authority to deploy or introducing a long-lived owner token.

Why the hand-rolled floor: excoveralls' own `minimum_coverage` is silently ignored when
`mix coveralls` aggregates across an umbrella, so the floor is enforced by grepping the
`[TOTAL]` line instead. Parse failure emits a warning and passes (it never *falsely* fails
CI); only a real drop below 85% fails the build.

Cross-app measurement caveat: coverage is attributed to the app that *runs* the line, so code
in `apps/mcp` that is primarily exercised through `apps/mcp_web` (e.g. `Mcp.Auth`, hit by the
web OAuth e2e tests) reads low in the domain report despite being well covered. Read a low
per-file number against where that code is actually driven from before "fixing" it.

## What's intentionally not covered

The uncovered remainder is mostly surfaces where a test would be brittle or would just
assert the mock, not the behavior. Left uncovered on purpose:

- **Thin Oban scheduling glue** — `health/whoop/sync_worker`,
  `health/withings/sync_worker`, `environment/sync_worker`,
  `parqet/keepalive_worker`, `parqet/rent_sync_worker`, `cron/tick`, and
  `approvals/expiry_sweeper`. The work they delegate to *is* covered, and the glue
  is exercised live in production. This does not include the authority-bearing
  worker boundaries: Cron `RunJob` and Trigger `FireJob`/`EvalJob` are directly
  tested for definition/action drift, legacy payload rejection, durable execution
  claims, and dedup/cooldown behavior. Insights is also an exception: its worker's
  `perform/1` delegation is directly covered because Console refresh and the weekly
  schedule intentionally share that same entry point.
- **Live-socket glue** — `Mcp.Providers.Http`'s Mint TLS dialer + the SSRF-guarded connect
  (needs a real socket; the *parse/guard* logic is covered via the `:http_request` seam and
  `providers_http_ssrf_test.exs`). The food S3 client is covered with a local chunked server,
  including a server that ignores `Range`, so its retained-byte ceiling is exercised for real.
- **A multi-file upload draining past its first entry** (`console_documents_live_test.exs`)
  — the harness cannot express it: consuming an entry stops its `UploadChannel` with
  `{:shutdown, :closed}`, which kills the single `UploadClient` behind a `file_input` and
  the sibling channels linked to it, so the first consume tears down the rest of the
  selection (see the AGENTS.md gotcha). What IS covered: that a 15-file selection clears
  preflight (proving the `max_entries` cap) and that its first entry is ingested with no
  submit anywhere (proving consume-on-progress). The rest is identical per-entry code;
  full-batch behavior is verified in a browser instead.
- **Thin glue** — `llm/provider` (a behaviour), the `repos/*` modules, `encrypted/binary`,
  and one-line pass-throughs.

The floor sits at 85 rather than chasing the last points so the suite stays honest — every
test asserts real behavior, not the existence of a stub.

## Adding tests for a new tool or context

1. Domain logic → a `*_test.exs` that checks out the context's repo sandbox and asserts on
   the public context functions.
2. A new repo → add its test database config and register it in the relevant app test helper;
   add it to `McpWeb.ConnCase` when web tests touch it.
3. The tool wrapper → `Mcp.ToolHelpers.call_tool/2` for arg coercion, branches, and the
   error envelope.
4. Any outbound HTTP → add a seam (`Application.get_env(:mcp, :x_request, &default/4)`,
   default = the real Finch call) and stub it; never hit the network from a test.
5. A sensitive effect → assert it stages (`status: "pending_approval"`) and that drift fails;
   add the scope-gate case to the web flow test if it introduces a new scope.
6. Keep it green: `mix precommit` before pushing (CI runs the same checks plus the floor).
