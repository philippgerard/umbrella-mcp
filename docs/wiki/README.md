# GitHub Wiki source

This directory is the canonical, version-controlled source for the repository's
published GitHub Wiki. The remote Wiki is a derived mirror and must not be edited
independently.

`README.md` is maintainer-only and is deliberately excluded from publication.
Every other top-level Markdown file is published unchanged. Keep page filenames
aligned with their GitHub Wiki slugs; `_Sidebar.md` and `_Footer.md` retain their
special GitHub Wiki behavior.

## Editing workflow

1. Change the relevant files in `docs/wiki/` in the same commit as the behavior
   they document.
2. Keep Wiki-style internal links such as `[Scope Reference](Scope-Reference)`.
3. From `apps/mcp`, run the focused documentation test while iterating:

   ```bash
   mix test test/mcp/docs_wiki_test.exs
   ```

4. Run `mix precommit` before merging or pushing to `main`.
5. A green push to `main` publishes the exact successful revision automatically.
   Pull-request runs remain read-only.
6. For a local parity check or an explicitly requested manual fallback:

   ```bash
   scripts/publish-wiki --check
   scripts/publish-wiki --publish
   ```

The publication helper derives the repository dynamically, uses the authenticated
GitHub CLI credential helper, creates a fresh temporary clone, excludes this file,
removes stale Markdown pages only inside that verified clone, and pushes a
documentation-only Wiki commit. It prints no credentials. CI supplies GitHub's
short-lived repository token to that helper and grants <code>contents: write</code>
only to the main-only publication job; it does not store an owner PAT or retain a
runner login.

The helper clones the existing Wiki repository, and GitHub creates that
repository only when a first page is saved. On a new repository, enable the
Wiki, save one placeholder page in the web interface, and restrict Wiki editing
to collaborators before the first push to `main`; otherwise the helper stops
with `could not clone the GitHub Wiki`.

To compare an already-cloned Wiki worktree during local tests, set
`GITHUB_WIKI_WORKTREE` to that directory. The parity test then requires exact
filename and content equality with every publishable page and rejects a remote
`README.md`.

## Documentation ownership

| Change | Wiki pages to review |
|---|---|
| Supported scopes or scope sensitivity | `Authentication-and-Scopes.md`, `Scope-Reference.md`, relevant domain/security pages |
| Tool registration, name, description, scope, or approval policy | `Tool-Naming-and-Discovery.md`, `Scope-Reference.md`, relevant domain and approval pages |
| Domain behavior or persisted schema | Relevant domain page, `Persistence-and-Data-Lifecycle.md`, `Cross-Domain-Surfaces.md` when disclosure changes |
| Cross-domain read, trigger, or Insights behavior | `Cross-Domain-Surfaces.md`, `Insights-and-Pattern-Discovery.md`, relevant scope/security pages |
| Runtime setting, secret catalog, endpoint, or route | `Configuration.md`, `Getting-Started.md`, `Architecture.md`, relevant operator/security pages |
| Scheduled or background work | Relevant domain page, `Console-and-Operations.md`, `Deployment.md` when operational behavior changes |
| Authentication, approval, delegation, or recovery behavior | `Authentication-and-Scopes.md`, `Approvals-and-Delegation.md`, `Security-Model.md`, `Troubleshooting-and-Recovery.md` |
| Console navigation or operator workflow | `Console-and-Operations.md`; keep `DESIGN.md` authoritative for UI/UX decisions |
| Test or CI contract | `Testing-and-Contributing.md`; keep `TESTING.md` authoritative for implementation detail |

Application code, configuration, migrations, and tests remain authoritative when
documentation disagrees with behavior.

## Public-content policy

The tracked source and published Wiki must not contain:

- personal names, usernames, account identifiers, email addresses, or personal
  URI schemes;
- credentials, tokens, secret values, cookies, private keys, or production
  authorization examples;
- private domains, hostnames, IP addresses, network names, absolute local paths,
  deployment target IDs, or control-plane identifiers;
- exact locations, coordinates, personal routines, raw observations, provider
  payloads, database contents, or other owner-specific records.

Use reserved examples and placeholders such as `mcp.example`, `<public-host>`,
`<console-host>`, `<token>`, and `<data-dir>`. Intrinsic public API names, scope
names, tool names, environment-variable names, and generic technology names may
remain when required to explain product behavior.

Intended public attribution is the one exception to the names rule: the
copyright holder's name in the license and notice files, and the maintainer's
GitHub login in `.github/CODEOWNERS` and the workflow test that pins it.

## Publishing a public snapshot

The public repository is a separate repository that receives file snapshots of
reviewed commits. It shares no history with the development repository.

Three rules hold at all times:

- Never change the visibility of the development repository and never transfer
  it. Its history, pull requests, workflow logs, releases, and Wiki history
  contain private data that the current tree does not.
- Never push from a development clone to the public repository, not even a new
  branch: Git sends the ancestry of whatever is pushed. Keep the public clone
  in its own directory with the public repository as its only remote, and give
  the public repository a different name from the development repository so an
  existing remote cannot point at it by accident.
- Never push development tags. The bridge release tags reach the development
  history.

`main` is kept publishable, so there is no public-only branch to maintain. The
deployment and audit jobs are opt-in per repository and the Wiki job follows
the repository's Wiki setting; see the Deployment page.

### First publication

1. Pick a commit on `main` whose CI run is green.
2. Export it from a development clone. Use a public identity; a GitHub
   no-reply address keeps a personal address out of the commit.

   ```bash
   scripts/export-public-snapshot <commit> <new-directory> "<name>" "<no-reply address>"
   ```

   The export is a Git repository with exactly one commit, no remote, and the
   same tree as the reviewed commit. The script refuses a directory that
   exists or that lies inside any Git work tree. It creates the commit without
   Git hooks, signing, or a commit template and dates it in UTC, checks that
   the commit object holds only the tree, the given identity, and the message,
   prints that object, and removes the directory again if any step fails.
3. Inside the export directory, run the checks. The publication privacy test
   lists tracked and untracked files through Git, so it needs the export to be
   a Git repository, which the script creates.

   ```bash
   mix deps.get
   mix hex.audit
   mix precommit
   mix sobelow --root apps/mcp_web --exit Low --skip
   node --test scripts/tailscale/*.test.mjs
   node scripts/third-party-licenses.mjs --check
   docker buildx build --check .
   git status --porcelain
   ```

   Also run a secret scanner over the directory. `git status --porcelain` must
   print nothing: a check that leaves a new unignored file behind has found
   something that would otherwise be published by a later commit. If any check
   requires a change, discard the export, fix the development repository, and
   export again.
4. Read `git ls-files` once. Every listed file becomes public, including
   images and fixtures.
5. Create the public repository empty: no generated README, license, or ignore
   file. Before the first push, set what a push does not create:
   - Actions: read-only default token, no pull-request approval by Actions,
     and approval required for workflows from all outside contributors.
   - Security: private vulnerability reporting (the security policy depends on
     it), dependency alerts, secret scanning, and push protection.
   - Wiki: either turn the Wiki off, which skips the publication job, or
     create one placeholder page so the Wiki repository exists and restrict
     editing to collaborators. With the Wiki off, the "Published Wiki" link
     at the top of the root `README.md` leads nowhere; remove it in the
     development repository before exporting.
   - Deployment: leave `DEPLOY_ENABLED` unset unless this repository is to
     deploy. If it is, store every deployment target as a secret. Without
     deployment, Dependabot's Tailscale image pull requests are not merged
     automatically; if development stays private, close them and take the
     update through the next snapshot.
   - Account: enable the settings that keep the account's e-mail address
     private and block pushes that expose it, because merges made in the web
     interface are authored with the account's address.
6. Add the public repository as the only remote of the export and push `main`.
7. After the push, create the branch ruleset for `main` with the required
   validation check. Create the release-tag ruleset, the code-owner ruleset,
   and the protected release environment only if bridge releases are to be
   built from the public repository; the Deployment page lists them.

The public repository starts without release tags, so the bridge release
workflow has no earlier version to compare against. Number the first release
there above every version already notarized from the development repository.

### Later snapshots

Development stays in the development repository, which also remains the
deployment source. Publish later snapshots as ordinary commits on the public
history, and publish security fixes promptly rather than with the next large
update. Run the same script from the development clone against a clean clone of
the public repository:

```bash
scripts/export-public-snapshot --update <commit> <public-clone> "<name>" "<no-reply address>" "<message>"
```

It replaces every tracked file of the public clone with the files of the
reviewed commit and adds one commit on top of the current branch. A plain
`git commit` in the public clone would take the name, address, signing key,
hooks, and commit template from that machine's global Git configuration, so
the script sets the public identity itself, creates the commit without hooks
or signing, and checks the commit object and its tree. It refuses a clone
that holds uncommitted, untracked, or ignored files, because it stages every
file it finds: use a fresh clone, or run `git clean -fdx` in a clone where the
checks were run before. It also refuses a shallow clone and any clone whose
history starts in the development repository, resets the clone if a step
fails, and never pushes.

Write the public commit message fresh; development commit messages and
pull-request texts are not reviewed for publication. Run the checks from the
first publication inside the public clone before pushing. Commits that exist
only in the public repository, such as a merged pull request, are overwritten
by the next snapshot unless the same change is made in the development
repository first.
