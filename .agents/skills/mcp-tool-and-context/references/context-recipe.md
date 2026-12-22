# Tool and context recipe

## Tool contract

- Keep one bounded context per domain or integration.
- Stateful contexts own a SQLite repository named `Mcp.Repos.<Ctx>`, migrations under
  `apps/mcp/priv/repos/<ctx>/`, context logic in `apps/mcp/lib/mcp/<ctx>.ex` and its
  subdirectory, and tools in `apps/mcp/lib/mcp/tools/`.
- `Mcp.Registry` is the authoritative tool list and asserts scopes at boot. A tool
  without a supported scope must refuse to boot.
- Canonical tool IDs are dotted, such as `alpaca.cancel_order`. Anubis advertises
  dot-free wire names, such as `alpaca_cancel_order`. `Mcp.Tool.wire_name/1` is the
  only sanitizer.
- A wire rename resets connector permission for that tool.
- A tool module's `@moduledoc` is its client description. Make it self-sufficient:
  purpose, when to use it versus siblings, parameter formats, and important gotchas.
- `use Mcp.Tool` derives the human title.

## Adding a stateful context or tool

1. Add `Mcp.Repos.<Ctx>` with `Ecto.Repo`, `otp_app: :mcp`, and
   `Ecto.Adapters.SQLite3`.
2. Generate an additive migration with `mix ecto.gen.migration`. When adopting a
   standalone store, use `CREATE TABLE IF NOT EXISTS` with the final cumulative
   schema.
3. Add Ecto schemas, context logic, and tool modules. A tool uses
   `Anubis.Server.Component`, declares scopes, uses `Mcp.Tool`, defines `name/0`,
   `scopes/0`, schema, and `execute/2`.
4. Wire the repository or tool through:
   - `config/config.exs` for repositories and priv paths;
   - `config/runtime.exs` for database paths and environment input;
   - `config/test.exs` for sandboxes and hermetic defaults;
   - `apps/mcp/test/test_helper.exs`;
   - `application.ex` for supervised repositories;
   - `server.ex` for the component and wire name;
   - `registry.ex` for the canonical tool list;
   - `auth/config.ex` for supported scopes.
5. Update Scope Reference and Tool Naming and Discovery for any tool or scope
   change. Use `$docs-and-release` for the complete ownership map.

## HTTP integrations

- Standardize on `Mcp.Finch`.
- Put every outbound call behind an app-environment function or client-module seam
  whose default is the real implementation.
- Replace the seam in tests with deterministic responses. Do not require live
  credentials or network access.
- Keep transport, response classification, persistence, and tool-envelope tests
  separate where practical.

## Settings and credentials

- Credentials are flat app keys such as `:kagi_api_key`, read with
  `Application.get_env`.
- `Mcp.Secrets` is an encrypted override layer over environment configuration.
  A Console save persists the encrypted row and updates the normalized native
  application value live.
- `Mcp.Secrets.Boot` runs after migrations and before outbound, automation, and MCP
  consumers. Unknown keys, decrypt failures, and malformed typed envelopes abort
  startup.
- Add new credentials to the catalog with a flat `app_key` and seed them in
  `runtime.exs`. Never store credentials or settings as nested keyword lists.
- Typed settings declare their type and a privacy-safe default.
- Use `$approval-surface` when a non-secret setting redirects credentials or changes
  global semantics.
- When mirroring credentials from another application, read the source environment,
  re-read and merge the destination environment, preserve every existing variable,
  and add explicit Compose forwarding. A bare environment save replaces the whole
  value and can destroy owner secrets.
- Never print live environment values, credentials, hostnames, or resource IDs.

## Data adoption

- Copy an existing standalone SQLite database to `/data/<ctx>.db` and adopt it in
  place.
- Migrations remain additive and use `IF NOT EXISTS`; Ecto schemas must match the
  live columns and types.
- Contexts whose adopted database already contains an incompatible
  `schema_migrations` table use `migration_source: "ecto_schema_migrations"`.
- Preserve production compatibility across deploys.
