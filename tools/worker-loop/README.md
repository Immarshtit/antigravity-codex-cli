# Worker improvement loop — `Invoke-WorkerLoop.ps1`

A cheap "maker" model drafts, a **different** "critic" model grades, only the failed checks are fixed,
and the loop stops after **at most N rounds** (default 3, max 5).
A pass is **not** final approval — a human or a stronger model should review the result against the sources.

```powershell
# Validate the spec and model selection only (no model calls)
pwsh -NoProfile -File tools\worker-loop\Invoke-WorkerLoop.ps1 -Spec tools\worker-loop\example-spec.json -DryRun
# Run it
pwsh -NoProfile -File tools\worker-loop\Invoke-WorkerLoop.ps1 -Spec tools\worker-loop\example-spec.json
```

Requires the `omp` agent CLI (models are called as `omp -p --no-tools ... --mode json --model <id>`, prompt via stdin)
with providers configured in `~/.omp/agent/models.yml`. Default external models: `opencode-go/deepseek-v4.1-flash`
and `opencode-go/glm-5.3-flash`.

- **Exit codes:** `0` pass / `1` all rounds used without passing / `2` refused before start (spec error, secret, path, model rule) /
  `3` runtime error (omp timeout, non-zero exit, API error, empty reply, secret-looking reply)
- **Report:** `<ReportDir>\<id>-worker-loop.md` (default `<BaseDir>\reports\`); disable with `-NoReport`.
  Existing reports are never overwritten (`-2`, `-3` suffixes). A reviewer section is appended at the end.
- **Raw logs per round:** `<LogRoot>\<id>-<time>-<4 chars>\` (default `<BaseDir>\logs\worker-loop\`) — keep it out of git.
  - `r<N>-maker.prompt.txt` / `r<N>-critic.prompt.txt` — prompts actually sent
  - `*.jsonl` — raw omp output, `*.stderr.txt` — omp stderr
  - `r<N>-output.md` — that round's result, `override.yml` — config overlay that disables the `mcp:rea` extension
- **Options:** `-BaseDir` (root for relative `sources`, default current directory) · `-LogRoot` · `-ReportDir` ·
  `-TimeoutSec 600` (per call; on timeout only that process tree is killed and the exit code is `3`) ·
  `-AllowUntracked` · `-AllowSameModel` · `-MaxRounds` (1–5) · `-LocalModel` / `-LocalHealthUrl` ·
  `-ExtraDenyName` / `-ExtraDenyLike` · `-DryRun`

## Sources (`sources`)

- **Only git-tracked files are sent to external models.** Untracked files are refused.
  - Use `-AllowUntracked` if you really need to; path and secret checks still apply.
  - `local_only` specs (local model only) do not have this restriction.
- Prompts contain an alias (`원문 1`, `원문 2`) or the path relative to `-BaseDir`, not the absolute path.
- Both the requested path and the **final target** (junctions, symlinks, 8.3 short names resolved) are checked.
  - Hard links cannot be detected (no single final path) — do not hard-link secret files.

## Model selection (`-Maker` / `-Critic`, default `auto`)

| Situation | Maker | Critic |
|---|---|---|
| `-LocalModel` given and its health URL answers | local model | DeepSeek |
| otherwise | DeepSeek | GLM-5.3-Flash |
| spec has `"local_only": true` | local model | local model (same model → needs `-AllowSameModel`; critic reliability is low) |

- **The script never starts a model server.** If the local model is requested but its health URL does not answer, it refuses.
- `-LocalModel` must look like `<provider>/<model>`; the `<provider>` entry in `~/.omp/agent/models.yml` must have a loopback
  `baseUrl` (127.0.0.1 / localhost / ::1). Only provider header lines and `baseUrl` lines are read — never key lines.
- The local health check is a TCP connect + `GET <LocalHealthUrl>` (status < 500), loopback hosts only.
- Maker and critic must differ — a model grading itself is biased. Comparison is by omp model string.

## What is blocked

- **Secret file paths:** `token.txt`, `*token*.txt`, `.credentials.yaml/json`, `*credentials*`, `.env*`, `auth.json`,
  `oauth_creds.json`, `google_accounts.json`, `.netrc`, `.npmrc`, `.pypirc`, `*.pem/key/crt/pfx/p12`, `id_rsa` / `id_ed25519` / `id_ecdsa`,
  and anything under `.omp\`, `.codex\`, `.gemini\`, `.ssh\`, `.gnupg\`, `.aws\`. Add your own with `-ExtraDenyName` / `-ExtraDenyLike`.
  The spec file itself is checked too.
- **Secret-looking strings:** `sk-…`, `AKIA…`, `ghp_…`, `xox…-`, private key headers, `AIza…`, long `Bearer` values, JWTs,
  Discord webhook URLs, and assignments like `password = value` / `api_key: value` (value 8+ chars).
  - **Scanned:** sources, `task`, every check's `text` / `desc` / `words` / `pattern`, the **fully assembled prompt right before sending**,
    and **model replies**. A hit in a reply is not written to the report and ends with exit code `3`.
  - Only the location (line number) and kind are printed, never the value. Spec JSON parse errors do not echo content.
  - **Treated as documentation examples:** keys ending in `_env` / `file` / `_path` / `_url` / `_name` / `tokenizer` / `tokens`;
    upper-case env var names (`MY_ENGINE_KEY`); placeholders (`<…>`, `...`, `$env:X`, `%X%`, `${X}`, `{{…}}`, `$var`);
    field paths (`config.token`); code expressions (`[Environment]::…`, `readToken(…)`, `a::b`).
  - **Limits:** pattern matching can miss secrets of other shapes. Not putting secret files in `sources` is the first line of defense.
- **Source size:** more than 200,000 characters in total is refused — split the job.
- **Finish condition:** no `checks` → no start. Open-ended conditions ("until it looks right") are not supported.

## Spec JSON

```jsonc
{
  "id": "example",                    // report/log name (letters, digits, _ and -)
  "task": "Instructions …",           // sources are appended automatically
  "sources": ["docs\\README.md"],     // relative to -BaseDir, or absolute
  "max_rounds": 3,                    // optional, default 3, max 5
  "local_only": false,                // optional; true forbids external models
  "checks": [ … ]
}
```

| type | fields | passes when (checked by the script) |
|---|---|---|
| `count` | `pattern`, at least one of `min` / `max` | number of lines matching the regex is in range (`min` ≤ `max`) |
| `max_line_len` | `pattern`, `max` (≥ 1) | every matching line is at most `max` chars |
| `include` | `words` (non-empty strings) | all words present |
| `exclude` | `words` | none of the words present |
| `only_lines` | `pattern` | every non-blank line matches the regex |
| `max_chars` | `max` (≥ 1) | total length ≤ `max` |
| `critic` | `text` | the critic model, seeing only sources and result, returns JSON `pass: true` |

- **Specs are fully validated before any call.** Missing fields, out-of-range values, bad regexes, `max_rounds` outside 1–5,
  or an `id` over 60 chars / with path characters → exit code `2`. Regexes are precompiled with a 1-second match timeout.
- **Case:** `pattern` is case-insensitive; `include` / `exclude` are case-sensitive.
- **Length:** .NET string length (UTF-16 units). `max_line_len` trims each line; `only_lines` skips whitespace-only lines.
- **Critic verdicts:** only a JSON boolean `true` passes. Strings like `"false"` / `"yes"`, missing items, or no JSON → FAIL.
- Every check needs a unique `id` (≤ 20 chars); `desc` is optional.
- Mix mechanical and critic checks: let the script count things, and leave only judgement (facts, order, invention) to `critic`.
  Write critic `text` as an explicit rule ("Pass if …").

## 한국어 요약

싼 모델이 만들고 다른 모델이 채점해 실패 항목만 고치는 반복 루프입니다 (최대 5회). 끝 조건은 스펙 JSON 의 `checks`, 외부 모델에는 git 추적 파일만 보내며, 원문·지시·프롬프트·응답 모두 비밀값 패턴 검사를 합니다. 먼저 `-DryRun` 으로 검사하세요. 종료 코드 0 통과 / 1 미통과 / 2 시작 전 거부 / 3 실행 오류.
