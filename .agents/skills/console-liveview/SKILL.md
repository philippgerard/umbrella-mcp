---
name: console-liveview
description: Implement or review the private Phoenix LiveView Console in apps/mcp_web, including HEEx, shared tc-* styling, navigation, forms, streams, uploads, JavaScript hooks, accessibility, inline approvals, and LiveView tests. Use for any Console page, component, interaction, CSS, JavaScript, upload, or browser behavior change.
---

# Console LiveView

Preserve the Console design system, interaction model, and accessibility contracts.

## Workflow

1. Read `DESIGN.md`, `apps/mcp_web/README.md`, and [references/console-contract.md](references/console-contract.md) before editing.
2. Reuse `<.console_layout>` and shared Console components. Put shared styling in the scoped `tc-*` system instead of page-local variants.
3. Drive forms from `to_form/2`, give key controls stable DOM IDs, and use streams for collections.
4. Use colocated hooks or registered external hooks; never raw inline scripts.
5. Preserve upload consume-on-progress behavior and debounce PubSub reloads.
6. Use `$approval-surface` for any sensitive Console mutation or inline approval dialog.
7. Add focused `Phoenix.LiveViewTest` coverage using selectors and outcomes rather than raw HTML or mutable copy.
8. For browser-only behavior such as focus trapping, shortcuts, or real upload channels, perform a browser smoke check when practical.
9. Run focused tests from `apps/mcp_web`, then `mix precommit`.

Use `$docs-and-release` when navigation, settings, approvals, authentication, recovery, or other operator-visible behavior changes.
