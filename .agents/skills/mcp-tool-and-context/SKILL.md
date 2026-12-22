---
name: mcp-tool-and-context
description: Implement or review Elixir changes in apps/mcp, especially MCP tools, bounded contexts, Ecto repositories and migrations, Registry and scope wiring, outbound HTTP integrations, transport behavior, email, persisted data adoption, and core tests. Use for new or changed tools and contexts, provider clients, schemas, jobs, and other domain-layer work.
---

# MCP Tool and Context

Follow the repository-wide invariants in `AGENTS.md` first.

## Workflow

1. Read `README.md`, `apps/mcp/README.md`, and the relevant existing context, tool, migration, and tests before designing the change.
2. For a new or changed tool, context, repository, integration, or adopted store, read [references/context-recipe.md](references/context-recipe.md).
3. Read only the relevant parts of [references/core-gotchas.md](references/core-gotchas.md) for transport deadlines, persistence, jobs, mail, dates, shell processes, or dependency upgrades.
4. Keep outbound HTTP injectable through app environment and use `Mcp.Finch`.
5. Add focused tests in `apps/mcp`; run the narrowest useful test first.
6. Use `$approval-surface` for any sensitive effect, delegated authority, passkey flow, or high-impact setting.
7. Use `$provider-sync-diagnostics` for synchronization, reconciliation, normalization, or provider-failure work.
8. Use `$docs-and-release` when behavior, scopes, persistence, configuration, or operations documentation changes.
9. Finish with `mix precommit` from the umbrella root.

Do not deploy, push, publish, or open a pull request unless explicitly requested.
