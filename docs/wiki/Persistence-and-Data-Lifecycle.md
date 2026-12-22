# Persistence and Data Lifecycle

## Repository layout

Production places databases under the configured <code>DATA_DIR</code>.

| Repository | File | Responsibility |
|---|---|---|
| Auth | <code>oauth.db</code> | OAuth clients/codes/tokens, pending authorization requests, service tokens, passkeys |
| Oban | <code>oban.db</code> | Durable jobs and cron |
| Logbook | <code>logbook.db</code> | Immutable agent log entries and search, additive correction/resolution links, write provenance, and memory upkeep bookkeeping (<code>log_entry_reviews</code>, <code>logbook_upkeep_runs</code>) |
| Zettel | <code>zettel.db</code> | Notes and versioned documents |
| Health | <code>health.db</code> | Health record, provider sync, immutable provider-neutral ingest evidence and projections, Apple companion receipts, replay-safe provider token-rotation state, and idempotent Whoop Journal imports |
| Music | <code>music.db</code> | Last.fm scrobbles and checkpoints |
| Mood | <code>mood.db</code> | Mood observations and terminology |
| Persona | <code>persona.db</code> | Logical agent profiles, V1/V2 daily states, episode plans, and typed overlay history |
| Insights | <code>insights.db</code> | Durable pattern scan receipts, aggregate run/evidence ledger, canonical candidate projection |
| Environment | <code>environment.db</code> | Location continuity and environmental history |
| Todos | <code>todos.db</code> | Durable local tasks and provider state |
| Parqet | <code>parqet.db</code> | Local portfolio ledger and sync metadata |
| Scalable | <code>scalable.db</code> | Dynamic client registration, encrypted OAuth token set, and short-lived PKCE state |
| Cron | <code>cron.db</code> | User schedules and runs |
| Approvals | <code>approvals.db</code> | Pending actions and delegated policies |
| LLM | <code>llm.db</code> | Internal cost ledger |
| Food | <code>foodlog.db</code> | Food, goals, photos metadata, analytics |
| Email | <code>email.db</code> | Terminal send outcomes, unresolved executor quota/idempotency claims with bounded reconciliation metadata, and sweep idempotence |
| Bank | <code>bank.db</code> | PSD2 cache and local categorization |
| CRM | <code>crm.db</code> | Relationship history keyed by contact UID, reviewed external chat identities, metadata-only daily activity, ingest receipts, fenced-writer lease state, and replay tombstones |
| Documents | <code>documents.db</code> | Vault metadata, OCR pages, pipeline |
| Triggers | <code>triggers.db</code> | Rules, state, fire history |
| Audit | <code>audit.db</code> | Security/audit chain records |
| Secrets | <code>secrets.db</code> | Encrypted runtime overrides |
| Sync Diagnostics | <code>sync_diagnostics.db</code> | Redacted, bounded failed/partial remote-run history |

Repositories use SQLite WAL mode, a shared five-second busy timeout, and one
shared query Telemetry event tagged by repository.
SQLite may retain and reuse a WAL file after checkpointing, so its on-disk file
length is storage footprint rather than evidence of uncheckpointed work.

Scalable's OAuth store has one deployment registration row, at most one linked
token set, and bounded single-use callback states. Access and refresh tokens and
PKCE code verifiers use the encrypted Ecto field type. The public client id,
fixed native callback URI, issue timestamps, expiry metadata, and opaque state
lookup key are ordinary metadata. The callback is always
<code>http://127.0.0.1:49179/oauth/scalable/callback</code>; it contains no
deployment or owner identifier. Neither callback URL, authorization code, nor
state is written to umbrella application request logs. The manually pasted
callback URL, code, and provider query are parsed in memory and are never
reflected or persisted. Only the state row created before the browser
redirect—opaque lookup state, encrypted verifier, creation time, and 15-minute
expiry—survives between requests, and completion consumes it once before token
exchange. Refresh and authorization update encrypted fields through changesets
rather than conflict-upsert SQL. Disconnect removes the binding and outstanding
states but retains the fixed-loopback public registration for reuse.

## Files outside SQLite

| Store | Location | Protection |
|---|---|---|
| Vault originals | Dedicated store below the configured data root | AES-256-GCM |
| Food photos | Local store below the configured data root | Optional S3 archival |
| Private-network access state | Separate persistent store | Provider-managed |

Vault metadata does not replace the encrypted original; both the database and
file volume are required for a complete restore.

## Migrations

Migrations are additive and forward-only:

- production upgrades roll forward,
- schema changes avoid destructive rewrites,
- retained personal data is not assumed removable by rollback,
- restore procedures start from a backup and then run current migrations.

Generate new migrations from the relevant app/context using the standard Mix
migration task and keep the final cumulative schema compatible with existing
production files.

## Adopted legacy databases

Health, Food, and Bank can adopt in place a SQLite store that predates this
project. This path exists for the maintainer's migration from separate,
unpublished predecessor servers; a fresh installation creates these databases
normally and never needs it.

Rules:

- Copy the live file to the exact production filename.
- Ecto schemas must match the existing live columns and types.
- Adoption migrations use idempotent
  <code>CREATE TABLE IF NOT EXISTS</code> with the cumulative schema.
- These repos use <code>ecto_schema_migrations</code> because the legacy
  <code>schema_migrations</code> table has an incompatible shape.
- Future changes remain additive.

Do not create a blank replacement database and assume provider history can be
reconstructed.

## Raw data ownership

- Health source payloads stay in Health.
- Provider-neutral Health batches retain immutable source-object revisions,
  transport and producer/device lineage, tombstones, and optional raw envelopes.
  Resolvers expose typed projections and bounded provenance, not raw envelopes.
- Derived Apple sleep sessions, their segments, and their input links are stored
  separately from provider-composed sessions and carry their own projector
  version, so recomposing sleep never rebuilds current daily projections. They are
  always recomputed from current evidence rather than mutated in place, so a
  correction or tombstone reshapes or removes them idempotently.
- The companion's self-reported scan progress is retained per installation
  transport and query lane as an explicitly unverified claim. It holds counters
  only, never a health value, and is never merged into a server-authoritative
  count.
- Bounded evidence reads add index-only migrations. Because
  <code>started_at</code> is ISO 8601 text whose fractional precision varies by
  producer, the measurement instant is indexed as a numeric expression; text
  collation would be neither chronological nor safe for range filters.
- Apple companion requests commit their complete accepted batch to Health before
  queuing projection. The Oban job retains only the opaque batch receipt id, not
  submitted Health values. One server-owned logical Apple connection spans
  companion installations; each batch separately retains a pseudonymous
  installation transport reference. Unknown types, condensed quantities, and
  records without enough time semantics remain source evidence until a code-owned
  mapping can make a safe typed fact. Wire version 2 retains its
  compatibility-only bounded inline condensed quantity series. Version 3 stages
  ordered chunks separately and binds a compact <code>chunked-v1</code> manifest
  to the same single evidence object; it does not expand points into arbitrary
  observations. Versions 2 and 3 retain raw sleep categories and the original
  bounded HealthKit metadata timezone as <code>raw_time_zone</code> evidence. Only
  canonical <code>time_zone</code> drives projection. A version-1 object may be
  enriched with that raw timezone, and a condensed quantity with its exact
  series or manifest without changing source identity or source revision;
  divergent series fails closed. Version-1/version-2 accepted evidence and
  persisted companion outboxes remain readable/transportable without rewrite.
- The native companion persists a separate captured and acknowledged opaque
  anchor for each exact HealthKit query lane. Captured anchors move atomically
  with the local outbox; acknowledged anchors move only after ordered server
  acknowledgements. The protected state file is atomically replaced and excluded
  from backup, while the endpoint and shared canary bearer stay in Keychain. A
  separate checksummed, protected, backup-excluded spool stores version-3 chunks
  and a durable first-unacknowledged upload cursor. Its fail-closed resource
  bounds are 240 MB or 19,000 chunks per series, 480 MB total, and 100 active or
  stored series; capacity failure advances neither anchor nor outbox. It
  retains server revision and terminal state only for mutable composites. The
  first configuration also binds state to an opaque canonical-destination
  fingerprint, so queued evidence cannot be redirected. The server cannot
  reconstruct a lost anchor.
- The companion activation flag defaults to false, including when decoding
  legacy state without that field. Credential storage and local authorization do
  not change it. Explicit activation enables background delivery and import;
  pausing returns it to false without deleting the credential, anchors,
  mutable-composite revisions and terminal objects, or pending outbox. Automatic
  and observer work requires both activation and a credential. A successful
  observer callback durably drains every currently available page before
  completion and uploads only afterwards.
- Token rotation preserves the bound endpoint and protected synchronization
  state. A destination change requires reset, which is refused while any lane
  outbox or accepted-series cleanup intent is nonempty and therefore cannot
  discard pending, quarantined, or not-yet-cleaned evidence. Reset removes every
  remaining completed/staging spool directory before clearing state; cleanup
  failure preserves the old binding. A technically permanent failure remains in FIFO order until an
  explicit technical requeue clears only its retry disposition; batch id,
  payload, and order remain unchanged. Composite conflicts are excluded and
  require the separate user-confirmed local-successor flow.
- Store-local Apple device identifiers are discarded. Device presence can be
  retained separately from a one-way UDI identity hash, and a bounded
  <code>ExternalUUID</code> string is retained only through its one-way exact-lineage
  hash.
- Provider sync cursors are account- and resource-scoped and move forward only
  after the corresponding normalized evidence and compatibility projection have
  committed. They never serve as evidence or imply deletion by omission.
- Whoop Journal source labels and cycle-level free-text notes stay in Health.
- Mood raw labels stay in Mood.
- Generated project-agent profiles, daily snapshots, V2 compositions, episode
  chapters, ritual history, and explicitly selected typed signal markers stay
  in Persona. Persona consumes no conversation text, human evidence, provider
  payload, or external model output.
- Last.fm track-level history stays in Music.
- Exact location and payloads stay in Environment.
- CRM stores only daily direct-chat time bounds and direction counts, explicit
  deleted-day ordering markers, bounded identity-review hints, and
  HMAC-pseudonymized provider identifiers. There is no field for a message body,
  title, attachment, reaction, or arbitrary Beeper payload; allowed free-text
  hints remain trusted bridge-supplied profile metadata.
- The macOS bridge's encrypted local state is a separate source-side trust
  boundary. It contains the random writer grant/epoch, exact current and
  superseded durable outbox bytes, raw provider ids, bounded profile hints, and
  a bounded metadata index required for replay and reconciliation.
  Content-bearing Beeper response bytes enter process
  memory, but message text, titles, attachments, reactions, and other content
  fields are never intentionally modeled, logged, persisted, or uploaded.
- Sync Diagnostics stores only bounded operational summaries and allowlisted
  component-error fields; it never owns provider payloads or source records.
- Document originals/OCR stay in Vault.
- Insights persists aggregate requests, readiness/coverage/rejection diagnostics,
  hypothesis decisions, and candidate projections only; it never copies the raw
  daily series or source payloads.
- Timeline owns no source copy.
- Finance owns no source copy.
- Knowledge owns no source copy.

This makes cross-context disclosure reviewable at the public API boundary.
Persona tables are classified as simulated agent state and are not exposed
through the curated raw-data Inspector.

### Logbook upkeep bookkeeping

Two additive tables in <code>logbook.db</code> record memory upkeep. Neither
alters the entry, search, link, or provenance tables.

| Table | Responsibility |
|---|---|
| <code>log_entry_reviews</code> | One row per entry and kind (<code>correction</code> or <code>open_question</code>): the entry was examined for that kind of upkeep work and needs nothing further. Stores the entry id, the kind, the connection id of the caller, and the creation time. |
| <code>logbook_upkeep_runs</code> | One row per accepted upkeep report: agent, the entry id the current-state document is reported to cover, the number of newly recorded reviews, an optional note of at most 300 characters, the connection id of the caller, and the creation time. |

A review row only removes its entry from future upkeep worklists. It does not
flag, demote, or hide the entry anywhere else. The highest covered entry id of
an agent's runs is its state cursor. Both tables are hidden from the curated
raw-data Inspector, and no tool returns their rows except the latest run of
the agent named in an upkeep worklist.

### Insights pattern ledger

The additive Insights lifecycle keeps delivery, evidence, and owner-visible truth
separate:

| Table | Responsibility |
|---|---|
| <code>pattern_scan_tasks</code> | Expiring caller-bound handles for native MCP clients, linked to shared scan receipts. A cancellation applies to one handle. |
| <code>pattern_scan_requests</code> | Stable public scan id, canonical/diagnostic lane, bounded parameters, queued/running/retrying/terminal state, attempt count, terminal run link, and privacy-safe failure summary |
| <code>pattern_runs</code> | Terminal status, window, model/feature versions, authority, readiness, feature coverage, rejection funnel, warnings, duration, and receipt link |
| <code>pattern_run_sources</code> | Bounded aggregate source state and coverage for one run |
| <code>pattern_evidence</code> | Immutable per-run hit, comparable-miss, contradiction, or non-evaluable decision with aggregate statistics |
| <code>pattern_candidates</code> | Current canonical projection, evidence lifecycle counters/pointers, bounded transition history, and independent owner preference |

Oban owns retryable delivery; <code>insights.db</code> owns the user-visible
receipt. If enqueue fails, the request becomes explicitly failed rather than
remaining ambiguous. Canonical requests coalesce while active, and retries keep
one public scan id. Terminal runs outlive operational Oban rows.

Only a ready, source-complete default-window canonical run may project evidence.
Diagnostic, partial, non-ready, and failed run metadata remains inspectable;
non-authoritative hypothesis evidence is immutable when available and never
updates a candidate. A truncated run has no hypothesis evidence. Candidate
pointers distinguish the latest evaluation from the last positive canonical
evidence so weakening can retain the evidence it is weakening.

Legacy model-v1 candidates remain readable. One unambiguous factor/outcome/lag
match is adopted in place when authoritative v2 evidence arrives, preserving id
and owner preference; ambiguous matches fail closed rather than merging rows.

### CRM chat metadata tables

The additive CRM foundation keeps each concern separate:

| Table | Responsibility |
|---|---|
| <code>crm_chat_source_instances</code> | Installation-specific HMAC receipt lane, contiguous sequence, latest upload coverage range/completeness, last success |
| <code>crm_external_identities</code> | Installation-independent HMAC account/network/peer identity, candidate/confirmed/ignored state, optional CardDAV UID, bounded review hints and revision |
| <code>crm_chat_activity_days</code> | Per-identity/local-day first/last UTC timestamps and counts, or an explicit deletion marker, plus writer epoch and monotonic accepted order within that epoch |
| <code>crm_chat_ingest_batches</code> | Newest 512 receipts per source lane: opaque receipt, HMAC batch id, keyed canonical-payload digest, sequence, coverage, schema version, accepted counts, and writer epoch |
| <code>crm_chat_writer_lease</code> | Singleton destination-wide fenced-writer state: HMAC installation and grant, epoch, server-time expiry/release, revision, and acquired/renewed timestamps |
| <code>crm_external_identity_tombstones</code> | Minimal HMAC account/network/peer replay suppression for identities removed by contact forget |

Writer-lease transitions and nonduplicate batch acceptance are serialized with
immediate CRM transactions. Batch acceptance updates the receipt, source
progress, identities, and daily snapshots atomically. Exact retained duplicates
are acknowledged before fence validation but perform no mutation. A takeover
increments the writer epoch, and the day upsert accepts a higher epoch before
considering installation-local accepted order; this prevents delayed old-writer
snapshots from replacing current rows. Admission fails closed before committing growth beyond 32
source lanes globally or 8 per account, 10,000 identities globally or 5,000 per
account, and 250,000 activity days globally or 100,000 per account. The limits
may be lowered but never raised by application configuration. Receipt pruning
runs in the same transaction and preserves the newest 512 rows for each source
lane; retry/idempotency recognition is therefore bounded to that retained
window, while contiguous source sequence remains durable. A candidate is
invisible to CRM reads until explicit owner
confirmation. Ignoring purges its review hints and activity while retaining the
ignored marker. Reconsidering returns a confirmed or ignored row to candidate
review; it does not reconstruct data already deleted by ignore. Relinking a CRM
contact moves its confirmed external identities. Forgetting deletes those
identities and their activity and retains only minimal HMAC account/network/peer
tombstones so a later replay, including from a new installation, cannot
resurrect them.

### macOS bridge local state

The development bridge keeps a separate, bounded source-side state envelope in
its Application Support directory. The file is canonical JSON sealed with
AES-256-GCM and authenticated context; its random 32-byte key, the two
credentials, installation UUID, initialized-state witness, and non-secret
credential-update witness live in distinct device-only, non-synchronizing
Keychain slots. The update witness is written before either bearer changes and
is removed only after the complete pair or a complete clear is read back; a
surviving witness blocks startup and activation across relaunch. The envelope
and process-lock file are excluded from backup, reject symbolic links, and use
owner-only filesystem permissions. The default encrypted-file ceiling is 64 MiB.

The plaintext state shape—visible only after successful local decryption—holds:

- synchronization disabled/enabled state, a hashed canonical-destination
  binding, and a key-derived binding that prevents a different state-encryption
  key—and therefore a different derived index key—from interpreting the existing
  metadata index;
- one 32–128-character random writer grant, its last owned epoch, and a durable
  reconciliation-required flag;
- at most 32 stable account lanes;
- at most 250,000 absolute daily aggregates with raw peer IDs and bounded
  profile hints;
- at most 25,000 raw chat/routing locators with opaque cursors and last-scan
  timestamps;
- at most 250,000 keyed message fingerprints mapped only to day, direction, and
  timestamp, never raw message IDs or content;
- at most one current pending batch per account plus bounded superseded batches,
  with one defensive global ceiling of 512 across both forms. Each retains the
  exact canonical CRM request bytes, sequence, counts, affected-day revisions,
  and the optional frozen writer grant/epoch that accompanied those immutable
  bytes. A superseded entry also tracks which affected days still require
  replacement under the current writer epoch; split replacement batches remove
  that coverage incrementally without relabelling or discarding the old bytes.

The decoder independently rechecks string, count, body, collection, and total
state limits before use. The current envelope is schema version 2; a version-1
envelope decodes in place, preserves every legacy pending body byte exactly, and
leaves its writer grant and frozen fence absent rather than inventing current
authority. Losing or replacing either ciphertext or its Keychain
key is not treated as empty state. A surviving initialized-state witness with a
missing state file also fails closed, because silently starting a new lane could
duplicate or reorder durable CRM activity.

Every load/save validates the key-derived binding against the actual encryption
key. An allowed empty-outbox reset writes the replacement-key binding into the
fresh encrypted state, preserves the installation UUID, and requires engine
recreation; the two crash windows either preserve the old state or finish the
staged replacement on load.

The public engine derives and acquires the canonical nonblocking Application
Support lock internally, so a second live engine fails. Only internal test
initializers can omit or replace that path. The native app acquires one
application lease before reading configuration and keeps a single engine
lifecycle; a second process cannot operate the same state.

The named <code>diagnostics:read</code> surface is the only MCP disclosure from
Sync Diagnostics. It maps fields explicitly, keeps component errors out of list
responses until one retained row is requested, and never serializes an Ecto row
or provider source map wholesale. Every retained row is re-allowlisted and
redacted at disclosure time as well as on write, so adopted or directly inserted
legacy data cannot bypass the MCP boundary. An unavailable diagnostics store is
reported explicitly rather than appearing as empty history. The separate Request
Log and runtime logs are not part of this scope.

## Identity

Avoid cross-database row-id coupling.

- Vault documents use stable application-defined logical references.
- Todo items use stable application-defined logical references.
- Evidence links store stable refs, not foreign row ids.
- Pattern candidates use semantic fingerprints independent of changing evidence.
- Persona, Zettel, and Logbook share a validated logical project-agent slug.
  OAuth subjects and client ids remain separate authentication/audit identities
  and never become Persona row keys.
- An agent's current-state document is an ordinary row set in the Zettel
  <code>documents</code> table under the key
  <code>memory/&lt;agent&gt;/current</code>. It adds no table and no migration;
  each changed write is a new version, identical content writes nothing, and
  earlier versions are kept.

## Deletion semantics

Important soft/durable behaviors:

- Vault delete is soft; originals remain immutable and can be restored by dedup logic.
- Logbook entries are never updated or deleted. A correction or resolution is a
  separate link row from the later entry to the earlier one, so a mistaken link
  can only flag and demote an entry that stays fully readable. Write provenance
  is stored per new entry and is not backfilled for older entries. Upkeep
  review and run rows are append-only bookkeeping; no tool updates or deletes
  them, and they never change an entry.
- Todos retain soft-delete/provider reconciliation information.
- OAuth authorization requests are short-lived and single-use. Expired,
  consumed, and denied rows are pruned by the Auth retention sweep; issued codes
  have their own independent expiry and single-use state.
- Oban rows are operational and pruned after their retention window; domain run
  history is stored in owning contexts when it must outlive the queue.
- Mood and symptom observations keep pending terminology in their owning store.
  The queue carries only the observation kind and ID. If enqueue fails after
  the observation commits, a five-minute sweep recovers the pending work.
- A food-photo entry is committed to <code>foodlog.db</code> before its Oban
  analysis job is accepted. The entry id remains stable across queue/provider
  retries, and terminal finalization inserts macro items at most once.
- Sync Diagnostics stores no successful runs, keeps at most 20 failed/partial
  rows per source/resource lane, hides rows older than 30 days, and physically
  removes expired rows on writes and through a daily retention sweep.
- Pattern candidates retain bounded transition history and separate owner
  preference. Run and immutable evidence reads are bounded at the API; they are
  not inferred from the candidate summary.
- Re-importing an overlapping Whoop Journal export upserts observations; absence
  from a partial file never acts as deletion or an implicit false answer.
- Provider-neutral Health source objects are append-only revisions. A higher
  revision becomes current only after successful projection; a failed correction
  preserves the previous current projection. Removal requires an explicit
  tombstone, and omission from any batch is never deletion. Apple quantities are
  immutable. Apple workout and sleep composites carry the last observed server
  head as <code>base_revision</code>—zero for first delivery—but never select their
  new revision. The server assigns internal revisions to new content hashes,
  rejects historical non-head content when its predecessor is stale or
  unconfirmed, and allocates a new head when that historical content explicitly
  names the current head as predecessor. Thus A→B→A creates a new head only from
  B; a stale A retry returns <code>stale_base_revision</code>. It likewise rejects
  a novel correction whose predecessor is stale. When an unchanged local
  composite would intentionally become the successor, the companion rereads it
  and requires explicit user confirmation with the expected base. Another 409
  requires a fresh reread and confirmation; generic requeue never supplies that
  authority. The parent tombstone is terminal for every later new upsert.
  Sleep-stage removal sends the recomposed parent. An
  exact retry of the same accepted batch id and content remains idempotent,
  including after deletion.
- Apple version-2/version-3 raw sleep samples are immutable independent objects with
  explicit tombstones. They do not inherit the revision or wake-day semantics of
  the still-supported composed sleep-session shape. The current native client
  emits raw sleep and does not invent composed parents.
- Persona keeps one immutable generated row per logical agent and local date.
  V1 rows remain readable without backfill; additive composition rows identify
  V2 days. Episode chapter plans persist active and inactive decisions. Ritual
  and signal rows remain durable after their activation window expires; there
  is no Persona delete tool.
- Approval/audit records are append-oriented security evidence.
- The owner-only MCP request ledger in <code>audit.db</code> intentionally keeps
  plaintext tool arguments/results (64 KiB per body). It prunes on writer
  startup, hourly, and after each 200 writes to the newest 2,000 rows and 30
  days. Treat the database and its backups as PII-bearing private data.

Use domain tools rather than direct SQL for lifecycle changes.

## Encryption keys

### Settings store

<code>secrets.db</code> uses AES-256-GCM through <code>Mcp.Vault</code>.

- Preferred key: <code>SECRETS_KEY</code>.
- Fallback: stable SHA-256 derivation from <code>SECRET_KEY_BASE</code>.
- A malformed explicit key aborts startup.

### Vault originals

- Preferred key: <code>DOCUMENTS_CIPHER_KEY</code>.
- Fallback: domain-separated HMAC derivation from <code>SECRET_KEY_BASE</code>.
- A malformed explicit key aborts startup.

Keys must be backed up separately from data volumes. Do not rotate either key
without a tested re-encryption/migration procedure; substituting a new key makes
existing ciphertext unreadable.

## Backup set

A recoverable backup needs:

- the full data volume, including SQLite WAL-consistent state,
- the dedicated document-originals volume,
- private-network sidecar state if the same node identity should survive,
- <code>SECRET_KEY_BASE</code>,
- explicit <code>SECRETS_KEY</code> if configured,
- explicit <code>DOCUMENTS_CIPHER_KEY</code> if configured,
- deployment configuration required to reconnect providers.

Store key material outside the same backup archive as ciphertext when practical.

## Restore principles

1. Restore files with correct ownership for the release user.
2. Restore the required encryption keys before boot.
3. Boot one application node.
4. Let current additive migrations run.
5. Verify <code>/ready</code>.
6. Verify Console login and passkey state.
7. Verify Data Sources without forcing every provider at once.
8. Verify Vault can decrypt a known logical asset.
9. Verify audit-chain health.

If all passkeys are lost but data/keys are intact, use the documented host-only
break-glass operation. See [Troubleshooting and Recovery](Troubleshooting-and-Recovery).

## Operational warning: partial restarts

Restart the application and its private-network access layer as one deployment
unit. A partial restart can leave the public MCP route healthy while private
Console access remains unavailable. Recover with a full stack restart and verify
the configured private origin.
