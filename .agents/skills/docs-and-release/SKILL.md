---
name: docs-and-release
description: Update or review repository documentation ownership, docs/wiki publication, README, DESIGN.md, TESTING.md, app READMEs, CI-gated deployment behavior, Docker or Tailscale operations, and release validation. Use for documentation drift, public docs, Wiki checks or publication, deployment changes, production operations, or release handoffs.
---

# Docs and Release

Keep version-controlled sources authoritative and production changes explicitly gated.

## Workflow

1. Read [references/ownership-and-release.md](references/ownership-and-release.md) completely.
2. Determine the authoritative destination before editing; do not duplicate catalogs or runbooks across files.
3. Update documentation in the same change when authoritative code, configuration, migrations, routes, schedules, scopes, settings, or UI behavior changes.
4. Use reserved examples and placeholders. Do not publish PII, credentials, private infrastructure, exact locations, production payloads, or absolute local paths.
5. While editing Wiki content, run `mix test test/mcp/docs_wiki_test.exs` from `apps/mcp`.
6. Run `mix precommit` from the umbrella root.
7. After the repository commit is final, use `scripts/publish-wiki --check`.
8. Run Wiki publication, deployment, push, or webhook actions only when explicitly requested.
9. After any deployment, follow the canonical post-deploy checklist rather than treating a push or successful build as proof of production state.
