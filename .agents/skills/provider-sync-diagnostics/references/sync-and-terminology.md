# Sync diagnostics and terminology

## Evidence boundary

- Treat current persisted diagnostics, job state, Console output, provider
  responses, and current code as evidence.
- Aggregate status text does not identify a provider endpoint or root cause.
- For diagnosis-only work, do not edit code, mutate jobs, refresh credentials, or
  trigger external syncs unless explicitly authorized.
- Protect event names, provider content, account identifiers, exact locations,
  and payloads in reports and fixtures.

## Diagnostic allowlist

`Sync.diagnostic_message/1` is an allowlist. An unmapped raw error becomes the
generic `"Environment sync failed"` at phase `"sync"`; this is a diagnostic
coverage gap, not safe evidence that the failure was generic.

Whenever a new raw sync error can surface, add a privacy-safe allowlist mapping in
the same change. Only pre-hashed identifiers such as an event fingerprint may pass
through verbatim.

## Strict location reconciliation

`LocationResolver.resolve_strict/2` halts on the first bad event. A displayed
count of one says nothing about the total affected events.

Use the existing `:open_meteo_request` seam to exercise the real resolver against
controlled responses. When authorized to reproduce with real calendar data, call
the strict resolver once per event to isolate failures without exposing event
content.

## City normalization

`CityNormalizer` caches only high-confidence proposals. Low-confidence,
unparseable, or unavailable answers return `:skip` without a row, so the same
candidate can repeatedly call the gateway and stall reconciliation.

The built-in IATA city table avoids that path. Tests of gateway and cache behavior
must use a candidate not already in the table or they silently stop testing the
intended branch.

## Provider dates

Whoop daily biometric rows use wake-day dating: sleep end, then cycle end, then
cycle start, with the noon rule. Dating by cycle start files pre-midnight sleep
under the previous date and can produce gaps or duplicates. Withings sleep rows
already provide wake-day dates.

## Mood and symptom terminology

Evidence state and terminology state are separate. Explicit owner reports are
confirmed; agent observations begin unconfirmed and stay out of summaries and
timelines until owner review. Always retain the raw label.

Taxonomy hints select an exact current catalog value only. They cannot create a
canonical type, override an established mapping, or expose learned aliases.

Resolution order is deterministic canonical or alias, validated caller hint,
current terminology cache, then `Mcp.Llm`. Only unresolved short labels reach the
gateway; notes and transcripts never do. Gateway failure must not block the
observation write.

Normalization caches key by normalized raw value, normalizer version, and catalog
revision. Accepted aliases remain reusable; uncertain entries are reconsidered
after normalizer or catalog changes, and transient failures use a cooldown.
Only explicit owner review may add a canonical type, which increments catalog
revision and invalidates uncertain decisions.
