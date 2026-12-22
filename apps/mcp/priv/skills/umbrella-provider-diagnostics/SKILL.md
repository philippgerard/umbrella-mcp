---
name: umbrella-provider-diagnostics
description: Diagnose stale, missing, or partially synchronized provider data with MCP Umbrella and distinguish current status from retained failure evidence.
---

# Diagnose a provider sync

Use the connected Umbrella server's read-only diagnostics tools. Find the wire
names below in the client's tool catalog. Clients may prefix them with the
connection name. The connection needs `diagnostics:read`.

1. Call `diagnostics_list_sources`. Match the provider the user asked about.
   Use its returned `mcp` and `source_id` in subsequent calls. If several
   providers fit the request, clarify which one the user means.
2. Call `diagnostics_get_source_snapshot` with that pair. Check which fields are
   available, including configuration, connection, sync state, last run, and last
   success. Compare the newest retained failure's timestamp to the latest
   success before describing a failure as current.
3. When history matters, call `diagnostics_list_sync_failures` with the same
   pair and a small `limit`. Use `resource` only for a known exact lane. If an
   individual failed or partial run could explain the symptom, pass its returned
   integer `id` to `diagnostics_get_sync_failure` and inspect the component
   errors. An empty history covers only retained failed or partial runs.
4. Report the observed provider state, when the evidence was recorded, and which
   component or lane was affected. Identify any missing evidence. Qualify a
   suspected cause if only an aggregate status or generic error is available.

If the tools or history are unavailable, explain that limit. Keep the diagnosis
within these scoped reads. Changes such as retries, reauthorization, or settings
updates require a separate request and the server's normal authorization flow.
