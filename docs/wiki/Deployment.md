# Deployment

## Release artifact

The Dockerfile builds one Mix release named <code>mcp</code> containing both
applications:

- <code>mcp</code>
- <code>mcp_web</code>

Build stages:

1. Resolve/compile production dependencies.
2. Compile applications.
3. Build and digest web assets.
4. Create the release.
5. Resolve the checked-out source revision from a narrow, non-secret Git metadata
   allowlist and record it with the build timestamp.
6. Copy the release into a minimal Linux runtime.
7. Run as an unprivileged runtime user.

The image prepares the document-originals directory with runtime ownership so
new volumes inherit usable permissions.

The Docker context exposes only <code>.git/HEAD</code> and loose
<code>.git/refs/heads</code> entries to an isolated provenance stage. Git remote
configuration, objects, logs, hooks, and other repository state remain excluded;
this prevents authenticated clone URLs from entering the context or image cache.
The resulting short revision and UTC build time appear in the Console header.

Release automation may also pass an expected revision as
<code>--build-arg VCS_REF=...</code>. When both sources are available, a mismatch
fails the image build. A valid caller revision is used when Git metadata is
unavailable; only when neither source can identify the build does the Console
fall back to the Mix application version.
Builder, runtime, and private-network sidecar images are tag-and-digest pinned;
Dependabot proposes reviewed digest updates instead of allowing mutable tags to
change deployment inputs silently.

The build-tools and runtime stages also apply available Debian updates within
the pinned release, including fixes published after the base image was built.
The builder and isolated replay job inherit the patched build-tools stage.
Dependency maintenance must refresh these package layers when reusing a build
cache; a pinned base alone does not include subsequently published fixes.
The Dockerfile's <code>DEBIAN_PACKAGES_REFRESHED</code> date is that refresh:
both upgrade steps depend on it, so changing it in a reviewed maintenance PR
makes the gated deployment rebuild them even when the base digests are
unchanged. A base-image bump invalidates them on its own.

### Build-tool bootstrap pins

Hex and Rebar are executable build inputs. The Dockerfile therefore installs
exact artifacts from <code>builds.hex.pm</code> with their published SHA-512
checksums instead of running unversioned <code>mix local.hex</code> and
<code>mix local.rebar</code>.

Each pin is a coupled tuple:

- tool version,
- Elixir version used for the published artifact,
- OTP release used for the published artifact,
- SHA-512 checksum.

Dependabot's Docker updater manages image references, but it does not update
these arbitrary artifact ARGs. Review them manually when the builder image
changes and during routine dependency maintenance:

1. Review the official Hex and Rebar release pages.
2. Read the official <code>builds.hex.pm/installs/hex.csv</code> and
   <code>builds.hex.pm/installs/rebar.csv</code> catalogs.
3. Select artifacts compatible with the pinned builder's Elixir and OTP
   versions. A builder bump can require a new build/checksum tuple even when
   the tool version stays unchanged.
4. Update every field in the corresponding Dockerfile tuple atomically.
5. Download the exact artifact URL and independently compare
   <code>shasum -a 512</code> with the catalog before review.
6. Run <code>docker buildx build --check .</code> and
   <code>docker buildx build --target build-tools .</code>, then confirm the
   reported Hex/Rebar versions. A temporary <code>MIX_HOME</code> install is a
   lighter local checksum check when Docker execution is unavailable.

Do not update only the version or only the checksum. A mismatch must fail the
image build.

## Compose topology

The tracked <code>docker-compose.yml</code> is the maintainer's own deployment,
not a turnkey example. Three parts of it are specific to that setup and must be
replaced to run the stack elsewhere:

- The application joins an external network named
  <code>dokploy-network</code>, which the maintainer's deployment platform
  creates. Compose refuses to start when that network does not exist. Use a
  network your reverse proxy shares, or publish the application port.
- The application service publishes no host port. The public route comes from a
  reverse proxy configured in that platform. Any reverse proxy works if it
  terminates TLS for <code>PHX_HOST</code>, forwards to the application port
  (<code>4000</code> in the Compose file), and sends
  <code>X-Forwarded-Proto: https</code>. Production redirects every request it
  does not see as HTTPS and trusts that header to decide, so a proxy that omits
  it causes a redirect loop.
- The Console is published by a Tailscale sidecar that shares the application's
  network namespace. It needs a Tailscale account, the <code>TS_AUTHKEY</code>
  enrollment key, HTTPS certificates enabled for the tailnet, the host's
  <code>/dev/net/tun</code> device, and the <code>NET_ADMIN</code> capability.
  <code>tailscale/serve.json</code> refers to <code>${TS_CERT_DOMAIN}</code>;
  the Compose file does not set it, because the Tailscale container fills it in
  with the node's certificate domain. Any other private route works if it serves
  the loopback Console port (<code>4001</code> in the Compose file) over HTTPS
  at the stable hostname configured as <code>CONSOLE_HOST</code>.

The generic requirements are listed under
[Getting Started](Getting-Started#first-production-boot).

Services:

### Application service

- configured public MCP endpoint,
- separately configured loopback Console endpoint,
- persistent application-data volume,
- dedicated document-originals volume,
- attachment to the deployment platform network,
- restart policy <code>unless-stopped</code>.

### Private-network access layer

- publishes only the loopback Console into the private network,
- persists provider state when stable node identity is required.

The reverse proxy routes the public service. The Console must not receive a public route.

### Isolated Health replay job

The `health-replay` Compose profile is a default-inactive, manual pre-deploy
migration gate. It is not part of normal startup and has no dependency on the
application or private-network sidecar. The dedicated image keeps Mix and the
compiled candidate code available without starting the release.

Its only production-data mount is the existing application volume at
<code>/source</code> in read-only mode. The job has no external network, service
credentials, ports, or persistent writable filesystem. It runs non-root with a
read-only root filesystem, no Linux capabilities, no-new-privileges, bounded
CPU, memory and PIDs, and a private size-bounded <code>/work</code> tmpfs. Runtime
guards verify the exact mount flags and capacity, loopback-only interfaces,
empty swap table, and expected candidate revision before snapshotting. Baseline
and candidate working copies are created and removed sequentially so they never
coexist; the one-shot container is also the preferred OOM victim under unexpected
host-wide memory pressure. A fixed two-hour wall-clock
limit terminates a stuck snapshot rather than pinning live WAL growth without a
bound.

Build and run the job only from an exact clean, reviewed candidate revision and
inside the existing Compose project context; otherwise the named volume may
resolve to a new empty volume rather than production data. The wrapper rejects
dirty or changing worktrees, builds a revision-tagged image, verifies its image
label, and binds the same expected revision inside the job:

~~~bash
scripts/run-health-replay \
  --project-name <compose-project> \
  --as-of 2026-08-01T12:00:00Z \
  --timezone Etc/UTC
~~~

The <code>--as-of</code> instant and the IANA timezone shown are examples.

The project name is mandatory and must exactly match the existing deployment
platform Compose project. The wrapper supplies it to every Compose command so
the source volume cannot resolve from a checkout-directory default.

The candidate revision is validated by the image provenance stage. Never push
to <code>main</code> merely to make this pre-deploy runner available: that path
may already trigger the ordinary gated deployment and its migrations. If the
deployment platform lacks one-shot Compose execution, use a separately
authorized operator terminal in the existing project context or an isolated
temporary job that mounts the same volume read-only.

This is currently a manual gate, not a prerequisite enforced by the CI deploy
job. Do not begin rollout until the wrapper has returned a passing aggregate
report for the exact candidate image.

That report attests exactly one Git revision. Fast-forward an unchanged
<code>main</code> to that same commit with a lease. Squashing, rebasing, amending,
merging another commit, or any concurrent change invalidates the evidence and
requires another replay before deployment.

The job reports only aggregate compatibility, integrity, semantics, event and
backfill outcomes. It leaves no snapshot outside container-private tmpfs. Its
3-GiB snapshot cap reserves 2 GiB of the verified 8-GiB tmpfs beyond the
snapshot and one sequential working copy. A
failure for swap, capacity, mount proof, credential scrubbing, SQLite integrity,
or replay parity blocks rollout. See [Health Ingestion Architecture](Health-Ingestion-Architecture)
for the evidence boundary.

## CI gate

GitHub Actions runs on every pull request and push to <code>main</code>:

1. Install dependencies.
2. Audit Hex dependencies.
3. Compile with warnings as errors.
4. Build and digest production assets.
5. Check formatting.
6. Reject unused locked dependencies.
7. Run Sobelow against the web app with the reviewed baseline.
8. Run the test suite with coverage.
9. Enforce the configured domain coverage floor.
10. Validate the Tailscale lifecycle, Compose contract, immutable container image,
    binary version, and isolated unauthenticated daemon startup.
11. Build the release image on amd64 and arm64, boot it with placeholder values,
    and probe its public health and Console liveness paths.

The deployment job waits for all of these, so an image that does not build or
start never reaches the host.

The independent <strong>Beeper Bridge CI</strong> workflow uses a cheap Ubuntu
change detector and allocates the macOS 15 Beeper job only for the
bridge package manifest, app host, implementation sources, tests, Xcode
project, or native workflow. Bridge documentation, server, and iOS-only changes skip it. When
selected, the job builds and tests the Swift package with warnings as errors,
builds the Xcode Release <code>.app</code> with signing disabled, and inspects its
exact file set, linker-only ad-hoc signature, absence of effective entitlements,
property list, bundled Finder icon and privacy manifest, declared entitlements,
and Release settings. Web/MCP validation, Wiki publication, and deployment remain in their
own workflow and do not allocate a macOS runner for unrelated changes. Main
bridge pushes cannot cancel one another; PR updates may cancel only their own
superseded native run. This bundle gate does not apply a
Developer ID signature, notarize, distribute, or canary a production macOS app.

The unsigned gate checks the literal single Keychain access-group declaration
<code>$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)</code>; it cannot prove
build-setting expansion or provisioning-profile authorization. Before release,
inspect the exact signed app for exactly one expanded default group and run a
synthetic data-protection Keychain add/read/update/delete canary. Any
<code>errSecMissingEntitlement</code> (<code>-34018</code>) blocks release. The
canary must delete its item and must never use or print either bridge bearer.

A push schedules this workflow. It is not, by itself, evidence that a production
deployment started or completed.

## Beeper bridge draft release

The bridge release is a separate, manual workflow implemented with native Apple
and GitHub tools; it does not add Fastlane or another Ruby release dependency.
Create a reviewed <code>beeper-bridge-vX.Y.Z</code> tag contained in
<code>main</code>; the repository owner then dispatches the workflow from
<code>main</code> with the matching numeric version.
The entry job fails closed unless the dispatch ref is <code>main</code> and both
the original run actor (<code>github.actor</code>) and current triggering actor
(<code>github.triggering_actor</code>) are the repository owner. A non-owner can
therefore neither start nor rerun a release. The workflow requires successful
main Beeper Bridge CI for that exact commit, refuses a non-increasing or existing
release and, after the first valid bridge tag, refuses another release unless
the app host, package or dependency lock, implementation sources, or Xcode
project changed. Tests and documentation alone are not release-worthy
application changes.

Configure a protected <code>beeper-bridge-release</code> GitHub environment with
the Developer ID Application credential, its Developer ID distribution
provisioning profile for the bundle ID and Keychain group, the Apple team
identifier, and the signing team's Apple ID plus an app-specific password for
notarization. The environment secret names are
<code>APPLE_CERTIFICATE</code>,
<code>APPLE_CERTIFICATE_PASSWORD</code>,
<code>APPLE_PROVISIONING_PROFILE</code>, <code>APPLE_TEAM_ID</code>,
<code>APPLE_ID</code>, and <code>APPLE_PASSWORD</code>. Store the P12
certificate and provisioning profile as single-line base64; store the
certificate password, Apple ID, Apple app-specific password, and team ID as raw
values. <code>APPLE_PASSWORD</code> must never contain the Apple Account
password. Before adding secrets, protect <code>main</code> with a core ruleset
that has no bypass and always requires a pull request, resolved review threads,
and the existing strict CI status gate. Its required-approval count is zero so
the sole maintainer can merge an owner-authored green pull request. A separate
protected-path ruleset requires the owner's Code Owner approval for
<code>CODEOWNERS</code>, the entire
<code>.github/workflows/</code> directory, and
<code>clients/beeper_bridge/scripts/validate-release-version.sh</code>. Any
workflow can reference the release environment, and the release workflow
executes that validator before resolving the reviewed tag. The owner has a
pull-request-only bypass for that second
rule solely to avoid self-review deadlock; it does not bypass the core rule, so an
owner-authored change still requires a pull request, resolved threads, and CI. Make
<code>refs/tags/beeper-bridge-v*</code> immutable after creation by blocking
update and deletion, enable repository release immutability before publication,
and restrict the environment's deployment branches to <code>main</code>. Also
add a required reviewer to that environment. The workflow does not check for
that rule, so it is a gate the operator configures on top of the workflow's own
checks; with one maintainer it is a second deliberate confirmation by the same
person, not an independent approval. The owner-only
<code>workflow_dispatch</code> check, main-only environment, Code Owner boundary,
core PR/status and resolved-thread gates, and immutable tag together form the
authority boundary.
If any of those available controls cannot be enforced, do not store long-lived
Apple release credentials in GitHub. The workflow checks the tag again around
draft creation, but repository protections remain mandatory. Provisioning these
controls and secrets does not authorize tag creation, a workflow run, a draft,
publication, or production activation.

None of these rulesets, the environment, or its secrets is a tracked file. A
newly created repository or a fork has none of them until an operator provisions
them, and the workflow cannot verify that they exist.

The repository is public, so pull requests can come from forks. The release
workflow has no pull-request trigger, and every job in it requires the
<code>main</code> ref and the repository owner as actor. GitHub runs a fork's
<code>pull_request</code> workflows with a read-only token and without
repository or environment secrets, and a pull-request ref is not
<code>main</code>, so the main-only environment rule refuses a job that names
the environment. A changed workflow gains release authority only after it is
merged, which the protected-path ruleset places behind Code Owner approval.
Require approval before workflows from outside contributors run, so that fork
code does not execute on a runner unreviewed.

The secretless job tests the immutable tag and creates a checksummed universal
unsigned archive first. Only then may the protected signing job download that
archive; it does not check out or execute application source, but it executes
the reviewed inline commands in the protected workflow file. It verifies the
certificate/profile relationship, exact effective entitlements, hardened
runtime, secure timestamp, both architectures, and accepted notarization,
staples and assesses the app and DMG, and produces a SHA-256 checksum. A
separate workflow artifact retains the accepted notarization logs and Xcode
version as release evidence for 30 days.

A separate job has <code>contents: write</code>; its checked-in command creates a
draft GitHub Release containing the universal macOS 14+ DMG and checksum.
Repository and workflow protection, rather than the token scope alone, constrain
that authority. A draft release is visible only to accounts with write access;
a published release is downloadable by anyone.

Workflow artifacts are a separate channel, and the draft does not keep the
signed build confidential. The run stores the unsigned archive and the
notarization evidence as artifacts for 30 days and the signed DMG with its
checksum for 7 days. In a public repository any signed-in GitHub user can
download them, and read the run logs, until they expire or are deleted. After
the draft exists and the DMG and digest are retained, delete the run's
artifacts if the unreviewed signed build must not remain obtainable. In every
case, treat only a published release whose digest equals the retained canaried
digest as authorized.

Keep a release as a draft until the privacy-manifest determination and every
documented Keychain and metadata-only canary pass against that exact unchanged
artifact. Publishing the draft does not configure or enable
<code>BEEPER_INGEST_TOKEN</code>; production intake remains a later, independent,
explicitly reviewed operation.

Retain the exact canaried DMG and SHA-256 outside the mutable draft. Immediately
before publication, re-resolve the tag commit, download the draft asset into an
empty directory, and require its digest to equal the retained digest. Publish
only that draft, then run <code>gh release verify TAG</code> and
<code>gh release verify-asset TAG PATH_TO_CANARIED_DMG</code> and repeat the
signature, notarization, and Gatekeeper checks. Immutable Releases turn any
later correction into a new, higher version: never move or reuse a tag, replace
a published asset, or publish an older binary. Verify encrypted-state
compatibility before a forward-fix rollback release.

The workflow intentionally refuses any existing draft. If a run failed before
draft creation, rerun the same immutable tag. If an incomplete draft exists,
inspect and record it; an authorized operator may delete that unpublished draft
and rerun only after discarding all prior canary evidence. Never delete or
rewrite a published release.

## Gated deployment-platform deployment

On a green push or exact-revision workflow dispatch to <code>main</code>, the
deploy job calls the configured deployment platform after both the umbrella and
Tailscale validation jobs complete. Main runs are serialized and cannot cancel
an active deployment. A run whose revision is no longer the head of
<code>main</code> before any production change ends with a skipped-deployment
notice and a successful status; the newer run deploys the cumulative tree. A
check that fails after a production change still fails the run. The daily audit
uses its own workflow concurrency group and its own maintenance job, so it cannot
cancel a pending deployment run or overwrite a deployment request. The independent
Beeper bridge workflow does not gate a web/MCP deployment. The deploy job
requires the platform API credential, platform URL, and target
deployment identifier to be available to CI.

Missing configuration fails the deployment visibly. Keep independent
auto-deploy disabled and the normal Compose command unchanged. API acceptance
alone is insufficient: CI waits for terminal completion and verifies the
private endpoint before recording a successful rollout.

An operator-triggered deployment is a fallback, not a substitute for the gate.
Use it only after equivalent validation has passed, and always complete the
post-deploy verification below. Do not enable a direct push/webhook deployment
path merely to compensate for missing CI configuration, because that would
remove the validation boundary.

### Automatic Tailscale maintenance

The separate Dependabot <code>docker-compose</code> entry checks the Tailscale
image every day, including weekends. Its cron schedule also allows Dependabot's
default automatic rebasing to refresh an open PR after main advances and trigger
fresh validation. Version and digest remain pinned together. A trusted
<code>workflow_run</code> job accepts only a same-repository Dependabot PR whose
only change is that image reference, whose validation jobs succeeded, and whose
head and base remain current. The candidate must match the published stable
registry image and support both Linux architectures used by validation and
production. Development releases and changes to other dependencies remain outside
automatic adoption.

After merging that exact head, the job explicitly dispatches fresh main CI with
the returned merge revision. This is necessary because merges made with
<code>GITHUB_TOKEN</code> do not trigger the usual push workflow. The privileged
adoption job never executes PR code or downloads its artifacts. Adoption runs
are grouped by triggering event, actor, head repository, and branch, so unrelated
CI completions cannot cancel a pending Tailscale adoption. The job finds the PR
through its immutable commit association, including merged PRs. A rerun therefore
recovers an automation-owned squash merge if dispatch failed; a newer main
revision must pass its own validation. No additional owner token is required.

The deployment driver compares the complete source tree, with only the Tailscale
image normalized, against the last verified runtime journal. This accounts for
cumulative application changes across skipped or failed runs. Application changes
use the ordinary platform build. Dokploy tracks a dedicated
<code>dokploy-validated</code> branch, configured as <code>deploymentBranch</code>
in <code>scripts/tailscale/config.json</code>. Create this branch once at the
already deployed source revision and select it as the Compose source branch.
Keep the repository, source integration, enabled patches, command and deployment
history unchanged, and independent auto-deploy disabled. Main remains the branch
for development and Dependabot PRs.

After successful main validation, the deployment job holds the host lease,
confirms no unresolved platform deployment and that its revision is still current,
then advances <code>dokploy-validated</code> to that exact SHA without force. Only
the deployment job gains repository write permission for this promotion. The
driver confirms the promoted SHA before either deployment route. An unexpected
divergence or refused promotion fails before deployment. The promoted branch
records CI approval; the host journal separately records verified production.
Main deployment runs remain serialized through terminal completion and the
private canary, so a newer main commit cannot move the promoted branch during a
managed deployment. The full route calls normal <code>compose.deploy</code>,
which clones the approved branch and applies the existing platform patches.
An unconfirmed request is reconciled to one matching deployment receipt and is
never repeated. Independent manual ref changes, source refreshes or platform
deployments do not participate in this serialization. Source and application
conflict checks detect them where possible; CI cannot prevent operator actions.
An eligible image-only change uses the
dedicated maintenance job and existing generated Compose file plus a temporary
image override. It recreates only Tailscale with dependencies and builds disabled.
The application owns the shared network namespace, so it remains running during
this operation. Full application replacement still coordinates the sidecar.
After the platform reports a full deployment done, recording waits a bounded
time for both containers and an authenticated Tailscale node before it runs the
complete verification. The journal is written only after every check passes.

If the sidecar or application is stopped or unready while a verified journal
exists, planning selects only the full deployment route. That recovery must
reproduce the journaled node identity, addresses, and state volume. Source or
checkout errors still fail planning. Without a verified journal, an unavailable
runtime fails planning with a manual-recovery diagnostic.

Deployment is opt-in per repository. The deployment job, the daily audit, and
the automatic adoption of a validated Tailscale image run only where the
repository variable <code>DEPLOY_ENABLED</code> is <code>true</code>. A
configured <code>DOKPLOY_COMPOSE_ID</code> variable also enables them, so a
setup that predates the switch keeps deploying. A fork or a copy without this
configuration skips all three and stays green; Dependabot's Tailscale image
pull requests then wait for a person to review and merge them.

Provision these repository settings:

| Setting | Kind | Purpose |
| --- | --- | --- |
| <code>DEPLOY_ENABLED</code> | Variable | <code>true</code> enables the deployment job, the daily audit, and automatic Tailscale image adoption |
| <code>DOKPLOY_API_KEY</code> | Secret | Existing deployment API credential |
| <code>DOKPLOY_URL</code> | Secret, or variable | Deployment platform origin |
| <code>DOKPLOY_COMPOSE_ID</code> | Secret, or variable | Existing Compose service |
| <code>DOKPLOY_TAILSCALE_SCHEDULE_ID</code> | Secret, or variable | Dedicated deployment maintenance job |
| <code>DOKPLOY_TAILSCALE_AUDIT_SCHEDULE_ID</code> | Secret, or variable | Separate dedicated audit maintenance job |
| <code>TAILSCALE_PEER_PROJECT</code> | Secret, or variable | Existing peer Compose project for HTTPS verification |

Each target is read from a secret of that name first and from a variable second.
GitHub masks secrets in run logs but prints variables in the environment of
every step, and anyone can read the run logs of a public repository. In a public
repository store every target as a secret, so the control-plane origin and the
target identifiers stay out of the logs. Variables are acceptable only where
the run logs are private.

Each dedicated job must be a disabled <code>dokploy-server</code> schedule. The
deployment description is <code>tailscale-lifecycle-v1</code>; the audit description
is <code>tailscale-audit-v1</code>. The audit and deployment jobs
must be different schedules, and neither may be a shared operator schedule.
The audit uses only its own job, including for lease release. CI uploads the validated runtime script for each request, executes it
once, and reconciles its deployment receipt after a timeout instead of replaying
an uncertain operation. The Dokploy container needs Node 24, Docker Compose, Git,
and <code>flock</code>. The runtime journal and cross-project deployment lease
live under the persistent <code>/etc/dokploy/tailscale-maintenance</code> directory.
Private configuration and node-state contents never enter repository artifacts.

Verification checks the running architecture-specific image, persistent state
mount, stable node identity and addresses, healthcheck, Serve target, and HTTPS
health response through another existing tailnet node. The HTTPS probe uses the
tailnet TCP transport while retaining certificate and hostname verification; it
does not depend on container DNS or a new authentication key. On failure, the
updater restores and verifies only the previous sidecar image when it still owns
the application/source baseline. It does not roll back application data.

The global lock and lease give both projects' maintenance operations mutual
exclusion. When either is held by another operation, the job exits successfully
with a busy receipt bound to its request and makes no change. CI then repeats
that same request once a minute for up to forty attempts. A failed operation,
an unknown outcome, or a receipt for
another request is never repeated. Manual platform deployments do not take that
lock: changed source or application identity makes maintenance fail rather than
overwrite another deployment. A lost CI process can leave a lease for up to forty
minutes; inspect the existing operation before clearing it. Retain the previous
image until verification completes.

Daily CI checks both runtime drift and private service health. A newer published
stable image that has not been adopted within forty-eight hours fails the audit.
An audit whose revision is no longer the head of <code>main</code> is skipped
with a notice; the next audit covers it. When the audited <code>main</code>
revision has its own push or exact-revision dispatch CI run still queued or in
progress, and that run started (or was queued) less than an hour ago, the audit is
deferred with an explicit receipt. A completed run, including a failed one, or a
run older than an hour does not defer the audit, so an undeployed revision then
fails it. Freshness is rechecked around queued attempts; a superseded read-only
audit returns a skipped result. Deployment failures after mutation still fail.
The audit job needs read access
to Actions for this check.
Workflow and platform failure notifications remain the alert channels. A failed
audit is not permission to overwrite application state or widen private routing.

## Pre-deploy checklist

- <code>mix precommit</code> passes.
- A Health-schema or provider-normalization change passes the isolated
  full-history replay against the intended production volume and exact candidate
  image; archive only the aggregate report, never a snapshot.
- Coverage remains at or above the floor.
- Migrations are additive and reviewed for live adopted stores.
- New environment variables are forwarded through Compose.
- Existing deployment-platform environment is read-merged rather than replaced.
- Required secrets and encryption keys exist.
- Apple Health companion intake remains intentionally disabled when
  <code>APPLE_HEALTH_INGEST_TOKEN</code> is absent. If it is enabled, use an
  independent high-entropy bearer, require evidence from the signed exact-build
  real-device fixture and controlled non-production companion canary, and
  preserve the complete existing deployment environment while adding it. The
  first nil-anchor run after explicit activation can export the complete
  accessible history. The current
  shared bearer has no pairing or per-installation revocation, and the client
  does not poll projection receipts; treat activation as a manual canary, not a
  general rollout. Credential storage must leave transfer inactive. Verify the
  credential-free local authorization check creates no capture/upload, and that
  only the explicitly reviewed activation action begins the nil-anchor import.
  Verify pause retains anchors and pending work while suppressing observer and
  foreground attempts, then resumes only through explicit activation. Verify a
  successful observer callback durably drains every currently available page
  before completion. Exercise same-endpoint token rotation, fail-closed
  destination mismatch, reset refusal with a nonempty outbox, and unchanged FIFO
  requeue of a corrected technically permanent batch. Separately prove that
  generic requeue cannot clear a composite conflict, the user-confirmed successor
  action rereads unchanged HealthKit content with the expected base, and another
  409 requires another confirmation. Verify versions 2 and 3 preserve an unknown
  bounded timezone as <code>raw_time_zone</code> evidence while only canonical
  <code>time_zone</code> controls projection. The current canary must not request
  Active Energy or Distance read permission or emit those optional workout
  totals; its workout provenance must be
  <code>statistics_source=not_collected</code> until separate anchored quantity
  reconciliation exists.
  For version 3, verify multi-chunk series use the static
  <code>PUT /health/apple/series/chunks</code> path before the parent POST, resume
  at the durable first-unacknowledged cursor, and replay from zero after the
  controlled 409 prefix/incomplete signals. Verify 413 quarantines without
  truncation and 429 honors <code>Retry-After</code>. Exercise the 240 MB/19,000
  chunks-per-series, 480 MB-total, and 100-series local capacity seam with
  synthetic unit fixtures only; prove it advances neither anchor nor outbox.
  An accepted/tombstoned series must retain its cleanup intent until local spool
  removal succeeds, and destination reset must refuse pending cleanup before
  removing any orphaned spool evidence.
- Beeper chat intake remains intentionally disabled while
  <code>BEEPER_INGEST_TOKEN</code> is absent. The repository includes a
  fixture-capable core and functional native menu-bar app with write-only
  credential/configuration controls, explicit activation, serialized runtime
  scheduling, reset/status handling, launch-at-login reconciliation, and
  encrypted state. Do not treat a passing package or unsigned bundle test as
  authority to activate production. Run the warnings-as-errors Swift build,
  full test, and Xcode bundle commands in
  [Testing and Contributing](Testing-and-Contributing) locally; the independent,
  path-scoped macOS 15 <code>beeper_bridge</code> CI job repeats them for bridge
  application and test changes without coupling native validation to Wiki
  publication or web/MCP deployment.
  Before configuring the token, require the exact build to be
  Developer-ID-signed, notarized, and hardened with
  reviewed effective sandbox, Keychain, network, launch-at-login, and
  encrypted-state behavior. Archive its Xcode privacy report and obtain an
  explicit privacy-manifest policy determination. The current empty
  collected-data declaration is only an inference for a wholly user-controlled
  self-hosted CRM with no developer/partner access, telemetry, message logs,
  backups, or support-export path; it is not an Apple ruling. If uncertainty
  remains, declare conservative contact, user-id, and communications metadata
  categories. Run that artifact against a controlled non-production destination
  with content canaries and prove no message content reaches logs, durable state,
  outbox, UI, or CRM payload. Exercise exact-byte retry, 409 recovery without
  renumbering a durable outbox, destination binding, token rotation, response
  caps, redirects, supported direct-chat filtering, re-observed deletion
  correction, and both daylight-saving transitions. Keep production disabled
  until the owner explicitly accepts that Beeper's plain-HTTP loopback listener
  is not cryptographically authenticated, or Beeper supplies authenticated local
  transport; routing, signature, and port-owner checks do not eliminate the
  same-user bind/swap race. Activation in the app records this acknowledgement;
  that acknowledgement does not remove the threat. Exercise two updated
  Companion installations against the controlled destination: exactly one must
  hold the lease while the other reports Standby and performs no Beeper reads or
  batch uploads. After natural expiry or revision-bound Console release, the
  standby must acquire a higher epoch automatically; the stale writer must be
  inert, while an exact retained prior/legacy duplicate can still receive its
  original acknowledgment. After the first acquire, also prove an old non-lease
  client cannot make a new write. This is shared-bearer fencing, not per-device
  credential pairing. Each Mac still has one local engine lifecycle; verify the
  app acquires its canonical nonblocking Application Support lease before
  configuration and refuses a second process. Only after every gate passes,
  read-merge an independent random bearer into production and run a deliberately
  bounded signed-client canary.
- Console hostname has not changed unexpectedly.
- New provider callbacks match <code>PUBLIC_URL</code>.
- Any live brokerage-mode change is intentional.
- The intended effective Environment state is recorded for comparison after
  deployment: <code>LOCAL_TZ</code>, synchronization enabled/disabled, selected
  travel calendars, and the canonical home place. Account for stored Settings
  overrides taking precedence over deployment environment values; on a fresh
  installation the privacy-preserving fallbacks are <code>Etc/UTC</code>,
  synchronization disabled, no travel calendars, and no home.
- Before the action-binding migration, inventory the Cron schedules and Trigger
  rules that should resume. The migration intentionally disables every existing
  definition and clears Cron next-run timestamps, so each retained automation
  will need one reviewed update and fresh passkey approval after deployment.

## Environment update safety

Some deployment-platform environment saves replace the whole environment. Before adding a
variable:

1. Read the current environment.
2. Merge the new key.
3. Preserve every existing variable.
4. Add a matching <code>${VAR:-}</code> forwarding entry in Compose when the
   container needs it.

A value present only in deployment-platform substitution state does not reach
the container unless Compose forwards it.

Runtime configuration can expose more settings than a particular Compose
manifest forwards. Audit the manifest and explicitly forward every value the
container must receive before relying on deployment-platform configuration.

Never print secret values in logs or documentation.

### Console-managed runtime settings

Do not recreate the container merely to change a cataloged Console setting.
Saving an override encrypts it in <code>secrets.db</code> and updates the running
application immediately. The effective precedence is stored override, validated
deployment environment, then catalog default. Clearing an override restores the
fallback live.

<code>LOCAL_TZ</code>, <code>ENVIRONMENT_SYNC_ENABLED</code>, and
<code>ENVIRONMENT_TRAVEL_CALENDARS</code> can therefore be operated from the
private Console without editing deployment-platform environment state. Preserve
their environment variables only when they are useful as bootstrap or headless
fallbacks. A stored timezone change still requires a fresh passkey after
enrollment; clearing or importing that step-up value is gated as well. The
approved action binds the reviewed setting revision and, for a clear, the exact
fallback. Environment or stored-state drift requires a fresh review. Approval
daily caps remain on UTC and do not move with <code>LOCAL_TZ</code>.

Home is different: the Console preview flow persists a canonical place in
<code>environment.db</code>. <code>ENVIRONMENT_HOME_LOCATION</code> is only an
optional bootstrap query used when that database has no home row. Do not expect
editing the variable to replace an existing home.

Back up <code>secrets.db</code> and <code>environment.db</code> with the rest of
the application data, and preserve the key required to decrypt
<code>secrets.db</code> separately. Losing the encrypted override store or its
key is not equivalent to clearing a setting cleanly.

## Post-deploy verification

1. Confirm the deployment reached its terminal successful state.
2. <code>GET /health</code> returns 200.
3. <code>GET /ready</code> returns 200.
4. Protected-resource metadata advertises the expected scopes and resource URL.
5. Authorization-server metadata uses the exact public issuer.
6. Public <code>/mcp</code> rejects a missing bearer.
7. Verify the optional Apple Health routes only through their negative boundary:
   when intentionally disabled, <code>POST /health/apple/batches</code>,
   <code>PUT /health/apple/series/chunks</code>, and
   <code>POST /health/apple/scan-status</code> return 503; when configured, a
   missing or invalid bearer returns 401. Do not submit synthetic Health values
   or a synthetic scan report as a production smoke test because both accepted
   evidence and the explicitly unverified scan claim are durable. A positive
   canary uses the signed companion only after its full-history scope and
   destination have been explicitly reviewed.
8. Verify the optional Beeper routes through their negative boundary: when
   intentionally disabled, <code>POST /crm/chat-activity/preflight</code>,
   <code>POST /crm/chat-activity/batches</code>, and
   <code>POST /crm/chat-activity/writer-lease</code> return 503; when configured,
   a missing or invalid bearer returns 401. Do not submit a synthetic batch as a
   smoke test because accepted rows are durable CRM metadata. Do not positively
   acquire a writer lease as a generic smoke request either: the first acquire
   creates durable coordination state and permanently activates fenced protocol
   mode for new batches. Valid preflight, first acquire, and first positive batch
   belong to the signed, canary-proven bridge flow.
9. Console is reachable through the private network and not through the public host.
10. Unauthenticated Console navigation reaches login.
11. The Console header shows the deployed short source revision and UTC build time;
   compare the revision with the intended deployment commit.
12. In Console → Settings, compare the effective Environment values with the
   pre-deploy intent: local timezone, synchronization enabled/disabled, selected
   travel calendars, and canonical home. Check the displayed
   <code>store</code>/<code>env</code>/<code>default</code> source rather than
   assuming deployment-platform values won precedence.
13. Data Sources shows expected provider state.
14. On the first deployment containing the action-binding migration, confirm
    legacy Cron schedules and Trigger rules are disabled. For every definition
    that should resume, review its identity and bound action, submit an update,
    complete the fresh passkey ceremony, and then confirm the intended enabled
    state. An enabled Cron schedule should also regain a next-run timestamp.
    Leave unwanted definitions disabled or remove them through the same gated
    controls; do not re-enable rows directly in SQLite.
15. Review logs for migration, key, repository, Oban, or provider startup errors.

## Rollback posture

Database migrations are forward-only. Prefer:

- fix-forward application deploys,
- restoring a complete backup set when data recovery is required,
- running current additive migrations after restore.

Do not assume an old image can safely run against a schema containing newer
feature-era columns/records.

## Restart safety

Use a compose-level restart.

Restart the application and its private-network access layer as one deployment
unit. If private Console access disappears after a partial restart, restart the
complete stack and verify the configured private origin.

The private-network sidecar also has an in-container watchdog. It checks the
provider health endpoint, the declarative Serve mapping, and the loopback Console
listener. It additionally correlates repeated missing-peer relay errors with
Console endpoint timeouts. Sustained failure terminates the provider wrapper;
<code>restart: unless-stopped</code> then starts it again with the same persistent
node state. Authentication-once mode prevents recovery from depending on reusing
an expired or single-use deployment key while the persisted login is valid. A
Docker healthcheck exposes the same basic signals for operators but does not
perform the restart by itself.

Disable key expiry for the sidecar's machine in the Tailscale admin console. An
expired node key logs the sidecar out, and restarts cannot repair that; see
[Tailscale sidecar is logged out and keeps restarting](Troubleshooting-and-Recovery#tailscale-sidecar-is-logged-out-and-keeps-restarting).

Both probes hit the Console's dedicated liveness path, which is answered ahead of
the request logger and allocates no session. They previously probed the login
page: at two probes every thirty seconds that traffic accounted for the large
majority of the container's log output, and because the container log is bounded
by a line count rather than a time range, it evicted the history an operator
needs while diagnosing an incident. Keep operational polling on paths that are
not logged.

Normal offline-peer noise does not trigger recovery unless it coincides with a
Console endpoint timeout. Thresholds are documented in Configuration and should
remain high enough to avoid cycling on a device that is intentionally offline.
