---
name: codex-delegate
description: >-
  Delegate a coding task, bug investigation, second opinion, or follow-up turn
  to the local official OpenAI Codex CLI (`codex exec` / `codex exec resume`).
  Use when the user asks to ask Codex, hand off a task to Codex, get Codex's
  analysis, or continue a previous Codex session.
---

# Codex CLI Task Delegation

Delegate scoped engineering tasks to the local official `codex` CLI (`codex exec`
and `codex exec resume`). Always use the official local binary and never extract,
inspect, or proxy credentials from `~/.codex/auth.json`.

Helper script path:
`$env:USERPROFILE\.gemini\config\plugins\codex-cli\scripts\run-codex.ps1` (Windows) or
`~/.gemini/config/plugins/codex-cli/scripts/run-codex.ps1` — adjust if the plugin is installed elsewhere.

## Step 1: Preflight check

Confirm the local `codex` CLI is available and authenticated:

```powershell
pwsh -NoProfile -File "$env:USERPROFILE\.gemini\config\plugins\codex-cli\scripts\run-codex.ps1" -Mode status
```

If unauthenticated, stop and ask the user to run `codex login` or provide `CODEX_API_KEY`.

## Step 2: Select least-privilege sandbox mode

- **`read-only` (default)**: Use for root-cause investigation, architecture second opinions,
  implementation plans, log triage, and explanations.
- **`workspace-write`**: Use **only** when the user explicitly asks Codex to modify files
  or implement a patch in the repository.
  - Prefer adding `-Worktree` when the user wants Codex to work in an isolated Git worktree
    without touching the current working tree.
  - Never use `--dangerously-bypass-approvals-and-sandbox` or `danger-full-access`.

## Step 3: Run `codex exec` or resume a session

For multi-line or Korean prompts, write the prompt to a UTF-8 file (e.g., in the scratch directory)
and pass `-PromptFile` along with `-OutputFile` so the final message is captured cleanly.

### New delegation task

```powershell
pwsh -NoProfile -File "$env:USERPROFILE\.gemini\config\plugins\codex-cli\scripts\run-codex.ps1" `
  -Mode exec -Sandbox read-only -WorkingDir "<repo-path>" `
  -PromptFile "<prompt-file>" -OutputFile "<output-file>"
```

Useful optional flags:
- `-Sandbox workspace-write` (only when edits are explicitly requested)
- `-Worktree` (isolated managed Git worktree for safe experimentation)
- `-Model "<model>"` and `-ReasoningEffort "low|medium|high|xhigh"`
- `-Ephemeral` (do not persist session rollout files for one-off queries)
- `-SkipGitRepoCheck` (only if `<repo-path>` is outside a Git repository)

### Continue a previous Codex session (`codex exec resume`)

Use `-Mode resume` with `-Last` (most recent session in that workspace) or `-SessionId <uuid>`
when following up on a previous Codex investigation or patch:

```powershell
pwsh -NoProfile -File "$env:USERPROFILE\.gemini\config\plugins\codex-cli\scripts\run-codex.ps1" `
  -Mode resume -Last -Sandbox read-only -WorkingDir "<repo-path>" `
  -PromptFile "<followup-prompt-file>" -OutputFile "<output-file>"
```

## Step 4: Verify and report back

1. Allow long-running Codex tasks enough time (`NotificationTimeoutSeconds: 180` or higher)
   rather than aborting early.
2. Read the final response from `-OutputFile` (or stdout) and summarize Codex's result clearly.
3. If `-Sandbox workspace-write` was used, run `git status` and `git diff --stat` in `<repo-path>`
   so the user sees every file Codex modified, and verify tests/builds if applicable.
