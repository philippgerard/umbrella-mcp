# Security policy

umbrella-mcp stores credentials and personal health, financial, and
communication data for its operator. Please report security problems privately.

## Reporting a vulnerability

Use GitHub's private vulnerability reporting: open this repository's
**Security** tab and choose **Report a vulnerability**. The report is visible
only to you and the maintainer.

Do not open a public issue, discussion, or pull request for a suspected
vulnerability, and do not include exploit details in commit messages.

A useful report says:

- which revision you looked at,
- which component is affected (for example OAuth, scope filtering, the approval
  gate, the secrets store, an ingestion endpoint, the Console, or a client),
- what an attacker needs beforehand (a token, a scope, network position),
- what they gain, and
- the steps or a minimal proof of concept.

Use synthetic data in reports. Never include real credentials or anyone's
personal data.

## What to expect

One person maintains this project in their spare time. Reports are read and
handled on a best-effort basis, without a guaranteed response time. Fixes land
on `main`; there are no release branches and no backports, so the supported
version is always the current `main`.

There is no bug bounty.

## Scope

In scope is the code in this repository: the MCP and OAuth endpoints, scope
and approval enforcement, delegated auto-execution, the secrets store, the
ingestion endpoints, the Console, the build and release workflows, and the two
native clients.

Out of scope:

- any running instance you do not operate yourself. Do not probe, scan, or
  test someone else's deployment, including the maintainer's;
- vulnerabilities in third-party services the project integrates with, which
  belong with those providers;
- findings that require prior control of the host, the container, or the
  operator's private network;
- missing hardening with no demonstrated impact.

Vulnerabilities in a dependency are welcome when they are reachable through
this project's use of it.

## Background

The threat model, trust boundaries, and known limits are described in
[docs/wiki/Security-Model.md](docs/wiki/Security-Model.md). This project has
not had an independent security audit.
