# Glossary

## Approval gate

The stage → review → passkey-confirm → execute substrate for sensitive effects.

## Authoritative Insights scan

An unfiltered canonical 365-completed-day scan with no skipped/truncated source
and v2 readiness <code>ready</code>. The only run allowed to move the projected
pattern-candidate ledger.

## Bounded context

A domain module with an explicit public API and, when stateful, its own SQLite
repository and migrations.

## Canonical tool name

Internal dotted name such as <code>email.send</code>.

## Canonical pattern scan

The default unfiltered discovery lane over the 365 completed local days ending
yesterday. It can become authoritative; diagnostic scans cannot.

## Comparable miss

A fully evaluable canonical check with the same known sources and sufficiently
similar paired sample/coverage that did not pass. Two misses whose window ends
are at least 28 days apart, with no intervening hit, are required to weaken a
candidate.

## Connection

An OAuth client authorization or named service-token principal with an explicit
scope set.

## Console session

Ordinary authenticated owner browser session. It is not sensitive-action approval
authority.

## Delegated policy

Passkey-granted standing authority for one connection/tool pair, optionally
constrained by caps, target lists, and expiry.

## Evidence state

Machine-owned projected pattern status: tentative, recurring, robust, or
weakened. It is distinct from the immutable per-run evaluation decision.

## Grant-time sensitivity

Whether adding a scope requires passkey approval. Distinct from per-action sensitivity.

## Inspector

Curated read-only Console surface opened by a separate fixed 15-minute passkey window.

## Application-defined logical reference

Stable logical identity independent of a database row id or storage path.

## Owner preference

Human workflow state for a pattern: new, following, or dismissed. Independent
from evidence state.

## Diagnostic pattern scan

A discovery request with a custom date or source parameter. Its aggregate run
evidence is inspectable but never updates canonical candidates or owner
preferences.

## Not-evaluable pattern check

A neutral hypothesis decision caused by insufficient readiness, unstable/missing
source identity, or non-comparable coverage. It is not counted as a miss or
contradiction.

## Partial scan

An Insights run with one or more skipped sources but no truncation. Its aggregate
run and immutable evidence can be retained, but it cannot update the canonical
candidate projection.

## Pattern contradiction

A comparable hit in the opposite direction. The first remains pending; a second
same-direction contradiction at least 28 window-days later flips the candidate
in place to recurring.

## Pattern scan receipt

Durable public status for queued discovery. One stable scan id spans queued,
running, retrying, and terminal delivery and links to the terminal run when one
exists.

## Per-action sensitivity

Whether one tool effect must enter the approval substrate. A scope can be
non-sensitive to grant while particular actions are sensitive.

## Public endpoint

Internet-facing Phoenix endpoint serving MCP, OAuth, probes, provider callbacks,
and bounded ingest routes.

## Scope

Grantable <code>service:action</code> authority used to filter and deny MCP tools.

## Service token

Named, scoped, revocable non-interactive bearer using the same authorization gate
as OAuth connections.

## Source-complete

An Insights feature read with neither skipped sources nor truncation. It is
authoritative only when the window/filter is canonical and readiness is ready.

## Tool policy

Tool-declared metadata identifying sensitivity, auto-grantability, target
interpretation, and amount interpretation.

## Truncated scan

An Insights feature read that hit a source cap. Recorded as failed; no hypothesis
evidence or candidate projection from that read is persisted.

## Wire tool name

Client-visible dot-free tool name such as <code>email_send</code>.

## Wake-day

Dating convention where a sleep/biometric row belongs to the calendar day on
which sleep ended, important for next-day factor/outcome alignment.
