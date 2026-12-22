# Contributing

mcp_umbrella is one person's self-hosted system, published as-is. It is built
for a single owner and is not a general-purpose product, so the bar for adding
features is whether the maintainer needs them. That shapes how contributions
work here.

## Issues

Bug reports are welcome. Please include the revision, what you did, what you
expected, and what happened.

This software handles personal data, so check what you paste. Remove tokens,
hostnames, account identifiers, and personal data from logs, payloads, and
screenshots before posting them. Use invented values in examples.

Report suspected vulnerabilities privately, as described in
[SECURITY.md](SECURITY.md), never in a public issue.

Feature requests may be closed without action when they do not fit the
maintainer's own use.

## Pull requests

Open an issue and agree on the change before writing a pull request. Small
fixes for a reported bug are the most likely to be merged. Unsolicited
features and large refactorings will usually be declined.

Development happens in a separate private repository. This public repository
receives reviewed snapshots of it, so its history has one commit per snapshot
rather than one per change. An accepted pull request is applied to the
development repository first and appears here with the next snapshot; the pull
request itself may then be closed rather than merged.

By submitting a contribution you agree that it is licensed under the Apache
License, Version 2.0, the license of this project (see [LICENSE](LICENSE)).

## Development

The toolchain versions are pinned in `.github/workflows/ci.yml` (Elixir and
Erlang/OTP). From the repository root:

```bash
mix setup        # dependencies and per-context SQLite databases
mix phx.server   # public endpoint and Console on local ports
mix precommit    # compile with warnings as errors, unused-lock check, format, tests
```

Tests need no credentials and no network access, but they need a Git clone:
the publication privacy check lists files through Git. Run `mix precommit` before
you push; CI runs the same checks plus a dependency audit, a static security
scan, and a coverage floor.

## Rules a change must follow

- **Commits.** Conventional commits (`feat:`, `fix:`, `docs:`, `chore:`, `test:`),
  no emojis, and no references to AI tools in commits, pull requests, or
  comments.
- **No private data in the tree.** Fixtures, examples, and documentation use
  synthetic values and reserved forms (`example.com` addresses, `*.example`
  hosts, placeholder identifiers). Never paste a captured provider response,
  log line, or database row, even as a regression fixture: rewrite it with
  invented values that keep the property the test needs. The suite scans every
  tracked file for common leaks, but it cannot recognize realistic personal
  data, so this rule depends on the author.
- **Migrations are additive.** Existing databases must keep working across
  deploys. Do not rename or drop columns, setting keys, tool names, or scopes.
- **Tests stay hermetic.** Outbound HTTP goes through a replaceable seam; tests
  never call a real provider.
- **Sensitive effects go through the approval gate.** A tool that changes
  something outside the server declares a policy and stages its effect; it
  never executes inline.
- **Documentation changes with behavior.** `docs/wiki/` is the canonical
  documentation. Update the affected pages in the same change.

## Where to read more

- [README.md](README.md) for the overview and documentation map.
- [docs/wiki/Testing-and-Contributing.md](docs/wiki/Testing-and-Contributing.md)
  for test patterns and how to add a context or a tool.
- [TESTING.md](TESTING.md) for the test and CI implementation.
- [AGENTS.md](AGENTS.md) for the architecture invariants. It is written as the
  working guide for coding agents and applies equally to people.

## Conduct

Be respectful and stay on the technical subject. The maintainer may hide or
remove comments and block accounts that harass others or post personal data.
