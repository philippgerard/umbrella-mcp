# Troubleshooting and Recovery

## Start with the probes

| Probe | Meaning |
|---|---|
| <code>/health</code> 200 | HTTP process is alive |
| <code>/ready</code> 200 | Auth/Oban repos, Finch, and tool registry are ready |
| <code>/ready</code> 503 | One readiness dependency failed; public response intentionally hides which |

Then inspect deployment logs and Console → Data Sources/Requests/System.

## OAuth or connector cannot authenticate

Check:

1. <code>PUBLIC_URL</code> exactly matches the external scheme/host.
2. Protected-resource metadata names <code>&lt;issuer&gt;/mcp</code>.
3. Authorization-server metadata uses the same issuer.
4. Client uses authorization code + PKCE S256.
5. Redirect URI matches the registered value.
6. Access token audience/resource is accepted.
7. The approving browser/device can reach the private Console origin after
   <code>/oauth/authorize</code> redirects there.
8. The pending authorization request has not expired or already been consumed.
9. System clock is sane.

An issuer mismatch can complete parts of the flow yet break connector calls.
After authorization-server metadata changes, recreate the client connection so
it fetches discovery again. A dynamic-registration response must omit absent
optional metadata rather than returning JSON null values. If a connection loses
an entire refresh-token family, inspect for reuse of a rotated token outside the
bounded retry window, then start a new authorization.

If passkeys are enrolled, OAuth consent requires a fresh user-verified WebAuthn
assertion and has no owner-password fallback. With zero passkeys, the owner
password remains the bootstrap path. A request already pinned to passkey
authentication does not downgrade after credential removal or break-glass reset;
restart the OAuth connection to create a fresh bootstrap request.

## Scalable authorization stops at a loopback page

Scalable allowlists hosted HTTPS callbacks. The umbrella therefore registers a
native public client with the fixed
<code>http://127.0.0.1:49179/oauth/scalable/callback</code> redirect and does not
run a listener on the owner's device. A browser message that this loopback page
cannot be reached is expected after the owner grants access; it is not evidence
that Scalable denied the grant.

1. Copy the complete URL from the browser address bar without editing or
   decoding it.
2. Return to the original handoff page opened by the Console's signed Connect
   link.
3. Paste it into <strong>Scalable callback URL</strong> and select
   <strong>Complete connection</strong>.
4. Confirm the connected state, then use <code>scalable.status</code> and
   <code>scalable.list_capabilities</code> if a client-side check is needed.

Keep that URL out of chat, tickets, shell history, screenshots, and request-log
inspection: it contains a short-lived authorization code and state. The Console
Connect handoff page is the only supported destination. It is owner-gated by the
signed link, its completion POST is CSRF-protected, every response is no-store,
and the Scalable routes disable request logging. The page does not echo the
pasted value. Neither callback URL, code, nor state is written to umbrella
application request logs; the callback URL, code, and provider query are not
persisted.

The state and encrypted PKCE verifier expire after 15 minutes and are consumed
exactly once. An invalid/expired message means the URL was malformed, altered,
already submitted, or belongs to an expired/different attempt. A provider denial
also consumes its matching state. Return to Data Sources, request a fresh
Connect link, and restart the entire browser flow.

A token-exchange failure after a structurally valid paste also consumes the
state before reporting the provider failure. Do not paste the same URL again;
request a fresh Connect link and restart authorization. Verify Scalable MCP
access remains enabled under Profile → Security before granting again.

If <strong>connect</strong> instead fails at dynamic registration with HTTP 400
<code>invalid_redirect_uri</code>, first verify the deployed revision uses the
fixed native loopback callback above. An older build may still be attempting a
deployment-hosted callback, which Scalable rejects unless it is explicitly
allowlisted. Avoid rapid blind retries because the provider registration
endpoint is rate-limited; deploy the corrected revision, reload Data Sources,
and begin one fresh attempt.

## Tool is missing

- Confirm the connection has the required scope.
- After a deployment or server restart, refresh the client's MCP metadata:
  use MCP Restart for a direct Codex MCP connection. For the Umbrella MCP
  developer plugin, open its connection in Plugins, choose Refresh, confirm the
  updated metadata, then start a new task. A reviewed/published plugin also
  requires a newly scanned, submitted, approved, and published version.
- Reconnect and authorize again only when the required scope is absent; metadata
  refresh does not grant scopes.
- Confirm the tool is present in Console → Tools.
- Confirm startup did not reject the registry.
- Remember that wire names use underscores, not canonical dots.

## Tool returns pending approval

- Open Console → Approvals.
- Inspect exact target/amount/effect.
- Complete the fresh passkey ceremony.
- Poll with the domain's approval-status tool if available.

If the request expired, denied, or drifted, fetch fresh provider state and submit
a new effect. Do not assume a stale approval can be replayed.

If Console → Automation shows a policy as <strong>needs replacement</strong>, it
does not authorize automatic execution. This can happen after a tool's supported
constraint dimensions change. For tools still eligible for delegation, revoke
that row and stage a fresh grant using only the controls currently rendered for
the tool. Do not edit or silently strip the stored constraints because that
would change the authority the owner reviewed.

Old Todo sync grants can be revoked. The <code>todo:write</code> scope alone
authorizes new sync jobs, including remote writes.

## Todo sync reports a closed socket or stays running

A CalDAV <code>PROPFIND</code>, <code>REPORT</code>, or resource
<code>GET</code> for which the transport reports a closed socket is retried once
automatically. A second failure is a current provider, network, or deployment
egress problem; inspect the bounded error and retry later rather than changing
credentials based on that symptom alone. The same message does not distinguish a
provider close from an intermediary close.

PUT and DELETE are single-attempt. If their response is lost, the remote outcome
may be uncertain. Run <code>todo.sync</code> again so it performs a complete
remote read and builds a fresh revision- and ETag-bound plan. Todo write-failure
diagnostics retain only a privacy-safe classification
and HTTP status when available, never the resource href or provider body.

An old <code>running</code> sync row is diagnostic state, not proof that work is
still executing. Exceptions and exits during the write phase finish it as
<code>interrupted</code>; application startup repairs rows abandoned by an
earlier application execution without contacting CalDAV. Poll the job with
<code>todo_status</code> and its <code>job_id</code>. Once an interrupted job
has failed, inspect sync health and begin a fresh sync.

## Todo sync says a successful write returned no ETag

Some CalDAV providers accept a VTODO PUT, normalize the object, expose it under
the task UID, and omit the response ETag. The worker never repeats that PUT.
It first checks the safe response target, then performs at most one lookup in
the exact target calendar collection. A unique same-UID resource with a
stored ETag and matching portable content is adopted automatically, including
its canonical href.

If the lookup finds no resource, multiple resources, an unsafe href, no stored
ETag, or different portable content, the remote outcome remains uncertain and
the local task stays dirty. Run a fresh <code>todo.sync</code>: its complete
remote read can reconcile a task that the provider committed before the earlier
verification failed, then it will send only any still-required change.

## Cron or Trigger stopped after an upgrade or action change

The action-binding migration intentionally disables every pre-gate Cron schedule
and Trigger rule; it also clears Cron next-run timestamps. Open Console → Tasks or
Console → Triggers, review the complete cadence/condition, action, and payload,
then submit one freshly passkey-approved update for each definition that should
resume. Ensure the reviewed update explicitly leaves the definition enabled.

If an existing definition later reports that its action binding changed, the
configured action, automation wake endpoint, or notification endpoint no longer
matches the implementation that was approved. Do not re-enable the row directly
or edit its fingerprint. Review the current action and submit a new approved
update so the stored binding matches current configuration. A constrained
delegated policy containing legacy readable automation targets also fails closed;
re-grant it with the canonical target tokens shown by the current approval flow.

## Console is dark but public MCP works

Likely causes are a wedged private-network peer path, a lost Serve mapping, a
failed loopback Console listener, or a partial restart that broke the shared
network attachment.

Recovery:

1. Check whether the private-network sidecar restarted automatically and inspect
   its recent <code>tailscale-watchdog</code> reason.
2. Verify the provider health endpoint, Serve mapping, and loopback Console
   listener.
3. Verify the client device is connected to the private network.
4. If automatic recovery did not restore the path, restart the complete
   deployment stack and verify the configured Console origin.
5. If the sidecar keeps restarting, check whether it is
   [logged out of the private network](#tailscale-sidecar-is-logged-out-and-keeps-restarting).
   Further restarts do not repair that state.

Do not diagnose public <code>/mcp</code> health as proof that the private Console
path is intact. Repeated missing-peer relay messages alone may describe a device
that is intentionally offline; the watchdog requires a correlated Console
timeout or repeated endpoint timeouts before it restarts the sidecar.

## Tailscale sidecar is logged out and keeps restarting

This applies to deployments that publish the Console through the tracked
Tailscale sidecar. Typical symptoms are a dark Console while public MCP works,
a sidecar with a growing restart count, and a deploy job or daily audit that
fails its private-network verification.

A Tailscale node key expires after 180 days by default unless key expiry is
disabled for the machine. The sidecar then tries the stored
<code>TS_AUTHKEY</code> once per start. Auth keys expire too, after at most 90
days, so an old one is rejected, the container exits, and Docker starts it again.

Confirm it on the deployment host. The filter removes login URLs:

```bash
docker logs --timestamps --since 5m <sidecar-container> 2>&1 |
  grep -E 'boot: |RegisterReq|invalid key' |
  sed -E 's#[^ ]+/a/[^ ]+#LOGIN-URL#g' | tail -n 30
```

<code>invalid key: API key does not exist</code> followed by
<code>failed to auth tailscale</code> confirms this failure. Do not run a plain
<code>docker inspect</code> on the sidecar and share its output: it contains
<code>TS_AUTHKEY</code> in clear text.

Recovery:

1. Note the machine's name, owner, tags, and address in the Tailscale admin
   console. Do not remove the machine, delete the sidecar's state volume, or run
   <code>tailscale logout</code> or <code>tailscale login</code>. Each of these
   can discard the node identity.
2. Generate a new auth key as the machine's owner: reusable, not ephemeral, with
   a short expiry, and with the machine's current tags, if any. Pre-approve it if
   the tailnet uses device approval.
3. Replace <code>TS_AUTHKEY</code> in the deployment environment and deploy the
   complete stack. A restart keeps the old value.
4. Check that the sidecar is healthy, its log shows
   <code>Startup complete</code>, and
   <code>tailscale status --self --peers=false</code> inside the container
   reports the same name and address as before.
5. Disable key expiry for the machine. Check this again after every new login.
6. Rerun the failed deploy job so that it records a verified deployment. Until
   one succeeds, the daily audit keeps failing.
7. Revoke the new auth key. The sidecar uses its persisted login from then on.

Stop before step 6 if the machine returns with another address or a numbered
name such as <code>console-1</code>. Tailscale has then registered a second
machine, and a rerun would record its identity as the new baseline. A changed
Console hostname can also break passkeys that are bound to the old one. Keep both
machines and the state volume until the original identity is restored or the
change is deliberate.

Disabling key expiry after the key has expired may not log the node in again.
The admin console can offer <code>Temporarily extend key</code> for an expired
machine, but do not rely on it: if the log still shows the rejected auth key
after one restart, continue with a new auth key.

To prevent this, disable key expiry when the sidecar is first enrolled.

## Lost every passkey

This cannot be recovered from the UI by design.

From the release host/container, run the release command with the appropriate
installation prefix:

~~~bash
<release-bin>/mcp eval "Mcp.Recovery.reset_passkeys() |> IO.inspect()"
~~~

The operation:

- removes all passkeys,
- revokes all delegated auto-execution policies,
- writes an audit/log record,
- returns the system to password bootstrap.

Then log in with the owner password and enroll two fresh passkeys.

## Inspector unlock repeatedly fails

- Use the stable configured Console HTTPS origin.
- Confirm the passkey belongs to the current RP ID.
- Confirm the credential was not removed.
- Start a new unlock after 15 minutes; the window is absolute and non-sliding.
- A Console login passkey assertion does not automatically open Inspector.

## Release crashes on an optional integer

Compose forwards an unset <code>${VAR:-}</code> as <code>""</code>, which is
truthy in Elixir. Optional integer parsing must treat blank as absent.

Check recently added timeout/lookback/cap variables and route them through the
runtime <code>read_int</code> helper.

## Migration error mentions <code>schema_migrations.version</code>

Health, Food, and Bank adopt legacy SQLite stores with a different migration
ledger shape. They must use <code>ecto_schema_migrations</code>.

Do not delete the legacy ledger or recreate the live database. Verify the repo's
<code>migration_source</code> and the adopted schema.

## SQLite is busy/locked

- Confirm only one release node writes the files.
- Confirm WAL mode and busy timeout are configured.
- Avoid manual long-running write transactions.
- Use domain APIs instead of ad hoc SQL.
- Check concurrent migration/backup processes.
- For auto-policy daily caps, preserve immediate transaction behavior.

## Last.fm stops after a username change

The archive binds to its initial username. It refuses to mix accounts.

Restore the original configured username or provision a fresh
<code>music.db</code>. Do not edit the binding manually.

## Last.fm reports that Pro is required

Last.fm error 33 means the account that owns <code>LASTFM_API_KEY</code> has no
active Pro subscription. No setting fixes it. Activate Pro on that account; the
worker probes once a day and resumes the archive without further action.

## Food photo archive reports a local read failure

Read the retained detail for <code>food/photo-archive</code> with
<code>diagnostics_get_sync_failure</code>. The numeric <code>entry_id</code> and
filesystem error <code>code</code> identify the affected row and failure. Older
diagnostics may lack both fields. The archive source does not track successful
runs.

- For a retryable <code>local_read</code> failure, check the image store mount and
  access permissions. The next scheduled batch will try the photo again.
- For a quarantined photo, locate the entry in <code>foodlog.db</code>. The
  <code>image_archive_quarantined_at</code> timestamp persists even after the
  diagnostic history expires. Use the retained image locator and hash to verify
  a restored copy from a backup or the corresponding archive object. After
  restoring the verified file to the stored relative path, clear the quarantine
  timestamp for that entry in an authorized database repair. Normal scheduling
  will consider it again.

## Data Sources says history in progress forever

The status is a durable checkpoint, not live worker proof.

- Check recent sync outcome/error.
- Check adapter enabled and credentials.
- Check Oban queue state through the system dashboard.
- Confirm rate-limit/backfill configuration.
- Trigger the supported force-sync/reconnect path rather than editing rows.

## Whoop sync reports an OAuth refresh failure

- If the investigating connection has <code>diagnostics:read</code>, call
  <code>diagnostics_get_source_snapshot</code> for <code>health/whoop</code>, then
  <code>diagnostics_list_sync_failures</code> and
  <code>diagnostics_get_sync_failure</code>. Otherwise open the same retained
  Whoop failure details in Console → Data Sources. Do not ask for raw logs.
- The adapter retains the HTTP status
  and an allowlisted OAuth error code, but never the provider description,
  response body, credentials, or tokens.
- Let the bounded retry finish for an explicit OAuth <code>server_error</code>
  or <code>temporarily_unavailable</code> response, and for the status-only
  failures listed below, so a transient upstream fault can recover without an
  unnecessary re-link.
- A transport loss, timeout, malformed or non-rotating success response, or a
  bare HTTP 500 cannot prove whether WHOOP consumed its one-use token. The
  adapter quarantines that attempt, reports
  <code>rotation_outcome_unknown</code>, and requires one fresh authorization
  instead of risking a replay. A recent in-flight marker gets a two-minute
  deployment-overlap lease before it can be classified as abandoned.
- HTTP 408/429 and status-only 5xx responses other than 500 retry rather than
  immediately quarantine. That is an availability tradeoff, not proof that the
  token endpoint did not act: 502/503/504 can hide an upstream request that
  already rotated the one-use token. If that happened, the next attempt is
  rejected with <code>invalid_request</code> or <code>invalid_grant</code> and the
  connection still needs a fresh authorization. If it did not happen, bounded
  retry recovers without an unnecessary re-link.
- Re-link Whoop for <code>invalid_request</code>, <code>invalid_grant</code>, a
  missing refresh token, <code>rotation_outcome_unknown</code>, or
  <code>rotation_persistence_failed</code>. Do not edit or reuse the stored
  rotating refresh token.
- Treat <code>invalid_scope</code>, <code>invalid_client</code>,
  <code>unauthorized_client</code>, and <code>unsupported_grant_type</code> as
  adapter or OAuth-client configuration faults.
- A quarantined connection stops later scheduled attempts, so repeated
  15-minute failures should not accumulate. Fresh authorization clears the
  quarantine. Because the worker then stops recording runs at all, the only
  status symptom is a <code>last_run_at</code> that quietly stops moving while
  the schedule still claims every 15 minutes; the quarantine itself is written
  to the application log as a warning naming the reason.
- The default Whoop schedule runs at <code>:08/:23/:38/:53</code>, deliberately
  away from shared quarter-hour boundaries. A refresh gateway failure at another
  minute is retained evidence for provider escalation; do not move the schedule
  back to <code>:00/:15/:30/:45</code> while investigating it.
- A failed run intentionally preserves the prior successful-sync timestamp.

## Data Sources stays at awaiting sync after authorization

- Confirm the adapter is enabled. A disabled adapter is shown explicitly and
  does not enqueue work.
- Allow the immediate recovery worker and its bounded retries to finish. The
  card says <code>awaiting sync</code>; it does not claim the worker is executing.
- Check the provider worker's Oban state for unavailable, retryable, or suspended
  work. A suspended job is not reported as queued.
- If the immediate queue handoff failed, the saved connection remains valid and
  the normal 15-minute Whoop or hourly Withings schedule is the fallback.
- Use the supported force-sync only after checking the queue. Do not reconnect
  repeatedly or edit credential-generation rows.
- The old failure remains under <code>view recent failures</code> even while it
  is no longer presented as current health.

## CRM chat-metadata preflight, writer lease, or intake fails

A 503 means <code>BEEPER_INGEST_TOKEN</code> is absent or invalid, or CRM
storage/key material is unavailable. The token must be an independent random
RFC 6750 bearer of at least 32 bytes. For a controlled non-production canary,
configure it through Console → Settings or read-merge it into that environment,
then confirm Compose forwarding. Keep it unset in production until the exact
app is Developer-ID-signed, notarized, privacy-reviewed, and has passed the
signed-build canary and multi-installation fencing gates. A
configured route returns 401 for a missing or incorrect bearer. All three routes use
the same bearer and <code>X-Beeper-Installation-ID</code> header. Preflight
accepts only <code>schema_version</code>, <code>source</code>, and
<code>account_id</code> and returns the configured timezone, batch limits, and
expected sequence without writing a source lane or receipt. HTTP 413 there means
its 4,096-byte raw JSON ceiling was exceeded; HTTP 429 has
<code>Retry-After</code> and comes from its independent 64-request/minute per-IP
budget.
Writer lease accepts the closed acquire/renew/release contract, has the same
4,096-byte ceiling, and uses an independent 30-request/minute per-IP budget.
Batch intake additionally needs both <code>X-Beeper-Writer-Epoch</code> and
<code>X-Beeper-Writer-Grant</code> after fenced mode activates. All three routes
accept only POST; alternate methods return 405 before JSON parsing.

A 409 is deliberate sequencing, idempotency, or writer-fencing protection.
<code>writer_fence_required</code> means fenced mode is active and the new batch
omitted both fence headers. <code>writer_superseded</code> means this
installation/grant/epoch no longer owns an unexpired lease. Retry the exact same
batch id, sequence, and exact persisted payload bytes when acceptance was
uncertain. Do not mint a new batch id, skip a sequence, or edit the payload to
hide the conflict. The preflight and 409 expected-sequence values help setup and
recovery, but are advisory: never renumber or discard an existing durable
outbox to match them. A 400 identifies a closed-schema validation failure.
<code>invalid_writer_fence</code> means the two batch headers were malformed,
duplicated, incomplete, or invalid; <code>invalid_writer_lease</code> means the
coordination operation, grant, or epoch was invalid. Closed-object shape errors
remain <code>unknown_field</code> or <code>missing_field</code>.
Remove the unrecognized key or invalid shape at the bridge boundary rather than
weakening server validation; ensure allowed hint strings came only from profile
metadata.

A 507 with <code>source_capacity</code>, <code>identity_capacity</code>, or
<code>activity_capacity</code> means the authenticated lane reached a cumulative
CRM chat-storage ceiling. The whole batch was rolled back and its sequence did
not advance. Do not loop retries or raise the code-owned hard cap; review stale
source lanes and identity lifecycle with the owner before deciding how to
reduce retained data.

The Chat activity Data Source reports durable receipts, declared coverage, and
privacy-safe writer fencing/epoch plus held, expired, or released lease state,
not a live bridge connection. A held lease names no Mac and does not prove the
holder is online. If a holder is genuinely unavailable, the owner may stage the
revision-bound <strong>release writer lease</strong> action and complete its
fresh passkey review; that action does not select the next standby Mac.
Candidate identities remain invisible to CRM reads
until reviewed at the canonical <code>/crm/identities</code> route. The legacy
<code>/data-sources/contact-identities</code> path is only a compatibility alias.

If a bridge reports a privacy-boundary failure, keep transfer paused. Preserve
the encrypted state for investigation but do not copy it into logs: it contains
the writer grant/epoch, raw provider identifiers, profile hints, the bounded
metadata index, and exact current and superseded outbox bytes with their frozen
fences. Content-bearing Beeper fields are not expected in durable
state; a canary match there blocks production activation.

The native app's <code>unconfigured</code>, <code>disabled</code>,
<code>enabled_idle</code>, <code>syncing</code>, <code>standby</code>,
<code>waiting_retry</code>, and <code>attention</code> phases are local host
state, not server health. The menu and Settings render them as <strong>Setup
Required</strong>, <strong>Off</strong>, <strong>Active</strong>,
<strong>Syncing…</strong>, <strong>Standby</strong>,
<strong>Waiting to Retry</strong>, and <strong>Needs
Attention</strong>; raw phase values remain internal diagnostics. Saving or
rotating credentials quiesces and disables the bridge. When aggregate
<code>status.configured</code> is true, both credential rows show the same fixed
mask and <strong>Stored</strong> label for the pair; the app does not inspect an
individual Keychain slot for this display or reveal token characters or length.
Replacement fields remain empty. Automatic startup,
15-minute, wake, restored-network, and retry triggers run only while enabled and
are single-flight. A non-retryable failure enters <code>attention</code> and
suspends automatic scheduling; inspect the sanitized error code, correct the
cause, then use <strong>Sync Now</strong>. If the UI says another process owns the
state, stop the duplicate process rather than deleting the lock or state.

### I need to configure another Mac with the existing CRM token

The shared CRM bearer does not need to be rotated merely because the native app
keeps saved credentials write-only.

1. In Console → Settings → Beeper, check the Bridge ingest token source. If it is
   <strong>env</strong>, use the existing <strong>import from env</strong> action
   first; this preserves the exact effective value and does not rotate it.
2. Choose <strong>copy stored token · passkey</strong>. This stages a fresh,
   value-free <code>console.reveal_secret</code> PendingAction bound to the
   vault-keyed exact stored revision, current Console session, and this live
   Settings tab.
3. Complete the fresh passkey from the shared review. To use <strong>Approve
   later</strong>, keep the original Settings tab open and open Approvals in a new
   tab in the same Console session. The inbox can approve but cannot show or copy
   the token.
4. Back in the original Settings tab, choose <strong>copy now</strong> within 30
   seconds, then paste it into the new Mac's empty <strong>CRM ingest
   token</strong> field.
5. On that Mac, create a separate Beeper Desktop Approved Connection and paste
   its per-Mac token into the write-only <strong>Beeper bearer token</strong>
   field. Never reuse the CRM bearer for this boundary.

The retrieval grant and browser bytes are one-use and short-lived. If approval
expires, the tab closes, the Console session changes, the setting revision
drifts, or copy is dismissed or already consumed, start a new attempt and use a
fresh passkey. Do not look for the plaintext in the approval history, page HTML,
URL, or audit; those surfaces contain none. Paste promptly because the operating-
system clipboard and clipboard managers may retain or synchronize copied text
beyond the Console's resume-aware 30-second copy deadline. Heap erasure while a
browser is suspended is best effort.

Copying the stored value does not rotate it, disable another Mac, change the
writer lease, or alter any installation's local crawl/outbox state. A newly
enabled Mac may correctly show <strong>Standby</strong> while another installation
holds the lease. If compromise is suspected, rotate the shared CRM token instead
and update every Mac that uses it.

### The macOS bridge remains off after saving credentials

Settings reports the newest action under <strong>Last operation error</strong>
and the runtime's earlier state under the separate <strong>Sync
diagnostic</strong>. When both are present, diagnose the operation error first;
an earlier <code>missing_beeper_credential</code> sync diagnostic must not hide
the result of the latest save.

- <code>invalid_beeper_credential</code> means the Beeper field is empty, too
  large, or contains whitespace or another non-printable byte. Copy a fresh
  Approved Connection token with Beeper's copy action; do not add or trim
  characters manually.
- <code>invalid_crm_credential</code> means the CRM field is shorter than 32
  bytes or is not an RFC 6750 bearer. A trailing line feed is invalid. For an
  additional Mac, recover and paste the existing shared token with the procedure
  above; do not rotate it simply to fill the write-only field. If compromise is
  suspected and you intentionally rotate it, generate a replacement without a
  line feed:

  <pre><code>openssl rand -hex 32 | tr -d '\n' | pbcopy
  </code></pre>

  Save that exact value in Console → Settings → Beeper → Bridge ingest token and
  update every Mac that uses the shared bearer. Do not use
  <code>openssl rand -hex 32 | pbcopy</code>, which copies OpenSSL's trailing line
  feed too.
- <code>keychain_error</code> means validation passed but the device-only
  Keychain operation failed. Keep the bridge disabled and investigate the exact
  installed signed build rather than repeatedly generating credentials.
- <code>credential_save_verification_failed</code> means both writes returned but
  the exact pair could not be read back. The app restores the prior pair and
  remains disabled.
- <code>credential_rollback_failed</code> means that restoration could not be
  verified. The host enters <code>attention</code>, remains disabled, and must not
  be activated until the device-only Keychain failure is resolved.
- <code>credential_recovery_required</code> means a credential update or clear
  was interrupted and its non-secret Keychain witness survived relaunch. Save a
  fresh complete pair or choose <strong>Clear Credentials</strong>; only an exact
  readback clears the witness. Do not delete one bearer or the witness manually.

A failed save retains both drafts only while Settings remains open so the
rejected field can be corrected and retried. Closing Settings clears those
drafts; a successful save also clears them and requires a fresh loopback-risk
acknowledgement. Closing Settings resets that acknowledgement.
The primary <strong>Bridge Enabled</strong> switch mirrors the host's
<code>status.enabled</code>. While off, it can enable only after a bare HTTPS CRM
origin and both credentials are configured and the one subordinate loopback
acknowledgement checkbox is selected. Server coordination is mandatory rather
than a second checkbox. A failed enable leaves it off; turning it off disables
the bridge. Enabling can immediately start the default 365-day initial metadata
scan, while saving credentials alone never starts a scan. Settings intentionally
has no second Activate or Disable button; Runtime contains only <strong>Sync
Now</strong>.

<strong>Standby</strong> is normal on a second updated Mac. It polls the
server-provided lease interval but performs no Beeper source crawl and uploads no
new batch until it acquires ownership. If an upgraded version-1 state contains a
legacy pending batch, preserve and submit those exact frozen bytes without
inventing a fence: an already committed batch can receive its duplicate receipt.
If the server instead requires fencing, the app quarantines those bytes as
superseded, adopts the server's current sequence, performs the bounded full
reconciliation, and publishes replacement coverage under the current epoch. It
must never relabel, edit, or discard the old payload to make it look current.

### The macOS bridge reports a source-crawl error

The bridge uses fixed pagination budgets, source-volume bounds, and opaque
continuation cursors bounded to 4 KiB after UTF-8 encoding. It does not inspect a
cursor's character set or content. Cursor-cycle detection compares exact UTF-8
bytes without parsing or normalization. For message pages, a non-empty explicit
directional cursor is authoritative. An absent or empty explicit field uses the
legacy provider-order <code>message.sortKey</code> fallback: the first item for a
fresh initial newest checkpoint, and the last item for continuation or an
<code>after</code>-page newest checkpoint. The bridge does not reorder a page.
Empty pages normally cannot supply the fallback. Forward and backward passes have
bounded automatic recovery when <code>items=[]</code>,
<code>hasMore=true</code>, and both response cursors are absent or empty. An
<code>incremental_after</code> request with a bounded cursor is repeated once. If
the first page repeats that shape, the bridge starts one unanchored List Messages
rebase from the configured <code>historyStart</code>, 365 days by default. A later
continuation that repeats it retains the latest validated checkpoint and proceeds
to rolling reconciliation. Beeper can set <code>hasMore</code> from older-history
availability when no newer messages are currently available locally. An
<code>initial_history</code> or <code>reconciliation_before</code> request is also repeated once when it is either the
initial nil-cursor/nil-direction request or a later bounded-cursor
<code>before</code> continuation. If that shape persists, only that chat is
deferred without a new locator, checkpoint, aggregate mutation, or batch;
healthy chats continue and normal scheduled runs retry from its previously
committed state and checkpoint, or unanchored when there is no checkpoint.
Writer reconciliation remains required, and a lane
cannot publish a partial aggregate day for the deferred peer until that history
completes; unrelated peers in the account can still publish. Recovery never
uses message Search. Retry and rebase consume
the same 500-page and 50,000-message per-chat budgets as the original run. An
explicit cursor over
4 KiB still fails instead of falling back, and both cursor forms share the same
bound and cycle protection. A failed recovery or later source check does not
persist that account's in-progress crawl, new aggregates or checkpoint, and does
not create or submit its new CRM batch. A pre-existing outbox may already have
been accepted before source crawling, and earlier accounts in the same run may
already be durable:

| Error code | Meaning |
|---|---|
| <code>chat_page_capacity</code> | Beeper still reported another chat-search page after the 50-page run budget. |
| <code>message_page_capacity</code> | Required message traversal did not finish within the shared 500-page per-chat run budget; incremental, reconciliation, the compatibility retry, and any history rebase consume the same budget. |
| <code>chat_cursor_missing</code> | A chat page said more results exist but omitted its required continuation cursor or supplied an empty string. |
| <code>message_cursor_missing</code> | A message page needed a continuation or newest checkpoint but supplied neither a usable explicit cursor nor the required provider-order message sort key. The exact empty incremental anomaly is retried once: a repeated first page is rebased, while a repeated later continuation retains its validated checkpoint and proceeds to rolling reconciliation. A missing cursor during the rebase is the final failure. An exact empty initial-history or backward-reconciliation page is retried and then deferred instead of producing this code when its request is either the initial nil-cursor/nil-direction shape or a bounded-cursor <code>before</code> continuation. |
| <code>chat_cursor_capacity</code> | A chat continuation cursor exceeded the 4 KiB UTF-8 bound. |
| <code>message_cursor_capacity</code> | An explicit message cursor or fallback message sort key exceeded the 4 KiB UTF-8 bound. An over-bound explicit cursor is not replaced by a fallback. |
| <code>chat_cursor_stalled</code> | Chat search reused exact continuation-cursor bytes already seen in the current crawl. |
| <code>message_cursor_stalled</code> | Message pagination reused exact continuation-cursor bytes already seen in the current pass. |
| <code>chat_count_capacity</code> | The current account crawl exceeded its 5,000-chat run limit, or its stored chat-locator set would exceed 25,000. |
| <code>message_count_capacity</code> | Required traversal used the shared 50,000-message per-chat run budget before incremental, reconciliation, compatibility recovery, or history rebase completed. |
| <code>message_index_capacity</code> | The current account's metadata-only message-fingerprint index would exceed its fixed 250,000-item bound. |

Only a thrown <code>message_cursor_missing</code>,
<code>message_cursor_capacity</code>, or <code>message_cursor_stalled</code>
writes a cursor diagnostic. The app writes exactly one local OSLog record for
that thrown failure under subsystem <code>dev.umbrella.beeper-bridge</code> and
category <code>sync-diagnostics</code>. Successful cursor handling and every
other failure write no record through this diagnostic path. A compatibility
retry, deferred history or reconciliation, or successful history rebase writes no failure
record. If the automatic rebase ends in a cursor failure, exactly one record
describes that final failure with <code>pass=initial_history</code>. Inspect only
that category immediately
after the failure:

<pre><code>log show --last 5m --predicate 'subsystem == "dev.umbrella.beeper-bridge" AND category == "sync-diagnostics"' --style compact
</code></pre>

The record contains only the closed fields
<code>event=message_cursor_failure</code>, <code>failure</code>,
<code>pass</code>, <code>site</code>, zero-based <code>page_index</code>,
<code>item_count</code>, <code>has_more</code>, and the shape fields
<code>request_cursor</code>, <code>oldest_cursor</code>,
<code>newest_cursor</code>, <code>first_sort_key</code>, and
<code>last_sort_key</code>. <code>failure</code> is one of the three message
cursor codes above; <code>pass</code> is <code>initial_history</code>,
<code>incremental_after</code>, or <code>reconciliation_before</code>; and
<code>site</code> is <code>checkpoint</code> or <code>continuation</code>.
<code>page_index</code> is a zero-based integer, <code>item_count</code> is an
integer, and <code>has_more</code> is <code>true</code> or <code>false</code>.
Every cursor shape is exactly <code>missing</code>, <code>empty</code>,
<code>present_bounded</code>, or <code>over_capacity</code>. OSLog adds its normal
system timestamp and process metadata, but the diagnostic message never
interpolates raw cursor values, IDs, provider or message timestamps, tokens,
URLs, message content, or response payloads. It is diagnostic only: it does not
alter failure behavior or reset state, and it does not itself initiate recovery;
the bounded retry, deferral, and rebase happen before any final failure is
emitted.

If Settings remains <strong>Active</strong> and shows
<strong>Deferred histories</strong> with the static
<strong>Message History Deferred</strong> diagnostic, the bounded compatibility retry
completed and only the reported number of chat histories were postponed. This
is not an attention state: other chats can synchronize and the normal schedule
will retry automatically. A later clean run clears the count and diagnostic.
Standby, failure, and disabled states also clear the stale pair atomically. The
timestamp is labeled <strong>Last completed sync</strong>, because the completed
run may have been partial. The UI intentionally does not identify the affected
account, chat, cursor, or message.

These eleven closed codes are non-retryable attention states. When one is shown,
the exact automatic compatibility recovery has already run where applicable.
Do not edit encrypted state, fabricate a cursor, or repeatedly choose
<strong>Sync Now</strong>. Record the exact sanitized code and the app and Beeper
versions. Only after updating or restarting Beeper, or installing a reviewed
bridge fix, use one manual run to verify that the condition changed.
If a capacity error is legitimate for the account, changing the fixed budget
requires a reviewed forward build and another bounded-memory/privacy assessment;
do not raise it as an ad hoc recovery step. The separate
<code>state_capacity</code> code continues to cover other durable-state, batch,
and file bounds rather than one of these source-crawl conditions.

A destination change is not an ordinary edit. It disables and quiesces the
host, requires destructive confirmation, refuses any pending exact-byte outbox,
rotates the state key, preserves the installation UUID and launch-at-login
preference, and requires sequence recovery at the new origin. Drain the old
outbox first; never delete or rewrite it to make reset succeed. Launch at login
also has separate desired and actual states. If macOS reports
<code>requiresApproval</code>, approve the item in Login Items and use
<strong>Apply Desired State</strong> rather than repeatedly toggling it.

The required <code>.acceptUnauthenticatedLoopbackSource</code> argument on local
client construction is deliberate. That explicit opt-in acknowledges that plain
loopback HTTP does not authenticate the listener; do not replace it with a
point-in-time signature or port-owner check and claim the same-user bind/swap
race is solved. Keep production paused until the owner accepts that boundary or
Beeper provides authenticated local transport.

Updated bridge installations may coexist. One holds the destination-wide lease;
the others show Standby and take over automatically after expiry or a reviewed
Console release. If a second updated Mac appears to crawl or upload while on
standby, preserve both encrypted states and treat that as a fencing defect. The
shared CRM bearer still is not per-device pairing, and an old bridge version
without writer-lease support cannot make new writes after fenced mode has been
activated; update it before re-enabling it. Each Mac still permits only one
local process for its own Application Support state.

## CRM Contacts directory looks incomplete or stale

The first <code>/crm</code> render intentionally shows at most 100 local CRM
summaries for the default <strong>In CRM</strong> view and starts no CardDAV
directory request. This is the fast local path, not a missing remote load. The
filter's labelled segments mean the bounded merged <strong>All</strong>, locally
tracked <strong>In CRM</strong>, and present <strong>In CardDAV</strong>. Selecting
All or In CardDAV explicitly starts the strict all-or-error provider fetch. A contact
present in both sources is expected in both filtered views. Search and a new
source choice behave independently: typing takes effect only when
<strong>search</strong> is submitted, while choosing a segment immediately reloads
that source with the current submitted query. Results are paged 100 at a time.
The submitted query and selected source stay active through paging and refresh.
Choosing a different source returns to the first page and clears the selected
detail.

Ordinary directory and selected-contact reads may reuse a successful strict
CardDAV snapshot for five minutes. The in-memory snapshot retains at most 5,001
allowlisted contacts; it does not make the provider fetch itself
cardinality-bounded. The page's <strong>refresh</strong> action bypasses this TTL.
Provider failures are not cached, and a successful CardDAV write invalidates the
snapshot, so one manual refresh is the right freshness check after provider or
credential recovery.

An exact <code>N contacts</code> label applies to the selected source only and
means its required source, projection, and merge stayed inside every bound.
<code>at least N contacts within the safety bound</code> means that selected view
reached the explicit 5,000-contact boundary, so the exact total is deliberately
unavailable. Source membership is applied on the server before search, count,
and paging. In CRM makes no CardDAV request. Do not raise the code-owned bound or
interpret a zero result as an authoritative absence when the page still names a
safety-bound or unavailable state. Search narrows only the bounded projection;
it does not extend the source bound.

If CardDAV is unavailable during the initial load or refresh, All switches to a
bounded local CRM fallback and withholds an exact global total. In CardDAV shows
no rows but explicitly says availability is unknown; it is not an exact zero. In
CRM remains usable because it never requested CardDAV. The padded warning is
visual supporting context, while the canonical directory status line announces
the state once. Local-storage and refresh failures are severe alerts; their
padded error notices are not ordinary provider warnings.
If the asynchronous refresh fails before returning any valid directory result,
the previous results remain visible and are labelled as stale rather than
cleared. Retrying CardDAV is appropriate after checking the provider
configuration and transport; repeatedly refreshing does not create a more
authoritative snapshot.

A selected contact has independent CardDAV and local-detail outcomes. Missing
or unavailable CardDAV contact points do not erase local relationship history.
The selected shell appears immediately while generation-guarded CardDAV
contact-point and local-profile reads run independently. Relationship counts,
history, and editors remain withheld until the local profile is authoritative;
their absence during that loading state is not an empty CRM record.
If a selected contact is missing from a strict source that reached the 5,001-row
capacity, the page reports that its availability is unknown outside the current
safety bound; it does not report the contact absent. Only an uncapped successful
strict result can support the ordinary no-current-card state.
Conversely, if the local CRM detail read fails, the page may retain CardDAV contact points but
withholds every local write editor; it does not substitute zero interactions,
notes, tags, or chat days. Truncation notices are also expected boundaries: each
contact-point category shows at most 20 unique displayable allowlisted values.
The snapshot examines only the first 32 source locator entries per category
before validation and deduplication. More than 32 entries, an invalid category
shape, or an invalid or oversized locator makes that category incomplete. The
page then names the exact number of unique displayable values retained by the
bounded projection and says the raw source total is unavailable. A separate
<em>showing 20 of 25</em> notice means exactly 25 retained values exist and only
20 fit the display; truncation and incompleteness may appear together. Tags show
at most 50, and each interaction/note/confirmed-chat history at most 20 rows, all
with exact counts where available. Confirmed chat activity is intentionally
inside a native disclosure closed by default. Its summary still reports the
loaded scope, and opening it reveals the existing newest-20 rows; no new provider
read or persistence change occurs. The page never prints raw CardDAV UIDs, raw
provider peer IDs, or raw chat account identifiers for diagnosis.

The detail is intentionally read-first. Seeing contact points, relationship
state, and histories without an edit form does not mean the local detail failed.
No editor is open by default; use the compact action bar to open one interaction,
note, tag, or cadence editor. Choosing another action replaces the open editor
without refetching the already loaded relationship reads.

## CRM Identity matching search is empty, slow, or cancelled

Automatic exact-match suggestions fail closed when CardDAV is unavailable, the
strict snapshot reached its 5,001-contact capacity, or an identity supplies a
locator category whose retained evidence is incomplete. The Identity matching
page renders a table of the newest 100 rows, indexes exact evidence once, and reports the
full lifecycle-state total. Source-bound and incomplete suggestion states are
calm warnings; affected cards say <em>not checked</em>, while unrelated categories
do not disable otherwise safe exact suggestions. Only transient provider
unavailability uses explicit retry wording, and that retry bypasses the cache.
None of these states is the same as an authoritative no-match. Manual
matching runs only after
<strong>search</strong> is submitted, returns at most 20 results from the current
bounded snapshot, and may find formatted phone input or multi-token names after
normalization. These conveniences never auto-link a contact.

The picker waits at most 12 seconds for one manual search. Cancelling or closing
it stops only that UI waiter. The shared single-flight provider task may continue
up to its configurable 60-second default deadline and, if it succeeds, populate
the five-minute success cache. Picker state stays local to the open row, so a
search does not rerender or disable unrelated identity rows. A late result is ignored, so reopening the picker or
submitting a later search cannot be overwritten by the cancelled generation. A
subsequent search may therefore complete from the newly populated cache; do not
open repeated parallel searches to force provider progress.

An empty result means only that the query did not match the retained bounded
projection. When the page names the safety bound, it does not prove that the
contact is absent. Search results are selected through server-held indexes, so a
raw CardDAV UID should never appear in browser parameters or be requested for
manual recovery.

Confirmation cannot be cancelled after submit. Wait for its result or reload
Identity matching before retrying an uncertain outcome. Confirmation revalidates
the server-held UID against the current shared snapshot and refetches after TTL
expiry or invalidation. A known UID may link even in a capped snapshot; if that
UID is missing from a capped source, availability is unknown outside the safety
bound and no local link is written. Fix provider access or wait for a successful
strict read, then search and confirm again. None of these recovery steps writes
CardDAV or exposes message content.

Bulk controls do not broaden matching. <strong>select exact</strong> chooses only
rows with one current unique phone, email, or service-qualified username match;
a name-only resemblance is never eligible. <strong>select addable</strong> further
limits that set to 25 identities with a supported Contacts addition. Link-only
and ignore validate every selected current row and change all or none locally.
If one row changed in another tab, clear the selection, refresh, and review the
current table rather than retrying the stale batch.

Local link or ignore results remove only the affected rows and do not start a
new suggestion pass. After a CardDAV approval changes or may have changed one or
more contacts, the other suggestions intentionally show <em>refresh needed</em>
and their suggestion-based link actions remain unavailable. Use the explicit
<strong>refresh</strong> action once when ready; passkey completion no longer
rematches the full table automatically.

## A linked chat identity is missing from Contacts

Local identity confirmation and CardDAV enrichment are deliberately separate.
If you chose <strong>link only</strong>, the chat activity is associated with the
CRM contact but the vCard remains unchanged. Open the confirmed identity and use
<strong>add to Contacts</strong> to prepare the available WhatsApp, Signal, or
Telegram contact point. The CardDAV change remains pending until its fresh
passkey review succeeds; Approve later keeps that same request in Approvals.

A selected bulk <strong>link + add to Contacts</strong> action accepts at most 25
identities and 25 unique contacts. It commits the valid local links first, groups
same-contact additions into one card, and stages one plural passkey approval.
CardDAV cannot update several contacts transactionally. A possibly-partial or
outcome-uncertain result therefore means some remote state may have changed even
though the batch did not report full success. Refresh Contacts before staging a
new batch; do not assume a retry is safe. Cancellation, denial, expiry, drift,
failure, and partial/uncertain execution never undo the local links.

An <em>already present</em> result means the same service/value is already on the
card, so no duplicate or pending request is created. If the page says no
compatible contact point is available, the bridge did not provide a valid
network-specific username or E.164 phone for this identity; a display name or
Beeper reference is never written as a substitute.

If execution reports drift, the contact or meaningful identity hint changed
after staging, so CardDAV was not called. Refresh Identity matching and prepare
a new update against the current card. Preparation reuses the current strict
snapshot's private, TTL- and generation-bound unique UID-to-href target and then
does only one current-card GET plus ETag check; it does not start another full
directory crawl. The href, ETag, and other raw provider target data are not
exposed in the public projection, UI, or logs. The bounded UID remains a
server-side join key and is never browser input or rendered copy. A CardDAV transport or provider failure
after approval has an unknown remote outcome: do not retry from the consumed
request. Refresh or inspect the contact first; prepare a new update only if the
endpoint is still absent. Denied, expired, drifted, and failed requests never
undo the local CRM link. Conversely, reconsidering a local link does not remove
an endpoint that was already written; remove it explicitly in Contacts if
desired.

## Apple Health companion intake returns 503 or 401

A 503 response whose error says that Apple Health ingest is not configured means
the optional endpoint is disabled while
<code>APPLE_HEALTH_INGEST_TOKEN</code> is absent, shorter than 32 bytes, or not a
valid RFC 6750 bearer-token string. Configure an independent randomly generated
bearer through Console → Settings, or read-merge it into the deployment
environment and confirm Compose forwarding. A valid configured endpoint returns
401 for a missing or invalid bearer. Another 503 without a receipt means acceptance
is unconfirmed; inspect readiness and bounded application errors, then retry the
exact same request without advancing the HealthKit query anchor.

In the native companion, a captured anchor may be ahead of the acknowledged
anchor while its ordered outbox is pending. This is expected and survives
relaunch. Never delete the protected state file, reset an anchor, edit a pending
batch, or mint a replacement batch id to clear the status. First check the
transfer status: saving credentials does not activate synchronization, and a
local authorization check intentionally captures and uploads nothing. A retry
occurs on a later launch, foreground activation, manual synchronization,
protected-data notification, or HealthKit observer event after the persisted
backoff permits it, but only while both durable activation and a credential are
present. Pausing retains the outbox and anchors while suppressing those attempts;
explicit activation resumes them. A pause does not cancel a capture or request
that was already in flight. The manual-canary build does not yet schedule a
separate background network-retry task.

A successful observer callback durably drains every page currently available for
its lane before calling HealthKit completion; network upload follows separately.
If capture fails, the last unstaged anchor remains unchanged. Do not diagnose an
observer callback as successful merely because the network was not held open.

In a version-2 or version-3 evidence envelope, a bounded <code>raw_time_zone</code> with no
canonical <code>time_zone</code> is expected when HealthKit supplied an unknown or
non-IANA label. The raw value is preserved for provenance but cannot drive a
projection; do not rewrite it into a guessed IANA zone. Version 1 rejects
<code>raw_time_zone</code>. Replaying the object as a newer evidence version does
not create a new source identity or source revision.

A version-3 condensed quantity first uploads ordered chunks to the static
<code>PUT /health/apple/series/chunks</code> route, then posts its parent. The
client advances its protected upload cursor only after a matching accepted or
duplicate chunk receipt. HTTP 409 <code>series_prefix_missing</code> on PUT or
<code>series_incomplete</code> on the parent POST is an explicit reset signal: the
client sets that cursor to zero and proves the identical prefix again. Do not
edit the cursor, skip a chunk, or mint a replacement HealthKit UUID.

On the read side, <code>health.get_quantity_series_points</code> re-verifies the
stored chunk digest and the series count and contiguity invariants on every page.
<code>series_integrity_failed</code> means stored bytes no longer match their
recorded digest and is a storage-integrity fault, not a client error; do not retry
it in a loop. <code>series_incomplete</code> on a read means the stored chunks no
longer sum to the recorded point count. Both fail closed rather than serving
partial data as whole, and neither ever deletes evidence.

A read <code>invalid_cursor</code> means the cursor was replayed against a
different filter set, a different tool, or a series whose content changed. Restart
the traversal from the first page; never hand-edit a cursor. An
<code>invalid_series_ref</code> or <code>unknown_series</code> means the handle
does not resolve to a current source object, which is the expected answer after
its logical object was superseded.

If <code>health.get_sleep_sessions</code> is empty while raw sleep evidence is
clearly stored, read <code>derived_sleep_backfill</code> in
<code>health.get_intake_status</code>. The projector only composes what a batch
delivers, so previously accepted evidence is composed by a scheduled backfill
instead; <code>running</code> means it is still catching up and
<code>complete</code> means there is genuinely nothing left to compose. A
<code>sleep_backfill_*</code> cancellation carries the underlying bounded code
and needs an operator decision rather than a retry.

A <code>last_error_code</code> of <code>exqlite_error</code> with
<code>interrupted</code> in the log is a deadline, not a data problem. Nothing in
this stack imposes a per-statement timeout: the 15s budget belongs to the whole
database checkout, so it covers the entire step transaction and kills whichever
statement happens to be running when it expires. Do not read the statement named
in the traceback as the slow one — one step runs the group-window read, up to
eight boundary probes per window, and a session/segment write per composed night
under a single budget.

The statements that scale most steeply with stored history are the projector's
group-window read and its boundary probe. Both filter on
<code>unixepoch(started_at, 'subsec')</code> and
<code>unixepoch(ended_at, 'subsec')</code> over ISO-8601 TEXT columns, which no
plain column index can serve, so both depend on
<code>idx_health_source_objects_group_instant</code> carrying those expressions.
Check that the index exists, that its definition still lists both of them, and
that <code>EXPLAIN QUERY PLAN</code> for the window read shows a range seek
rather than <code>USE TEMP B-TREE FOR ORDER BY</code>. An index that exists but
omits the ended-at expression still plans as a range seek while silently
fetching every walked row from the table to filter it.

Read <code>error_count</code> and <code>last_error_code</code> in the same block
before concluding anything from <code>running</code>. A backfill that cancels
itself every scheduled run keeps its status at <code>running</code> with a
<code>processed_samples</code> figure that never moves — and a figure that is an
exact multiple of the step batch size is a strong hint that each run halts at the
same object rather than that work merely finished. Re-enqueuing such a job is
pointless: the worker cancels deliberately because repetition does not fix the
underlying condition.

Both fields are cumulative and are never cleared, so they describe the worst run
the cursor has ever had, not the current one. A backfill that has recovered still
reports its old <code>error_count</code> and <code>last_error_code</code>
indefinitely. Only <code>processed_samples</code> advancing across successive
scheduled runs, and ultimately <code>state</code> reaching <code>complete</code>
with a non-null <code>completed_at</code>, distinguish a recovered backfill from
a stalled one.

The exception class behind a cancellation is also written to the application log
with its stacktrace. The exception <em>message</em> is withheld by default,
because it quotes values: a <code>MatchError</code> carries the term that failed
to match, which for this projector is health evidence.

A narrow allowlist exists for classes whose message describes the database engine
rather than the data it holds. <code>Exqlite.Error</code> is on it: its message is
the SQLite error string — <code>UNIQUE constraint failed: table.column</code>,
<code>database is locked</code>, <code>too many SQL variables</code> — which names
schema objects and engine conditions, never row values. Withholding it once cost
a full diagnosis cycle on a stalled backfill whose only remaining symptom was
<code>exqlite_error</code>. Allowlisted messages are length-bounded, and a test
pins the list by name so a class cannot be added to it unreviewed.

The stacktrace is sanitized before it is logged, because it is not inherently
payload-free either. A frame can carry the actual argument list rather than an
arity — Erlang keeps it for the top frame of a function_clause or a BIF badarg —
and the formatter renders those values. Every frame is reduced to
module/function/arity plus file and line, which also drops the
<code>error_info</code> whose formatter can reach back into the offending
arguments. What remains identifies where the failure happened without quoting
what it happened to.

If a day reports <code>conflict_reason: mirrored_origin</code>, one provider is
arriving both directly and mirrored through Apple Health. That is expected, and
nothing is summed. Resolve it with an exact source filter, or enable the declared
precedence policy so the direct record wins; the mirror then appears under
<code>suppressed_candidates</code> rather than disappearing. The repository's
tracked <code>config/config.exs</code> enables that policy, so seeing the raw
conflict here means either the pair is undeclared, the request passed
<code>prefer_direct_origin: false</code>, or the configuration was changed.
A plain <code>multiple_candidates</code> conflict between an Apple Health producer
and a provider means the mirror pair is not declared yet — read the real bundle
id from <code>healthkit_producers</code> in <code>health.get_intake_status</code>
and declare it, rather than inferring the vendor from the name.

A <code>multiple_candidates</code> conflict can also survive the policy
legitimately: two of the same provider's own devices disagreeing on one day is a
real conflict between direct records, not a mirror, and the resolver is correct
to refuse to choose. Distinguish the two by whether the candidates differ in
<code>device_ref</code> or in <code>connector</code>.

A recurring job that stops making progress while every other queue keeps running
is usually an orphan, not a bug in the worker. Look for its row in
<code>executing</code> with an old <code>attempted_at</code> on the Console's
<code>/oban</code> page. A node that stopped mid-run leaves the job there, and on
a serial queue it holds the only slot while uniqueness rejects each later insert
as a duplicate, so the schedule keeps firing and keeps being discarded.
<code>Oban.Plugins.Lifeline</code> now rescues such rows after five minutes; a job
stuck for longer than that points at something else. A progress counter that is
an exact multiple of the worker's batch size is a good sign the run was cut off
rather than that it finished.

A batch that fails with <code>sleep_group_too_large</code> means one source,
producer, and device combination holds more raw sleep samples in the recomposed
window than the projector ceiling allows. The projection deliberately fails
rather than rebuilding sessions from a truncated sample set, so previously
projected sleep sessions stay intact. Investigate why one lane produced that many
samples before raising anything; the ceiling can only be lowered by
configuration, never raised.

A <code>stale_scan_report</code>-shaped outcome on the scan-status route is
reported per lane as <code>disposition=stale</code> and means a delivery arrived
out of order; newer device state is deliberately preserved. That channel is
best-effort by contract: a failure there never affects a HealthKit anchor, an
outbox entry, or a batch, and the status simply reports the device scan as
unreported.

HTTP 413 <code>series_too_large</code> is a fail-closed per-series server staging
limit, not permission to truncate the HealthKit series. HTTP 429
<code>series_source_capacity</code> is temporary aggregate staging pressure; honor
<code>Retry-After</code>. Stale incomplete unbound staging expires after seven
days, so a later replay may legitimately receive the 409 reset signal. A fully
uploaded but still unbound validated series may expire too; accepted/completed
and tombstoned evidence is not TTL-pruned. A valid final chunk releases its
whole-series admission reservation before returning success, but only the later
parent POST binds the Health source object and batch receipt.

A local <code>quantity_series_spool_capacity_reached</code> error means the
protected spool reached its implementation budget: 240 MB or 19,000 chunks per
series, 480 MB total, or 100 stored/active series. The failed capture did not
advance its HealthKit anchor and created no outbox item. Drain accepted work and
allow durable cleanup to reclaim exact UUID-scoped spool evidence; do not delete
the protected directory manually. Cleanup failure remains visible as
<code>series_spool_cleanup_failed</code> and retries after relaunch.

An authentication failure calls for bearer rotation at the already bound
endpoint. Token replacement preserves installation id, anchors, mutable-composite
revision state, and outbox. A destination-binding mismatch instead fails closed:
queued Health evidence cannot be redirected by editing the endpoint. Changing
destination requires reset, which is available only after every lane outbox and
accepted-series cleanup intent is empty; it clears orphaned/completed local spool
evidence before synchronization state and creates a new installation id.
If pending or quarantined batches remain, repair and drain them to the bound
destination rather than discarding them.

A technically permanent batch is quarantined and blocks later batches in that
lane at its FIFO position. Correct the root cause, then use the explicit
technical requeue action. Requeue preserves the exact batch id, payload, and
order and clears only the permanent retry state. It deliberately ignores a
composite conflict. Never edit the protected state file or mint a replacement
batch id.

A 503 response containing an accepted receipt with
<code>queue_state=deferred</code> has a different meaning: the complete Health
batch committed, but its Oban projection handoff was unavailable. Inspect
readiness and the Oban queue, then resend the exact same batch id and unchanged
content. Do not mint a replacement batch, change the payload, delete the
receipt, or advance the HealthKit query anchor. The idempotent retry repairs the
queue handoff; the companion advances its anchor only after
<code>queue_state</code> is <code>queued</code>, <code>already_queued</code>, or
<code>not_needed</code>.

HTTP 409 <code>stale_base_revision</code> means a previously unseen workout or
sleep composite was based on an old server head. Read the ordinal-only
<code>revision_hints</code>, reread the corresponding HealthKit object and its
associated inputs, and do not advance the query anchor. If that reread has
genuinely changed, the fresh local composite can replace the still-unaccepted
record and retry against <code>expected_base_revision</code>. If the local content
is unchanged, do not use technical requeue: making it the server successor is an
intentional decision. Use the separate local-version confirmation action. It
rereads HealthKit again, requires identical content, applies the expected base,
and only then releases the retry. If HealthKit changed, nothing is released. If
the server returns another 409, the old confirmation is stale and a new reread
and user confirmation are required. Do not treat the expected predecessor as a
requested new revision. The same conflict applies to a historical non-head
content hash with a stale or unconfirmed predecessor; it is not a historical
no-op. An intentional A→B→A reversion creates a new head only when the final A
names the current B head as its predecessor.

HTTP 409 <code>source_object_tombstoned</code> is terminal: do not retry that
logical object under a new batch id. An exact retry of an already accepted old
batch remains a duplicate and is safe even if the object was later deleted.

Do not diagnose the route by inserting synthetic HealthKit samples into
production or by editing normalized Health tables. Exercise the negative
authentication boundary, then let the first positive request contain real
HealthKit identity from the signed trusted companion. Its first nil-anchor query
after explicit activation can export the complete accessible history. The static
bearer has no pairing or per-installation revocation and accepted receipts are
not polled for projection completion, so keep the test controlled and do not
interpret a cleared local outbox as proof that every established MCP read has
changed.

## Insights scan stays queued or retrying

Poll the durable <code>scan_id</code> with
<code>insights_get_pattern_scan</code>. Do not enqueue replacement canonical
requests: while one is active they resolve to the same receipt, and retries keep
that id.

- Confirm Oban is healthy.
- Inspect the receipt's state, attempt count, timestamps, and privacy-safe error
  code/summary.
- After a terminal state, follow <code>terminal_run_id</code> with
  <code>insights_get_pattern_run</code> for authority/readiness evidence.

Receipt completion alone does not mean the run was authoritative or that zero
candidates were found.

## Insights scan is partial or non-ready

A source failed/was skipped, or no declared hypothesis passed readiness.

- Inspect run authority, readiness, source aggregates, warnings, feature
  coverage, and the rejection funnel.
- Repair the source context.
- Run the canonical scan again.

The run and any available immutable hypothesis evidence remain inspectable, but
they never update the canonical candidate projection. Missing/changing source
identity or non-comparable coverage is neutral, not a miss.

## Insights scan fails as truncated

A source read hit its safety cap.

- Narrow a diagnostic window/source to understand density.
- Fix the source/query cap deliberately in code if the production dataset has
  legitimately outgrown it.
- Re-run the canonical scan after the fix.

The failed run persists terminal metadata but no hypothesis evidence or
candidate projection, and cannot weaken prior evidence.

## Email read sandbox fails closed

- Call <code>email_list_mailboxes</code>.
- Copy the folder name exactly as returned.
- Non-ASCII names may appear in IMAP UTF-7 form.
- Confirm LIST succeeds and the configured folder exists.

Do not bypass <code>Mcp.Email.open_mailbox/2</code>; every IMAP read must use it.

## Email send stages despite an auto policy

Inspect the policy fallback reason:

- target outside allowlist,
- one recipient in denylist,
- daily count exceeded,
- configured target list cannot apply,
- policy expired/revoked,
- no connection id,
- no active policy.

All To/Cc/Bcc recipients participate in target checks.

## Email send outcome remains unknown

Do not retry the original send or reuse its <code>client_request_id</code>.
The durable claim intentionally blocks automatic replay because SMTP may have
accepted the message before the connection failed.

- In Console → Data Sources → Email delivery, use <strong>Check Sent</strong> when the exact
  server-listed Sent folder is configured. Only a verified Message-ID match
  proves delivery; no match or an IMAP error leaves the claim unresolved.
- Otherwise choose <strong>Record delivered</strong> or
  <strong>record not delivered</strong> and complete the fresh passkey review.
  The decision is revision-bound, nondelegatable, and never sends mail.
- If a new message is intentionally required after marking not delivered,
  compose and approve it as a new action with a new idempotency key.

See [Email and Search](Domain-Email-and-Search#unknown-smtp-outcomes) for the
complete reconciliation contract.

## Vault OCR/classification fails

- Confirm <code>MISTRAL_API_KEY</code>.
- Confirm network/Finch health.
- Inspect document pipeline error state.
- Distinguish permanent bad-file rejection from retryable 429/5xx/network failure.
- Use reprocess after correcting configuration.
- Confirm original decryption works before blaming OCR.

Vault content must not be rerouted through OpenRouter as a workaround.

## Vault original cannot decrypt

Check:

- correct <code>DOCUMENTS_CIPHER_KEY</code>,
- correct original volume,
- metadata/original pairing,
- file integrity state.

If a different key was deployed, restore the original key. There is no safe
guess/fallback for encrypted data.

## Secrets cannot decrypt after deploy

Check whether <code>SECRETS_KEY</code> or <code>SECRET_KEY_BASE</code> changed.
Restore the key used to encrypt existing rows before rotating anything.

## Release fails at the Settings startup barrier

The application deliberately starts repositories and migrations, then decrypts
and validates every Console override before starting outbound clients, Oban, or
MCP serving. A <code>secrets_override_load_failed</code> startup error therefore
means the release refused to run with stale or type-confused configuration.

Distinguish the reported source:

- For a decryption/store-read failure, restore the matching
  <code>secrets.db</code> and its original <code>SECRETS_KEY</code> or
  <code>SECRET_KEY_BASE</code>. Do not replace only one half of that pair.
- For an invalid deployment fallback, correct the named environment value. Typed
  fallbacks accept a valid IANA timezone, the literal <code>true</code> or
  <code>false</code>, or comma-separated calendar names; blank values select the
  safe default.
- For an unknown stored catalog key, boot a compatible release that still knows
  that key or fix forward with an explicit reviewed migration. Do not downgrade
  to an image whose catalog predates stored rows.
- For a malformed stored typed value, restore a known-good complete backup and
  its matching key rather than deleting encrypted rows ad hoc.

An encrypted stored override wins over its environment fallback, so changing the
environment cannot repair a malformed stored row. Prefer fix-forward or a
complete backup restore over ad hoc database edits.

## CalDAV/CardDAV multibyte text is corrupted

Preserve the byte-bounded response as raw UTF-8 and parse it through
<code>Mcp.Dav.Xml</code>, which isolates the SAX parser behind depth, event,
value, heap, and timeout limits. Never convert the document to a character list
or build an in-memory xmerl tree; either path amplifies attacker-controlled
input before the hardened boundary can contain it.

## Partial restart broke private Console access

Restart the complete deployment stack, then verify the private access layer and
configured Console origin. Never copy a deployment's service names or node
identifiers into tracked files or documentation.
The sidecar watchdog handles a wedged provider process, but it cannot safely
repair a network namespace attachment that was replaced underneath it.

## Recovery verification

After any restore or break-glass action:

- <code>/health</code> and <code>/ready</code> are green,
- OAuth metadata matches the public origin,
- Console login works,
- two passkeys are enrolled,
- delegated policies have expected state,
- a known Vault asset decrypts,
- Data Sources are sane,
- audit-chain verification is healthy,
- full <code>mix precommit</code> passes before deploying a code repair.
