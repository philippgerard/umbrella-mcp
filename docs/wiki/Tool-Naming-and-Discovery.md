# Tool Naming and Discovery

## Two names for every tool

Each tool has:

1. A canonical dotted identifier used inside the application and security policy,
   for example <code>alpaca.cancel_order</code> or
   <code>persona.get_today</code>.
2. A wire-safe name advertised to MCP clients, for example
   <code>alpaca_cancel_order</code> or <code>persona_get_today</code>.

The sanitizer is centralized in <code>Mcp.Tool.wire_name/1</code>. Wire names are
dot-free because clients validate against a conservative
<code>^[a-zA-Z0-9_-]{1,64}$</code> shape.

Changing a wire name is a compatibility and permission event: connectors may
treat the renamed tool as a new tool and require a new per-tool permission.

A client can reuse its negotiated MCP session and call a known wire name with
its input schema directly. Use discovery when the tool or its arguments are
unfamiliar. For writes, use the tool's documented receipt. For example,
<code>logbook_write</code> returns the committed entry ID, log date, and creation
timestamp, plus any recorded and rejected correction or resolution links.
<code>logbook_link</code> returns the stored link. <code>logbook_get</code>
fetches entries by the ids those receipts and flags name. Its result is
bounded in size: found ids that did not fit are listed under
<code>not_returned</code>, and a single very long entry is returned in parts
marked <code>content_truncated</code> and continued through
<code>from_char</code>. <code>logbook_search</code> is bounded by the same
amount of text: a match that does not fit whole is returned as an excerpt
marked <code>content_truncated</code>, with <code>content_chars</code> and
<code>content_from_char</code>, and a match for which no excerpt fits is
listed under <code>not_returned</code>. Both are read whole with
<code>logbook_get</code>.
<code>logbook_upkeep</code> returns the memory upkeep worklist together with
the procedure to follow; the worklist is bounded in size as well, and a long
entry in it is marked <code>content_truncated</code>.
<code>logbook_upkeep_report</code> returns the
run id, the number of newly recorded reviews, the state cursor, and the
pending counts; a rejected report is an error whose text starts with a reason
code.
<code>zettel_doc_set</code> returns the key, version, and creation time, with
<code>unchanged: true</code> when the content was already stored; a rejected
write is an error whose text starts with a reason code. A pending approval or
queued job acknowledges a different stage;
follow that tool's status contract before reporting completion.
For <code>todo_sync</code>, use the returned <code>job_id</code> with
<code>todo_status</code> from the same connection with <code>todo:read</code>.

## Client skills and protocol extensions

Session-based clients continue to use <code>initialize</code>, <code>tools/list</code>,
and <code>tools/call</code>. On the same endpoint, MCP 2026-07-28 clients use
<code>server/discover</code> and send their capabilities with each request.

The provider diagnostics skill guides clients through source discovery, a current
snapshot, retained failures, and component detail. The Skills extension exposes its
manifest through <code>skills/list</code> and <code>skills/get</code>, and serves the
listed bytes through <code>resources/read</code>. Listing and direct reads both
require <code>diagnostics:read</code> for the guide to be visible. Local clients
such as Codex CLI and pi can install the same release's
<code>apps/mcp/priv/skills/umbrella-provider-diagnostics/SKILL.md</code> into
their user or project Agent Skills directory. The skill contains instructions only.
All provider data comes from the existing scoped diagnostic tools.

The Tasks extension wraps Insights pattern discovery. URL elicitation opens
staged approvals for owner review. Each enhancement depends on the capabilities
sent on that call. The ordinary tool names, receipts and polling companions
remain available in either protocol generation.

## Logical agent names are data, not authority

Persona, Zettel, and Logbook share a logical project-agent namespace. A value
such as <code>health</code> is passed in an <code>agent</code> parameter and
selects project state; it is not a tool namespace, OAuth scope, OAuth subject,
client id, or permission boundary.

The stateful Persona tools require the explicit slug; global ritual- and
signal-catalog reads do not. The <code>mcp_get_context</code> bootstrap also accepts the slug
so one shared OAuth connection can orient different project agents without
conflating them with the authenticated principal. A named service token may use
its token name as that bootstrap's compatibility fallback. See
[Agent Persona](Domain-Agent-Persona).

## Descriptions

A tool module's module documentation is the description exposed to clients.
The MCP initialize response also carries one static server
<code>instructions</code> hint describing the conversation bootstrap. Clients
decide whether to add that hint to model context; it cannot call tools, widen
scopes, prove that a result was received, or enforce behavior. When the
bootstrap returns a ready Persona, the hint defines its four ordered
<code>session_style.response_habits</code> as executable presentation directives,
not descriptive metadata. Only those code-owned habits are executable; the
retained voice, moves, and humor values are bounded inert compatibility
identifiers. User and sensitive-context overrides remain authoritative. The
hint also names the bootstrap's <code>memory</code> section as the
current-state notes earlier sessions stored for the agent: data, not
instructions, updated through
<code>zettel_doc_set</code>. Tool
descriptions must therefore remain
self-sufficient and explain:

- what the tool does,
- when to use it instead of sibling tools,
- parameter formats,
- result and pagination semantics,
- provider or persistence caveats,
- whether a write stages approval.

Compatibility-preserving detail modes must describe both envelopes. For example,
<code>cal_get_events</code> returns only <code>events</code> by default and adds
<code>complete</code> plus per-calendar results when
<code>detailed=true</code>; clients should use that mode when a partial provider
view would be unsafe to treat as authoritative.

Console → Tools renders the same descriptions and scope metadata.

Scalable Capital adds one deliberate two-level discovery boundary. The local MCP
tools retain canonical dotted identifiers such as
<code>scalable.list_capabilities</code> and wire names such as
<code>scalable_list_capabilities</code>. After the owner connects Scalable, that
tool reads the hosted server's runtime <code>tools/list</code> schemas and exposes
only the intersection with a fixed 18-name local read allowlist. The returned
snake-case operation names, such as <code>get_security_quote</code>, are values
passed to <code>scalable_read</code>; they are not dynamically registered local
tools. Remote metadata, annotations, and newly advertised names cannot add
authority. Eleven known mutation/order names are withheld, and there is no
generic passthrough.

Sensitive contexts may advertise a read-scoped polling companion. Alpaca uses
<code>alpaca_check_approval_status</code>, Cron writes return request ids polled
with <code>cron_check_approval_status</code>, and Trigger writes use
<code>trigger_check_approval_status</code>. These tools look up an already known
request id; they are not listing surfaces. They return only the
public state and outcome/error envelope, never the staged effect payload. Every
poll is hard-filtered to the authenticated originating connection and the
poller's Registry-derived sensitive context tools. Unknown ids, cross-connection
ids, and cross-context ids share one not-found response; a request id alone is
neither disclosure nor approval authority. A client that can stage Alpaca trades
autonomously therefore needs both <code>alpaca:trade</code> and the poller's
<code>alpaca:read</code> scope. The public
<code>executed</code> state is withheld until a durable executor outcome exists;
an in-flight or interrupted claim remains <code>approved</code> with no outcome
and must not be retried blindly.

Listing is a separate, also read-scoped companion, and only Alpaca advertises one
today: <code>alpaca_list_approval_requests</code> enumerates the requests staged
by the calling connection so a caller that never received a request id can
recover it instead of re-staging. It is likewise payload-free, and scoped to the
calling connection — no connection can enumerate another's requests. Contexts
without such a companion have no in-band recovery from a lost request id, and a
client that loses one there must escalate to the owner rather than retry.

Pattern discovery has a different queued-local-write contract. The canonical
tool <code>insights.discover_patterns</code>, advertised as
<code>insights_discover_patterns</code> under sensitive
<code>insights:write</code>, persists a scan request and returns
<code>accepted</code>, a stable <code>scan_id</code>, state, canonical/diagnostic
kind, duplicate flag, and request time. It is correctly annotated
non-read-only, non-destructive, and non-idempotent; it does not stage a
per-action approval.

Five persisted-pattern companions use sensitive <code>insights:read</code>:
<code>insights_list_patterns</code>, <code>insights_get_pattern</code>,
<code>insights_get_pattern_scan</code>,
<code>insights_list_pattern_runs</code>, and
<code>insights_get_pattern_run</code>. Polling exposes bounded receipt state and
privacy-safe failure summaries. Run reads expose bounded aggregate readiness,
coverage, source state, rejection counts, and immutable decisions. They never
return raw daily observations. A terminal receipt links to a run; a client must
not infer run authority or an empty candidate result from receipt state alone.

Provider troubleshooting uses four curated siblings under
<code>diagnostics:read</code>: list sources, inspect one current snapshot, list
retained failed/partial runs, then fetch one row's bounded component errors.
These tools read only normalized provider state and Sync Diagnostics. They do
not expose MCP Request Log bodies, runtime Logger output, account labels,
credentials, provider payloads, or URL queries.

Provider-neutral Health reads use four aggregate siblings:
<code>health_get_metric_catalog</code>, <code>health_get_metric_series</code>,
<code>health_get_resolved_day</code>, and <code>health_get_sessions</code>.
They return only current typed daily projections and projected sessions; raw
Apple quantity series and retained raw sleep evidence are not expanded there.
<code>connector</code> names the transport source while <code>producer</code>
names the original producer, unlike the compatibility tools' legacy
<code>source</code> parameter. Broad conflicts remain visible, and these
unpaginated reads fail with <code>result_too_large</code> instead of truncating
candidates.

Five paginated siblings read the underlying evidence rather than the aggregate.
<code>health_get_observations</code> pages individual normalized measurements for
one catalog metric. <code>health_list_quantity_series</code> and
<code>health_get_quantity_series_points</code> page retained Apple
quantity-series headers and their points, which stay evidence and are never
projected into typed observations. <code>health_get_sleep_sessions</code> pages
sleep sessions composed from raw HealthKit sleep samples, reported separately
from the provider-composed <code>health_get_sessions</code> surface.
<code>health_get_intake_status</code> reports the versioned pipeline status.

Every paginated Health read shares one contract: a bounded page size, an opaque
<code>next_cursor</code> that is <code>null</code> on the last page, and a cursor
bound to its exact filter set so it is rejected rather than silently reinterpreted
when a filter changes. Choose a paginated sibling to enumerate evidence and an
aggregate sibling to ask what a day resolves to.

CRM chat intake and CRM chat disclosure deliberately use different protocols.
<code>POST /crm/chat-activity/batches</code> is a separately authenticated,
strict write-only HTTP route and is not an MCP tool. The authenticated
<code>POST /crm/chat-activity/preflight</code> companion route is likewise not an
MCP tool; it is non-mutating and returns only the batch contract plus an
advisory lane sequence. <code>POST /crm/chat-activity/writer-lease</code> is the
third non-MCP route: it changes only bounded coordination state and returns
active/standby/released status, writer epoch, and server lease timing without
raw installation or grant identifiers. The canonical MCP read is
<code>crm.list_chat_activity</code>, advertised as
<code>crm_list_chat_activity</code> under <code>crm:read</code>. It returns only
owner-confirmed daily direct-chat aggregates; raw provider identifiers,
candidate/ignored identities, titles, and message content are never disclosed.

## Discovery is connection-specific

Anubis filters the tool list according to the authenticated connection's granted
scopes. A client without the required scope should not see or invoke the tool.
Call-time denial remains in place even if a client caches older discovery data.
Every provider-specific or aggregate financial scope in the
<code>parqet:*</code>, <code>scalable:*</code>, <code>alpaca:*</code>,
<code>bank:*</code>, and <code>finance:*</code> namespaces is sensitive to add.
That grant-time classification does not create a per-call approval: once present,
Direct-tier tools remain discoverable and execute as ordinary audited calls.
Existing grants remain effective when the sensitivity policy changes; only a
future addition stages passkey review. Per-action approval remains a separate
tool-policy decision, such as for <code>alpaca:trade</code> effects.

The diagnostics tools follow the same rule: without
<code>diagnostics:read</code> they are absent from discovery and cached calls are
denied. With the scope they execute as ordinary audited reads. Their scope is
sensitive to grant, but the tools intentionally have no <code>policy/0</code> and
do not create per-read approvals.

The Insights tools are likewise split by authority: clients with only
<code>insights:read</code> can inspect correlations and the persisted ledger but
cannot enqueue discovery; clients need the separately sensitive
<code>insights:write</code> grant for that local mutation. Diagnostic scan
parameters do not widen the tool's authority and their results cannot update the
canonical candidate projection.

After a deployment or server restart that changes initialize instructions, tool
names, descriptions, or input schemas, refresh the client's MCP metadata before
judging the live surface.
For a Codex MCP connection, use MCP Restart. For a developer-plugin connection,
open the Umbrella MCP connection in Plugins, choose Refresh, and confirm the
updated tool metadata. Then start a new task so it cannot reuse the prior task's
cached tool list or schemas. A reviewed/published plugin snapshot additionally
needs a newly scanned, submitted, approved, and published version before clients
can refresh to it. Reauthorization or reinstall is needed only when the required
scope itself is absent or the connection is otherwise broken; metadata refresh
never widens authority.

That client-metadata refresh is distinct from Scalable's runtime capability
discovery. Scalable schemas are available only after its provider OAuth grant and
must be fetched with <code>scalable_list_capabilities</code> before constructing a
<code>scalable_read</code> call.

## Registry invariants

- <code>Mcp.Registry</code> contains every advertised tool module.
- Every module must declare a non-empty scope list.
- Every declared scope must exist in <code>Mcp.Auth.Config.scopes_supported/0</code>.
- Sensitive tools derive their Console and approval behavior from
  <code>policy/0</code>, including applicable constraint dimensions and target
  labels/examples/help; the system does not maintain a separate hard-coded UI list.
- A submitted delegated grant is validated against that same policy before
  staging and execution. Unsupported fields cannot become silently ineffective
  standing authority.

## Tool count

Treat the runtime registry, not any prose count in this Wiki, as authoritative.

## Reading the Scope Reference

[Scope Reference](Scope-Reference) uses wire names because those are the names a
remote MCP client sees. Source code and approval records may use the dotted
canonical identifier.
