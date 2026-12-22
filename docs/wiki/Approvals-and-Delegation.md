# Approvals and Delegation

The approval substrate converts a consequential tool call into an exact,
reviewable, single-use effect.

## Sensitive tools

Current MCP tools entering the substrate:

| Domain | Sensitive effects |
|---|---|
| Alpaca | place stock order, cancel order, close position |
| Email | send |
| Calendar | update, delete |
| Contacts | update, delete |
| Cron | create, update, delete, run now |
| Triggers | create, update, delete, fire now |

Each tool declares a <code>ToolPolicy</code>. Registry-derived metadata controls
the gate, Automation UI, amount/target interpretation, and auto-grant eligibility.

<code>todo.sync</code> is authorized by <code>todo:write</code> and runs as a
background job. Existing Todo sync approval receipts retain the passkey path
for their staged actions and can still be polled. Old Todo delegation grants
no longer apply.

Scalable Capital is intentionally absent from this table: the local integration
exposes only a fixed read allowlist plus its connection helper, while all 11
published hosted mutations/order operations are withheld. Scalable trading must
not be exposed until fixed request schemas and the provider's fresh confirmation
semantics can be mapped to canonical local effects and executed through this
same approval contract. A remote MCP annotation or generic proxy call cannot
stand in for that mapping.

## Manual approval flow

~~~mermaid
sequenceDiagram
  participant C as MCP client
  participant T as Tool
  participant A as Approvals
  participant O as Owner Console
  participant E as Executor

  C->>T: scoped tool call
  T->>T: resolve canonical effect
  T->>A: submit(tool, effect, connection)
  A-->>C: pending_approval + request id + approval metadata
  C-->>O: ask to approve at the request deep link
  O->>A: inspect exact persisted effect
  O->>A: fresh WebAuthn assertion
  A->>A: verify origin, challenge, payload hash, state
  A->>E: execute approved effect
  E-->>A: result
  A-->>C: pollable final state
~~~

The pending MCP response includes an <code>approval_url</code> that points to
<code>/approvals/&lt;request_id&gt;</code> on the private Console origin. An agent can
pass that URL to the owner with its approval request. The route shows only that
persisted action, requires the ordinary Console session, and still starts a fresh
row-bound passkey ceremony; knowing the URL is not approval authority. If login
is required, the Console returns to the deep link after successful authentication.
While that page remains open, a matching passkey completion or resolution in
another Console tab replaces the pending review with the row's terminal status.
The browser callback is bound to the active request and ceremony nonce; late or
mismatched callbacks are ignored. Executed, failed, rejected, and expired rows
show a terminal summary and no longer offer approval controls.

The client can poll the context-specific approval-status tool where provided;
pending poll results repeat the deep link. The global Console Approvals page
remains the authoritative inbox/history. Selected Console-origin actions also
open an in-place dialog, but that dialog renders and confirms the same persisted
row; it is not a parallel approval channel.
The stored-Beeper-token copy action is narrower: Approvals may confirm its
value-free row, but only the same Console session's still-connected originating
Settings LiveView can claim the one-use capability needed to redeem the
resulting ephemeral grant. The inbox never displays or delivers the token.

## MCP response contract

Submission has two deliberately different success shapes:

- A manually reviewable action returns <code>status=pending_approval</code> plus
  <code>request_id</code>, <code>approval_url</code>, <code>poll_with</code>, and
  <code>expires_at</code>. Preserve the request id and poll the named tool.
- A delegated action that finishes successfully returns
  <code>status=executed</code>, <code>auto=true</code>, and the provider result in
  <code>outcome</code>. It has no <code>request_id</code>.

On a 2026-07-28 call advertising URL elicitation, a manually staged action
instead returns <code>input_required</code> with the same Console approval link
and a signed <code>requestState</code>. Retry the original arguments with that
state and the navigation response to retrieve the request ID, expiry and poll
tool. The continuation binds the caller, tool and arguments, and expires after
ten minutes. Accepting, declining or cancelling navigation leaves the actual
decision to the Console. Follow the read-scoped poll tool to learn the outcome.

If delegated auto-execution fails, the original call returns an MCP tool error,
has no <code>request_id</code>, and is not retried automatically. Uncertain
external-mutation outcomes must be reconciled from fresh provider state rather
than repeated blindly.

A context polling tool looks up a previously known <code>request_id</code>; it is
not a pending-request listing surface. The request must have been staged by the
authenticated connection and its canonical tool must remain inside that poller's
Registry-derived sensitive context set. Unknown ids, another connection's ids,
and ids for another context all produce the same not-found result, so possession
of a request id alone discloses nothing. Poll responses use
<code>pending</code>, <code>approved</code>, <code>denied</code>,
<code>expired</code>, or <code>executed</code>. The internal single-use claim is
made before the executor runs. While that claim has no durable outcome, polling
conservatively continues to publish <code>approved</code> with a null outcome;
this can mean in-flight work or an interrupted process and must not trigger an
automatic retry. Reconcile fresh provider state if it does not settle.

Once the executor has returned and its outcome is durably recorded, polling
publishes <code>executed</code>:

- success has <code>outcome.ok=true</code> and places the executor/provider result
  under <code>outcome.outcome</code>;
- failure has <code>outcome.ok=false</code> and places the recorded error under
  <code>outcome.error</code>.

The public <code>executed</code> state therefore means the claimed effect reached
the executor and produced a recorded success or failure. It does not prove that
an external provider completed the effect. In particular, a successful Alpaca
order response is not necessarily filled; use <code>alpaca_get_order</code> on
the returned order id to inspect the actual provider order and fill state.

## Content binding

The persisted row contains:

- tool identity,
- originating connection,
- resolved effect,
- canonical payload hash,
- request/expiry timestamps,
- state and approval/execution metadata.

The WebAuthn challenge binds to the stored row. Confirmation recomputes/validates
the binding rather than trusting the browser's presentation.

This prevents:

- argument substitution,
- approving one effect and executing another,
- executing stale mutable state,
- replaying an already-resolved request.

## States

| State | Meaning |
|---|---|
| <code>pending</code> | Awaiting owner or auto-policy decision |
| <code>approved</code> | Authority reserved; ready for exactly-once execution |
| <code>denied</code> | Owner rejected |
| <code>expired</code> | TTL elapsed before approval |
| <code>executed</code> | Internal execution was atomically claimed; agent polling waits for a recorded outcome before publishing this state |

Execution failure is recorded as an audit event/result after the row has been
claimed; the system must not replay an external mutation casually.

A manually staged request stays approvable for ten minutes by default. A tool may
declare a longer review window through <code>approval_ttl</code> in its
<code>policy/0</code>. Calendar and Contacts update/delete requests with a
single version ETag use 24 hours. The ETag makes execution fail if the resource
has changed. Requests without a version ETag use the ten-minute default, as do
trades, email sends, Cron/Trigger management, Console administrative effects,
and delegated auto-execution reservations.

## Drift protection

The effect includes provider concurrency state when relevant:

- Calendar/Contacts: ETag and exact remote object identity.
- Connection/service-token scope changes: staged current and final scope sets.
- Cron/Triggers: complete before/after rule definitions plus the bound action
  kind and non-secret specification fingerprint.

Execution fails if reality no longer matches the approved precondition.

## Dedupe and pending reuse

Equivalent unexpired pending effects can reuse an existing row. Some Console
operations dedupe per target so multiple tabs cannot create competing pending
scope changes for one connection.

The UI disables repeated submission and exposes the existing review instead.
Stored-Beeper-token recovery is the exception to pending reuse: every attempt
stages a fresh value-free row and a fresh origin/session binding. If its original
Settings tab closes or the request expires, the owner starts a new attempt.

## Delegated auto-execution

An auto policy is keyed by connection and tool. It can define:

- <code>per_action_cap</code>
- <code>daily_count_cap</code>
- <code>daily_notional_cap</code>
- <code>allowlist</code>
- <code>denylist</code>
- <code>expires_at</code>

These fields are capability-dependent, not a universal form. Daily count and
expiry apply to every auto-grantable tool. Notional fields appear only when the
tool declares a USD amount, and target lists appear only when it declares an
allow/deny target. Every field is optional. Unsupported, malformed, or unknown
fields are rejected before activation and also fail closed if found in a legacy
stored policy.

The policy is itself granted through a fresh passkey ceremony. A Console grant
proposal opens an in-place review over that same content-bound row, and the
currently effective policy does not change until execution succeeds.
Console/grant actions are never auto-eligible.

### Fail-safe evaluation

Any of these falls back to a pending manual approval:

- no connection,
- no active policy,
- tool not auto-grantable,
- expired policy,
- target outside allowlist,
- target inside denylist,
- configured list cannot apply to the tool's target shape,
- action or daily cap exceeded,
- required amount cannot be resolved.

### Targets

A tool can define one target or a list:

- Alpaca order/close: symbol
- Contact update/delete: the vCard UID, or the full pinned contact href only when
  that card has no UID. This scopes one contact, never an address book. Use the
  <code>uid</code> returned by <code>contacts.list</code>,
  <code>contacts.search</code>, or <code>contacts.get</code>; an href entry does not
  match a normal UID-bearing card.
- Email: union of all recipients
- Cron: canonical schedule identity plus canonical action binding
- Trigger create: canonical unique-name identity plus canonical action binding
- Existing trigger operations: canonical rule-id identity plus canonical action binding

Symbols and recipients compare case-insensitively. Contact UIDs and hrefs are
opaque provider identifiers and compare case-sensitively. Cron and Trigger
authority targets compare exactly. They are type-prefixed SHA-256 tokens over
domain-separated, byte-length-prefixed stable fields:

- a Cron identity hashes agent and name as separate fields, so
  <code>agent=a/b, name=c</code> cannot alias
  <code>agent=a, name=b/c</code>;
- Trigger name and Trigger id use distinct target types;
- an action binding hashes action name, action kind, and the non-secret
  implementation fingerprint as separate fields.

The approval review keeps the readable automation identity/action alongside
the canonical policy tokens. Copy tokens exactly when constraining a delegated
policy; case variants are different targets. Legacy readable automation target
entries and malformed/non-canonical tokens fail closed to manual approval,
including in deny-only policies, so this format change cannot silently weaken
an existing deny list. Re-grant constrained Cron/Trigger policies using the
canonical tokens. For every target list, all targets must be allowed and none
denied.

For <code>email.send</code>, this delegated target layer is not the global send
boundary. The global Email Settings list is checked first and again at execute
time. A delegated empty allowlist means no additional target restriction; a
non-empty delegated allowlist may only narrow which globally valid sends can
auto-execute. It cannot expand the global list. A policy shown as
<code>never expires</code> has no expiry timestamp; that label says nothing about
its recipient or cap constraints.

### Recurring automation is standing authority

Approving creation or update of an enabled recurring Cron schedule or Trigger
rule is one ceremony that grants standing authority for its future firings. The
system does not ask for another passkey on every tick or matching event; that is
the purpose of automation.

A delegated policy's daily count applies to the management call that creates or
updates the rule. It does not count the rule's later autonomous fires. Review
the cadence, filters/threshold, action, and exact payload/template as durable
authority. Disable or delete the rule to stop it.

Each rule persists the approved action kind and a non-secret fingerprint of the
operator-owned action specification. If <code>ACTIONS</code>, a wake endpoint,
or the notification endpoint changes that binding, the old rule fails closed
and disables instead of following the remapped action. Updating the rule through
the approval flow establishes a new binding.

### Amounts

An amount function returns:

- known numeric amount,
- unknown amount, which always fails safe to manual approval,
- not applicable, meaning a notional cap does not constrain that tool.

Alpaca stock orders and position closes have a notional dimension. A full close
uses the absolute current market value; a quantity close uses the absolute
quantity times a conservative current price; and a percentage close uses the
absolute current market value times the percentage divided by 100. Missing
positions, unparseable values, a missing conservative price, or other uncertainty
produce an unknown amount. That unknown result falls back to manual approval even
when the delegated policy has no dollar cap.

Canceling an order has no notional dimension, so a dollar cap is not applicable
to that tool. Count and other applicable constraints still remain in force.

### Daily cap race protection

Auto claims are serialized with an immediate SQLite transaction. Usage includes:

- already executed rows,
- in-flight rows reserved as approved.

An approved reservation remains charged across a UTC midnight until it is
resolved, because it can still execute in the new day. This closes the rollover
window in which a replacement claim could otherwise consume the same capacity.
If the process dies before claiming execution, the expiry sweep atomically moves
the orphaned auto reservation to <code>expired</code> before releasing its
capacity. A competing late executor either claims it first and remains charged,
or loses the single-use transition and cannot perform the effect.

The resolved notional is stored at reservation time so later market-price drift
cannot alter past usage accounting. A daily budget always spans one UTC calendar
day, from 00:00:00 UTC to the next UTC midnight. It deliberately does not use
<code>LOCAL_TZ</code>, so changing a presentation or domain timezone cannot
reset, extend, or replay delegated authority.

### Optional constraints

The current policy schema permits a grant with no cap and no expiry. Such a grant
continues until revoked. If an expiry is supplied, it is clamped to a maximum of
90 days.

Operational recommendation:

- set an expiry,
- set a daily count,
- set an amount where meaningful,
- set target lists,
- keep different clients on separate policies,
- review and revoke unused grants.

## Notifications and audit

Every auto-run:

- appends approval/audit events,
- emits a bounded trigger event,
- attempts real-time owner notification,
- remains visible in history.

An absent notification webhook does not suppress audit.

## Console actions using the same substrate

The substrate also protects selected owner administration:

- adding sensitive connection/service-token scopes,
- changing credential destination hosts/endpoints,
- granting delegated policies,
- passkey-set mutation after bootstrap,
- selected bulk connection removals,
- manual classification of an SMTP attempt whose transport outcome is unknown,
- release of a currently held Beeper Companion writer lease,
- one-time copy authorization for the stored Beeper ingest token,
- Console Task schedule and Trigger create/update/toggle/delete/run/fire actions.

These actions use effect-specific executors and drift checks.

A one-time action that adds a sensitive scope is connection-authority review, not
approval of every later call. This includes <code>diagnostics:read</code> and every
Parqet, Scalable, Alpaca, Bank, or aggregate Finance scope. Approvals may stage
and review the existing <code>console.set_connection_scopes</code> or
<code>console.set_service_token_scopes</code> effect for a named credential. Once
applied, the scope gate authorizes Direct-tier calls without another Pending
Action or delegated auto-policy row. A tool policy such as Alpaca trade approval
is a separate execution gate. Existing grants are not retroactively staged when
scope sensitivity changes, and removing a scope applies directly.

An ordinary authenticated Console session therefore cannot bypass the
automation gate. The review shows identity, action binding, before/after
definition, exact payload (or rendered test-fire payload), and a warning when
the effect establishes recurring standing authority.

Console routes owner-initiated automation proposals to an in-place dialog:

- delegated Automation policy grants,
- Task/Trigger create, update, enable, and disable proposals,
- Task/Trigger delete, run-now, and fire-now proposals.

Unknown-SMTP classification is deliberately ineligible for delegation. The
owner records delivered or not delivered from the contextual Email delivery
page, and the staged effect binds the complete bounded claim snapshot and its
current revision. The page opens the same row-bound review in place; Approve
later leaves that row in the global inbox. A fresh passkey is required; drift
fails closed, absence from Sent is never proof of non-delivery, and execution
never retransmits the message. The optional Sent mailbox is an
evidence-authority setting, so setting or clearing it after passkey enrollment
also requires content-bound step-up approval.

Beeper writer-lease release is likewise Console-only and ineligible for
delegation. Data Sources offers it only while a lease is held and stages
<code>console.release_beeper_writer</code> with the expected ownership revision,
the reviewed epoch, and Console provenance. No CRM bearer, writer grant,
installation identifier, or derived installation hash enters the pending row or
review. The same staged row opens in the shared inline dialog, and Approve later
preserves it in the global inbox. A fresh passkey can release only a lease still
held at the reviewed ownership revision; expiry, takeover, or another release
causes drift and fails closed. A heartbeat by the same owner does not change
that ownership revision. Execution does not select or authenticate the
next standby Companion.

Stored-Beeper-token recovery is also Console-only and ineligible for delegation.
It is the sole credential-copy exception and requires an enrolled passkey; there
is no zero-passkey or owner-password path. Settings offers it only for an
encrypted-store <code>beeper.ingest_token</code>. An effective environment value
must first use the existing exact-value import, which does not rotate it.

Each attempt stages a fresh <code>console.reveal_secret</code> PendingAction whose
effect contains only context, key, display label, expected stored revision, and
Console provenance. The token is absent from the row, review, challenge payload,
URL, notification, outcome, and audit. A fresh user-verified passkey executes the
same value-free row, rechecks the vault-keyed exact revision, and authorizes one
ephemeral redemption for the same Console session. Only the original connected
Settings LiveView may claim the 256-bit capability needed for that redemption.
The durable outcome contains only delivery kind and expiry metadata; it is not
the secret.

The original tab receives the opaque request id, target id, expiry, and
origin-only capability through its socket, then makes one authenticated,
CSRF-protected POST whose route logging is disabled. The no-store response is
held under a 30-second copy deadline, checked before copy and when the page
resumes, and reaches the clipboard only after a separate <strong>copy
now</strong> action. Plaintext never enters LiveView state or events, HTML, DOM
attributes, browser storage, a flash, or a failure response. Only a correct
request/session/capability tuple atomically consumes the grant; a missing or
wrong capability returns the same failure without consuming it. Drift, wrong
session, expiry, replay, disconnect, navigation, or restart fails closed.

<strong>Approve later</strong> preserves the same value-free row, but recovery is
possible only if Approvals is opened in a new tab in the same Console session and
the original Settings tab remains connected. The Approvals screen can authorize
delivery but cannot receive it. If either binding is lost, stage a new copy
request and perform another fresh passkey ceremony. Recovery does not rotate the
CRM bearer, release or acquire a writer lease, or alter another Mac.

The optional CRM Identity matching enrichment is also Console-only and
ineligible for delegation. Up to 25 local identity links are a separate completed
CRM decision before the remote action is staged. The local bulk confirmation
itself is all-or-none, but the later CardDAV effect is not a cross-contact
transaction. The server groups identities for the same contact into one card and
stages one bounded plural effect containing at most 25 unique contacts, bound to
every meaningful confirmed-link state, uniquely resolved contact, and current
ETag. One fresh passkey reviews that exact batch. The in-place review names only
bounded contact names, networks, exact additions, and aggregate counts; raw
CardDAV locators, full vCard bytes, internal contact UIDs, identity fingerprints,
and Beeper identifiers are not rendered. Approve later preserves the same row.
Discard, expiry, drift, execution failure, or a partial/uncertain remote outcome
leaves every valid local link unchanged, and an already-present endpoint creates
no pending action. A partial result is not presented as rollback: the owner must
refresh Contacts before deciding whether to stage missing additions again.

MCP actions that require fresh manual approval use the global Approvals inbox;
delegated-authorized calls may auto-execute within whatever bounds their
reviewed grant sets.
Approve later from an in-place dialog preserves the same pending row in the
inbox. This is a presentation choice, not an authority distinction: every
manual path uses the same persisted bytes, human-review floor, row-bound fresh
passkey, atomic single-use transition, executor, and drift checks.
For <code>console.reveal_secret</code>, those persisted bytes are deliberately
value-free metadata; the secret follows only the separate origin-bound one-use
delivery described above.

The Console shows invisible direction and control characters as explicit
escapes and isolates reviewed text directionally. This is display-only: the
persisted bytes and passkey binding are unchanged. A bounded ceremony watchdog
returns a stuck or timed-out passkey prompt to a retryable state, and its late
callback cannot resolve a newer ceremony.

<code>Approve later</code> closes an in-place dialog while preserving its
pending row in the global inbox. <code>Discard request</code> denies that same
row and leaves effective state unchanged. Until approved execution succeeds,
the current policy, schedule, or rule remains authoritative. Success notices
identify only the completed operation and never repeat its payload or template.
The history status also distinguishes a successfully executed effect from a
consumed row whose executor returned an error.
For a stored-token copy, Approve later additionally requires the same Console
session and still-live originating Settings tab; a terminal history row contains
no token and cannot be reused to copy it.

### Upgrade behavior

The rollout that changes Settings revisions to vault-keyed HMACs deliberately
does not accept or translate an older unkeyed revision. Any still-pending
Console Settings set, clear, import, or stored-token-copy row staged by an older
release fails drift and must be staged and reviewed again; no effective setting
is changed by that failure.

The action-binding migration disables pre-gate Cron jobs and Trigger rules
before they can fire; Cron next-run timestamps are also cleared. Review each
existing definition and submit one update through the fresh passkey flow to
resume it under an explicit action binding.

## Operational handling

When reviewing:

1. Confirm the originating connection.
2. Read the exact target and amount.
3. Check remote identity/ETag where shown.
4. For recurring automation, confirm cadence/condition and understand that one
   approval authorizes later firings.
5. Confirm expiry and plan size.
6. Use a fresh passkey.
7. Inspect the final execution result.

When a client receives <code>pending_approval</code>:

- preserve the request id, before anything else,
- poll at a reasonable interval,
- do not resubmit a changed effect under the same mental approval,
- surface denied/expired/drift distinctly,
- fetch fresh provider state before retrying after drift.

Staging is not deduplicated. Every submission inserts an independent request, so
resubmitting after a lost or timed-out staging response does not resume the first
request — it creates a second one, and both remain separately approvable until
they expire. A client that never saw a staging response must therefore recover
the request id rather than retry. Alpaca exposes that recovery read as
<code>alpaca_list_approval_requests</code>, which enumerates the requests staged
by the calling connection. Contexts without such a listing offer no in-band
recovery: there, an unobserved staging response must be escalated to the owner
for Console resolution, never retried.
