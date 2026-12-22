---
name: approval-surface
description: Implement or review sensitive actions, Mcp.Approvals policies and executors, delegated auto-policies, passkey step-up ceremonies, Console-originated administrative effects, inline approval modals, and encrypted runtime Settings. Use whenever a change can execute a sensitive effect, alter authority, redirect credentials, or modify approval presentation or execution.
---

# Approval Surface

Treat the approval substrate as an authority boundary, not presentation glue.

## Workflow

1. Read [references/approval-contract.md](references/approval-contract.md) completely before editing.
2. Classify the effect as:
   - a registered MCP tool with `policy/0`;
   - a Console-only administrative effect staged directly; or
   - a typed or credential setting, including bootstrap behavior.
3. Trace the canonical effect from submission or staging through `PendingAction`, the executor, audit state, and final UI notification.
4. Keep sensitive sets, auto-policy eligibility, and Console grant inputs derived from Registry policies.
5. Bind fresh passkey ceremonies to the exact persisted action and current state revision. Fail closed on drift, stale callbacks, malformed targets, or legacy constraints.
6. For Console-originated changes, use the shared inline approval modal and preserve the global Approvals row as the recoverable fallback.
7. Never stage plaintext secrets.
8. Add focused context and LiveView tests for authorization, drift, single use, stale callbacks, retryability, and payload-free notices.
9. Run the focused tests, then `mix precommit`.

Use `$console-liveview` for the UI implementation and `$docs-and-release` for security or operator documentation changes.
