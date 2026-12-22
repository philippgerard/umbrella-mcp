---
name: provider-sync-diagnostics
description: Diagnose or change provider synchronization, reconciliation, retry, normalization, and diagnostic behavior, including Environment and Weather, calendar-derived travel, Whoop and Withings, CityNormalizer, mood and symptom terminology, persisted sync failures, and Oban workers. Use for stale data, aggregate sync errors, missing dates, retry behavior, provider transport failures, or terminology-resolution work.
---

# Provider Sync Diagnostics

Separate current evidence from inference and preserve privacy-safe diagnostics.

## Workflow

1. Read [references/sync-and-terminology.md](references/sync-and-terminology.md).
2. For diagnosis-only requests, keep the repository and external systems read-only.
3. Establish the current code path, schedule, persisted diagnostics, job state, and provider response before naming a root cause.
4. Treat aggregate status text as a symptom. Inspect retained privacy-safe failure details or reproduce through existing injectable seams.
5. Isolate per-event failures when a strict resolver halts on the first bad event.
6. Keep diagnostics allowlisted; never persist or report raw calendar content, exact locations, credentials, or provider payloads.
7. Preserve idempotent successful writes when retrying partial, transient failures.
8. Add focused tests for transport seams, retry boundaries, diagnostic mapping, dates, and cache invalidation.
9. Run focused `apps/mcp` tests, then `mix precommit`.

Use `$mcp-tool-and-context` for implementation structure and `$docs-and-release` for changed schedules, settings, recovery, persistence, or domain documentation.
