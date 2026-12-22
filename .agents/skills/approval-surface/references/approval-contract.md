# Approval and Settings contract

## Contents

- [Registered sensitive tools](#registered-sensitive-tools)
- [Console-only effects](#console-only-effects)
- [Approval presentation](#approval-presentation)
- [Authority and passkeys](#authority-and-passkeys)
- [Settings and secrets](#settings-and-secrets)

## Registered sensitive tools

A sensitive effect never executes inline.

1. The registered tool declares `policy/0` returning
   `%Mcp.Approvals.ToolPolicy{}` with sensitivity, auto-grantability, amount and
   target extraction, and target matching.
2. The tool calls `Mcp.Approvals.submit/3` and replies through
   `Mcp.Tools.ApprovalReply.reply/3`.
3. `Mcp.Approvals.Executor.run/2` owns the effect implementation.

`submit/3` either auto-executes inside a delegated policy's bounds or stages a
fresh passkey ceremony. The sensitive set, auto-policy engine, and Console grant
form are derived from Registry policies; do not introduce parallel hardcoded
lists.

Provider-backed amount resolution runs once before the immediate repository
transaction so network latency never holds the Approval write lock. The active
policy and every constraint are rechecked inside that transaction; the same
resolved amount is then used for the atomic cap claim and persisted reservation.
A tool with no amount function is not applicable to notional caps, so a bundle
cap does not constrain cancel operations. Stock orders and position closes
declare amounts; an unresolved amount always fails closed to manual approval,
including when a delegated policy omits dollar caps. A target function may return
one target or a list; every target must satisfy allow rules and none may satisfy
deny rules.

The persisted <code>executed</code> transition is the single-use claim and occurs
before the executor call. Agent-facing status must continue to publish
<code>approved</code> with no outcome until the executor returns and a success or
failure envelope is durable. Clients must not retry an in-flight or interrupted
claim; they reconcile external provider state.

Human targets match case-insensitively by default. Authority identities such as
Cron or Trigger identity and action bindings use exact matching and versioned
`Mcp.Approvals.Target` values. Malformed or legacy constraints fail closed to
manual approval.

`auto_grantable: false` always stages a fresh ceremony and excludes the tool from
the Console grant form.

## Console-only effects

Console-only administrative effects are not Registry tools and cannot be
delegated. Stage the canonical effect with `Mcp.Approvals.stage/3` or
`stage_once/3`, add a dedicated executor clause, and bind the current state
revision or precondition. Preserve fresh-passkey, single-use, and
drift-fails-closed behavior.

## Approval presentation

The global Approvals screen is the inbox for sensitive actions initiated through
MCP. A sensitive interaction initiated in the Console stages the same canonical
`PendingAction` and immediately presents it with
`McpWeb.Console.InlineApproval` and the shared dialog component.

This includes create or edit proposals and final-disabled changes, disable,
delete, run-now, and fire-now operations. Final enabled state is not a
presentation eligibility test.

Execution still happens only in the approval executor. Inline describes
presentation, not authority. Keep the review concise, place complete persisted
bytes behind progressive disclosure, and preserve the Approvals row for approve
later, navigation, timeout, or resolution in another tab.

Tests must bind the request ID, reviewed payload, row-derived challenge, ceremony
nonce, and completion to the same persisted row. Cover the review hold, stale
callbacks, cancellation, timeout, retry, drift, discard, one-time execution, focus
restoration, and payload-free success notices.

## Authority and passkeys

- A token alone is not authority for a sensitive effect. Delegated auto-execution
  exists only through the audited, notified, passkey-granted policy substrate. A
  grant's caps, target lists, and expiry are optional; every one that is set is
  enforced.
- Sensitive step-up is a fresh per-action passkey ceremony, separate from Console
  login.
- Once any passkey exists, enrolling or removing another requires step-up from an
  existing passkey.
- The first passkey bootstraps with the owner password while the approval tier is
  inert.
- If all passkeys are lost, use the host-only
  `Mcp.Recovery.reset_passkeys/0`; it also revokes every delegated auto-policy.

## Settings and secrets

`Mcp.Secrets` is an encrypted override layer over environment configuration for
raw credentials and versioned typed settings. A successful Console save persists
the row and updates the normalized native application value.

`Mcp.Secrets.Boot` runs after migrations and before outbound, automation, and MCP
consumers. Unknown keys, decrypt failures, and malformed typed envelopes abort
startup rather than temporarily exposing environment fallback.

Credentials use flat app keys. Add a catalog entry and seed the corresponding
environment input in `runtime.exs`. Never use a nested keyword list.

A typed setting declares its type and privacy-safe default. Mark a non-secret
setting `step_up: true` when it redirects stored credentials or changes global
semantics. Before the first passkey, it may apply directly as bootstrap; after
enrollment, set, clear, and import stage through approvals.

Never stage a password or secret because pending actions are plaintext.

Home location is the exception to generic catalog persistence. The Console
previews bounded candidates and explicit selection persists one canonical row in
the Environment repository. The environment variable is first-boot or headless
bootstrap only when no row exists.
