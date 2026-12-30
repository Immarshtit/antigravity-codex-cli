# Security Policy

## Reporting a vulnerability

Please report security issues **privately** through GitHub's "Report a vulnerability" (Security Advisories) on this
repository. Do not open a public issue for security problems, and never include real API keys, tokens, or personal data
in a report — use placeholders. We aim to acknowledge reports within 7 days.

## Supported versions

Only the latest commit on the default branch is supported.

## Security boundaries

- **No credential handling.** The plugin only calls the official `codex` binary; it never reads `~/.codex/auth.json`, extracts OAuth tokens, or proxies credentials.
- **Least privilege.** Reviews run with `--sandbox read-only`; `workspace-write` only on explicit request; `danger-full-access` and approval bypass are never used.
- **Outbound secret guard (worker loop).** `Invoke-WorkerLoop.ps1` sends only git-tracked sources to external models, checks the resolved final path against a secret-file deny list, and pattern-scans sources, task, checks, the assembled prompt and model replies; secret values are never printed. A local model is used only when its provider `baseUrl` is loopback.
- **Scoped process control.** `Resume-CodexGoal.ps1` only kills the process tree it started (PID + start time check) and only manages its own scheduled task.

## Out of scope

- Secrets that you commit to your own fork or configuration.
- Behaviour of third-party CLIs and services this project calls (report those to their vendors).
