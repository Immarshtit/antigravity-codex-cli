<#
.SYNOPSIS
  Overnight Codex goal resumer (Windows).
  When a long Codex task stops on the 5-hour usage limit, it is continued with
  `codex exec resume` once the limit clears; if the weekly limit is seen to reset,
  the runner stops and disables its own scheduled task.

.DESCRIPTION
  - Setup : record the current limits (weekly % and weekly reset time) as the baseline and
            create a scheduled task that calls Tick every -IntervalMinutes
  - Tick  : (called by the scheduled task) does nothing if done/stopped. If nothing is running and
            the 5-hour limit has cleared, a tiny probe call fetches fresh limits; unless a weekly reset
            is detected it starts/resumes the goal, watches limits every 5 minutes until it exits, and
            kills only the process tree it started itself if a weekly reset is seen
  - Status: state, latest limits, scheduled task state
  - Setup -NoTask : state only, no scheduled task (for testing)
  - Remove: delete the scheduled task (a running Codex is left alone unless -Force)

  Limits are read (read-only) from the rate_limits records Codex writes to
  ~/.codex/sessions/**/rollout-*.jsonl (primary = 5 hours, secondary = weekly).
  Weekly reset = weekly % dropped by 3+ points, or weekly resets_at moved by more than 1 hour.
  The goal file, progress file, and markers are supplied by you; the progress file is the
  document Codex is told (in the goal text) to keep updated, ending with -DoneMarker when finished.
  State and logs: <StateRoot>\<Id>\ (default %LOCALAPPDATA%\codex-goal\<Id>\).

.EXAMPLE
  pwsh -NoProfile -File .\Resume-CodexGoal.ps1 -Action Setup -Id my-goal -GoalFile .\goal.txt -ProgressFile .\progress.md -WorkDir C:\src\my-repo
  pwsh -NoProfile -File .\Resume-CodexGoal.ps1 -Action Status -Id my-goal
  pwsh -NoProfile -File .\Resume-CodexGoal.ps1 -Action Tick -Id my-goal -DryRun
  pwsh -NoProfile -File .\Resume-CodexGoal.ps1 -Action Remove -Id my-goal
#>
[CmdletBinding()]
param(
    [ValidateSet('Setup', 'Tick', 'Status', 'Remove')]
    [string]$Action = 'Tick',
    [ValidatePattern('^[A-Za-z0-9][A-Za-z0-9_-]*$')]
    [string]$Id = 'goal',
    [string]$GoalFile = (Join-Path $PSScriptRoot 'goal.txt'),
    [string]$ProgressFile = (Join-Path (Get-Location).Path 'codex-progress.md'),
    [string]$WorkDir = (Get-Location).Path,
    [string]$StateRoot = $(if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'codex-goal' } else { Join-Path $HOME '.codex-goal' }),
    [string]$CodexJs = $(if ($env:APPDATA) { Join-Path $env:APPDATA 'npm\node_modules\@openai\codex\bin\codex.js' } else { '' }),
    [string]$DoneMarker = 'GOAL COMPLETE',
    [string]$StopMarker = 'WEEKLY LIMIT RESET DETECTED',
    [int]$IntervalMinutes = 30,
    [int]$MaxRuns = 12,
    [int]$MinGapMinutes = 20,
    [double]$PrimaryBlockPct = 95,
    [switch]$Force,
    [switch]$NoTask,
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'
if ($Action -eq 'Setup') {
    $paths = $ExecutionContext.SessionState.Path
    $GoalFile = [System.IO.Path]::GetFullPath($paths.GetUnresolvedProviderPathFromPSPath($GoalFile))
    $ProgressFile = [System.IO.Path]::GetFullPath($paths.GetUnresolvedProviderPathFromPSPath($ProgressFile))
    $StateRoot = [System.IO.Path]::GetFullPath($paths.GetUnresolvedProviderPathFromPSPath($StateRoot))
}
$stateDir  = Join-Path $StateRoot $Id
$statePath = Join-Path $stateDir 'state.json'
$logPath   = Join-Path $stateDir 'tick.log'
$probeDir  = Join-Path $stateDir 'probe'
$taskName  = "CodexGoal-$Id"
$codexJs   = $CodexJs
$sessions  = Join-Path $HOME '.codex\sessions'
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)

# Start-Process joins ArgumentList with spaces. Escape trailing backslashes before the closing quote.
function Quote-ProcessPath([string]$Path) {
    if ($Path.Contains('"')) { throw 'Invalid path' }
    return '"' + ($Path -replace '(\\+)$', '$1$1') + '"'
}

function Write-Log([string]$msg) {
    $line = '{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $msg
    if (-not $DryRun) { [System.IO.File]::AppendAllText($logPath, $line + "`r`n", $utf8NoBom) }
    Write-Host $line
}

function Get-State {
    if (-not (Test-Path $statePath)) { return $null }
    return Get-Content $statePath -Raw -Encoding utf8 | ConvertFrom-Json
}

function Save-State($s) {
    if ($DryRun) { return }
    [System.IO.File]::WriteAllText($statePath, ($s | ConvertTo-Json -Depth 5), $utf8NoBom)
}

function Read-SharedLines([string]$path) {
    # Codex 가 쓰는 중인 파일도 읽을 수 있게 FileShare.ReadWrite
    $fs = [System.IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
    try {
        $sr = New-Object System.IO.StreamReader($fs, [System.Text.Encoding]::UTF8)
        return $sr.ReadToEnd() -split "`n"
    } finally { $fs.Dispose() }
}

function Get-RateLimits {
    # 가장 최근에 바뀐 rollout 몇 개에서 limit_id=codex 인 마지막 rate_limits 를 찾아, 시각이 가장 늦은 것
    if (-not (Test-Path $sessions)) { return $null }
    $files = Get-ChildItem $sessions -Recurse -Filter 'rollout-*.jsonl' -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 5
    $best = $null
    foreach ($f in $files) {
        $lines = Read-SharedLines $f.FullName
        for ($i = $lines.Count - 1; $i -ge 0; $i--) {
            $l = $lines[$i]
            if ($l -notmatch '"rate_limits"' -or $l -notmatch '"limit_id":"codex"') { continue }
            try { $o = $l | ConvertFrom-Json } catch { continue }
            $rl = $o.payload.rate_limits
            if (-not $rl -or -not $rl.primary -or -not $rl.secondary) { continue }
            $ts = [datetime]$o.timestamp
            if (-not $best -or $ts -gt $best.Ts) {
                $best = [pscustomobject]@{
                    Ts              = $ts.ToLocalTime()
                    PrimaryPct      = [double]$rl.primary.used_percent
                    PrimaryResetsAt = [long]$rl.primary.resets_at
                    WeeklyPct       = [double]$rl.secondary.used_percent
                    WeeklyResetsAt  = [long]$rl.secondary.resets_at
                    File            = $f.Name
                }
            }
            break
        }
    }
    return $best
}

function ConvertFrom-Epoch([long]$sec) { [DateTimeOffset]::FromUnixTimeSeconds($sec).LocalDateTime }

function Test-WeeklyReset($rl, $s) {
    if (-not $rl) { return $false }
    if ($rl.WeeklyPct -le ([double]$s.LastWeeklyPct - 3)) { return $true }
    if ([math]::Abs($rl.WeeklyResetsAt - [long]$s.WeeklyResetsAt) -gt 3600) { return $true }
    return $false
}

function Test-RunAlive($s) {
    if (-not $s.Pid) { return $false }
    $p = Get-Process -Id ([int]$s.Pid) -ErrorAction SilentlyContinue
    if (-not $p) { return $false }
    # PID 재사용 막기: 띄울 때 적어 둔 시작 시각과 같아야 우리 프로세스
    try { return ($p.StartTime.ToString('o') -eq [string]$s.PidStart) } catch { return $false }
}

function Stop-OurRun($s) {
    if (Test-RunAlive $s) {
        Write-Log "우리가 띄운 Codex 프로세스 트리 종료 PID $($s.Pid)"
        if (-not $DryRun) { & taskkill.exe /PID $s.Pid /T /F | Out-Null }
    }
}

function Disable-OurTask {
    if ($DryRun) { Write-Log "(DryRun) 예약 작업 끄기 건너뜀"; return }
    $t = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    if ($t) { Disable-ScheduledTask -TaskName $taskName | Out-Null; Write-Log "예약 작업 끔: $taskName" }
}

function Set-Final($s, [string]$status, [string]$reason) {
    $s.Status = $status; $s.Reason = $reason; $s.Pid = $null; $s.PidStart = $null
    Save-State $s
    Write-Log "상태 $status — $reason"
    Disable-OurTask
}

function Test-ProgressMarker([string]$marker) {
    if (-not (Test-Path -LiteralPath $ProgressFile)) { return $false }
    return (Get-Content -LiteralPath $ProgressFile -Raw -Encoding utf8) -match [regex]::Escape($marker)
}

function Invoke-Probe {
    # 아주 작은 호출 하나로 최신 rate_limits 를 받는다 (빈 폴더, 읽기 전용)
    New-Item -ItemType Directory -Force -Path $probeDir | Out-Null
    $out = Join-Path $stateDir 'probe.out'; $err = Join-Path $stateDir 'probe.err'
    $p = Start-Process -FilePath 'node' -WorkingDirectory $probeDir -WindowStyle Hidden -PassThru `
        -RedirectStandardOutput $out -RedirectStandardError $err `
        -ArgumentList @((Quote-ProcessPath $codexJs), 'exec', '--skip-git-repo-check', '-s', 'read-only', '-C', (Quote-ProcessPath $probeDir), '"Reply with exactly: ok"')
    if (-not $p.WaitForExit(180000)) {
        & taskkill.exe /PID $p.Id /T /F | Out-Null
        Write-Log "확인 호출 3분 넘김 — 종료"
        return $false
    }
    Write-Log "확인 호출 끝 (종료 코드 $($p.ExitCode))"
    return $true
}

function Start-OurRun($s) {
    $n = [int]$s.Runs + 1
    $goal = Get-Content -LiteralPath $GoalFile -Raw -Encoding utf8
    if ($s.SessionId) {
        $prompt = "한도가 풀려 재개기가 다시 불렀다. 아래 원래 목표를 이어 간다 — 진행 기록부터 읽고 멈춘 곳에서.`n`n" + $goal
        $argList = @((Quote-ProcessPath $codexJs), 'exec', 'resume', [string]$s.SessionId, '--json', '-c', 'sandbox_mode=workspace-write', '-')
    } else {
        $prompt = $goal
        $argList = @((Quote-ProcessPath $codexJs), 'exec', '--json', '-s', 'workspace-write', '-C', (Quote-ProcessPath $WorkDir), '-')
    }
    $promptPath = Join-Path $stateDir "prompt-$n.txt"
    $outPath    = Join-Path $stateDir "run-$n.jsonl"
    $errPath    = Join-Path $stateDir "run-$n.err"
    [System.IO.File]::WriteAllText($promptPath, $prompt, $utf8NoBom)
    $p = Start-Process -FilePath 'node' -WorkingDirectory $WorkDir -WindowStyle Hidden -PassThru `
        -RedirectStandardInput $promptPath -RedirectStandardOutput $outPath -RedirectStandardError $errPath `
        -ArgumentList $argList
    $s.Pid = $p.Id; $s.PidStart = $p.StartTime.ToString('o'); $s.Runs = $n
    $s.LastStart = (Get-Date).ToString('o'); $s.Status = 'running'; $s.LastOut = $outPath
    Save-State $s
    Write-Log "실행 $n 시작 (PID $($p.Id), $(if ($s.SessionId) { "resume $($s.SessionId)" } else { '새 세션' }))"
    return $p
}

function Find-SessionId([string]$outPath) {
    if (-not (Test-Path $outPath)) { return $null }
    $m = [regex]::Match((Get-Content $outPath -Raw -Encoding utf8), '"thread_id"\s*:\s*"([0-9a-fA-F-]{36})"')
    if ($m.Success) { return $m.Groups[1].Value }
    return $null
}

function Show-Limits($rl) {
    if (-not $rl) { return '한도 기록 없음' }
    '5시간 {0}% (초기화 {1:MM-dd HH:mm}) · 주간 {2}% (초기화 {3:MM-dd HH:mm}) · 기록 {4:MM-dd HH:mm}' -f `
        $rl.PrimaryPct, (ConvertFrom-Epoch $rl.PrimaryResetsAt), $rl.WeeklyPct, (ConvertFrom-Epoch $rl.WeeklyResetsAt), $rl.Ts
}

# ---------------- 동작 ----------------
New-Item -ItemType Directory -Force -Path $stateDir | Out-Null

switch ($Action) {

'Setup' {
    if (-not (Test-Path -LiteralPath $GoalFile)) { throw "목표 파일이 없다: $GoalFile" }
    if (-not $codexJs -or -not (Test-Path -LiteralPath $codexJs -PathType Leaf)) { throw "codex.js 가 없다 (-CodexJs 로 지정): $codexJs" }
    $codexJs = (Resolve-Path -LiteralPath $codexJs).Path
    if (-not (Test-Path -LiteralPath $WorkDir)) { throw "작업 폴더가 없다: $WorkDir" }
    $WorkDir = (Resolve-Path -LiteralPath $WorkDir).Path
    $old = Get-State
    if ($old -and $old.Status -eq 'running' -and (Test-RunAlive $old)) { throw "이미 실행 중 (PID $($old.Pid)) — Remove -Force 먼저" }
    $rl = Get-RateLimits
    if (-not $rl) { throw 'Codex 세션 기록에서 한도를 못 찾음 — Codex 를 한 번 쓴 뒤 다시' }
    $s = [pscustomobject]@{
        Id = $Id; Status = 'waiting'; Reason = ''; SessionId = $null; Pid = $null; PidStart = $null
        Runs = 0; LastStart = $null; LastOut = $null
        BaseWeeklyPct = $rl.WeeklyPct; LastWeeklyPct = $rl.WeeklyPct; WeeklyResetsAt = $rl.WeeklyResetsAt
        Created = (Get-Date).ToString('o')
        GoalFile = $GoalFile; ProgressFile = $ProgressFile; DoneMarker = $DoneMarker; StopMarker = $StopMarker
        WorkDir = $WorkDir; CodexJs = $codexJs
    }
    Save-State $s
    Write-Log "기준선: $(Show-Limits $rl)"
    if ($DryRun -or $NoTask) { Write-Log '예약 작업 만들기 건너뜀 (DryRun/NoTask)'; break }
    $pwsh = (Get-Command pwsh -ErrorAction Stop).Source
    $act = New-ScheduledTaskAction -Execute $pwsh -WorkingDirectory $WorkDir `
        -Argument ('-NoProfile -WindowStyle Hidden -ExecutionPolicy Bypass -File "{0}" -Action Tick -Id {1} -StateRoot "{2}"' -f $PSCommandPath, $Id, $StateRoot)
    $trg = New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) `
        -RepetitionInterval (New-TimeSpan -Minutes $IntervalMinutes) -RepetitionDuration (New-TimeSpan -Days 3)
    $set = New-ScheduledTaskSettingsSet -MultipleInstances IgnoreNew -StartWhenAvailable `
        -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Hours 12)
    $prn = New-ScheduledTaskPrincipal -UserId "$env:USERDOMAIN\$env:USERNAME" -LogonType Interactive -RunLevel Limited
    Register-ScheduledTask -TaskName $taskName -Action $act -Trigger $trg -Settings $set -Principal $prn -Force | Out-Null
    Write-Log "예약 작업 만듦: $taskName (1분 뒤 첫 실행, ${IntervalMinutes}분마다, 3일 뒤 자동 만료)"
}

'Status' {
    $s = Get-State
    if (-not $s) { 'Setup 전'; break }
    $s | Format-List Id, Status, Reason, SessionId, Pid, Runs, LastStart, BaseWeeklyPct, LastWeeklyPct, @{n='WeeklyResets';e={ConvertFrom-Epoch $_.WeeklyResetsAt}}
    "실행 중: $(Test-RunAlive $s)"
    "최근 한도: $(Show-Limits (Get-RateLimits))"
    $t = Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue
    "예약 작업: $(if ($t) { $t.State } else { '없음' })"
    if (Test-Path $logPath) { '--- 최근 기록'; Get-Content $logPath -Tail 8 -Encoding utf8 }
}

'Remove' {
    $s = Get-State
    if ($s -and (Test-RunAlive $s)) {
        if ($Force) { Stop-OurRun $s } else { Write-Log "Codex 실행 중 (PID $($s.Pid)) — 그대로 둠. 끄려면 -Force" }
    }
    if (Get-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue) {
        Unregister-ScheduledTask -TaskName $taskName -Confirm:$false
        Write-Log "예약 작업 지움: $taskName"
    }
    if ($s -and $s.Status -notin 'done', 'stopped') { $s.Status = 'stopped'; $s.Reason = '사용자가 Remove'; Save-State $s }
}

'Tick' {
    $mutex = New-Object System.Threading.Mutex($false, "Local\CodexGoal-$Id")
    if (-not $mutex.WaitOne(0)) { Write-Host '다른 Tick 이 돌고 있음'; break }
    try {
        $s = Get-State
        if (-not $s) { Write-Log 'Setup 전 — 아무것도 안 함'; break }
        # 예약 작업은 -Id 만 넘기므로, Setup 때 정한 파일·표시를 상태에서 가져온다
        if ($s.GoalFile) { $GoalFile = $s.GoalFile }
        if ($s.ProgressFile) { $ProgressFile = $s.ProgressFile }
        if ($s.DoneMarker) { $DoneMarker = $s.DoneMarker }
        if ($s.StopMarker) { $StopMarker = $s.StopMarker }
        if ($s.PSObject.Properties['WorkDir'] -and $s.WorkDir) { $WorkDir = $s.WorkDir }
        if ($s.PSObject.Properties['CodexJs'] -and $s.CodexJs) { $codexJs = $s.CodexJs }
        if ($s.Status -in 'done', 'stopped') { Write-Log "이미 $($s.Status) — 아무것도 안 함"; Disable-OurTask; break }

        $rl = Get-RateLimits
        if (Test-WeeklyReset $rl $s) { Stop-OurRun $s; Set-Final $s 'stopped' "주간 한도 초기화 감지 ($(Show-Limits $rl))"; break }
        if ($rl -and $rl.WeeklyPct -gt [double]$s.LastWeeklyPct) { $s.LastWeeklyPct = $rl.WeeklyPct; Save-State $s }

        if (Test-RunAlive $s) { Write-Log "실행 중 (PID $($s.Pid)) — 기다림"; break }
        if (-not $s.SessionId -and $s.LastOut) { $s.SessionId = Find-SessionId $s.LastOut; Save-State $s }
        if (Test-ProgressMarker $StopMarker) { Set-Final $s 'stopped' "진행 기록에 '$StopMarker' — Codex 가 스스로 멈춤"; break }
        if (Test-ProgressMarker $DoneMarker) { Set-Final $s 'done' "진행 기록에 '$DoneMarker' — 끝"; break }
        if ([int]$s.Runs -ge $MaxRuns) { Set-Final $s 'stopped' "실행 횟수 한도 $MaxRuns 회"; break }
        if ($s.LastStart -and ((Get-Date) - [datetime]$s.LastStart).TotalMinutes -lt $MinGapMinutes) { Write-Log "직전 시작 ${MinGapMinutes}분 안 — 기다림"; break }
        if ($rl -and $rl.PrimaryPct -ge $PrimaryBlockPct -and (Get-Date) -lt (ConvertFrom-Epoch $rl.PrimaryResetsAt).AddMinutes(1)) {
            Write-Log "5시간 한도 대기 ($(Show-Limits $rl))"; break
        }

        if ($DryRun) { Write-Log "(DryRun) 여기서 확인 호출 → 시작/재개 했을 것. $(Show-Limits $rl)"; break }

        # 시작 전 확인 호출로 최신 한도 받기
        $before = Get-Date
        if (-not (Invoke-Probe)) { break }
        $rl2 = Get-RateLimits
        if (-not $rl2 -or $rl2.Ts -lt $before.AddMinutes(-1)) { Write-Log '확인 호출 뒤에도 새 한도 기록 없음 — 이번엔 시작 안 함'; break }
        Write-Log "확인: $(Show-Limits $rl2)"
        if (Test-WeeklyReset $rl2 $s) { Set-Final $s 'stopped' "주간 한도 초기화 감지 ($(Show-Limits $rl2))"; break }
        if ($rl2.WeeklyPct -gt [double]$s.LastWeeklyPct) { $s.LastWeeklyPct = $rl2.WeeklyPct }
        if ($rl2.PrimaryPct -ge $PrimaryBlockPct) { Save-State $s; Write-Log '5시간 한도 아직 — 기다림'; break }

        $p = Start-OurRun $s
        # 끝날 때까지 5분마다 한도 감시 (이 Tick 이 도는 동안 다음 Tick 은 IgnoreNew 로 건너뜀)
        while (-not $p.WaitForExit(300000)) {
            if (-not $s.SessionId) { $s.SessionId = Find-SessionId $s.LastOut; if ($s.SessionId) { Save-State $s; Write-Log "세션 ID $($s.SessionId)" } }
            $rl3 = Get-RateLimits
            if (Test-WeeklyReset $rl3 $s) { Stop-OurRun $s; Set-Final $s 'stopped' "실행 중 주간 한도 초기화 감지 ($(Show-Limits $rl3))"; break }
            if ($rl3 -and $rl3.WeeklyPct -gt [double]$s.LastWeeklyPct) { $s.LastWeeklyPct = $rl3.WeeklyPct; Save-State $s }
        }
        if ($s.Status -eq 'stopped') { break }
        if (-not $s.SessionId) { $s.SessionId = Find-SessionId $s.LastOut }
        $s.Pid = $null; $s.PidStart = $null; $s.Status = 'waiting'
        Save-State $s
        Write-Log "실행 $($s.Runs) 끝 (종료 코드 $($p.ExitCode)) · $(Show-Limits (Get-RateLimits))"
        if (Test-ProgressMarker $StopMarker) { Set-Final $s 'stopped' "진행 기록에 '$StopMarker'" }
        elseif (Test-ProgressMarker $DoneMarker) { Set-Final $s 'done' "진행 기록에 '$DoneMarker' — 끝" }
    } finally {
        $mutex.ReleaseMutex(); $mutex.Dispose()
    }
}
}
