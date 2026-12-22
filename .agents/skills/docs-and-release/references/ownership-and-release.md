# Documentation and release ownership

## Authoritative documentation

- Application code, configuration, migrations, and tests are authoritative for
  behavior. Correct documentation drift in the same change.
- Keep `README.md` as the concise repository entry point: purpose, status and
  scope, system shape, design invariants, local commands, license, and links.
- `docs/wiki/` is the canonical version-controlled source for the published
  GitHub Wiki. The remote Wiki is a derived mirror and must not be edited
  independently.
- `docs/wiki/README.md` is maintainer-only and is never published.
- `DESIGN.md` owns Console product and UI decisions.
- `TESTING.md` owns test and CI implementation.
- Each app README owns its local boundaries and commands.
- Keep `CLAUDE.md` as a routing summary, not a second documentation catalog.

## Change routing

- Tool or scope changes update Scope Reference and Tool Naming and Discovery.
- Domain behavior, persistence, disclosure, or cross-domain changes update the
  relevant domain, persistence, cross-domain, and security pages.
- Runtime settings, routes, schedules, Console navigation, approvals, delegation,
  authentication, or recovery changes update their operator pages.

## Validation and publication

1. From `apps/mcp`, run `mix test test/mcp/docs_wiki_test.exs` while editing Wiki
   content.
2. Run `mix precommit` from the umbrella root.
3. After the repository commit is final, run `scripts/publish-wiki --check`.
4. Run `scripts/publish-wiki --publish` only when publication was explicitly
   requested.

## Publication privacy

Public documentation must not contain PII, credentials, private infrastructure
identifiers, personal accounts, exact locations, production payloads, private
domains, hosts or IPs, or absolute local paths. Use reserved examples and
placeholders. Intrinsic API, scope, tool, configuration, and technology names may
remain when required to explain behavior.

Never echo live environment values, credentials, keys, hostnames, or resource
identifiers in prose, commits, pull requests, or public documentation.

## Deployment

- Production deployment is CI-gated. A push to `main` starts validation; it is
  not evidence that production changed.
- The downstream deploy job may call the deployment platform only after required
  checks pass.
- Keep independent push or webhook auto-deploy disabled so it cannot race the CI
  gate.
- Use a manual deployment only as an explicitly requested fallback after
  equivalent validation.
- After deployment, complete the canonical checklist in
  `docs/wiki/Deployment.md`.

## Container operations

Never stop or start the umbrella container directly. The private-network sidecar
shares the umbrella network namespace; tearing it down can remove private Console
access while the public MCP endpoint remains reachable and masks the failure.

Use a Compose-level restart. If a direct stop or start already happened, restart
the sidecar as well so it reattaches and re-serves.

For watchdog shell changes, install a TERM trap before forking an interruptible
sleep and detach the sleep's file descriptors. An orphaned sleep that retains
stdout can keep a pipe open and block readers until the full wait expires.
