---
name: codex-review
description: >-
  Run a read-only code review or adversarial design review using the local
  official OpenAI Codex CLI (`codex review` / `codex exec --sandbox read-only`).
  Use when the user asks to review uncommitted changes, a branch diff, a commit,
  or get a second opinion from Codex without modifying repository files.
---

# Codex CLI Read-Only Code Review

Use the local official `codex` CLI to perform a read-only code review or steerable
second-opinion review. Never edit files during a review, and never read or copy
`~/.codex/auth.json`.

Helper script path:
`$env:USERPROFILE\.gemini\config\plugins\codex-cli\scripts\run-codex.ps1` (Windows) or
`~/.gemini/config/plugins/codex-cli/scripts/run-codex.ps1` — adjust if the plugin is installed elsewhere.

## Step 1: Preflight check

Verify the local `codex` binary and authentication status before running a review:

```powershell
pwsh -NoProfile -File "$env:USERPROFILE\.gemini\config\plugins\codex-cli\scripts\run-codex.ps1" -Mode status
```

If authentication fails, stop and ask the user to sign in via `codex login` (ChatGPT subscription)
or set `CODEX_API_KEY` / `OPENAI_API_KEY`.

## Step 2: Choose the review mode

### A. Standard repository review (`codex review`)

Use `-Mode review` when reviewing uncommitted changes, a branch diff, or a specific commit
without custom steering instructions:

- **Uncommitted changes** (staged, unstaged, untracked):
  ```powershell
  pwsh -NoProfile -File "$env:USERPROFILE\.gemini\config\plugins\codex-cli\scripts\run-codex.ps1" `
    -Mode review -WorkingDir "<repo-path>" -Uncommitted
  ```
- **Branch comparison against base branch** (e.g. `main`):
  ```powershell
  pwsh -NoProfile -File "$env:USERPROFILE\.gemini\config\plugins\codex-cli\scripts\run-codex.ps1" `
    -Mode review -WorkingDir "<repo-path>" -BaseBranch main
  ```
- **Specific commit**:
  ```powershell
  pwsh -NoProfile -File "$env:USERPROFILE\.gemini\config\plugins\codex-cli\scripts\run-codex.ps1" `
    -Mode review -WorkingDir "<repo-path>" -CommitSha <sha>
  ```

Optional overrides: `-Model "<model>"`, `-ReasoningEffort "low|medium|high|xhigh"`.

### B. Steerable / adversarial review (`codex exec --sandbox read-only`)

When the user asks for a **focused or adversarial review** (e.g., security, concurrency,
architecture tradeoffs, rollback risk, or specific files/questions), use `-Mode exec` with
`-Sandbox read-only` and `-Ephemeral` so custom instructions work reliably alongside any diff:

1. Write a focused prompt to a temporary UTF-8 file (e.g., under the conversation scratch folder)
   or pass `-Prompt "..."` directly for short instructions.
2. Run:
   ```powershell
   pwsh -NoProfile -File "$env:USERPROFILE\.gemini\config\plugins\codex-cli\scripts\run-codex.ps1" `
     -Mode exec -Sandbox read-only -Ephemeral -WorkingDir "<repo-path>" `
     -PromptFile "<prompt-file>" -OutputFile "<output-file>"
   ```
   Pass `-SkipGitRepoCheck` only if the target folder is not a Git repository.

## Step 3: Present findings clearly

1. Codex reviews can take 30–180 seconds on multi-file diffs; allow sufficient timeout
   (e.g., `NotificationTimeoutSeconds: 180`) instead of interrupting early.
2. Read the captured output file (if `-OutputFile` was used) or stdout.
3. Present Codex's findings concisely, separating:
   - **Critical / blocking defects** (with file paths and line numbers)
   - **Design / edge-case risks**
   - **Verified observations vs. items needing manual check**
4. If Codex reports issues, ask the user before applying any edits unless the user already
   requested fixing them.
