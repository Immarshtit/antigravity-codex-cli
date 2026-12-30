<#
.SYNOPSIS
  Worker improvement loop: a cheap "maker" model drafts -> a different "critic" model grades
  -> only the failed checks are fixed, for at most N rounds (default 3, max 5).

.DESCRIPTION
  - Maker and critic must be different models (refused unless -AllowSameModel).
  - The finish condition is the `checks` list in the spec JSON (mechanical checks + critic verdicts).
    Spec shape, ranges and regexes are all validated before any model call.
  - Model auto-selection: if -LocalModel is given and its health URL answers, the local model
    makes and DeepSeek grades; otherwise DeepSeek makes and GLM-5.3-Flash grades.
    The script never starts or switches model servers itself.
  - Secrets: for external models only git-tracked source files are sent (-AllowUntracked / local_only
    are the exceptions). Deny-listed paths are checked on the final path (8.3 names, junctions and
    symlinks resolved); sources, task, checks, the assembled prompt and model replies are all
    pattern-scanned for secret-looking strings.
  - Exit codes: 0 pass / 1 not passed within N rounds / 2 refused before start /
    3 runtime error (omp failure, timeout, API error, secret-looking reply)
  - Raw logs: <LogRoot>\<id>-<time>-<4 chars>\ ; report: <ReportDir>\<id>-worker-loop.md (-2, -3 ... if it exists)
  - A pass is not final approval: a human or a stronger model must review the result against the sources.
  Usage: README.md in this folder.
  Requires: omp (oh-my-pi style agent CLI) with providers configured in ~/.omp/agent/models.yml.
#>
param(
  [Parameter(Mandatory = $true)][string]$Spec,
  [string]$Maker = 'auto',
  [string]$Critic = 'auto',
  [int]$MaxRounds = 0,
  [int]$TimeoutSec = 600,
  # Base folder for relative `sources` paths (default: current directory)
  [string]$BaseDir = (Get-Location).Path,
  # Where raw prompts/replies and the report are written
  [string]$LogRoot = '',
  [string]$ReportDir = '',
  # Optional local model (omp model id, e.g. "local/qwen3-8b") and its health endpoint
  [string]$LocalModel = '',
  [string]$LocalHealthUrl = 'http://127.0.0.1:8080/health',
  # Extra deny-listed file names / wildcard paths (added to the built-in generic list)
  [string[]]$ExtraDenyName = @(),
  [string[]]$ExtraDenyLike = @(),
  [switch]$AllowSameModel,
  [switch]$AllowUntracked,
  [switch]$NoReport,
  [switch]$DryRun,
  # For tests: a fake omp to exercise timeout/error handling
  [string]$OmpPath = '',
  [string]$OmpArgsOverride = ''
)
$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding $false } catch { }
$Utf8 = New-Object Text.UTF8Encoding $false

if (-not (Test-Path -LiteralPath $BaseDir -PathType Container)) { Write-Host "[거부] BaseDir 없음: $BaseDir" -ForegroundColor Red; exit 2 }
$root = (Resolve-Path -LiteralPath $BaseDir).Path.TrimEnd('\')
if (-not $LogRoot)   { $LogRoot   = Join-Path $root 'logs\worker-loop' }
if (-not $ReportDir) { $ReportDir = Join-Path $root 'reports' }
$ompDefault = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'omp\omp.exe' } else { 'omp' }
$omp  = if ($OmpPath) { $OmpPath } else { $ompDefault }
$Deep = 'opencode-go/deepseek-v4.1-flash'
$Glm  = 'opencode-go/glm-5.3-flash'
$MaxSourceChars = 200000

function Stop-Loop([string]$msg) { Write-Host "[거부] $msg" -ForegroundColor Red; exit 2 }
function Get-Type($v) { if ($null -eq $v) { 'null' } else { $v.GetType().Name } }
function Test-Int($v) { $v -is [int] -or $v -is [long] }

# ---------- 최종 경로 (8.3 이름·정션·심볼릭 링크 해제) ----------
if (-not ('WlPath' -as [type])) {
  Add-Type -TypeDefinition @'
using System; using System.IO; using System.Text; using System.Runtime.InteropServices; using Microsoft.Win32.SafeHandles;
public static class WlPath {
  [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
  static extern uint GetFinalPathNameByHandleW(SafeFileHandle h, StringBuilder buf, uint len, uint flags);
  public static string Final(string path) {
    using (var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete)) {
      var sb = new StringBuilder(2048);
      uint n = GetFinalPathNameByHandleW(fs.SafeFileHandle, sb, (uint)sb.Capacity, 0);
      if (n == 0 || n >= sb.Capacity) throw new IOException("final path");
      string s = sb.ToString();
      if (s.StartsWith(@"\\?\UNC\")) return @"\\" + s.Substring(8);
      if (s.StartsWith(@"\\?\")) return s.Substring(4);
      return s;
    }
  }
}
'@
}

# ---------- 비밀값 막기 ----------
# Generic deny list. Add your project's plain-text secret files with -ExtraDenyName / -ExtraDenyLike.
$denyName = @('token.txt','.credentials.yaml','.credentials.json','credentials.json','.env','auth.json',
              'oauth_creds.json','google_accounts.json','.netrc','.npmrc','.pypirc','id_rsa','id_ed25519','id_ecdsa') + $ExtraDenyName
$denyLike = @('*.pem','*.key','*.crt','*.pfx','*.p12','*token*.txt','*credentials*','*\.omp\*','*\.codex\*','*\.ssh\*',
              '*\.gnupg\*','*\.aws\*','*\.gemini\antigravity\*','*\.gemini\oauth_creds*','*\.gemini\google_accounts*','*\.claude\.credentials*') + $ExtraDenyLike
$secretRx = @(
  @{ n = 'OpenAI·Anthropic 계열 키'; rx = 'sk-[A-Za-z0-9_\-]{20,}' },
  @{ n = 'AWS 키';                   rx = 'AKIA[0-9A-Z]{16}' },
  @{ n = 'GitHub 토큰';              rx = 'gh[pousr]_[A-Za-z0-9]{30,}' },
  @{ n = 'Slack 토큰';               rx = 'xox[abpr]-[A-Za-z0-9\-]{10,}' },
  @{ n = '개인 키';                  rx = '-----BEGIN [A-Z ]*PRIVATE KEY-----' },
  @{ n = 'Google 키';                rx = 'AIza[0-9A-Za-z_\-]{30,}' },
  @{ n = 'Bearer 토큰';              rx = '(?i)\bBearer\s+[A-Za-z0-9_\-\.+/=]{12,}' },
  @{ n = 'JWT';                      rx = 'eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}' },
  @{ n = 'Discord 웹훅';             rx = '(?i)discord(app)?\.com/api/webhooks/\d+/[A-Za-z0-9_\-]{20,}' }
)
# "키 = 값" 모양. 값이 환경 변수 이름·자리표시자면 문서 예시로 보고 넘어간다
$assignRx = '(?i)(?<k>[\w\-]*(api[_-]?key|secret|password|passwd|pwd|token)[\w\-]*)["'']?\s*[:=]\s*["'']?(?<v>[^\s"''`,;)}\]]{8,})'
function Find-Secret([string]$text) {
  $n = 0
  foreach ($line in ($text -split "`r?`n")) {
    $n++
    foreach ($s in $secretRx) { if ($line -match $s.rx) { return "$n 째 줄 ($($s.n) 모양)" } }
    foreach ($m in [regex]::Matches($line, $assignRx)) {
      $k = $m.Groups['k'].Value; $v = $m.Groups['v'].Value
      if ($k -match '(?i)(_?env|_?file|tokens|tokenizer|_?name|_?path|_?url)$') { continue }   # tokenFile·api_key_env 등
      if ($v -match '^\[[A-Za-z_][\w\.]*$|^[A-Za-z_][\w\.]*\(|::') { continue }             # 코드 식 ([Environment]::…, readToken(…), String::from…)
      if ($v -cmatch '^[A-Z][A-Z0-9]*_[A-Z0-9_]*$') { continue }                  # 환경 변수 이름
      if ($v -match '^(<.*>|\.\.\.|…|x{3,}|\*{3,}|\$env:\w+|%\w+%|\$\{\w+\}|\$\w+|\{\{.*\}\})$') { continue }  # 자리표시자
      if ($v -match '^[a-z_]+\.[a-z_]+$') { continue }                             # 필드 경로 (config.token 등)
      return "$n 째 줄 ('$k = …' 대입 모양)"
    }
  }
  return $null
}
function Assert-NoSecret([string]$text, [string]$where) {
  $hit = Find-Secret $text
  if ($hit) { Stop-Loop "$where $hit — 값은 표시하지 않음. 빼고 다시" }
}
function Test-DeniedPath([string]$p) {
  $name = Split-Path $p -Leaf
  if ($name -match '(?i)^\.env(?!(?:\.(?:example|sample|template))$)') { return $true }
  if ($denyName -contains $name) { return $true }
  foreach ($pat in $denyLike) { if ($p -like $pat -or $name -like $pat) { return $true } }
  return $false
}
function Resolve-Checked([string]$p, [string]$what, [string]$base = $root) {
  $full = if ([IO.Path]::IsPathRooted($p)) { $p } else { Join-Path $base $p }
  if (-not (Test-Path -LiteralPath $full -PathType Leaf)) { Stop-Loop "$what 파일 없음: $p" }
  $req = (Resolve-Path -LiteralPath $full).Path
  try { $final = [WlPath]::Final($req) } catch { Stop-Loop "$what 의 실제 경로를 확인하지 못함: $p" }
  if ((Test-DeniedPath $req) -or (Test-DeniedPath $final)) { Stop-Loop "비밀값 경로는 넘기지 않음: $p" }
  return $final
}
function Test-GitTracked([string]$final) {
  $ErrorActionPreference = 'Continue'   # PS 5.1: 외부 명령의 stderr 가 예외로 바뀌지 않게
  $dir = Split-Path $final -Parent
  $top = & git -C $dir rev-parse --show-toplevel 2>$null
  if ($LASTEXITCODE -ne 0 -or -not $top) { return $false }
  $top = ($top | Select-Object -First 1).Replace('/', '\')
  if (-not $final.StartsWith($top, [StringComparison]::OrdinalIgnoreCase)) { return $false }
  $rel = $final.Substring($top.Length).TrimStart('\').Replace('\', '/')
  & git -C $top ls-files --error-unmatch -- $rel 2>$null | Out-Null
  return ($LASTEXITCODE -eq 0)
}

# ---------- 스펙 읽기·검증 ----------
if ($MaxRounds -lt 0) { Stop-Loop "-MaxRounds 는 0(스펙 값) 또는 1~5" }
if ($TimeoutSec -lt 10 -or $TimeoutSec -gt 3600) { Stop-Loop "-TimeoutSec 는 10~3600" }
$specFinal = Resolve-Checked $Spec '스펙' (Get-Location).Path
try { $s = [IO.File]::ReadAllText($specFinal, $Utf8) | ConvertFrom-Json } catch { Stop-Loop "스펙 JSON 해석 실패 (형식 오류 — 내용은 표시하지 않음)" }
if ($s -isnot [pscustomobject]) { Stop-Loop "스펙 최상위는 JSON 객체여야 함" }
if ($s.id -isnot [string] -or $s.id.Length -gt 60 -or $s.id -notmatch '^[\w\-가-힣]+$') { Stop-Loop "스펙 id 는 60자 이하 문자열 (글자·숫자·_·- 만)" }
if ($s.task -isnot [string] -or -not $s.task.Trim()) { Stop-Loop "스펙 task (지시문) 는 비어 있지 않은 문자열" }
if ($null -ne $s.local_only -and $s.local_only -isnot [bool]) { Stop-Loop "local_only 는 true/false" }
$localOnly = [bool]($s.local_only -eq $true)
if ($null -ne $s.max_rounds -and (-not (Test-Int $s.max_rounds) -or $s.max_rounds -lt 1 -or $s.max_rounds -gt 5)) { Stop-Loop "max_rounds 는 1~5 정수" }
if ($MaxRounds -eq 0) { $MaxRounds = if ($null -ne $s.max_rounds) { [int]$s.max_rounds } else { 3 } }
if ($MaxRounds -gt 5) { Stop-Loop "회차는 5 이하 (끝없는 반복 방지)" }
if ($null -ne $s.sources -and $s.sources -isnot [array] -and $s.sources -isnot [string]) { Stop-Loop "sources 는 경로 문자열 목록" }

$checks = @($s.checks)
if ($null -eq $s.checks -or $checks.Count -eq 0) { Stop-Loop "checks 가 없음 — 끝 조건 없이는 시작하지 않는다" }
$knownTypes = 'count','max_line_len','include','exclude','only_lines','max_chars','critic'
$seen = @{}; $rxCache = @{}
foreach ($c in $checks) {
  if ($c -isnot [pscustomobject]) { Stop-Loop "check 는 JSON 객체여야 함" }
  if ($c.id -isnot [string] -or $c.id -notmatch '^[\w\-]{1,20}$') { Stop-Loop "check id 는 20자 이하 문자열 (글자·숫자·_·-)" }
  if ($seen.ContainsKey($c.id)) { Stop-Loop "check id 중복: $($c.id)" }
  $seen[$c.id] = 1
  if ($knownTypes -notcontains $c.type) { Stop-Loop "모르는 check type ($($c.id)). 쓸 수 있는 것: $($knownTypes -join ', ')" }
  if ($null -ne $c.desc -and $c.desc -isnot [string]) { Stop-Loop "desc 는 문자열 ($($c.id))" }
  switch ($c.type) {
    'critic' { if ($c.text -isnot [string] -or -not $c.text.Trim()) { Stop-Loop "critic check 의 text 는 비어 있지 않은 문자열 ($($c.id))" } }
    { $_ -in 'count','max_line_len','only_lines' } {
      if ($c.pattern -isnot [string] -or -not $c.pattern) { Stop-Loop "$($c.type) check 의 pattern 은 비어 있지 않은 문자열 ($($c.id))" }
      try { $rxCache[$c.id] = New-Object Text.RegularExpressions.Regex ($c.pattern, [Text.RegularExpressions.RegexOptions]::IgnoreCase, [TimeSpan]::FromSeconds(1)) }
      catch { Stop-Loop "정규식 오류 ($($c.id)) — 호출 전에 고칠 것" }
    }
    'count' {
      if ($null -eq $c.min -and $null -eq $c.max) { Stop-Loop "count check 에 min·max 중 하나는 있어야 함 ($($c.id))" }
      foreach ($k in 'min','max') { if ($null -ne $c.$k -and (-not (Test-Int $c.$k) -or $c.$k -lt 0)) { Stop-Loop "count 의 $k 는 0 이상 정수 ($($c.id))" } }
      if ($null -ne $c.min -and $null -ne $c.max -and $c.min -gt $c.max) { Stop-Loop "count 의 min 이 max 보다 큼 ($($c.id))" }
    }
    { $_ -in 'max_line_len','max_chars' } { if (-not (Test-Int $c.max) -or $c.max -lt 1) { Stop-Loop "$($c.type) 의 max 는 1 이상 정수 ($($c.id))" } }
    { $_ -in 'include','exclude' } {
      $w = @($c.words)
      if ($null -eq $c.words -or $w.Count -eq 0) { Stop-Loop "$($c.type) check 의 words 가 없음 ($($c.id))" }
      foreach ($x in $w) { if ($x -isnot [string] -or $x -eq '') { Stop-Loop "$($c.type) 의 words 에 빈 값·문자열 아닌 값 ($($c.id))" } }
    }
  }
  # checks 의 모든 글자도 밖으로 나간다 (비평 기준·실패 사유) → 같이 검사
  Assert-NoSecret ((@($c.text, $c.desc, $c.pattern) + @($c.words)) -join "`n") "check $($c.id)"
}
$criticChecks = @($checks | Where-Object { $_.type -eq 'critic' })
$mechChecks   = @($checks | Where-Object { $_.type -ne 'critic' })
Assert-NoSecret ([string]$s.task) '지시문(task)'

# ---------- 모델 고르기 ----------
function Test-LocalReady {
  if (-not $LocalModel) { return $false }
  try { $u = [Uri]$LocalHealthUrl } catch { return $false }
  if ($u.Host -notin '127.0.0.1', 'localhost', '[::1]', '::1') { return $false }   # 로컬 모델은 루프백만
  $c = New-Object Net.Sockets.TcpClient
  try { $ar = $c.BeginConnect($u.Host.Trim('[', ']'), $u.Port, $null, $null); if (-not ($ar.AsyncWaitHandle.WaitOne(700) -and $c.Connected)) { return $false } }
  catch { return $false } finally { $c.Close() }
  try {
    $req = [Net.HttpWebRequest]::Create($u); $req.Timeout = 2000
    $req.Proxy = $null; $req.AllowAutoRedirect = $false
    $resp = $req.GetResponse()
    try { return ([int]$resp.StatusCode -eq 200) } finally { $resp.Close() }
  } catch [Net.WebException] {
    if ($_.Exception.Response) { $code = [int]$_.Exception.Response.StatusCode; return ($code -lt 500) }   # 401 등 = 떠 있음, 503 = 로딩 중
    return $false
  } catch { return $false }
}
function Test-LocalLoopback([string]$provider) {
  $f = Join-Path $HOME '.omp\agent\models.yml'
  if (-not (Test-Path -LiteralPath $f)) { return $false }
  # 공급자 머리줄과 baseUrl 줄만 꺼낸다 (키 줄은 꺼내지 않음)
  $cur = ''; $url = ''
  foreach ($m in (Select-String -LiteralPath $f -Encoding UTF8 -Pattern '^\s{2}[\w\-]+:\s*$', '^\s+baseUrl:\s*(\S+)')) {
    if ($m.Line -match '^\s{2}([\w\-]+):\s*$') { $cur = $Matches[1] }
    elseif ($cur -eq $provider -and $m.Line -match 'baseUrl:\s*(\S+)') { $url = $Matches[1].Trim('"', "'") }
  }
  return ($url -match '^https?://(127\.0\.0\.1|localhost|\[::1\])(:\d+)?(/|$)')
}
$localProvider = if ($LocalModel -match '^([\w\-]+)/') { $Matches[1] } else { '' }
if ($LocalModel -and -not $localProvider) { Stop-Loop "-LocalModel 은 '<공급자>/<모델>' 모양이어야 함: $LocalModel" }
$localUp = Test-LocalReady
if ($localOnly -and -not $LocalModel) { Stop-Loop "local_only 스펙인데 -LocalModel 이 없음" }
if ($Maker -eq 'auto')  { $Maker  = if ($localOnly -or $localUp) { $LocalModel } else { $Deep } }
if ($Critic -eq 'auto') { $Critic = if ($localOnly) { $LocalModel } elseif ($Maker -eq $Deep) { $Glm } else { $Deep } }
$external = $false
foreach ($m in @($Maker, $Critic)) {
  if ($localProvider -and $m -like "$localProvider/*") {
    if (-not $localUp) { Stop-Loop "로컬 모델 서버($LocalHealthUrl)가 응답하지 않음 — $m 을 쓸 수 없다. 이 스크립트는 서버를 켜지 않는다" }
    if (-not (Test-LocalLoopback $localProvider)) { Stop-Loop "omp 설정의 '$localProvider' 공급자 주소가 루프백(127.0.0.1)인지 확인하지 못함 — 로컬 전용으로 볼 수 없다" }
  } else {
    $external = $true
    if ($localOnly) { Stop-Loop "local_only 스펙인데 밖으로 나가는 모델 지정: $m" }
  }
}
if ($Maker -eq $Critic -and $criticChecks.Count -gt 0 -and -not $AllowSameModel) {
  Stop-Loop "만드는 모델과 채점 모델이 같음 ($Maker). 자기 채점은 편을 든다 — 다른 모델을 주거나, 알고 쓰려면 -AllowSameModel"
}
if (-not $OmpPath -and -not (Test-Path -LiteralPath $omp)) { Stop-Loop "omp 없음: $omp" }

# ---------- 원문 읽기 ----------
$srcText = ''; $i = 0
foreach ($p in @($s.sources)) {
  if ($null -eq $p) { continue }
  if ($p -isnot [string] -or -not $p) { Stop-Loop "sources 에 빈 값·문자열 아닌 값" }
  $i++
  $final = Resolve-Checked $p "원문 $i"
  if ($external -and -not $AllowUntracked -and -not (Test-GitTracked $final)) {
    Stop-Loop "원문 $i 가 git 추적 파일이 아님 — 외부 모델에는 추적 파일만 보낸다. 꼭 보내야 하면 -AllowUntracked (비밀값 검사는 그대로)"
  }
  $t = [IO.File]::ReadAllText($final, $Utf8)
  Assert-NoSecret $t "원문 $i"
  $alias = if ($final.StartsWith("$root\", [StringComparison]::OrdinalIgnoreCase)) { $final.Substring($root.Length + 1) } else { "원문$i\" + (Split-Path $final -Leaf) }
  $srcText += "`n[원문: $alias]`n$t`n"
}
if ($srcText.Length -gt $MaxSourceChars) { Stop-Loop "원문이 너무 김 ($($srcText.Length)자 > $MaxSourceChars). 나눠서" }

$runId  = (Get-Date -Format 'yyyyMMdd-HHmmss') + '-' + ([guid]::NewGuid().ToString('N').Substring(0, 4))
$logDir = Join-Path $LogRoot "$($s.id)-$runId"
Write-Host "스펙 $($s.id) · 만들기 $Maker · 채점 $Critic · 최대 $MaxRounds 회 · 기한 호출당 $TimeoutSec 초 · 검사 기계 $($mechChecks.Count)/비평 $($criticChecks.Count) · 로컬 모델 $(if ($localUp) {$LocalModel} elseif ($LocalModel) {'꺼짐'} else {'없음'})"
if ($DryRun) { Write-Host "DryRun — 호출하지 않음"; exit 0 }
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
[IO.File]::WriteAllText((Join-Path $logDir 'override.yml'), "disabledExtensions:`n  - `"mcp:rea`"`n", $Utf8)

# ---------- 호출 (기한·종료 코드·stopReason 확인) ----------
function Invoke-Omp([string]$model, [string]$prompt, [string]$tag) {
  $ErrorActionPreference = 'Continue'   # throw 는 그대로 멈춘다. taskkill 의 stderr 만 예외로 바뀌지 않게
  $hit = Find-Secret $prompt
  if ($hit) { throw "보내려던 프롬프트($tag)의 $hit — 보내지 않음" }
  [IO.File]::WriteAllText((Join-Path $logDir "$tag.prompt.txt"), $prompt, $Utf8)
  $psi = New-Object Diagnostics.ProcessStartInfo
  $psi.FileName = $omp
  $psi.Arguments = if ($OmpArgsOverride) { $OmpArgsOverride } else {
    '-p --no-session --no-tools --no-context-files --no-rules --no-skills --no-extensions --config "' + (Join-Path $logDir 'override.yml') + '" --mode json --model "' + $model + '"' }
  $psi.UseShellExecute = $false; $psi.CreateNoWindow = $true
  $psi.RedirectStandardInput = $true; $psi.RedirectStandardOutput = $true; $psi.RedirectStandardError = $true
  $psi.StandardOutputEncoding = $Utf8; $psi.StandardErrorEncoding = $Utf8
  $sw = [Diagnostics.Stopwatch]::StartNew()
  $p = [Diagnostics.Process]::Start($psi)
  $outTask = $p.StandardOutput.ReadToEndAsync(); $errTask = $p.StandardError.ReadToEndAsync()
  # 표준 입력은 비동기로 쓴다 — 자식이 입력을 안 읽으면 파이프가 차서 쓰기가 멈출 수 있으므로 같은 기한 안에서만 기다린다
  $b = $Utf8.GetBytes($prompt)
  $wt = $p.StandardInput.BaseStream.WriteAsync($b, 0, $b.Length)
  $ms = [int]($TimeoutSec * 1000)
  $wrote = $false; try { $wrote = $wt.Wait($ms) } catch { }
  if ($wrote) { try { $p.StandardInput.Close() } catch { } }
  $left = [Math]::Max(1, $ms - [int]$sw.ElapsedMilliseconds)
  if (-not $p.WaitForExit($left)) {
    & taskkill.exe /PID $p.Id /T /F 2>$null | Out-Null
    throw "$tag : 기한 $TimeoutSec 초 초과 — 프로세스 정리함"
  }
  $p.WaitForExit()
  $sw.Stop()
  $out = $outTask.Result; $err = $errTask.Result
  [IO.File]::WriteAllText((Join-Path $logDir "$tag.jsonl"), $out, $Utf8)
  if ($err) { [IO.File]::WriteAllText((Join-Path $logDir "$tag.stderr.txt"), $err, $Utf8) }
  if ($p.ExitCode -ne 0) { throw "$tag : omp 종료 코드 $($p.ExitCode) (기록 $tag.stderr.txt)" }
  $end = @($out -split "`r?`n" | Where-Object { $_ -like '*"type":"message_end"*' -and $_ -like '*"role":"assistant"*' }) | Select-Object -Last 1
  if (-not $end) { throw "$tag : 모델 응답 없음" }
  try { $m = ($end | ConvertFrom-Json).message } catch { throw "$tag : 응답 JSON 해석 실패" }
  if ($m.stopReason -in 'error', 'aborted' -or $m.errorMessage) { throw "$tag : API 오류 (stopReason=$($m.stopReason))" }
  $text = (@($m.content | Where-Object { $_.type -eq 'text' } | ForEach-Object { $_.text }) -join '').Trim()
  if (-not $text) { throw "$tag : 빈 응답" }
  $hit = Find-Secret $text
  if ($hit) { throw "$tag : 모델 응답의 $hit — 보고서에 싣지 않음" }
  $cost = 0.0; if ($m.usage -and $m.usage.cost) { $cost = [double]$m.usage.cost.total }
  [pscustomobject]@{ Text = $text; In = [int]$m.usage.input; Out = [int]$m.usage.output; Cost = $cost; Sec = [math]::Round($sw.Elapsed.TotalSeconds, 1); Stop = $m.stopReason }
}

# ---------- 기계 검사 ----------
function Test-Mech([string]$t) {
  $lines = @($t -split "`r?`n")
  $r = [ordered]@{}
  foreach ($c in $mechChecks) {
    $desc = if ($c.desc) { $c.desc } else { $c.type }
    $rx = $rxCache[$c.id]
    switch ($c.type) {
      'count' {
        $n = @($lines | Where-Object { $rx.IsMatch($_) }).Count
        $ok = $true; if ($null -ne $c.min -and $n -lt $c.min) { $ok = $false }; if ($null -ne $c.max -and $n -gt $c.max) { $ok = $false }
        $r[$c.id] = @{ pass = $ok; desc = $desc; note = "맞는 줄 $n 개 (기준 $($c.min)~$($c.max))" } }
      'max_line_len' {
        $bad = @($lines | Where-Object { $rx.IsMatch($_) -and $_.Trim().Length -gt $c.max })
        $r[$c.id] = @{ pass = ($bad.Count -eq 0); desc = $desc; note = "$($c.max)자 넘는 줄 $($bad.Count)개" } }
      'include' {
        $miss = @($c.words | Where-Object { $t.IndexOf([string]$_, [StringComparison]::Ordinal) -lt 0 })
        $r[$c.id] = @{ pass = ($miss.Count -eq 0); desc = $desc; note = $(if ($miss) { '빠짐: ' + ($miss -join ', ') } else { '모두 있음' }) } }
      'exclude' {
        $hit = @($c.words | Where-Object { $t.IndexOf([string]$_, [StringComparison]::Ordinal) -ge 0 })
        $r[$c.id] = @{ pass = ($hit.Count -eq 0); desc = $desc; note = $(if ($hit) { '들어 있음: ' + ($hit -join ', ') } else { '없음' }) } }
      'only_lines' {
        $other = @($lines | Where-Object { $_.Trim() -ne '' -and -not $rx.IsMatch($_) })
        $r[$c.id] = @{ pass = ($other.Count -eq 0); desc = $desc; note = "형식 밖 줄 $($other.Count)개" } }
      'max_chars' {
        $r[$c.id] = @{ pass = ($t.Length -le $c.max); desc = $desc; note = "$($t.Length)자 (기준 $($c.max) 이하)" } }
    }
  }
  $r
}

# 비평 응답에서 JSON 꺼내기: ```json 펜스 먼저, 아니면 중괄호 짝을 맞춰 처음으로 해석되는 객체
function Get-CriticJson([string]$t) {
  $cands = @()
  foreach ($m in [regex]::Matches($t, '(?s)```(?:json)?\s*(\{.*?\})\s*```')) { $cands += $m.Groups[1].Value }
  for ($i = 0; $i -lt $t.Length; $i++) {
    if ($t[$i] -ne '{') { continue }
    $depth = 0; $inStr = $false; $esc = $false
    for ($j = $i; $j -lt $t.Length; $j++) {
      $ch = $t[$j]
      if ($inStr) { if ($esc) { $esc = $false } elseif ($ch -eq '\') { $esc = $true } elseif ($ch -eq '"') { $inStr = $false }; continue }
      if ($ch -eq '"') { $inStr = $true } elseif ($ch -eq '{') { $depth++ } elseif ($ch -eq '}') { $depth--; if ($depth -eq 0) { $cands += $t.Substring($i, $j - $i + 1); break } }
    }
  }
  foreach ($c in $cands) { try { $o = $c | ConvertFrom-Json; if ($o -is [pscustomobject]) { return $o } } catch { } }
  return $null
}

$criticHead = "너는 비평가다. [원문]과 [결과]만 보고 아래 항목을 판정하라. 결과를 만든 과정은 모른다. 사소한 표현 차이는 문제로 보지 마라.`n"
foreach ($c in $criticChecks) { $criticHead += "$($c.id): $($c.text)`n" }
$ids = ($criticChecks | ForEach-Object { "`"$($_.id)`":{`"pass`":true 또는 false,`"issues`":[`"...`"]}" }) -join ','
$criticHead += "JSON 한 개만 출력: {$ids}. pass 는 따옴표 없는 true/false. issues 는 문제 문장과 이유를 짧게.`n$srcText`n[결과]`n"
$task = "$($s.task)`n$srcText"

# ---------- 루프 ----------
$rounds = @(); $prev = $null; $fails = $null; $done = $false; $runError = $null
try {
  for ($r = 1; $r -le $MaxRounds; $r++) {
    $p = if ($r -eq 1) { $task } else { "$task`n[이전 결과]`n$prev`n[고칠 점 — 이 항목만 고치고 나머지는 그대로 둔다]`n$fails" }
    $mk = Invoke-Omp $Maker $p "r$r-maker"
    $prev = $mk.Text
    $judg = Test-Mech $prev
    $cr = $null
    if ($criticChecks.Count -gt 0) {
      $cr = Invoke-Omp $Critic ($criticHead + $prev) "r$r-critic"
      $cj = Get-CriticJson $cr.Text
      foreach ($c in $criticChecks) {
        $v = if ($cj) { $cj.($c.id) } else { $null }
        if ($null -eq $v)                { $judg[$c.id] = @{ pass = $false; desc = "비평: $($c.text)"; note = '비평 JSON 에 이 항목 없음 (FAIL 처리)' } }
        elseif ($v.pass -isnot [bool])   { $judg[$c.id] = @{ pass = $false; desc = "비평: $($c.text)"; note = "pass 가 true/false 가 아님 ($(Get-Type $v.pass)) — FAIL 처리" } }
        else                             { $judg[$c.id] = @{ pass = $v.pass; desc = "비평: $($c.text)"; note = (@($v.issues | Where-Object { $_ -is [string] }) -join ' / ') } }
      }
    }
    $failed = @($judg.Keys | Where-Object { -not $judg[$_].pass })
    $fails = ($failed | ForEach-Object { "- $_ ($($judg[$_].desc)): $($judg[$_].note)" }) -join "`n"
    [IO.File]::WriteAllText((Join-Path $logDir "r$r-output.md"), $prev, $Utf8)
    $rounds += [pscustomobject]@{ Round = $r; Judg = $judg; Maker = $mk; Critic = $cr; Failed = $failed; Output = $prev }
    $cc = if ($cr) { "채점 $($cr.Sec)s `$$([math]::Round($cr.Cost,4))" } else { '채점 없음' }
    Write-Host "=== $r 회: 실패 $($failed.Count)개 · 만들기 $($mk.Sec)s in $($mk.In)/out $($mk.Out) `$$([math]::Round($mk.Cost,4)) · $cc"
    foreach ($k in $judg.Keys) { Write-Host ("  {0} {1} — {2}" -f $(if ($judg[$k].pass) { 'PASS' } else { 'FAIL' }), $k, $judg[$k].note) }
    if ($failed.Count -eq 0) { $done = $true; break }
  }
} catch {
  $runError = $_.Exception.Message
  Write-Host "[실행 오류] $runError" -ForegroundColor Red
}

# ---------- 보고 ----------
$sumSec = 0.0; $sumCost = 0.0
foreach ($x in $rounds) { $sumSec += $x.Maker.Sec; $sumCost += $x.Maker.Cost; if ($x.Critic) { $sumSec += $x.Critic.Sec; $sumCost += $x.Critic.Cost } }
$last = if ($rounds.Count) { $rounds[-1] } else { $null }
$status = if ($runError) { "실행 오류 (종료 3) — $runError" } elseif ($done) { "통과 ($($last.Round)회)" } else { "미통과 — $MaxRounds 회 안에 못 넘은 항목 $($last.Failed.Count)개" }
Write-Host "결과: $status · 합계 $([math]::Round($sumSec,1))초 · `$$([math]::Round($sumCost,4)) · 기록 $logDir"

if (-not $NoReport) {
  New-Item -ItemType Directory -Force -Path $ReportDir | Out-Null
  $base = Join-Path $ReportDir "$($s.id)-worker-loop"
  $rep = "$base.md"; $k = 2
  while (Test-Path -LiteralPath $rep) { $rep = "$base-$k.md"; $k++ }
  $sb = New-Object Text.StringBuilder
  [void]$sb.AppendLine("# 워커 루프 보고 — $($s.id) ($(Get-Date -Format 'yyyy-MM-dd HH:mm'))")
  [void]$sb.AppendLine()
  [void]$sb.AppendLine("- 도구: ``Invoke-WorkerLoop.ps1`` · 스펙: ``$Spec``")
  [void]$sb.AppendLine("- 만들기 ``$Maker`` · 채점 ``$Critic`` · 최대 $MaxRounds 회 · 호출 기한 $TimeoutSec 초")
  [void]$sb.AppendLine("- **결과: $status** · 합계 $([math]::Round($sumSec,1))초 · 약 `$$([math]::Round($sumCost,4))")
  [void]$sb.AppendLine("- 원본 기록 (프롬프트·응답): ``$logDir`` (git 추적 밖)")
  [void]$sb.AppendLine("- **이 통과는 최종 승인이 아니다.** 사람 또는 상위 모델이 원문과 대조해 검수한 뒤 반영한다.")
  [void]$sb.AppendLine()
  [void]$sb.AppendLine("## 회차별")
  [void]$sb.AppendLine("| 회 | 실패 | 실패 항목 | 만들기 | 채점 |")
  [void]$sb.AppendLine("|---|---|---|---|---|")
  foreach ($x in $rounds) {
    $fl = if ($x.Failed.Count) { ($x.Failed | ForEach-Object { "$_ : $(($x.Judg[$_].note) -replace '\|','/' -replace '\r?\n',' ')" }) -join '<br>' } else { '—' }
    $cc = if ($x.Critic) { "$($x.Critic.Sec)초, `$$([math]::Round($x.Critic.Cost,4))" } else { '—' }
    [void]$sb.AppendLine("| $($x.Round) | $($x.Failed.Count) | $fl | $($x.Maker.Sec)초, in $($x.Maker.In)/out $($x.Maker.Out), `$$([math]::Round($x.Maker.Cost,4)) | $cc |")
  }
  if ($last) {
    $ticks = 3; foreach ($m in [regex]::Matches($last.Output, '`+')) { if ($m.Length -ge $ticks) { $ticks = $m.Length + 1 } }
    $fence = '`' * $ticks
    [void]$sb.AppendLine()
    [void]$sb.AppendLine("## 마지막 결과 ($($last.Round)회)")
    [void]$sb.AppendLine()
    [void]$sb.AppendLine("${fence}text")
    [void]$sb.AppendLine($last.Output)
    [void]$sb.AppendLine($fence)
  }
  [void]$sb.AppendLine()
  [void]$sb.AppendLine("## 검수자 칸")
  [void]$sb.AppendLine("- 검수자: (이름) · 판정: (채택 / 수정 후 채택 / 버림) · 메모:")
  [IO.File]::WriteAllText($rep, $sb.ToString(), $Utf8)
  Write-Host "보고서: $rep"
}
if ($runError) { exit 3 } elseif ($done) { exit 0 } else { exit 1 }
