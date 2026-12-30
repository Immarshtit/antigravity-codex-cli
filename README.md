# antigravity-codex-cli

A local plugin for agent hosts that use the `~/.gemini/config/plugins/<name>/` layout (e.g. Antigravity) that safely
calls the **official OpenAI Codex CLI** (`codex review`, `codex exec`, `codex exec resume`), plus two standalone
PowerShell helpers for long-running and multi-model agent work.

## Design principles

- **Official binary only**: only the locally installed official `codex` CLI is invoked. The plugin never reads
  `~/.codex/auth.json`, never extracts OAuth tokens, and never proxies credentials.
- **Least-privilege sandbox**: reviews and analysis run `read-only` by default; `workspace-write` only when the user
  explicitly asks for edits. `danger-full-access` / approval bypass are never used.
- **UTF-8 safe on Windows**: `scripts/run-codex.ps1` passes multi-line and non-ASCII prompts through UTF-8 stdin,
  avoiding PowerShell quoting issues.

## Contents

| Path | What |
|---|---|
| `plugin.json`, `assets/logo.svg` | Plugin manifest and icon |
| `scripts/run-codex.ps1` | Wrapper: `-Mode status | review | exec | resume` |
| `skills/codex-review/SKILL.md` | `/codex-review` — read-only review of uncommitted changes, a base branch, or a commit; steerable/adversarial review |
| `skills/codex-delegate/SKILL.md` | `/codex-delegate` — delegate investigation, second opinions, or scoped patches via `codex exec`, continue with `codex exec resume` |
| `tools/codex-goal/Resume-CodexGoal.ps1` | Windows scheduled-task runner that resumes a long Codex goal after the 5-hour usage limit clears and stops when the weekly limit resets |
| `tools/worker-loop/Invoke-WorkerLoop.ps1` | Maker/critic improvement loop with spec-defined checks and outbound secret scanning (see its [README](tools/worker-loop/README.md)) |

## Requirements

1. Official Codex CLI: `npm install -g @openai/codex`
2. Authentication, one of:
   - ChatGPT subscription login: `codex login`
   - API key: `OPENAI_API_KEY` / `CODEX_API_KEY` environment variable (or `codex login --with-api-key`)
3. Check: `codex login status`
4. PowerShell 7 (`pwsh`) recommended; scripts also parse under Windows PowerShell 5.1.
5. `tools/worker-loop` additionally needs the `omp` agent CLI; `tools/codex-goal` needs Windows Task Scheduler and Node.js.

## Install

Copy (or clone) this folder to `~/.gemini/config/plugins/codex-cli/`. If you install it elsewhere, adjust the helper
path written in the two `SKILL.md` files.

## Usage

```powershell
# Plugin helper
pwsh -NoProfile -File scripts/run-codex.ps1 -Mode status
pwsh -NoProfile -File scripts/run-codex.ps1 -Mode review -WorkingDir <repo-path> -Uncommitted
pwsh -NoProfile -File scripts/run-codex.ps1 -Mode exec -Sandbox read-only -WorkingDir <repo-path> -PromptFile prompt.md -OutputFile out.md

# Long goal resumer (state in %LOCALAPPDATA%\codex-goal\<Id>)
pwsh -NoProfile -File tools/codex-goal/Resume-CodexGoal.ps1 -Action Setup -Id my-goal -GoalFile goal.txt -ProgressFile progress.md -WorkDir <repo-path>
pwsh -NoProfile -File tools/codex-goal/Resume-CodexGoal.ps1 -Action Status -Id my-goal

# Worker loop (validate only)
pwsh -NoProfile -File tools/worker-loop/Invoke-WorkerLoop.ps1 -Spec tools/worker-loop/example-spec.json -DryRun
```

## Tests / checks

```powershell
# Parse every .ps1 (no errors expected)
Get-ChildItem -Recurse -Filter *.ps1 | ForEach-Object {
  $e = $null; [void][System.Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$null, [ref]$e)
  "{0}: {1} error(s)" -f $_.Name, $e.Count
}
# Help / dry runs
pwsh -NoProfile -Command "Get-Help ./scripts/run-codex.ps1"
pwsh -NoProfile -File tools/codex-goal/Resume-CodexGoal.ps1 -Action Status -Id selftest -StateRoot $env:TEMP\codex-goal-test
```

## 한국어 요약

로컬에 설치된 공식 OpenAI Codex CLI 를 안전하게 부르는 에이전트 플러그인입니다 (인증 파일을 읽지 않고, 기본은 읽기 전용 샌드박스, 한글·여러 줄 프롬프트는 UTF-8 표준 입력). `/codex-review`(읽기 전용 리뷰)와 `/codex-delegate`(작업 위임·세션 이어 가기) 스킬, 5시간 한도가 풀리면 Codex 작업을 이어 가는 `Resume-CodexGoal.ps1`, 만들기·채점 모델을 나눠 반복 개선하는 `Invoke-WorkerLoop.ps1` 을 포함합니다.

## License

MIT — see [LICENSE](LICENSE). "OpenAI" and "Codex" are trademarks of their respective owner; this project is not affiliated with or endorsed by OpenAI.
