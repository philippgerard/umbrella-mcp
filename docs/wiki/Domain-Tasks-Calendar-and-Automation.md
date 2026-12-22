# Tasks, Calendar, and Automation

## Todos

Scopes:

- <code>todo:read</code>
- <code>todo:write</code>

Persistence: <code>todos.db</code>.

Todos is provider-neutral and durable. Local reads never depend on CalDAV.

Task fields include:

- proposed/open/in-progress/completed/cancelled lifecycle,
- due and defer dates,
- project and parent,
- tags,
- recurrence,
- soft deletion,
- local revision,
- provider identity.

### Local mutation

Create/update/complete/delete are local operations. The stable local record
remains usable during CalDAV outages.

### CalDAV VTODO synchronization

<code>todo_sync</code> uses <code>todo:write</code> and returns an accepted
<code>job_id</code> without a passkey ceremony. Matching requests from the same
connection share an in-flight job. Poll <code>todo_status</code> with the
<code>job_id</code> from the same connection, using <code>todo:read</code>.
The job status is retained for roughly 24 hours after it finishes. Call
<code>todo_status</code> without an ID for general sync health and the latest
recorded run.

The worker:

1. Discovers VTODO-capable CalDAV collections.
2. Performs a complete remote read across all of them, unless the caller supplied
   an explicit per-sync calendar.
3. Reconciles local and remote identities.
4. Refuses destructive/push behavior after a partial read.
5. Uses the explicit calendar or configured default only as the create target
   for new local-only todos. All creates use the collections from this sync's
   complete read. Already-linked rows retain their provider identity.
6. Builds a revision-bound create/update/delete plan and validates it before writing.
7. Uses <code>If-None-Match</code>/<code>If-Match</code> for remote writes and
   checks each local revision again before sending its request.

CalDAV discovery, REPORT, and resource GET are replay-safe reads. When the
transport reports a closed socket for one of those requests, the client retries
it once immediately with a fresh request. PUT and DELETE are never retried at
this layer: a lost write response can leave the remote outcome uncertain, so the
next operation must begin with a fresh read and a new plan.

New locally generated VTODOs derive their resource filename from the stable,
safely encoded UID. This interoperates with providers that store a task under
its UID instead of preserving a client-selected filename. A completed PUT may
legally omit its response ETag. In that case the worker does not replay the
write: it verifies the safe response target with GET, then may perform one
REPORT against the exact target calendar collection to locate the UID.
Recovery succeeds only when one direct-child resource has the same UID, a
stored ETag, and matching portable task fields. The canonical href and ETag are
then persisted. A missing, ambiguous, unsafe, or mismatched result remains dirty
with an outcome-uncertain error.

Some providers omit local project and parent extensions when normalizing a
VTODO. Their absence is tolerated during post-write verification and later
pulls preserve the local values; an explicitly returned conflicting value still
fails verification. Portable fields such as title, description, status,
priority, dates, recurrence, and tags must match the prepared content.

Sync records the outcome in the run ledger. Exceptions and process exits during
remote writes mark that row <code>interrupted</code>. At startup, any
<code>running</code> rows abandoned by a prior execution are marked interrupted
without contacting CalDAV. An interruption can leave remote changes partially
applied. A fresh sync reconciles the provider state before attempting writes.

The collection URL is provider identity. Its display name is presentation metadata.

Default target:

- <code>TODOS_DEFAULT_CALENDAR</code>, a calendar name or URL.

Console → Settings can discover the VTODO-capable collections separately from
VEVENT calendar discovery. The picker shows human-readable names but persists
the selected canonical URL, so the default keeps stable provider identity even
when presentation metadata changes. This default answers only “where should a
new local-only todo be created remotely?” It does not hide other task calendars
from an ordinary all-calendar read.

### Evidence links

Tasks and target objects use application-defined logical references. A Todo
evidence link requires Todo authority and the target context's read scope. The
link never stores a cross-database row id.

## Calendar

Scopes:

- <code>cal:read</code>
- <code>cal:write</code>

Provider: CalDAV over Finch.

Reads list calendars/events/upcoming events. Calendar create uses create-only
semantics and executes directly. Update/delete stage an ETag-bound approval so
the owner approves the exact event and remote version.

<code>cal_get_events</code> preserves its compact events-only response by
default. For an authoritative read, pass <code>detailed=true</code>; the result
then includes <code>complete</code> and one success or error entry per selected
calendar. A false completeness value means the returned events are only the
successful subset. A client may retry a narrower date window or one named
calendar when a provider response exceeded a bound, but it must not present the
partial set as a complete calendar view. Selecting an unknown calendar produces
an empty, incomplete detailed result rather than claiming that the calendar is
empty.

All iCalendar/XML processing preserves raw UTF-8 bytes; do not convert multibyte
XML input with a character-list transformation that corrupts encoding.
CalDAV response bodies are byte-bounded while Finch streams them. Multistatus
XML uses a bounded SAX extractor in an unlinked heap-limited worker; it rejects
non-UTF-8 input, DTD/entity declarations, excessive depth/event counts, and
oversized individual values. Concurrent calendar reads are capped at four.
Legitimate DESCRIPTION or other single values above the XML value ceiling
require a deliberate increase of both the value and parser-heap ceilings.

## Cron schedules

Scopes:

- <code>cron:read</code>
- <code>cron:write</code>

Persistence: <code>cron.db</code>.

The context stores recurring and one-shot schedules. Oban's minutely
<code>Mcp.Cron.Tick</code> finds due rows and enqueues one durable run job each.
Slow actions never block the scheduler scan. Each queued due run carries the
canonical expected schedule definition, including its action kind and
fingerprint. The worker reloads and revalidates that definition immediately
before execution; an edited schedule or remapped action is discarded rather
than fired.

Every create, update, delete, and run-now request is sensitive. MCP and Console
paths both stage the fully resolved schedule for a fresh passkey approval unless
a delegated policy allows the MCP call. Approval binds the stable
<code>agent/name</code>, action kind/specification fingerprint, schedule, and
payload; definition or action-registry drift fails closed. Clients poll
<code>cron_check_approval_status</code> with <code>cron:read</code>.

In Console, every create, update, enable, disable, delete, or run-now proposal
opens an in-place passkey dialog over the same persisted row. Final enabled
state is not a presentation eligibility test. <code>Approve later</code>
preserves the pending row in the global Approvals inbox;
<code>Discard request</code> denies it. MCP proposals that require fresh manual
approval use the inbox directly; delegated-authorized calls may auto-execute.
The effective schedule does not change until execution succeeds, and completion
notices do not repeat its payload.

Approving an enabled recurring schedule grants standing authority for its future
ticks without another passkey per fire. A management-call daily cap does not
count those later fires. Disable or delete the schedule to stop that authority.
Run-now approval queues the content-bound effect so long command/agent actions
do not block the passkey request; the worker revalidates immediately before fire.

### Action registry

The built-in action is <code>prompt</code>: a natural-language instruction sent
to an optional external agent wake endpoint, configured as described in
[Configuration](Configuration#external-automation-cron-and-notifications).
The wake response records execution output but is not itself an owner-message
transport. Repository seeds are therefore disabled and channel-neutral. An
operator who needs external notification must explicitly review the prompt,
choose an installed delivery tool, and enable the trigger.

For the built-in wake action, transport success and turn success are separate.
A 2xx response is successful when its structured contract reports success; an
explicit <code>success: false</code>, <code>turn_completed: false</code>, or error
field records a failed action even when the endpoint used HTTP 200 to acknowledge
that a failure notice was already delivered. Older 2xx responses without those
structured fields retain their HTTP-success behavior. Run history stores only
the HTTP status and bounded contract flags or error presence. When supplied by
the wake endpoint, it also retains a validated run UUID and allowlisted failure
and notification-queue categories. It never retains the wake response body or error
text. Scheduled prompts send the job name separately as <code>task_name</code>,
so failure notices identify the task without quoting its private instructions.
Use the run UUID to correlate a failed schedule with the wake service logs.
A <code>checkpoint</code> failure category identifies an incomplete turn that
stopped at a continuation point; it is not evidence of a provider outage.
A queued notification confirms durable handoff, not delivery to the phone;
inspect the transport status before rerunning a task that may have completed
external actions.

Required configuration:

- wake endpoint URL
- wake endpoint bearer token

Operators can optionally expose additional <code>command</code> or
<code>webhook</code> actions through the <code>ACTIONS</code> JSON allowlist.
Jobs cannot call arbitrary actions outside that registry.

Schedules persist a non-secret fingerprint of the selected operator action. A
registry or wake-endpoint change disables an old schedule rather than silently
redirecting it. Pre-gate schedules are disabled during upgrade and require one
approved update to resume.

## Triggers

Scopes:

- <code>triggers:read</code>
- <code>triggers:write</code>

Persistence: <code>triggers.db</code>.

Triggers are cross-context IF-THEN rules with two kinds.

Every create, update, delete, and fire-now request is sensitive. MCP and Console
paths stage the complete canonical rule (and an exact rendered test-fire
payload) for fresh passkey approval unless a delegated policy allows the MCP
call. Existing rules use stable ids; create uses the unique rule name. Both are
paired with the selected action kind/specification fingerprint. Clients poll
<code>trigger_check_approval_status</code> with <code>triggers:read</code>.

In Console, every create, update, enable, disable, delete, or fire-now proposal
opens an in-place passkey dialog over the same persisted row. Final enabled
state is not a presentation eligibility test. <code>Approve later</code>
preserves the pending row in the global Approvals inbox;
<code>Discard request</code> denies it. MCP proposals that require fresh manual
approval use the inbox directly; delegated-authorized calls may auto-execute.
The effective rule does not change until execution succeeds, and completion
notices do not repeat its template or rendered fire payload.

### Event rules

An event rule matches a topic from the code-owned catalog, applies filters, and
enqueues one durable fire. The queued effect contains the exact canonical rule
that matched and the already-rendered action payload. The worker reloads the
rule and action binding immediately before execution; an edit, disable, delete,
or action remap makes the queued effect fail closed instead of applying the old
event to a new definition. At the worker boundary, the definition, durable
per-trigger execution lease, once-per-subject history, and cooldown are claimed
and checked in one transaction. A competing job snoozes while the lease is
active, then either observes the committed cooldown/dedup result or recovers an
expired orphaned lease. Legacy id-only queue entries fail closed.

Representative topics:

- Vault document state
- Approval resolved/auto-executed
- Health biometric/body/blood-panel writes
- Food budget/review events
- Zettel note posting
- Insights pattern changes

Once-per-subject dedup prevents repeated handling of the same subject.

### Condition rules

A condition rule polls a code-owned metric catalog and compares a value with a
threshold.

Properties:

- Edge-triggered: fires when false becomes true.
- The false-to-true edge is claimed atomically before the action starts, so
  overlapping evaluations cannot execute the same edge twice.
- Re-arms after the condition becomes false.
- Optional re-nag interval.
- Per-rule poll interval with cost floors.
- Remote metrics poll no faster than 15 minutes.
- Expensive metrics poll no faster than 60 minutes.
- A missing/no-value state is distinct from an evaluation error.

Two local metrics watch memory upkeep, the periodic pass that keeps an agent's
Logbook links and current-state document up to date (see
[Knowledge, Notes, and Vault](Domain-Knowledge-Notes-and-Vault#upkeep)). Both
take a required <code>agent</code> argument, and an agent without Logbook
entries is a no-value poll.

| Metric | Unit | Value | Extra fields |
|---|---|---|---|
| <code>logbook.upkeep_age_days</code> | days | Whole days since the agent's last recorded upkeep run. Before the first run it counts from the agent's first Logbook entry. | <code>never_ran</code> is true before the first run |
| <code>logbook.upkeep_pending</code> | items | Pending corrections plus pending open questions plus entries above the state cursor | <code>corrections</code>, <code>open_questions</code>, <code>state_entries</code> |

A rule such as "upkeep age of at least 3 days" turns a scheduled upkeep task
that silently stopped into a notification. The pending count inherits the
limits of the upkeep worklist: wording is matched against fixed lexicons, and
only an agent's newest 2000 entries are scanned for it.

### Actions and payloads

Trigger actions use the cron action registry plus a built-in owner notification.
Templates interpolate only declared short scalar fields. A Vault event does not
embed document content; a woken agent must fetch authorized data separately.

Approving an enabled rule grants standing authority for all future matching
events or condition edges, without another passkey per fire. A management-call
daily cap does not count those fires. Action registry, wake-endpoint, or
notification-endpoint remapping disables the old rule until an approved update
binds the new specification. Pre-gate rules are disabled during upgrade.

### Operational behavior

- Trigger fires are durable Oban jobs.
- Event-action leases outlast the maximum synchronous action budget and are
  token-released after recording the result; a terminated worker's orphaned
  lease expires so a snoozed job can recover it.
- Condition evaluation jobs remain unique longer than the maximum synchronous
  action budget, while completed jobs do not delay the next legitimate poll.
- Domain fire history is authoritative even after Oban rows are pruned.
- Errors notify on transitions rather than every poll.
- Console → Triggers provides structured creation/editing and history. Existing
  event rules can be moved to another code-owned topic; the editor immediately
  refreshes the available filter fields, and save-time validation checks filters
  and template placeholders against the selected topic.

## Choosing Cron versus Trigger

Use Cron when time is the condition:

- every morning,
- once at a specific time,
- every N minutes.

Use an event trigger when a domain transition is the condition:

- document OCR finished,
- approval auto-executed,
- pattern became robust.

Use a condition trigger when a numeric/state threshold is the condition:

- balance below threshold,
- caffeine above threshold,
- overdue CRM count greater than zero.
