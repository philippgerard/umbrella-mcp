# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

An **Elixir/Phoenix umbrella** (`apps/mcp` + `apps/mcp_web`) that consolidates what were
separate MCP servers, plus newer local domains, behind **one** OAuth-gated Model Context
Protocol endpoint and a private-network operations Console. Each domain/integration is
an in-process **bounded context**; stateful contexts own a SQLite DB via Ecto in a single BEAM
node, so they share one auth layer, approval gate, secrets store, LLM gateway, and request log.

## Read these first

The deep guidance already lives in dedicated docs — read the relevant one before editing,
don't re-derive it:

- **`AGENTS.md`** — the working guide for coding agents and maintainers: ground rules,
  documentation ownership and Wiki-sync rules, architecture invariants, approval and
  authority invariants, secrets and Settings rules, data and terminology rules, owner design
  constraints, the always-on gotchas, and an Elixir/Phoenix/Ecto baseline. Follow it.
- **`.agents/skills/*/SKILL.md`** — the detailed task recipes and failure modes that
  `AGENTS.md` routes to: adding a tool or context, the approval surface, Console LiveView
  work, documentation and release, and provider sync diagnostics. Read the one that
  matches the task, with its `references/` files.
- **`README.md`** — the concise repository entrypoint and documentation map.
- **`docs/wiki/`** — the canonical source for detailed domain, scope, cross-domain,
  setup, configuration, persistence, security, and operator documentation. The remote
  GitHub Wiki is a derived mirror.
- **`TESTING.md`** — how the suite is structured (SQL sandbox, tool-wrapper helpers, HTTP
  seams, approval-gate/WebAuthn tests), the CI coverage floor, and what is intentionally
  left uncovered.

## Commands

Run from the umbrella root unless noted. `mix` tasks work at the root or inside a child app.

```bash
mix setup            # deps + per-context SQLite create/migrate/seed (all child apps)
mix phx.server       # serve locally — public endpoint :4000, Console endpoint :4001 (config/dev.exs)
mix test             # both apps, SQL-sandboxed
mix precommit        # compile --warnings-as-errors + deps.unlock --unused + format + test  (run before declaring done)
mix coveralls        # domain line-coverage report (CI fails under an 85% floor on apps/mcp)
mix sobelow          # Phoenix static security analysis (dev/test only)
mix hex.audit        # Hex retirement + security-advisory audit
```

To target the domain app, a file, or one test, enter `apps/mcp` first:

```bash
cd apps/mcp
mix test                                           # just apps/mcp
mix test test/mcp/caldav_http_test.exs             # one file
mix test test/mcp/caldav_http_test.exs:50          # one test by line
mix test --failed                                  # re-run last failures
```

## Architecture (the big picture)

**Two apps.** `apps/mcp` is the domain (contexts, tools, auth, approvals, secrets, LLM
gateway). `apps/mcp_web` is the HTTP edge and the Console — and it hosts **two separate
Phoenix endpoints**: `McpWeb.Endpoint` serves the public OAuth + `/mcp` surface (Bandit;
`router.ex`), and `McpWeb.ConsoleEndpoint` serves the LiveView Console, bound to loopback
and reached over a private network (`console_endpoint.ex` / `console_router.ex`). They are
distinct endpoints with distinct routers — know which one you're touching.

**One context per domain/integration.** Stateful contexts have a SQLite repo
`Mcp.Repos.<Ctx>` (migrations under `apps/mcp/priv/repos/<ctx>/`), context logic in
`apps/mcp/lib/mcp/<ctx>.ex` (+ a `<ctx>/` dir), and tools in either a grouped
`apps/mcp/lib/mcp/tools/<ctx>_tools.ex` file or a `tools/<ctx>/` directory. Stores that
predate this project are **adopted in place**; newer local stores are created normally. Schema
changes stay **additive** so production DBs keep working across deploys.

**The MCP server is built on `anubis_mcp`.** `Mcp.Server` registers each tool as an anubis
component; `Mcp.Registry` holds the source-of-truth `@tools` list and runs `assert_scopes!` at
boot — **a tool that declares no scope refuses to boot** (anubis treats empty scopes as
allow-all; the design is deny-by-default). A tool's **`@moduledoc` is its description to
clients** (the server-level `instructions:` in `Mcp.Server` only cover session context
bootstrap), so keep it self-sufficient.

**Two tool namespaces.** The canonical id is **dotted** (`alpaca.cancel_order`, used
internally); the wire name anubis advertises is **dot-free** (`alpaca_cancel_order`) because
claude.ai validates `^[a-zA-Z0-9_-]{1,64}$`. `Mcp.Tool.wire_name/1` is the single sanitizer.

**Three-layer safety model** (all shared across contexts):
1. **OAuth 2.1 + scopes** — every `/mcp` request needs a bearer (an OAuth access token or a
   named, scoped, revocable service token `mcpt_…`); the surface is scope-filtered per
   connection, deny-by-default. There is no loopback/IP bypass.
2. **The approval gate** — sensitive effects (trade, email send, calendar/contact
   update or deletion, remote Todo synchronization, and Cron/Trigger management)
   never execute inline. A registered MCP tool declares `policy/0`, calls
   `Mcp.Approvals.submit/…` to **stage** content-bound bytes, and the owner confirms
   with a **WebAuthn passkey** in the Console; the executor runs exactly the staged
   bytes (drift = hard fail). The MCP sensitive set, auto-policy engine, and Console
   grant form are all **derived from `policy/0`** — no hardcoded tool lists.
   Console-only administrative effects such as high-impact Settings changes stage
   against the same executor substrate but are not Registry tools and cannot be
   delegated.
3. **Delegated auto-execution** — the owner may grant a connection auto-execution of a
   sensitive tool — passkey-granted, revocable, audited, notified per run. Per-action/daily
   caps, allow/deny lists, and expiry are optional; a grant without them auto-executes until
   revoked, and every limit that is set is enforced.

**Settings** are flat app-keys read via `Application.get_env`. `Mcp.Secrets`
(Cloak-encrypted `secrets.db`) is an **override layer over env** for write-only
credentials and versioned typed runtime settings: saving in Console → Settings writes
the encrypted row *and* `put_env`s the normalized value live (no redeploy). A supervised
boot barrier applies stored values after migrations and before consumers; invalid
stored state fails startup. High-impact non-secret values step up after passkey
enrollment, while zero-passkey bootstrap remains possible. Home is selected from
server-resolved candidates and persisted in `environment.db`, not stored as a raw
Settings string. Keep all app keys flat, never nested keyword lists. The **LLM gateway
is OpenRouter API-keys only, internal-only** (no `llm.*` MCP tools; the Console reads
the cost ledger in-process).

**Mood/symptom normalization preserves two truths.** Raw wording is retained, while accepted
canonical values drive aggregates. Current taxonomy hints, deterministic aliases, and a
versioned terminology cache resolve locally before `Mcp.Llm`; only unresolved short labels
reach the gateway, never notes/transcripts. Agent observations remain unconfirmed until
review, and only explicit owner review may expand a canonical taxonomy. See AGENTS.md and the
`provider-sync-diagnostics` skill for the cache/revision contract.

## Conventions

- **Conventional commits** (`feat:`/`fix:`/`docs:`/`chore:`), **no emojis**, and **never
  reference AI tooling** in commits, PRs, or comments. The rule covers that metadata, not
  the checked-in agent instruction files; see `AGENTS.md`.
- Branch off `main` before changing anything; open the PR against this repo. A push to
  `main` starts the CI-gated release; it does not itself prove that production changed.
  The deploy job runs only after its required checks pass, and independent webhook
  auto-deploy stays disabled so it cannot race CI. Use a manual deployment only as an
  explicit, equivalently validated fallback. Follow `docs/wiki/Deployment.md` for the
  complete release and post-deploy verification contract.
- Don't commit `dist`/`node_modules`/`.env`/`*.db`. Deployment APIs may return live
  credentials, environment values, or private infrastructure identifiers; never echo
  them into messages, commits, or public documentation.
