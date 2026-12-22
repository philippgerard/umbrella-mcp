# Scope Reference

This is the complete supported scope vocabulary for the documented repository
snapshot. Tool names are MCP wire names.

Legend:

- **Sensitive grant**: adding the scope to a connection requires passkey approval.
- **Direct**: a scoped call executes without the per-action approval substrate.
- **Approval**: every effect tool in the scope enters the per-action approval
  substrate unless an applicable delegated policy permits auto-execution.
- **Mixed**: some tools execute directly and specific tools stage a sensitive effect.

## Summary

| Scope | Sensitive grant | Execution tier | Primary disclosure or authority |
|---|---:|---|---|
| <code>time:read</code> | No | Direct | Time and timezone conversion |
| <code>mcp:read</code> | No | Direct | Connection identity and scoped context bootstrap |
| <code>diagnostics:read</code> | Yes | Direct | Curated provider lifecycle and redacted failed/partial sync history |
| <code>persona:read</code> | No | Direct | Simulated factorized agent state plus fixed ritual and signal catalogs |
| <code>persona:write</code> | No | Direct | Typed, expiring Persona ritual and explicit signal overlays |
| <code>logbook:read</code> | No | Direct | Agent log entries |
| <code>logbook:write</code> | No | Direct | Append agent log entries |
| <code>zettel:read</code> | No | Direct | Notes and versioned documents |
| <code>zettel:write</code> | No | Direct | Note/document lifecycle |
| <code>health:read</code> | No | Direct | Health records and provider status |
| <code>health:log</code> | No | Direct | Symptom report/observation/review workflow |
| <code>health:write</code> | No | Direct | Health records and provider sync |
| <code>music:read</code> | No | Direct | Last.fm archive and sync state |
| <code>mood:read</code> | Yes | Direct | Confirmed mood records and aggregates |
| <code>mood:write</code> | Yes | Direct | Mood report/observation/review workflow |
| <code>parqet:read</code> | Yes | Direct | Local portfolio ledger and Connect status |
| <code>parqet:write</code> | Yes | Direct | Local ledger and Parqet synchronization |
| <code>cron:read</code> | No | Direct | Scheduled-action catalog and schedules |
| <code>cron:write</code> | No | Approval | Create/update/delete/run schedules |
| <code>kagi:read</code> | No | Direct | Web search and extraction |
| <code>knowledge:read</code> | No | Direct | Federated knowledge search; Vault still requires <code>vault:read</code> |
| <code>timeline:read</code> | Yes | Direct | Federated daily summaries across sensitive sources |
| <code>environment:read</code> | No | Direct | Persisted location/weather/AQ/pollen summaries |
| <code>location:write</code> | No | Direct | Manual location correction |
| <code>todo:read</code> | No | Direct | Local tasks, status, evidence refs |
| <code>todo:write</code> | No | Direct | Local task mutation and queued CalDAV sync |
| <code>insights:read</code> | Yes | Direct | Federated aggregate correlations, pattern candidates, receipts, and run evidence |
| <code>insights:write</code> | Yes | Direct | Queue canonical or isolated diagnostic pattern discovery |
| <code>cal:read</code> | No | Direct | CalDAV calendars and events |
| <code>cal:write</code> | No | Mixed | Create direct; update/delete approval-gated |
| <code>contacts:read</code> | No | Direct | CardDAV address books and contacts |
| <code>contacts:write</code> | No | Mixed | Create direct; update/delete approval-gated |
| <code>crm:read</code> | No | Direct | Relationship history and nudges |
| <code>crm:write</code> | No | Direct | Local relationship mutations |
| <code>vault:read</code> | No | Direct | Document metadata and OCR search |
| <code>vault:write</code> | No | Direct | Ingest, metadata update, reprocess, soft delete |
| <code>triggers:read</code> | No | Direct | Rule catalog, metrics, and fire history |
| <code>triggers:write</code> | No | Approval | Rule mutation and explicit firing |
| <code>scalable:read</code> | Yes | Direct | Scalable connection state and fixed hosted-MCP portfolio/market reads |
| <code>scalable:write</code> | Yes | Direct | Owner-bound Scalable connection URL only; no portfolio or order mutation |
| <code>alpaca:read</code> | Yes | Direct | Brokerage account, market, position, and order reads |
| <code>alpaca:trade</code> | Yes | Approval | Place/cancel/close brokerage effects |
| <code>finance:read</code> | Yes | Direct | Federated configured-source summaries; currently Parqet/Alpaca/Scalable/Bank |
| <code>food:read</code> | No | Direct | Food, nutrition, goals, weight, analytics |
| <code>food:write</code> | No | Direct | Food/water/weight logging and correction |
| <code>email:read</code> | No | Direct | IMAP reads, with optional folder sandbox |
| <code>email:write</code> | No | Direct | Save IMAP drafts |
| <code>email:send</code> | Yes | Approval | SMTP delivery within send policy |
| <code>bank:read</code> | Yes | Direct | Accounts, transactions, reports, categories |
| <code>bank:write</code> | Yes | Direct | Local categorization, aliases, labels, nudges |

## Core

### <code>time:read</code>

Read current time and perform offset/DST-aware timezone conversion.

Tools: <code>time_get_current_time</code>, <code>time_convert_time</code>.

### <code>mcp:read</code>

Inspect the authenticated connection and bootstrap a conversation with a compact
context response filtered by its granted scopes. The optional logical
<code>agent</code> selects Persona, Zettel inbox, and Logbook state independently
of OAuth identity.

Tools: <code>mcp_whoami</code>, <code>mcp_get_context</code>.

### <code>diagnostics:read</code> — sensitive grant

Inspect registered external providers through privacy-safe lifecycle snapshots
and the bounded Sync Diagnostics ledger. List calls return current coarse state
and redacted failed/partial run summaries; the detail call adds only the stored,
allowlisted component-error fields. Account labels, credentials, URL queries,
provider payloads, MCP Request Log bodies, and runtime logs are never returned.

Adding this scope to an OAuth connection or named service token requires one
fresh passkey approval. Calls then execute directly and remain request-audited;
they do not define <code>policy/0</code> or create a Pending Action per read.

Tools: <code>diagnostics_list_sources</code>,
<code>diagnostics_get_source_snapshot</code>,
<code>diagnostics_list_sync_failures</code>,
<code>diagnostics_get_sync_failure</code>.

### <code>persona:read</code>

Read or lazily materialize the deterministic simulated daily state for an
explicit logical project agent, including V2 facets, optional episode, stored
phases, current effective presentation guidance, and active typed overlays.
Also list the fixed ritual and explicit-signal catalogs. The state is advisory
and cannot change accuracy, safety, authority, respect, or task completion.

Tools: <code>persona_get_today</code>, <code>persona_list_rituals</code>,
<code>persona_list_signals</code>.

### <code>persona:write</code>

Perform one fixed, time-bounded ritual or record one explicit, typed and
expiring signal bucket for a logical project agent. These calls accept no
free-form behavior instruction or provider payload, support caller-scoped
idempotency, and execute directly because they change only local presentation
state.

Tools: <code>persona_perform_ritual</code>,
<code>persona_record_signal</code>.

See [Agent Persona](Domain-Agent-Persona).

## Logbook and Zettel

### <code>logbook:read</code>

Read and FTS-search append-only agent log entries, and fetch entries of one
agent by id. Results flag entries that a later entry corrected or resolved;
flagged entries are never hidden. A fetch by id reports an id of another agent
as missing and never returns its content.

<code>logbook_upkeep</code> lists the memory upkeep work: pending counts for
every agent with a canonical slug, or one agent's bounded worklist with entry
text. With this scope alone it also reveals whether an agent's current-state
document exists, its version, update time, and character count. The document
content is returned only to a connection that also holds
<code>zettel:read</code>.

Tools: <code>logbook_read</code>, <code>logbook_search</code>,
<code>logbook_get</code>, <code>logbook_upkeep</code>.

### <code>logbook:write</code>

Append a dated log entry for an agent, optionally linked to earlier entries of
the same agent that it corrects or resolves, and link two existing entries
after the fact. Entries are never edited or deleted.

This scope does not return entry text, but link validation and the correction
hint confirm facts about earlier entries: whether an entry id exists, whether
it belongs to the named agent, whether it contains a given quote, and which
earlier entries share keywords with a newly written entry. Hint snippets of
earlier entries require <code>logbook:read</code> as well.

<code>logbook_upkeep_report</code> records the result of a memory upkeep run:
which entries were reviewed and how far the current-state document reflects
the Logbook. It writes bookkeeping only and never edits, hides, or deletes an
entry or a document. Its receipt holds pending counts, and its reason codes
confirm whether an entry id belongs to the named agent; an id of another agent
is reported like an id that does not exist.

Tools: <code>logbook_write</code>, <code>logbook_link</code>,
<code>logbook_upkeep_report</code>.

### <code>zettel:read</code>

Read/search inbox notes and versioned documents, including document history and listing.
With <code>mcp:read</code>, this scope also places the agent's current-state
document (<code>memory/&lt;agent&gt;/current</code>) in the <code>memory</code>
section of <code>mcp_get_context</code>; that is the same text
<code>zettel_doc_get</code> returns.

Tools: <code>zettel_get_inbox</code>, <code>zettel_search_notes</code>,
<code>zettel_doc_get</code>, <code>zettel_doc_history</code>,
<code>zettel_doc_list</code>.

### <code>zettel:write</code>

Post, keep, discard, or bulk-discard notes and set versioned documents.
Document writes keep every earlier version, skip identical content, and accept
an expected version. A write result never returns document content. Without
<code>zettel:read</code> it still reveals whether a key exists, its current
version number, the stored character count of a current-state document (in a
<code>shrink_guard</code> rejection), and whether the submitted content equals
the latest version (<code>unchanged: true</code>).
Writes to an agent's current-state document must name the version they
replace, are capped in size, and are refused when one write drops more than a
quarter of a sizeable document. These guards catch accidents; they do not
prove that the writer read the document, do not detect replaced lines or
gradual shrinkage, and do not bind the document to one connection. Version
history is the recovery. See
[Knowledge, Notes, and Vault](Domain-Knowledge-Notes-and-Vault#current-state-document).

Tools: <code>zettel_post_note</code>, <code>zettel_keep_note</code>,
<code>zettel_discard_note</code>, <code>zettel_discard_notes</code>,
<code>zettel_doc_set</code>.

## Health and Mood

### <code>health:read</code>

Read activity, daily biometrics, body composition, vitals, blood panels and
markers, symptom observations including their review state, confirmed-only
symptom summaries, medication/supplement regimens, weight series, registered
sources, Whoop/Withings connection state, provider-neutral metric, projection,
resolved-day, and session reads, paginated normalized single measurements,
bounded Apple quantity-series evidence, derived Apple sleep sessions, and the
versioned intake and coverage status.

Tools: <code>health_get_activity_events</code>,
<code>health_get_biometric_daily</code>, <code>health_get_blood_markers</code>,
<code>health_get_blood_panels</code>, <code>health_get_body_composition</code>,
<code>health_get_daily_summary</code>, <code>health_get_intake_status</code>,
<code>health_get_metric_catalog</code>,
<code>health_get_metric_series</code>, <code>health_get_observations</code>,
<code>health_get_quantity_series_points</code>,
<code>health_get_resolved_day</code>, <code>health_get_sessions</code>,
<code>health_get_sleep_sessions</code>, <code>health_get_symptom_summary</code>,
<code>health_get_symptoms</code>, <code>health_get_vital_measurements</code>,
<code>health_health_check</code>, <code>health_list_markers</code>,
<code>health_list_medications</code>,
<code>health_list_quantity_series</code>, <code>health_list_sources</code>,
<code>health_list_supplements</code>, <code>health_weight_series</code>,
<code>health_whoop_oauth_status</code>, <code>health_whoop_unmapped_sports</code>,
<code>health_withings_oauth_status</code>.

### <code>health:log</code>

Use the symptom terminology and evidence workflow. Explicit reports are
confirmed; agent observations require confidence and stay out of summaries until
owner review.

Tools: <code>health_get_symptom_taxonomy</code>,
<code>health_observe_symptom</code>, <code>health_report_symptom</code>,
<code>health_review_symptom</code>.

### <code>health:write</code>

Upsert/delete clinical and biometric records, manage medication/supplement
episodes, and request provider synchronization.

Tools: <code>health_add_medication</code>, <code>health_add_supplement</code>,
<code>health_delete_activity</code>, <code>health_delete_biometric_daily</code>,
<code>health_delete_blood_panel</code>, <code>health_delete_body_composition</code>,
<code>health_delete_medication</code>, <code>health_delete_supplement</code>,
<code>health_delete_vital_measurement</code>, <code>health_update_medication</code>,
<code>health_update_supplement</code>, <code>health_upsert_activity</code>,
<code>health_upsert_biometric_daily</code>, <code>health_upsert_blood_panel</code>,
<code>health_upsert_body_composition</code>,
<code>health_upsert_vital_measurement</code>,
<code>health_whoop_force_sync</code>, <code>health_withings_force_sync</code>.

### <code>mood:read</code> — sensitive grant

Read confirmed mood observations and daily aggregates. The scope itself is
sensitive because mood data and its aggregates are unusually private.

Tools: <code>mood_get_daily_summary</code>, <code>mood_list</code>.

### <code>mood:write</code> — sensitive grant

Fetch the canonical taxonomy, submit explicit reports or confidence-bearing
observations, and review pending evidence/terminology decisions.

Tools: <code>mood_get_taxonomy</code>, <code>mood_observe</code>,
<code>mood_report</code>, <code>mood_review</code>.

## Music and Food

### <code>music:read</code>

Read completed Last.fm scrobbles, daily summaries, top items, and durable
synchronization/backfill status. Currently-playing rows are not persisted.

Tools: <code>music_get_daily_summary</code>, <code>music_get_scrobbles</code>,
<code>music_get_sync_status</code>, <code>music_get_top_items</code>.

### <code>food:read</code>

Read entries, day summaries, goals, profile, weight history, review queues,
external food lookup results, nutrition history/adherence, caffeine analysis,
computed targets, and CSV export.

Tools: <code>food_analyze_caffeine</code>,
<code>food_compute_target_goals</code>, <code>food_export_csv</code>,
<code>food_get_adherence_summary</code>, <code>food_get_day_summary</code>,
<code>food_get_entries</code>, <code>food_get_entry</code>,
<code>food_get_goals</code>, <code>food_get_needs_review</code>,
<code>food_get_user_profile</code>, <code>food_get_weight_history</code>,
<code>food_lookup_barcode</code>, <code>food_lookup_food</code>,
<code>food_query_history</code>, <code>food_recalibrate_goals_from_history</code>.

### <code>food:write</code>

Log food, barcode items, water, and weight; manage profile/goals; correct,
confirm, delete, or reanalyze entries/items. Photo logging returns a durable
queued receipt; <code>food_get_entry</code> exposes the result after background
analysis, and a completion trigger may wake the agent with the final status.

Tools: <code>food_confirm_item</code>, <code>food_delete_entry</code>,
<code>food_delete_item</code>, <code>food_log_barcode</code>,
<code>food_log_food</code>, <code>food_log_water</code>,
<code>food_log_weight</code>, <code>food_reanalyze_entry</code>,
<code>food_set_goals</code>, <code>food_set_user_profile</code>,
<code>food_update_entry</code>, <code>food_update_item</code>.

## Search and Knowledge

### <code>kagi:read</code>

Call Kagi search or extract a URL into Markdown. The tools fail closed when the
API key is absent.

Tools: <code>kagi_search</code>, <code>kagi_extract</code>.

### <code>knowledge:read</code>

Search Zettel notes/documents, Logbook, and CRM independently; optionally include
Kagi web results. Vault OCR text is included only when the same connection also
has <code>vault:read</code>.

Tools: <code>knowledge_search</code>.

## Timeline, Environment, and Location

### <code>timeline:read</code> — sensitive grant

Read compact daily/range summaries from Health, Mood, Food, Bank, Logbook,
Zettel, Calendar, CRM, Vault metadata, and Environment. Sources are isolated and
failures are reported under <code>sources_skipped</code>. Maximum range: 31 days.

Tools: <code>timeline_get_day</code>, <code>timeline_get_range</code>.

### <code>environment:read</code>

Read persisted daily location continuity, hourly weather, sunshine, air quality,
and pollen summaries. Reads are SQLite-only.

Tools: <code>environment_get_day</code>, <code>environment_get_range</code>.

### <code>location:write</code>

Set an explicit/manual location correction used at the highest precedence in
environment assignment.

Tools: <code>location_set</code>.

## Todos and Calendar

### <code>todo:read</code>

Read local durable tasks, sync health, connection-bound sync job status, legacy
approval status, and evidence references. Evidence target details remain hidden
without the target read scope.

Tools: <code>todo_check_approval_status</code>, <code>todo_get</code>,
<code>todo_list</code>, <code>todo_list_evidence</code>,
<code>todo_status</code>.

### <code>todo:write</code>

Create/update/complete/delete local tasks and manage evidence refs directly.
<code>todo_sync</code> queues a CalDAV VTODO sync without per-action approval.
Each sync requires a complete remote read and uses local revisions and remote
ETags to protect against concurrent changes.

Tools: <code>todo_complete</code>, <code>todo_create</code>,
<code>todo_delete</code>, <code>todo_link_evidence</code>,
<code>todo_sync</code>, <code>todo_unlink_evidence</code>,
<code>todo_update</code>.

### <code>cal:read</code>

List calendars, fetch ranged/upcoming events, and poll staged calendar approval status.
<code>cal_get_events</code> accepts <code>detailed=true</code> to report whether
the selected calendar view is complete and to expose bounded per-calendar
provider errors; its default remains the compact events-only response.

Tools: <code>cal_check_approval_status</code>, <code>cal_get_events</code>,
<code>cal_get_upcoming</code>, <code>cal_list_calendars</code>.

### <code>cal:write</code>

Create uses create-only semantics and executes directly. Update/delete stage an
ETag/content-bound approval.

Tools: <code>cal_create_event</code>, <code>cal_update_event</code>,
<code>cal_delete_event</code>.

## Contacts and CRM

### <code>contacts:read</code>

List address books and contacts, search/get contacts, compute year-agnostic
birthdays, and poll approval status.

Tools: <code>contacts_birthdays</code>,
<code>contacts_check_approval_status</code>, <code>contacts_get</code>,
<code>contacts_list</code>, <code>contacts_list_addressbooks</code>,
<code>contacts_search</code>.

### <code>contacts:write</code>

Create is direct and cannot overwrite an existing CardDAV object. Update/delete
are ETag-bound and approval-gated; update preserves unmodeled vCard properties.

Tools: <code>contacts_create_contact</code>,
<code>contacts_update_contact</code>, <code>contacts_delete_contact</code>.

### <code>crm:read</code>

Read contact relationship profiles, interactions, owner-confirmed daily
direct-chat metadata, overdue cadence items, search results, and upstream-orphan
reconciliation state. Only confirmed outbound chat activity resets cadence;
inbound-only days remain readable.

Tools: <code>crm_get_overdue</code>, <code>crm_get_profile</code>,
<code>crm_list_chat_activity</code>, <code>crm_list_contacts</code>,
<code>crm_list_interactions</code>,
<code>crm_list_orphans</code>, <code>crm_search</code>.

### <code>crm:write</code>

Mutate the local relationship layer: interactions, notes, cadence, tags, relinks,
and owner-directed forgetting.

Tools: <code>crm_add_note</code>, <code>crm_delete_interaction</code>,
<code>crm_delete_note</code>, <code>crm_forget_contact</code>,
<code>crm_log_interaction</code>, <code>crm_relink_contact</code>,
<code>crm_set_cadence</code>, <code>crm_tag_contact</code>,
<code>crm_untag_contact</code>, <code>crm_update_note</code>.

## Vault

### <code>vault:read</code>

Read document metadata/status and search OCR-derived page text. Original downloads
remain Console-only.

Tools: <code>vault_get_document</code>,
<code>vault_list_documents</code>, <code>vault_search</code>.

### <code>vault:write</code>

Ingest bounded URL/base64 content, update metadata, re-run the pipeline, or soft-delete.

Tools: <code>vault_delete_document</code>, <code>vault_ingest</code>,
<code>vault_reprocess</code>, <code>vault_update_document</code>.

## Cron and Triggers

### <code>cron:read</code>

List the code/config-owned action allowlist and inspect schedules.

Tools: <code>cron_list_actions</code>, <code>cron_schedule_get</code>,
<code>cron_schedule_list</code>, <code>cron_check_approval_status</code>.

### <code>cron:write</code>

Create, update, delete, or run a schedule. Every operation stages passkey
approval unless a passkey-granted delegated policy permits it. Approval binds schedule
identity, canonical definition, and action-specification fingerprint. Approving
an enabled recurring schedule grants standing authority for later ticks.

Tools: <code>cron_schedule_create</code>,
<code>cron_schedule_delete</code>, <code>cron_schedule_run_now</code>,
<code>cron_schedule_update</code>.

### <code>triggers:read</code>

Inspect rules, the code-owned topic/metric catalogs, and fire history.

Tools: <code>trigger_get</code>, <code>trigger_history</code>,
<code>trigger_list</code>, <code>trigger_list_metrics</code>,
<code>trigger_list_topics</code>, <code>trigger_check_approval_status</code>.

### <code>triggers:write</code>

Create/update/delete a rule or explicitly request a fire. Every operation stages
passkey approval unless a passkey-granted delegated policy permits it. Approval binds
rule identity, canonical definition, and action-specification fingerprint.
Approving an enabled rule grants standing authority for future matching fires.
Event payload interpolation remains limited to declared short scalars.

Tools: <code>trigger_create</code>, <code>trigger_delete</code>,
<code>trigger_fire_now</code>, <code>trigger_update</code>.

## Financial scope grant policy

Every scope in the <code>parqet:*</code>, <code>scalable:*</code>,
<code>alpaca:*</code>, <code>bank:*</code>, and <code>finance:*</code>
namespaces is a sensitive grant. Adding one to an OAuth connection or named
service token requires a fresh passkey ceremony. Tightening this classification
does not revoke, remove, or retroactively re-approve a scope that a connection
already holds; it governs future additions.

Grant sensitivity does not change the execution tier. Once a connection holds a
financial scope, tools marked Direct below continue to execute as ordinary
scoped, audited calls. A tool enters per-action approval only when its own policy
requires it; <code>alpaca:trade</code> is both a sensitive grant and a per-action
approval tier.

## Parqet

### <code>parqet:read</code> — sensitive grant

Read the local portfolio/holding/activity/rent/quote ledger plus Connect status,
remote views, synchronization state, and net worth.

Tools: <code>parqet_get_portfolio</code>,
<code>parqet_get_remote_portfolio</code>, <code>parqet_get_sync_status</code>,
<code>parqet_help</code>, <code>parqet_holding_equity</code>,
<code>parqet_list_activities</code>, <code>parqet_list_holdings</code>,
<code>parqet_list_portfolios</code>, <code>parqet_list_quotes</code>,
<code>parqet_list_rent_schedules</code>,
<code>parqet_list_stale_parqet_views</code>,
<code>parqet_net_worth</code>, <code>parqet_status</code>.

### <code>parqet:write</code> — sensitive grant

Manage the local ledger, rent schedules, quotes, remote-view reconciliation, and
explicit synchronization to Parqet.

Tools: <code>parqet_add_activities</code>, <code>parqet_add_activity</code>,
<code>parqet_add_cash</code>, <code>parqet_add_commodity</code>,
<code>parqet_add_custom</code>, <code>parqet_add_liability</code>,
<code>parqet_add_real_estate</code>, <code>parqet_archive_holding</code>,
<code>parqet_archive_portfolio</code>, <code>parqet_connect_url</code>,
<code>parqet_create_portfolio</code>, <code>parqet_create_rent_schedule</code>,
<code>parqet_delete_activity</code>, <code>parqet_log_rental_income</code>,
<code>parqet_mark_parqet_view_deleted</code>,
<code>parqet_materialize_rent</code>, <code>parqet_rebuild_parqet_view</code>,
<code>parqet_revalue_holding</code>, <code>parqet_sync_to_parqet</code>,
<code>parqet_update_activity</code>, <code>parqet_update_holding</code>,
<code>parqet_update_rent_schedule</code>, <code>parqet_void_quote</code>.

## Scalable Capital, Alpaca, and Federated Finance

### <code>scalable:read</code> — sensitive grant

Read privacy-safe connection state and call only the 18 Scalable operations in
the gateway's fixed read allowlist. Because Scalable publishes operation names
without a stable unauthenticated schema catalog, the account's current input
schemas are discovered only after OAuth. <code>scalable_list_capabilities</code>
filters that live catalog against the code-owned allowlist;
<code>scalable_read</code> accepts one returned operation plus arguments matching
its live schema. Remote annotations and newly advertised operations cannot add
authority.

The allowlist covers account profile; accessible portfolios; portfolio overview,
holdings, cash, performance, transactions, transaction detail, and overnight
summary; security/derivative search; quote, chart, and news; and watchlist,
price-alert, and savings-plan reads. Eleven published watchlist, price-alert,
savings-plan, preview, submit, and cancel mutations remain withheld. See
[Finance, Bank, Parqet, Alpaca, and Scalable Capital](Domain-Finance-Bank-Parqet-and-Alpaca)
for the exact upstream names and trading boundary.

Tools: <code>scalable_status</code>,
<code>scalable_list_capabilities</code>, <code>scalable_read</code>.

### <code>scalable:write</code> — sensitive grant

Create a short-lived owner-bound URL that begins Scalable's DCR plus
Authorization Code/S256-PKCE browser flow. Despite the namespace suffix, this
scope exposes no hosted-MCP mutation, savings-plan change, or order. The owner
must first activate MCP access in Scalable under Profile → Security, complete
authorization in the browser, and finish the signed handoff opened from the
private Console. Scalable
allowlists hosted HTTPS callbacks, so the native registration uses the fixed
<code>http://127.0.0.1:49179/oauth/scalable/callback</code> redirect. The owner
copies that complete browser address after consent and pastes it back into the
owner-gated handoff page opened by the signed Connect link. Its CSRF-protected
completion and no-store responses accept the 15-minute state exactly once.
Neither callback URL, authorization code, nor state is written to umbrella
application request logs; the pasted URL, code, and provider query are not
persisted or reflected. This completion is a provider callback handoff, not
another MCP tool or an expansion of <code>scalable:write</code>. A token-exchange
failure consumes the attempt and
requires a fresh Connect link and restarted authorization. An existing binding
must be disconnected from Console → Data Sources before another account can be
linked.

Tool: <code>scalable_connect_url</code>.

### <code>alpaca:read</code> — sensitive grant

Read account, positions, order state, clock/calendar/assets/watchlists,
portfolio history, and stock/crypto market data. The account response remains
provider-shaped and does not reconstruct retired PDT fields.

The <code>closed</code> order filter means terminal orders, not fill-only or
closed-position profit and loss; canceled, rejected, and expired orders can also
appear. Portfolio history is account-wide rather than a per-position realized
profit-and-loss ledger. Pending approval requests are not Alpaca orders, and
<code>alpaca_check_approval_status</code> polls only an already known
<code>request_id</code>.

When the <code>request_id</code> itself was lost — a staging response that never
arrived — <code>alpaca_list_approval_requests</code> is the recovery surface. It
enumerates the approval-gated Alpaca requests staged by the calling connection,
newest first, filtered to that connection and never carrying the staged payload.
Terminal requests are included, so an already-executed order is distinguishable
from one that was never staged; a pending request appears here and nowhere in
<code>alpaca_get_orders</code>. It is the read a caller owes itself before
re-staging, because staging is not deduplicated and a blind retry creates a
second independently approvable request.

Tools: <code>alpaca_check_approval_status</code>,
<code>alpaca_get_account</code>, <code>alpaca_get_asset</code>,
<code>alpaca_get_calendar</code>, <code>alpaca_get_clock</code>,
<code>alpaca_get_crypto_bars</code>, <code>alpaca_get_order</code>,
<code>alpaca_get_orders</code>, <code>alpaca_get_portfolio_history</code>,
<code>alpaca_get_position</code>, <code>alpaca_get_positions</code>,
<code>alpaca_get_stock_bars</code>, <code>alpaca_get_stock_latest_quote</code>,
<code>alpaca_get_stock_latest_trade</code>,
<code>alpaca_get_stock_snapshot</code>, <code>alpaca_get_watchlists</code>,
<code>alpaca_list_approval_requests</code>.

### <code>alpaca:trade</code> — sensitive grant and per-action approval

Place stock orders, cancel orders, or close positions. Effects are content-bound
through the approval substrate and may be auto-executed only by a
passkey-granted policy, whose caps, target list, and expiry are optional. Position closes are valued conservatively for full,
quantity, and percentage closes; an unknown close amount always falls back to
manual approval. Polling publishes <code>executed</code> only after the executor
returned with a recorded outcome, and it is not proof of an Alpaca fill.

The scopes remain independent. A trade-only connection sees the three effect
tools but cannot call the read-scoped approval poller, enumerate its own staged
requests, or read the resulting Alpaca order — so it can stage an effect it is
then unable to observe or recover. An unattended routine therefore needs both
<code>alpaca:trade</code> and <code>alpaca:read</code>; if either is missing, it
must fail closed rather than retrying an indeterminate effect.

Tools: <code>alpaca_place_stock_order</code>,
<code>alpaca_cancel_order</code>, <code>alpaca_close_position</code>.

### <code>finance:read</code> — sensitive grant

Read per-source net worth, balances, and holdings across every configured Finance
account-source adapter. The current defaults are Parqet, Alpaca, Scalable, and
Bank. Scalable appears as <code>unavailable</code> until its authenticated runtime
schemas and payload shapes have been reviewed for safe normalization; direct
allowlisted Scalable reads remain available through its own scope.

This aggregate scope intentionally derives every configured adapter's read scope,
so adding a future source silently expands an existing <code>finance:read</code>
grant without another consent. It currently inherits
<code>scalable:read</code>. The single owner has accepted that continuing-source
contract. No cross-source/cross-currency grand total is computed because sources
can overlap and no FX rate is fabricated.

Tools: <code>finance_net_worth</code>, <code>finance_balances</code>,
<code>finance_holdings</code>.

## Insights

### <code>insights:read</code> — sensitive grant

Read joined daily factors, run direct correlations, list/get aggregate
candidates, poll durable scan receipts, and inspect bounded canonical/diagnostic
terminal run evidence across Food, Health, Music, Mood, and Environment. This
broad scope exposes summaries without requiring each upstream scope separately.

Tools: <code>insights_daily_factors</code>, <code>insights_correlate</code>,
<code>insights_list_patterns</code>, <code>insights_get_pattern</code>,
<code>insights_get_pattern_scan</code>,
<code>insights_list_pattern_runs</code>,
<code>insights_get_pattern_run</code>.

Run tools disclose bounded aggregate readiness, feature/source coverage,
warnings, rejection counts, lifecycle decisions, and privacy-safe failure
summaries. They do not disclose raw daily observations or provider payloads.

### <code>insights:write</code> — sensitive grant

Queue pattern discovery and receive a durable receipt. An unfiltered request is
canonical; any date or source parameter makes the run diagnostic. The call is a
local, non-destructive, non-idempotent write because it persists a request and
run evidence, but it does not use the per-action approval substrate. Concurrent
canonical requests coalesce onto the existing active scan id.

Clients also holding <code>insights:read</code> can receive a native task for the
same queued scan. Reading its result requires the current read grant. Cancellation
requires both grants and affects only the caller's handle.

Tools: <code>insights_discover_patterns</code>.

See [Insights and Pattern Discovery](Insights-and-Pattern-Discovery).

## Email

### <code>email:read</code>

List mailboxes/messages, search, and get messages over IMAP. Inbound OTP/2FA
secrets are redacted. Optional <code>EMAIL_READ_MAILBOX</code> confines all reads
to one folder and its subtree. Message reads retain the <code>body</code> field
while adding explicit completeness, omission, content-type, and attachment
metadata; only a bounded non-attachment text MIME part is fetched, and attachment
bytes are never returned inline.

Tools: <code>email_get_message</code>, <code>email_list_mailboxes</code>,
<code>email_list_messages</code>, <code>email_search</code>.

### <code>email:write</code>

Save a draft into the configured drafts mailbox.

Tools: <code>email_save_draft</code>.

### <code>email:send</code> — sensitive grant and per-action approval

Inspect the send policy, submit an SMTP message, and poll its approval. Target
allowlists and a daily cap apply. Delegated policy target evaluation requires
all recipients to be allowed and none denied.

Tools: <code>email_get_send_policy</code>,
<code>email_check_approval_status</code>, <code>email_send</code>.

## Bank

### <code>bank:read</code> — sensitive grant

Read PSD2 cache health/sessions, accounts, balances, transactions, categories,
rules, merchant aliases, nudges, recurring activity, reports, and suggestions.

Tools: <code>bank_health</code>, <code>bank_latest_balances</code>,
<code>bank_list_accounts</code>, <code>bank_list_categories</code>,
<code>bank_list_category_rules</code>, <code>bank_list_merchant_aliases</code>,
<code>bank_list_nudges</code>, <code>bank_list_sessions</code>,
<code>bank_list_transactions</code>, <code>bank_report_by_category</code>,
<code>bank_report_by_counterparty</code>, <code>bank_report_by_month</code>,
<code>bank_report_summary</code>, <code>bank_report_recurring</code>,
<code>bank_suggest_merchant_aliases</code>, <code>bank_suggest_rules</code>.

### <code>bank:write</code> — sensitive grant

Mutate the local bank cache's account labels, categories, rules, merchant
aliases, transaction categorization, and nudge acknowledgements. These are
local-tier writes and execute directly after the sensitive scope has been granted.

Tools: <code>bank_ack_nudge</code>, <code>bank_add_category_rule</code>,
<code>bank_add_merchant_alias</code>, <code>bank_create_category</code>,
<code>bank_delete_category</code>, <code>bank_delete_category_rule</code>,
<code>bank_delete_merchant_alias</code>, <code>bank_normalize_merchants</code>,
<code>bank_recategorize</code>, <code>bank_set_account_label</code>,
<code>bank_set_transaction_category</code>.
