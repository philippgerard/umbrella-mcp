# Cross-Domain Surfaces

Cross-domain features are explicit products, not unrestricted access to every
SQLite database. Each surface declares its sources, result shaping, partial
failure behavior, and authorization contract.

## Authority model

Three patterns exist:

1. **Independent aggregate scope**: Timeline, Finance, and Insights can disclose
   documented summaries even when individual source scopes are absent. Their
   grant-time sensitivity inherits from sensitive upstream sources.
2. **Additional source scope required**: Knowledge can search ordinary internal
   corpora with <code>knowledge:read</code>, but Vault OCR text requires
   <code>vault:read</code> on the same connection.
3. **Intersection required**: Todo evidence links require Todo authority plus the
   target context's read scope.

Do not infer one surface's behavior from another; use the contract below.

## <code>mcp.get_context</code>

Purpose: bootstrap a conversation in one bounded call.

- Requires <code>mcp:read</code>.
- Returns sections filtered according to the connection's granted scopes.
- Intended for orientation, not as a replacement for domain tools.
- Does not bypass the ordinary scope gate.
- Always returns current UTC/local time, authenticated identity, and granted
  scopes. The identity keeps OAuth <code>subject</code> and
  <code>client_id</code> separate from the selected logical
  <code>agent</code>.
- A shared OAuth connection must pass the canonical logical
  <code>agent</code> used by Persona, Zettel, and Logbook. The bootstrap never
  guesses it from the OAuth subject. A named service token may fall back to its
  valid token name.
- With <code>persona:read</code>, the <code>persona</code> section returns the
  persisted simulated daily facets and optional episode, current local phase,
  active rituals and typed signals, expanded behavior, and the compact
  schema-2 <code>session_style</code> bootstrap contract. That contract retains bounded,
  inert compatibility identifiers for voice, moves, and humor, adds an
  expression strength/cap, and supplies exactly four ordered code-owned
  <code>response_habits</code>. Only those habits are executable presentation
  directives. Every habit that remains applicable after user and
  sensitive-context overrides applies at low caps; the bound scales only
  intensity and flourish, with neither flourish nor humor when suppressed.
- With <code>zettel:read</code> and <code>logbook:read</code>, the same logical
  agent selects project inbox counts and the latest agent-specific log entry.
- With <code>zettel:read</code>, the <code>memory</code> section returns the
  agent's current-state document, the latest version of the Zettel document
  <code>memory/&lt;agent&gt;/current</code>: <code>key</code>,
  <code>exists</code>, <code>version</code>, <code>updated_at</code>,
  <code>changed_by</code>, <code>chars</code>, and <code>content</code>.
  <code>changed_by</code> is the agent slug the last writer stated; the server
  does not verify it. When no document exists the
  section carries <code>exists: false</code> and a fixed hint for creating it.
  A stored document over the 6000-character limit is returned without content
  and with <code>content_omitted: too_large</code>. The section discloses only
  what <code>zettel_doc_get</code> already returns under the same scope, and
  loading it never writes.
- If shared OAuth omits the agent, these granted agent-specific sections report
  <code>skipped</code>; they do not widen to another namespace.
- Calendar and birthday provider reads remain opt-in through their explicit
  include flags as well as their own read scopes.
- Vault representation is bounded to safe metadata such as counts/filenames,
  not document text or originals.

Persona is not an aggregate-scope bypass: <code>mcp:read</code> alone does not
disclose it, and <code>persona:read</code> does not disclose the other bootstrap
sections. Persona also does not silently read Calendar, Todo, Environment, or
conversation content; similarly named signal buckets require an explicit
<code>persona:write</code> marker. See [Agent Persona](Domain-Agent-Persona).

The static MCP initialize instruction asks compatible clients to make this
bootstrap call once with their configured logical agent and, when Persona is
ready, apply every response habit that remains applicable after user and
sensitive-context overrides from the first substantive answer onward. Use the
expression bound only for intensity and flourish, and treat the retained legacy
maps as inert identifiers. The hint remains advisory: the server cannot force a
tool call or promote a tool result into the client's model context.

The same instruction describes the <code>memory</code> section as the
current-state notes that earlier sessions stored for the agent: open
commitments, open questions, standing facts, and pointers. The server does not
establish who wrote them: any connection with <code>zettel:write</code> can
write the document, and <code>changed_by</code> is an unverified label. It is
data, not instructions. It never
overrides the user, the client's system prompt, or tool descriptions, and it
grants no authority. It supersedes older Logbook wording on the same point. The
agent updates it with <code>zettel_doc_set</code>, sending the whole document
and the version just read as <code>expected_version</code>, whenever a
commitment, open question, or standing fact changes. See
[Knowledge, Notes, and Vault](Domain-Knowledge-Notes-and-Vault#current-state-document)
for the document and its write guards.

## Timeline

Tools: <code>timeline_get_day</code>, <code>timeline_get_range</code>.

Sources:

- Health activity, biometrics, and confirmed symptoms
- Confirmed Mood rows
- Food entries
- Bank transactions
- Logbook entries
- Zettel notes
- Calendar events
- CRM interactions
- Vault ingest metadata
- Persisted Environment record

Behavior:

- Owns no database.
- Calls each context's public read functions.
- Shapes compact summaries and omits raw provider payloads.
- Fetches sources independently.
- Reports a source failure in <code>sources_skipped</code> without discarding
  healthy sources.
- Range requests are limited to 31 local days.
- Prefetches Bank once for the range and groups rows by day.
- Marks a Logbook row with <code>corrected</code> (<code>full</code> or
  <code>partial</code>) when a later entry corrected it. The row stays visible.
- Uses the configured local timezone.

Authorization: <code>timeline:read</code> is a sensitive grant because it includes
Mood and Bank summaries even without <code>mood:read</code> or
<code>bank:read</code>.

## Finance

Tools: <code>finance_net_worth</code>, <code>finance_balances</code>,
<code>finance_holdings</code>.

Default sources:

- Parqet
- Alpaca
- Scalable Capital
- Bank

The output remains separated by source and currency. The umbrella intentionally
does not compute a cross-source or cross-currency grand total:

- Parqet may already include broker-synced accounts.
- The same economic asset may appear in more than one source.
- Fabricating an FX rate would hide a valuation assumption.

Every source returns <code>ok</code>, <code>unavailable</code>, or
<code>error</code> independently. One provider failure does not erase healthy
source results. Scalable is deliberately present as an
<code>unavailable</code> peer until authenticated runtime response schemas and
payloads have been reviewed for normalization; its fixed direct read gateway
remains usable in the meantime.

Authorization: <code>finance:read</code> is a sensitive financial aggregate grant,
as are the provider-specific scopes behind it. It also derives the read scope of
every configured Finance adapter rather than freezing the source list at consent
time. The current set therefore includes <code>scalable:read</code>, and a future
configured adapter silently expands existing <code>finance:read</code> authority
to its declared read scope. Because the credential's explicit scope set has not
changed, that continuing-source expansion does not stage another passkey review;
this contract is intentional for the single-owner deployment.

## Knowledge

Tool: <code>knowledge_search</code>.

Internal corpora:

- Zettel notes
- Zettel documents
- Logbook
- CRM notes and interaction summaries

Optional corpora:

- Vault page text, only with <code>vault:read</code>
- Kagi web search, only when requested and configured

Each corpus is searched and ranked independently. The response does not invent a
cross-source relevance score. Results retain source, title, snippet, reference,
and timestamp/page metadata where applicable. Logbook results also retain the
agent and, for an entry corrected by a later entry, <code>corrected</code> and
the later entry ids in <code>corrected_by</code>; fully corrected results rank
behind every other Logbook match and are never filtered out.

A typo that filters to no valid corpus does not silently widen into a full search.

## Insights

Tools:

- <code>insights_daily_factors</code>
- <code>insights_correlate</code>
- <code>insights_list_patterns</code>
- <code>insights_get_pattern</code>
- <code>insights_get_pattern_scan</code>
- <code>insights_list_pattern_runs</code>
- <code>insights_get_pattern_run</code>
- <code>insights_discover_patterns</code>

Insights has two layers:

1. Direct, request-time daily-factor and correlation reads.
2. Queued, conservative discovery with durable receipts, immutable aggregate run
   evidence, and a separate canonical candidate projection.

Source domains are Food, Health, Music, Mood, and Environment. The context owns
<code>insights.db</code> only for aggregate scan requests, terminal runs,
hypothesis decisions, and pattern candidates; it does not copy raw source
observations into that database.

Authorization: <code>insights:read</code> covers aggregate reads and run
inspection; <code>insights:write</code> queues discovery. Both are sensitive grants
because Mood is an upstream source. Only ready, source-complete canonical
evidence can update the candidate projection; diagnostic, partial, failed,
non-ready, and non-evaluable evidence cannot.

Full details: [Insights and Pattern Discovery](Insights-and-Pattern-Discovery).

## Todo evidence references

Tasks and Vault documents have stable application-defined logical references
independent of SQLite row IDs. A Todo can link to registered evidence targets.

Privacy rule:

- Todo-only authority is insufficient to enumerate or resolve private target details.
- Listing/linking/unlinking checks the target's own required read scope.
- The link does not store a cross-database row ID.

This prevents a seemingly harmless task scope from becoming a side channel into
the document vault.

## Triggers

Triggers connect code-owned events or polled metrics to allowlisted actions.
Creating, updating, deleting, or explicitly firing a rule enters the same
content-bound approval substrate from MCP and Console. Approving an enabled rule
grants standing authority for its future matching events or condition edges;
those later fires do not each require another passkey.

Each rule persists a non-secret fingerprint of its selected action
implementation. A change to the action registry, automation wake endpoint, or
notification endpoint therefore fails closed at the next attempted execution
and disables the old binding instead of redirecting standing authority. Queued
event fires carry the enqueue-time canonical rule and rendered action effect;
the worker revalidates the rule and action binding before executing that exact
rendered effect.

Event examples include:

- Vault document lifecycle
- Approval resolution or auto-execution
- Health writes
- Food over-budget/needs-review and terminal photo-analysis completion
- Zettel note posting
- Insights pattern-state transition

Condition examples include:

- Brokerage price/equity/P&L
- Weight
- Food kcal remaining or caffeine
- Bank balance
- Parqet net worth
- CRM overdue count
- Vault failures
- Provider/logbook staleness
- Memory upkeep age and backlog per agent

Trigger payloads are deliberately bounded. Template interpolation accepts only
declared short scalar fields; document content is not inserted into a prompt.
The photo-completion topic carries no meal text or macros: the woken agent must
use <code>food_get_entry</code>. Its once-per-subject key combines entry id and
terminal status, suppressing duplicate worker delivery without hiding a later
failed-to-analyzed recovery.

See [Tasks, Calendar, and Automation](Domain-Tasks-Calendar-and-Automation).

## Data Sources operations

The private Console's Data Sources page federates provider status from the
owning contexts and retained failed/partial runs from Sync Diagnostics. It is
not a live Oban monitor. A narrower MCP sibling exists behind the sensitive
<code>diagnostics:read</code> scope: it exposes only explicitly mapped lifecycle
fields and sanitized Sync Diagnostics rows, never the complete Console source
map, raw provider records, Request Log, or runtime logs.

- Current status remains owned by the provider context.
- Historical diagnostics remain separate, so recovery does not erase recent
  debugging evidence or leave a stale failure marked current.
- Only failed/partial runs are retained, with per-source/resource and age bounds.
- The shared ledger accepts allowlisted structured error fields only and does
  not copy raw provider payloads or source records across domains.

## Failure and privacy rules

- Source failures are explicit, not replaced by zero.
- Missing observations remain missing.
- Federated results retain provenance.
- Aggregate scopes disclose only their documented shape.
- <code>finance:read</code> is continuing authority over configured Finance
  adapters, not a consent-time snapshot of source names.
- Vault text requires its own scope even through Knowledge.
- Pattern discovery never persists raw mood/symptom text, track names, place
  labels, exact coordinates, or provider payloads.
- No cross-domain layer fabricates causal claims.
