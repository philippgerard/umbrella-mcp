# Umbrella Beeper Bridge

This directory contains the macOS 14+ Swift 6 core and native menu-bar app for
projecting Beeper Desktop metadata into the CRM chat-activity intake. The
repository can build a signed, notarized draft release. A workflow run or a
draft is not publication: only a release published after the release gates
below pass is authorized for production use.
The app is an `LSUIElement` utility, so it intentionally has no Dock tile while
running; open its standard macOS status menu from the monochrome sync item in
the menu bar. Finder and Applications use the bundled bridge app icon.

The code and artwork in this directory are covered by the repository
[LICENSE](../../LICENSE). Beeper, Signal, Telegram, WhatsApp, Apple, and macOS
are trademarks of their respective owners; this project is independent and is
not affiliated with or endorsed by any of them.

The package currently provides:

- narrow Beeper DTOs that do not model message text, drafts, attachment
  contents, transcriptions, link previews, reactions, or diagnostics;
- fail-closed direct-chat and connected-account selection that tolerates
  differing account- and participant-level self-ID formats only when one
  explicit self flag proves the two-person peer;
- daily inbound/outbound aggregation with explicit deletion correction and a
  bounded reconciliation window;
- an exact-byte, sequence-safe CRM outbox;
- AES-GCM local state backed by a non-synchronizing, ThisDeviceOnly Keychain
  key, plus private filesystem modes and a single-process lock;
- bounded Beeper and CRM transports, including a non-mutating CRM preflight;
- an Xcode `.app` target with a native menu-style status item, explicit settings,
  launch-at-login reconciliation, wake/network triggers, and a single-flight
  runtime coordinator.

## Build and test

From the repository root:

```bash
swift build --package-path clients/beeper_bridge -Xswiftc -warnings-as-errors
swift test --package-path clients/beeper_bridge -Xswiftc -warnings-as-errors

export BEEPER_DERIVED_DATA="$(mktemp -d "${TMPDIR:-/tmp}/beeper-bridge-derived.XXXXXX")"
xcodebuild \
  -project clients/beeper_bridge/UmbrellaBeeperBridgeApp.xcodeproj \
  -scheme UmbrellaBeeperBridgeMacApp \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -derivedDataPath "$BEEPER_DERIVED_DATA" \
  CODE_SIGNING_ALLOWED=NO \
  CONFIGURATION_BUILD_DIR="$BEEPER_DERIVED_DATA/Build/Products/Release" \
  build
```

GitHub Actions runs those commands on macOS 15. It inspects the resulting
`UmbrellaBeeperBridgeApp.app`, its fixed file set, property list, bundled app
icon and privacy manifest, declared entitlements, and Release build settings.
With `CODE_SIGNING_ALLOWED=NO`, the executable may carry only its
linker-generated ad-hoc signature: CI explicitly requires no Developer ID team,
sealed resources, or effective entitlements. That is unsigned development
evidence, not a release signature. The independent **Beeper Bridge CI** workflow uses a cheap change
detector and allocates this macOS job only for bridge
package, app-host, source, test, Xcode-project, or native workflow changes. Bridge documentation,
server, and iOS-only changes skip it. Web/MCP validation, Wiki publication, and
server deployment remain independent of this native-app workflow.

### Running your own signed copy

The commands above produce an unsigned bundle, which cannot use the
data-protection Keychain the app stores its credentials in. To run the app,
open `UmbrellaBeeperBridgeApp.xcodeproj` in Xcode and, under **Signing &
Capabilities**, select your own development team and a bundle identifier in a
namespace you control. The project sets no team, and the default
`dev.umbrella.beeper-bridge` identifier is the maintainer's release identifier;
do not ship a build under it. The Keychain access group follows the identifier
you choose, because it is declared as
`$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)`. The OSLog subsystem is a
fixed string in the source and stays `dev.umbrella.beeper-bridge`.

Keep that change local. Both bridge workflows and one server-side workflow test
assert the default identifier literally, so committing another value fails CI.

## Draft release workflow

The manual release path uses native Apple and GitHub tooling rather than
Fastlane, so it adds no Ruby release dependency. Create a reviewed
`beeper-bridge-vX.Y.Z` tag on `main`; the repository owner then dispatches
**Release Beeper bridge** from `main` with the matching numeric version. The
entry job fails closed unless the dispatch ref is `main` and both the original
run actor (`github.actor`) and the current triggering actor
(`github.triggering_actor`) are the repository owner. A non-owner can therefore
neither start nor rerun a release.
The workflow also rejects a tag outside trusted `main`, a tag commit without
successful main **Beeper Bridge CI**, a non-increasing version, an existing
release, or a release with no app-host, package, source, dependency-lock, or
Xcode-project change since the prior valid bridge tag. Tests or documentation
alone cannot produce another app release.

Before adding Apple credentials, make `refs/tags/beeper-bridge-v*` immutable
after creation by blocking update and deletion; enable repository release
immutability before publication; and restrict the `beeper-bridge-release`
environment's deployment branches to `main`. Protect `main` with a core ruleset
that has no bypass and always requires a pull request, resolved review threads,
and the existing strict CI status gate. Its required-approval count is zero so
the sole maintainer can merge an owner-authored green pull request. A separate
protected-path ruleset requires the owner's Code Owner approval for
`CODEOWNERS`, the entire `.github/workflows/` directory, and
`clients/beeper_bridge/scripts/validate-release-version.sh`.
Any workflow can reference the release environment, and the release workflow
executes that validator before resolving the reviewed tag. The
owner has a pull-request-only bypass for that second rule solely to avoid
self-review deadlock; it does not bypass the core rule, so an owner-authored
change still requires a pull request, resolved threads, and CI. Also add a
required reviewer to the environment. The workflow does not check for that
rule, so it is a gate the operator configures on top of the workflow's own
checks; with one maintainer it is a second deliberate confirmation by the same
person, not an independent approval. The
owner-only dispatch check, main-only environment, Code Owner boundary, main
PR/status gate, and immutable tag
together form the release authority boundary. The workflow re-resolves the tag
before and after draft creation, but those checks do not replace repository
protections. Provisioning these controls and secrets does not authorize tag
creation, a workflow run, a draft, publication, or production activation.

None of these rulesets, the environment, or its secrets is a tracked file: a
new repository or a fork has none of them until an operator provisions them,
and the workflow cannot verify that they exist.

The repository is public, so pull requests can come from forks. The release
workflow has no pull-request trigger, and every job in it requires the `main`
ref and the repository owner as actor. GitHub runs a fork's `pull_request`
workflows with a read-only token and without repository or environment secrets,
and a pull-request ref is not `main`, so the main-only environment rule refuses
a job that names the environment. A changed workflow gains release authority
only after it is merged behind the Code Owner rule. Require approval before
workflows from outside contributors run, so that fork code does not execute on
a runner unreviewed.

A secretless macOS job first tests the bridge and builds a universal unsigned
archive. A separate job scoped to the main-only `beeper-bridge-release` GitHub
environment receives the Developer ID Application credential, the Developer ID
distribution provisioning profile that authorizes the bundle's Keychain group,
and the signing team's Apple ID plus an app-specific password for notarization.
Use an Apple app-specific password, never the Apple Account password. That job
does not check out or execute application source, but it does execute the
reviewed inline commands from the protected workflow file. It verifies the transferred archive and
signing material, exports and inspects the exact signed app, notarizes and
staples both app and universal DMG, and emits a SHA-256 checksum. A final job
has `contents: write`; its checked-in command constrains it to creating a draft
GitHub Release containing that DMG and checksum, while repository protection is
the authority boundary for the broader token permission.

A draft release is visible only to accounts with write access; a published
release is downloadable by anyone. The draft does not keep the signed build
confidential, because workflow artifacts are a separate channel: the run stores
the unsigned archive and the notarization evidence for 30 days and the signed
DMG with its checksum for 7 days, and any signed-in GitHub user can download a
public repository's artifacts until they expire or are deleted. After the draft
exists and the DMG and digest are retained, delete the run's artifacts if the
unreviewed signed build must not remain obtainable. Treat only a published
release whose digest equals the retained canaried digest as authorized.

Keep a release as a draft until
the exact artifact has the explicit privacy-manifest determination and passes
the signed Keychain and metadata-only canaries below. Retain that exact DMG and
digest; immediately before publication, re-download the draft asset and require
the same tag commit and SHA-256. After publication, run `gh release verify` and
`gh release verify-asset` against the retained DMG. Never move or reuse a tag or
replace a published asset; recovery is a higher-version forward fix. Publishing
does not configure or enable `BEEPER_INGEST_TOKEN`.

## App behavior

The status item uses the native `.menu` presentation with plain informational
rows, separators, and standard menu commands rather than a custom popover.
Internal phases are rendered as **Setup Required**, **Off**, **Active**,
**Syncing…**, **Standby**, **Waiting to Retry**, or **Needs Attention** in both the menu and
Settings; raw phase values remain an internal persistence and diagnostic
contract. The menu offers the applicable standard commands, including
**Complete Setup…**, **Enable Bridge…**, **Sync Now**, **Disable Bridge**,
**Settings…**, and **Quit Umbrella Beeper Bridge**.

An exact empty history or reconciliation anomaly at either the unanchored request or a
bounded `before` continuation is retried once. If the retry fits within the
shared page budget and repeats the anomaly, the host remains **Active** instead
of moving into **Needs Attention**. Settings shows the aggregate **Deferred
histories** count and exposes the static **Message History Deferred** sync
diagnostic. The normal schedule remains active. A later clean run clears both
the count and diagnostic; standby, failure, and disabled states also clear the
stale deferral pair atomically. **Last completed sync** records a completed
partial run honestly rather than implying every history was available. No chat,
account, cursor, or message identifier is shown.

Settings keeps the saved Beeper Desktop bearer and CRM ingest bearer write-only.
When the aggregate host `status.configured` value is true, both credential rows
show the same fixed-length mask and **Stored** label as a pair-level presence
indicator. That indicator is derived only from `status.configured`: it does not
query either Keychain slot separately, cannot establish an individual slot's
state, and exposes no token bytes, fragments, or length. **Replace
Credentials…** reveals separate empty `SecureField` inputs for a new pair; saved
values are never loaded back into those fields. A failed save retains both
drafts for correction only while Settings remains open; a successful save or
closing Settings clears them and resets the activation acknowledgement. The
credentials occupy separate non-synchronizing,
`AfterFirstUnlockThisDeviceOnly` data-protection Keychain items. Saving or
rotating them first quiesces the engine, writes and verifies the pair, rolls both
values back if either write or readback fails, leaves synchronization disabled,
and requires explicit reactivation.

For a controlled setup, first store one independent CRM ingest bearer in the
server's Beeper setting and paste that exact value into the app's **CRM ingest
token** field. This command generates a 32-byte token and copies its 64
RFC 6750-compatible hexadecimal characters without a line feed:

```bash
openssl rand -hex 32 | tr -d '\n' | pbcopy
```

Do not use `openssl rand -hex 32 | pbcopy`: `openssl` terminates its output with
a line feed, and the app deliberately rejects that byte. Separately create a
Beeper Desktop Approved Connection and paste the token copied by Beeper into
the **Beeper bearer token** field. Never reuse one token for the other boundary,
and revoke and replace any value exposed outside its intended endpoints.

To add another Mac without rotating the shared CRM bearer, use Console →
Settings → Beeper → **copy stored token · passkey**. If the effective value comes
only from `BEEPER_INGEST_TOKEN`, first use the existing **import from env** action
to store that exact value, then start the copy flow. Every attempt stages a
value-free `console.reveal_secret` request and requires a fresh passkey. If you
choose **Approve later**, keep the original Settings tab open and approve from a
new Approvals tab in the same Console session. After approval, choose **copy
now** within 30 seconds and paste the value into the new Mac's empty **CRM ingest
token** field.

That recovery reads the existing server value; it neither rotates the bearer nor
changes any configured Mac. Each Mac must still create its own Beeper Desktop
Approved Connection and enter that local token in the app's separate, write-only
**Beeper bearer token** field. The native app never reads either saved token back
into its UI. If exposure or compromise is suspected, rotate the CRM bearer
instead of recovering it and update every Mac that uses it.

Paste promptly: the Console enforces a 30-second copy deadline and rechecks it
when the page resumes, but erasure while the browser is suspended is best effort.
macOS clipboard synchronization and clipboard managers are outside the Console
boundary and may retain the intentional owner transfer.

Set the CRM destination to its bare HTTPS origin, save both credentials, then
review **Last operation error** before the separately reported **Sync
diagnostic**.
The configured canonical origin is plain selectable text, not a link; changing
it is hidden behind the explicit destination-edit disclosure and destructive
reset confirmation.
`invalid_beeper_credential` identifies the Beeper field;
`invalid_crm_credential` identifies the CRM field, including a trailing line
feed. A successful save clears the drafts but does not enable the bridge. While
the bridge is off, accept the loopback-source acknowledgement and then turn on
**Bridge Enabled** only after the destination and the default 365-day initial
metadata scan have been approved.

The app entitlement declares exactly one default Keychain access group as
`$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)`. Xcode must expand that
value and the signed provisioning profile must authorize the resulting group.
A bare executable, ad-hoc signature, or signing-disabled CI artifact cannot
prove access to the macOS data-protection Keychain.

The first CRM destination is canonicalized to a bare HTTPS origin and stored in
encrypted bridge state. Changing it is a destructive, confirmed reset: the host
disables and quiesces first, refuses while an active or superseded exact-byte
outbox is pending,
rotates the state key, preserves the installation UUID and launch-at-login
preference, binds the new origin, and requires engine recreation and sequence
recovery. Clearing credentials removes both bearer items but retains local
state. A non-secret Keychain witness spans every pair update or clear; an
interrupted operation blocks startup and activation until the owner saves a
fresh verified pair or clears both credentials successfully.

A fresh or merely configured app remains disabled. The primary **Bridge
Enabled** switch mirrors `status.enabled`, including while the enabled host is
active, on standby, syncing, waiting to retry, or suspended in attention. While
it is off, the UI shows one subordinate checkbox for fresh acknowledgement of
the unauthenticated loopback threat. It remains required before every enable.
Turning the switch on invokes activation and leaves it off if activation fails;
turning it off disables the bridge. Settings has no duplicate Activate or
Disable buttons, and its Runtime section retains only **Sync Now**. Once enabled,
the actor host runs a full synchronization at startup, every 15 minutes, on wake, when the network
becomes available again, on bounded retry, or through **Sync Now**.
Overlapping triggers coalesce into one follow-up run. Non-retryable failures
enter an attention state and suspend automatic work until a manual run; status
contains only aggregate counts, timestamps, and sanitized error codes.

Every enabled installation has its own durable random writer-grant identifier.
Before reading Beeper or submitting activity, it acquires or renews the
destination-wide server lease. Exactly one compatible installation receives an
active writer epoch; the others report **Standby** and neither crawl nor upload.
A separate lightweight heartbeat follows the server's renewal hint (normally
75 seconds), independently of the 15-minute full-sync timer, so a five-minute
lease remains live during long crawls. Standby installations poll on the same
server-directed schedule and automatically start a reconciliation run when
they take over. Disabling or quitting sends a best-effort release.

The exact batch JSON remains unchanged by fencing. Its grant identifier and
writer epoch are stored adjacent to the immutable body and sent as request
headers. A legacy headerless or prior-epoch pending body is first retried with
its original metadata so a lost successful response can still receive a
duplicate receipt. A writer-fence rejection moves those unchanged bytes into a
bounded superseded queue, marks their days dirty, adopts the server sequence,
and requires a fresh Beeper reconciliation before replacement publication.
Replacement receipts subtract covered days from the superseded entry; the old
bytes are removed only after every affected day has durable replacement
coverage.

Merged Beeper chats are expanded through their explicit `merge.chatIDs` members.
Each underlying direct chat is read under its own account and counted once,
even if it also appears separately in search results. The merged parent is
never used as a message-history source. Malformed, self-referencing, nested, or
inconsistent parent/member links fail closed with `unexpected_response` rather
than assigning another account's activity to the current account.

Chat search keeps the original response pagination when expanding merged chats.
The default limit of 5,000 distinct candidate chat IDs per account per run
includes search results, merged parents, and their members; exceeding it reports
`chat_count_capacity`.

Source crawling is also fail-closed. The default run budget is 50 chat pages
and 500 message pages plus 50,000 messages per chat; incremental, reconciliation,
the compatibility retry described below, and any history rebase share those
per-chat budgets. If required source traversal cannot finish within a page
budget, the app publishes `chat_page_capacity` or `message_page_capacity`.
Continuation cursors remain opaque: the bridge accepts any non-empty string
without character-set or content inspection, up to 4 KiB after UTF-8 encoding.
Message pages support both Beeper pagination contracts. A non-empty explicit
`oldestCursor` or `newestCursor` is authoritative. Only when the required field
is absent or empty does the bridge use the provider-order `message.sortKey`: the
first item supplies a fresh initial newest checkpoint, while the last item
supplies page continuation and the newest checkpoint of an `after` page. The
bridge does not reorder the page or parse either representation. An empty page
normally cannot supply that compatibility fallback. Forward and backward passes
have bounded automatic recovery when `items=[]`, `hasMore=true`, and both
response cursors are absent or empty. Any `incremental_after` page with a
bounded request cursor repeats the identical List Messages request once. If the
first page repeats that shape, the bridge abandons the anchored pass and starts
an unanchored List Messages rebase at the configured `historyStart` (365 days by
default), never the message Search endpoint. If a later continuation repeats
it, the bridge retains the latest validated checkpoint and proceeds to normal
reconciliation: Beeper can set `hasMore` from older-history availability even
when no newer messages are currently available locally. An `initial_history` or
`reconciliation_before` pass repeats
an exact empty-page request once, whether it is the initial nil-cursor,
nil-direction request or a later bounded-cursor `before` continuation. If that
shape persists, the bridge defers only that chat, discards that chat's
provisional changes, stores no fabricated locator or checkpoint, and continues
with other chats. Deferred chats retain their previously committed state and
checkpoint. Later scheduled runs retry their usual incremental and reconciliation
passes, or start unanchored when the chat has no saved checkpoint.
During writer reconciliation the durable reconciliation flag remains set. Every
dirty aggregate day for the deferred peer remains dirty and excluded from
publication, because two source chat IDs can contribute to the same CRM peer/day
row; unrelated peers can still publish.
The retry and any rebase consume the same 500-page and 50,000-message budgets as
the rest of that chat's run. A thrown recovery failure does not persist that
account's in-progress crawl, new aggregates or checkpoint, and does not create
or submit its new CRM batch. A pre-existing outbox may already have been
accepted before source crawling, and earlier accounts in the run may already be
durable. Empty pages outside those exact pass and request shapes still have no
fallback, and an explicit cursor over the bound fails rather than falling back.
Explicit cursors and fallback sort keys share the same 4 KiB UTF-8 bound and
exact-byte cycle protection.

An absent or empty required chat cursor, or a message cursor with no usable
explicit or fallback value, becomes `chat_cursor_missing` or
`message_cursor_missing`; an over-bound value becomes `chat_cursor_capacity` or
`message_cursor_capacity`. Exact UTF-8 bytes, rather than a parsed or normalized
representation, drive cycle detection; reuse becomes `chat_cursor_stalled` or
`message_cursor_stalled`. Fixed source-volume bounds publish
`chat_count_capacity`, `message_count_capacity`, or `message_index_capacity`.
All eleven closed source-crawl errors enter attention without persisting the
partial crawl or aggregates in progress for the failing account. The generic
`state_capacity` code remains reserved for other durable-state, batch, and file
bounds.

Only a thrown `message_cursor_missing`, `message_cursor_capacity`, or
`message_cursor_stalled` failure writes a local OSLog diagnostic. The bridge
writes exactly one record per thrown failure under subsystem
`dev.umbrella.beeper-bridge` and category `sync-diagnostics`; successful cursor
handling and every other failure write no record through this diagnostic path.
The record has the closed fields `event=message_cursor_failure`, `failure`,
`pass`, `site`, `page_index`, `item_count`, `has_more`, `request_cursor`,
`oldest_cursor`, `newest_cursor`, `first_sort_key`, and `last_sort_key`.
`failure` is one of the three codes above; `pass` is `initial_history`,
`incremental_after`, or `reconciliation_before`; and `site` is `checkpoint` or
`continuation`. `page_index` is a zero-based integer, `item_count` is an
integer, and `has_more` is `true` or `false`. Each cursor-shape field is only
`missing`, `empty`, `present_bounded`, or `over_capacity`. OSLog adds its normal
system timestamp and process metadata, but the diagnostic message never
interpolates raw cursor values, IDs, provider or message timestamps, tokens,
URLs, message content, or response payloads. It is diagnostic only: it neither
causes recovery nor changes state. A successful compatibility retry, a deferred
history or reconciliation, or a successful history rebase writes no failure record. If
the automatic rebase ultimately throws one of the three cursor failures,
exactly one record is written for that final failure with
`pass=initial_history`.

Inspect only this local diagnostic category with:

```bash
log show --last 5m --predicate 'subsystem == "dev.umbrella.beeper-bridge" AND category == "sync-diagnostics"' --style compact
```

Launch at login is owner-controlled through `SMAppService.mainApp`. The desired
setting is stored in encrypted state, the UI shows the actual macOS registration
state, surfaces required Login Items approval, and can reapply a drifted desired
state. A canonical Application Support lease is acquired before configuration;
a second process cannot operate the same state and its controls remain disabled.

## Privacy boundary

Beeper's chat and message responses are content-bearing, so their raw bytes and
decoded JSON necessarily enter process memory transiently. The client projects
bounded responses into explicit metadata-only types and never deliberately
logs, persists, displays, or uploads message content. The tests inject content
canaries into raw Beeper JSON and verify that they do not appear in projected
DTOs, decrypted state, durable outbox bytes, CRM request bytes, local status, or
ciphertext.

### What is sent

The bridge uploads only to the one CRM origin you configure, which is your own
server, over bearer-authenticated HTTPS with redirects refused. Nothing is sent
to the project, to Beeper, or to any other party. A batch carries:

- for each supported Signal, Telegram, or WhatsApp account, an account lane
  identifier that is a SHA-256 digest of the network and your own user ID on
  it, not the raw account ID;
- for each direct-chat peer, an identity record with the network and the
  peer's participant ID as Beeper reports it, plus these fields when Beeper
  supplies them and they pass the bridge's bounds: the peer's display name
  (`display_name`, at most 120 characters), phone number in E.164 form
  (`phone_e164`), e-mail address (`email`), and username (`username`, at most
  128 characters);
- for each peer and local day, the chat type `direct`, the local date, the UTC
  timestamps of the first and last counted message, and the inbound and
  outbound message counts, or a deletion marker for a day whose count fell to
  zero;
- batch metadata: a batch ID, the lane sequence number, the configured
  timezone, and the covered time window.

Request headers add the installation UUID and, once writer fencing is active,
the writer-grant identifier and epoch. The preflight request carries the
account lane identifier, and the writer-lease request the grant identifier,
epoch, and operation; neither carries identity or activity data.

These are other people's contact identifiers. They leave the Mac for the CRM
you run, where they serve as matching hints for linking a chat peer to a
contact.

The local Beeper API itself is bearer-authenticated over plain loopback HTTP.
Loopback routing, disabled proxies, and rejected redirects do not authenticate
which same-user process owns that port. Constructing `BeeperClient` therefore
requires the explicit `.acceptUnauthenticatedLoopbackSource` assumption. Port
owner or code-signature checks alone cannot remove the listener-swap race.

## Not yet production-ready

The Xcode project declares App Sandbox, outbound network access, hardened
runtime, local-network ATS allowance, and a privacy manifest. The release
workflow can produce a Developer-ID-signed and notarized draft, but a successful
workflow is not distribution or production-activation authority. The empty
collected-data declaration is a project policy inference, not an Apple ruling:
it depends on the self-hosted CRM remaining wholly user-controlled, with no
developer or partner access and no telemetry, message logging, backups, or
support-export path that makes the data available to a third party. The iPhone
Health companion in this repository takes the conservative position for the same
self-hosted pattern and declares its data as collected and linked, so the two
manifests currently disagree. Settle one position for both before distributing
either app.

Before distribution, archive the Xcode privacy report for the exact Release
build and obtain an explicit privacy-manifest policy determination. If the
classification remains uncertain, declare the conservative contact, user-id,
and communications metadata categories. Then Developer-ID-sign and notarize
that unchanged build, verify the effective sandbox, hardened runtime, Keychain,
network, launch-at-login, and data-protection behavior, and pass the controlled
signed-build content-canary procedure documented in the Wiki. The owner must
explicitly accept the fixed unauthenticated-loopback risk. Server writer leases
now coordinate multiple compatible installations, but they still share the
configured ingest bearer: this is fencing, not per-device pairing, credential
revocation, or device authentication. The effective signed entitlements must contain exactly the one expanded
default Keychain group, and a synthetic signed-build canary must add, read,
update, and delete a data-protection Keychain item without `-34018`; it must
never print or reuse either bridge bearer. Until every one of those release
gates passes, leave
`BEEPER_INGEST_TOKEN` unset in production.
