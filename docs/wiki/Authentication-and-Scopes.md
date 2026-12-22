# Authentication and Scopes

## Authentication modes

Every request to <code>/mcp</code> must carry one of:

- an OAuth access token produced by authorization code + PKCE,
- a named service token created by the owner.

Both modes are normalized into the same claims shape and pass through the same
Anubis scope filter. There is no trusted-IP, loopback, or private-network bypass
for the public MCP endpoint.

## Logical agent context is not authentication

Some project-local state is keyed by an explicit logical <code>agent</code>
slug. That value selects Persona, Zettel inbox, the agent's current-state
document, and agent-specific Logbook context; it neither proves identity nor
adds authority.

A shared OAuth connection may serve several logical agents, so
<code>mcp.get_context</code> never derives the slug from the OAuth subject or
client id. Pass <code>agent</code> explicitly. If it is absent, those
agent-specific sections are marked skipped. A named service token may use its
valid token name as the bootstrap fallback. Stateful Persona reads, ritual
writes, and typed signal writes still require an explicit <code>agent</code>.

The bootstrap response keeps the dimensions separate: <code>subject</code> and
<code>client_id</code> describe authentication, while <code>agent</code>
describes the selected logical project. Ordinary scope checks remain the only
authority boundary. See [Agent Persona](Domain-Agent-Persona).

## OAuth flow

The public endpoint exposes:

- authorization-server metadata,
- protected-resource metadata,
- dynamic client registration,
- authorization request intake,
- token exchange,
- refresh-token rotation.

Current lifetimes:

| Artifact | Lifetime |
|---|---|
| Authorization code | 10 minutes |
| Access token | 1 hour |
| Refresh token | 30 days |

The supported grant is authorization code with S256 PKCE. Public clients use
token endpoint authentication method <code>none</code>. The OAuth issuer must
match the public origin exactly; an issuer/resource mismatch breaks connector
authentication.

Dynamic client registration returns only optional metadata that was actually
registered; absent values are omitted rather than serialized as JSON null.
The unauthenticated registration boundary accepts only the advertised
authorization-code and refresh-token grant types, applies strict per-field
metadata limits, and transactionally caps tokenless clients. A client that has
completed owner-approved authorization and obtained a token no longer consumes
that pending-registration capacity. Abandoned tokenless clients are still
removed by the regular Auth retention sweep. While the transient capacity is
full, the registration endpoint returns HTTP <code>503</code>, the OAuth
<code>temporarily_unavailable</code> error, and a conservative
one-hour <code>Retry-After</code> interval without disclosing the configured
capacity. Invalid metadata and redirect URIs remain
HTTP <code>400</code> errors and should be corrected rather than retried.

Registration answers <code>503</code> for a second, unrelated reason: SQLite
permits one writer per database, and a concurrent write to the auth store can
outlast the registration transaction's bounded retries. That is reported with
the same <code>temporarily_unavailable</code> error but a five-second
<code>Retry-After</code>, because it clears on its own rather than waiting on
the retention sweep. The two are distinguishable by that interval alone; neither
discloses anything about the store. A caller should honour whichever interval it
receives, and in particular must not read the short one as a reason to retry
faster than told.
Authorization-server discovery advertises <code>offline_access</code> for clients
that use refresh tokens. It is a protocol capability, not an MCP tool scope: it
does not appear in protected-resource scope metadata, the consent picker, or the
authority passed to tool discovery and calls.

<code>/oauth/authorize</code> validates the public client, redirect URI, PKCE
challenge, and requested scopes, then stores a short-lived opaque authorization
request in <code>oauth.db</code>. It redirects the browser to the private Console
to complete consent. The public host cannot mint authorization codes directly.

The pending authorization request is single-use. Final consent displays the exact
client, redirect URI, and requested scopes before issuing a code; sensitive
scopes are selectable only when this authorization uses a fresh passkey.

After approval or denial, the private Console completes the same-origin form POST
with a no-store handoff page. A nonce-authorized top-level navigation then opens
the validated registered callback, with a manual continuation link as fallback.
This keeps the Console's <code>form-action 'self'</code> policy strict while
supporting native clients that use loopback callbacks with dynamic ports.

Refresh tokens rotate on every successful use and are stored only as hashes. A
duplicate use of the immediately previous refresh token remains invalid. During
the bounded ten-second retry window it cannot revoke the valid successor, which
prevents benign concurrent client refreshes from destroying a connection. A
replay after that window revokes the complete token family and requires a new
authorization.

## Consent and least privilege

Scopes use <code>service:action</code> names. Consent options start unchecked.
Grant only what the connection needs.
The quick selectors add every enabled <code>:read</code> scope, every enabled
write/effect scope (<code>:write</code>, <code>:log</code>,
<code>:send</code>, and <code>:trade</code>), or every enabled scope. They never
remove a manual selection or select a disabled passkey-protected scope. The
visible checkboxes remain the complete submitted grant; a selector adds no
hidden authority, and every choice remains individually editable before
authorization.

When a passkey is enrolled, the fresh OAuth consent ceremony may grant sensitive
scopes as part of the exact reviewed scope set. With zero passkeys, the owner
password bootstrap can grant only non-sensitive scopes; enroll a passkey before
adding sensitive scopes later from Console → Connections.

The browser that starts OAuth authorization must be able to reach the private
Console. Once any passkey exists, consent requires a fresh user-verified WebAuthn
assertion. With zero enrolled passkeys, the owner password is accepted only as
the bootstrap path. A staged request that has required a passkey never downgrades
to password; after passkey recovery, start a new OAuth connection.

Successful authorization is written to the hash-chained Console audit with the
client, redirect URI, requested/granted scopes, factor, and passkey credential id
when applicable. Factorless denial is not attributed to the owner or retained in
that permanent chain. Passwords, PKCE verifiers, and authorization codes are not
included.

The suffix is a vocabulary, not a universal implementation:

- <code>:read</code> normally returns data.
- <code>:write</code> normally mutates data.
- <code>:log</code> is a specialized health observation/reporting tier.
- <code>:trade</code> and <code>:send</code> represent especially consequential effects.

Read [Scope Reference](Scope-Reference) for the exact behavior and tools of the
supported scope vocabulary.

## Sensitive scope additions

Adding these scopes requires fresh passkey authentication. That can happen in
the initial OAuth consent ceremony when a passkey is enrolled, or in a later
passkey-approved connection change:

| Reason | Scopes |
|---|---|
| Curated provider operations and retained failure history | <code>diagnostics:read</code> |
| Financial provider and aggregate authority | every <code>parqet:*</code>, <code>scalable:*</code>, <code>alpaca:*</code>, <code>bank:*</code>, and <code>finance:*</code> scope |
| External send authority | <code>email:send</code> |
| Mood observations and aggregates | <code>mood:read</code>, <code>mood:write</code> |
| Other federated data inheriting a sensitive source | <code>timeline:read</code>, <code>insights:read</code>, <code>insights:write</code> |

Removing a scope is de-escalation and does not require a ceremony.

Sensitivity is evaluated when authority is added. Existing connections and
service tokens keep financial scopes they already hold when this policy is
introduced; the system does not revoke or stage a retroactive re-approval for
them. Removing and later re-adding one of those scopes follows the new passkey
rule.

Sensitivity inheritance is deliberate:

- <code>finance:read</code> includes Bank summaries.
- <code>timeline:read</code> includes Bank and Mood summaries.
- <code>insights:read</code> includes Mood-derived aggregates and persisted run evidence.
- <code>insights:write</code> queues discovery that can update the same federated
  aggregate ledger, so adding it requires the same grant-time step-up even though
  the queued call has no separate per-action approval.

The aggregate scope is broad authority even if the connection does not hold each
source context's scope separately.

<code>finance:read</code> is also intentionally forward-compatible. Its inherited
read scopes are derived from every configured Finance account-source adapter,
rather than frozen when the connection consents. The current defaults are
Parqet, Alpaca, Scalable Capital, and Bank, so the grant includes
<code>scalable:read</code>. Adding a later configured source silently expands an
existing Finance grant to that source's declared read scope; this continuing
source-set authority is an explicit single-owner contract. Removing
<code>finance:read</code> removes the aggregate authority as usual.

## Outbound provider OAuth

The OAuth server above authenticates clients *to this MCP*. Scalable Capital uses
a separate outbound provider grant so this MCP can authenticate to Scalable's
hosted MCP endpoint. That flow dynamically registers one public client against
fixed Scalable endpoints, then uses Authorization Code with S256 PKCE and
refresh-token continuity. Because Scalable allowlists hosted HTTPS callbacks,
the registration is a native public client with the fixed
<code>http://127.0.0.1:49179/oauth/scalable/callback</code> redirect rather than a
callback under <code>PUBLIC_URL</code>.

The owner starts the flow from a short-lived signed URL after activating MCP
access in Scalable under Profile → Security. Once Scalable redirects the browser
to the loopback address, the owner copies the full address and pastes it back
into the owner-gated handoff page opened by that signed URL. The loopback page is
not expected to load; the umbrella does not bind that local port. The handoff
page and its responses are no-store, and its completion POST is CSRF-protected.
All Scalable start, callback, and completion routes disable request logging and
the pasted value is never reflected. Neither callback URL, authorization code,
nor state is written to umbrella application request logs; the callback URL,
code, and provider query are not persisted. The pre-created OAuth-state row
holds the opaque lookup state, encrypted PKCE verifier, and 15-minute expiry and
is consumed once. A token-exchange failure therefore requires a fresh Connect
link and a completely new browser flow rather than resubmitting the old URL.

The resulting hosted-provider bearer is not handed to the calling MCP client.
It remains encrypted in <code>scalable.db</code> and can be used only through the
fixed local Scalable read gateway. Scalable's remote tool annotations cannot
widen local scopes or create a tool dynamically.

## Scope sensitivity versus action sensitivity

These are independent:

- A sensitive scope requires a passkey when added to a connection.
- A sensitive action requires a fresh approval for each staged effect unless a
  delegated policy allows it.

Examples:

- <code>persona:read</code> and <code>persona:write</code> are non-sensitive
  grants. Ritual and signal writes execute directly because they select only
  fixed, expiring local presentation overlays and cannot carry arbitrary
  instructions, provider payloads, or conversation text.
- <code>bank:write</code> is sensitive at grant time, but bank mutations are local
  tier and do not use the per-action approval gate.
- Every Parqet, Scalable, Alpaca, Bank, and aggregate Finance scope is sensitive
  at grant time because it discloses financial records or authorizes a financial
  provider operation. Later reads and other Direct-tier calls do not stage an
  approval merely because the scope required passkey review.
- <code>alpaca:trade</code> is sensitive at both tiers: adding the scope requires
  passkey review, and each trade effect separately enters the action approval
  substrate unless a passkey-granted delegated policy permits execution.
- <code>diagnostics:read</code> is sensitive at grant time because it can reveal
  cross-provider operational state. Its structured reads execute inline after
  the grant and never enter the per-action or delegated-policy substrate.
- <code>mood:write</code> is sensitive at grant time because the data is unusually
  private; its writes are not external effects.
- <code>cal:write</code> is not sensitive at grant time, but update and delete
  tools are per-action approval-gated.
- <code>contacts:write</code> behaves similarly: create is direct and
  overwrite-safe; update/delete stage approval.
- <code>todo:write</code> authorizes both local task edits and queued CalDAV
  VTODO synchronization without per-action approval.
- Cron and Trigger create/update/delete/run-now/fire-now operations stage their
  complete canonical automation definitions. Approving an enabled recurring
  rule is one ceremony granting standing authority for later fires; those fires
  do not each consume an approval or delegated management-call count.

See [Approvals and Delegation](Approvals-and-Delegation).

## Service tokens

Service tokens are:

- named,
- scoped,
- revocable,
- presented as bearer tokens,
- subject to the same tool filtering as OAuth connections.

Their secret value is shown only when created. Store it in the caller's secret
manager. A service token cannot by itself approve a sensitive action.

## Out-of-band intake tokens

Public ingestion endpoints use independent high-entropy application tokens, not
OAuth scopes or MCP service tokens. Their authority is route-specific:

- <code>POST /food-photo</code> may store a food photo, create or reuse its Food
  entry, and queue background analysis. It does not grant read access.
- Document and location ingestion retain their own separate tokens and domain
  contracts.
- The Apple Health bearer covers only
  <code>POST /health/apple/batches</code>,
  <code>PUT /health/apple/series/chunks</code>, and
  <code>POST /health/apple/scan-status</code>; all three also require the stable
  installation header. Scan status carries no Health values and remains an
  explicitly unverified claim. None grants an MCP scope or Health read access.
- The Beeper token covers only its write-only batch route, non-mutating
  preflight route, and writer-lease coordination route. Preflight reports a
  closed contract and advisory lane sequence. Writer lease mutates only bounded
  fenced-writer coordination state and returns no raw installation or grant;
  none of these routes grants CRM reads, per-device authentication, or authority to
  modify queued client state.

Unset intake tokens disable their routes with HTTP 503. Do not reuse an intake
token as MCP authority or across ingestion domains.

## Multiple-scope operations

Most tools declare one domain scope. Some operations enforce additional scopes at
runtime:

- Todo evidence links require the relevant Todo scope and the target context's
  read scope. A Vault document link therefore requires <code>vault:read</code>.
- Knowledge searches Vault text only when the connection also has
  <code>vault:read</code>.
- Context bootstrap and federated aggregates filter or disclose sections
  according to their documented contracts.

## Deny-by-default enforcement

1. Tool modules declare their scopes.
2. <code>Mcp.Registry</code> asserts no registered tool is scopeless.
3. Auth validates the bearer and audience.
4. Anubis filters discovery and rejects calls that lack a required scope.
5. Sensitive tools additionally enter the approval substrate.

Cached client discovery never overrides call-time authorization.

## Changing scopes

Console → Connections edits OAuth connections and service tokens. A non-sensitive
change can apply directly. Adding sensitive authority stages an exact final scope
set for passkey review. Execution uses compare-and-set semantics so a stale
approval cannot overwrite a newer scope state.

The classification applies to additions, not to each use of an existing grant.
It also does not scan existing credentials and retroactively stage approvals when
a previously non-sensitive scope becomes sensitive.

Console → Approvals also presents a focused diagnostic-access view derived from
those same effective connection and service-token scopes. <code>Always allowed</code>
stages the existing scope-set action for one fresh passkey; <code>Not allowed</code>
removes only <code>diagnostics:read</code> immediately. Because a service token
cannot retain an empty scope set, the same de-escalation explicitly revokes a
diagnostics-only service token after confirmation. There is no separate
diagnostic grant or auto-policy record. Per-scope expiry is not currently
represented; any time-bounded access must wait for a first-class Auth grant
model rather than borrowing action-policy expiry.
