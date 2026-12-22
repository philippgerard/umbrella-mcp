# Umbrella client skills

The server serves these user-facing skills from the same files that local agents
can load. A host supporting Skills over MCP discovers the guides its connection
can use. A client with local Agent Skills support can load a reviewed copy from
a trusted Umbrella checkout.

For Codex or pi, run the following from the repository root to install the
provider diagnostics guide for your user account.

```sh
mkdir -p "$HOME/.agents/skills/umbrella-provider-diagnostics"
cp apps/mcp/priv/skills/umbrella-provider-diagnostics/SKILL.md \
  "$HOME/.agents/skills/umbrella-provider-diagnostics/SKILL.md"
```

Start a new client session. Configure the Umbrella MCP connection with
`diagnostics:read` for the guide's tools. Repeat the copy when updating to a
reviewed release. For project-only use, choose the project's `.agents/skills`
directory as the destination. A tools-only connection can follow the diagnostics
tool descriptions directly.
