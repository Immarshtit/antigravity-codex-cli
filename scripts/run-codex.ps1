<#
.SYNOPSIS
  Safe UTF-8 wrapper for invoking the official local OpenAI Codex CLI from Antigravity.

.DESCRIPTION
  Wraps official `codex login status`, `codex review`, `codex exec`, and `codex exec resume`.
  Never reads ~/.codex/auth.json or proxies credentials; delegates authentication strictly
  to the official local `codex` binary.
#>
[CmdletBinding()]
param(
  [Parameter(Mandatory = $true)]
  [ValidateSet('status', 'review', 'exec', 'resume')]
  [string]$Mode,

  [string]$WorkingDir = (Get-Location).Path,

  [ValidateSet('read-only', 'workspace-write')]
  [string]$Sandbox = 'read-only',

  [string]$Model,
  [string]$ReasoningEffort,
  [string]$Prompt,
  [string]$PromptFile,
  [string]$OutputFile,

  # Review-specific options
  [switch]$Uncommitted,
  [string]$BaseBranch,
  [string]$CommitSha,
  [string]$Title,

  # Exec / Resume options
  [string]$SessionId,
  [switch]$Last,
  [switch]$Ephemeral,
  [switch]$Worktree,
  [switch]$SkipGitRepoCheck,
  [switch]$Json,
  [switch]$ApproveForMe
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
if (Get-Variable -Name PSNativeCommandUseErrorActionPreference -ErrorAction SilentlyContinue) {
  $PSNativeCommandUseErrorActionPreference = $false
}

# Ensure UTF-8 I/O on Windows PowerShell and PowerShell 7 so Korean/multi-line prompts stay intact
$utf8NoBom = [System.Text.UTF8Encoding]::new($false)
[Console]::InputEncoding  = $utf8NoBom
[Console]::OutputEncoding = $utf8NoBom
$OutputEncoding           = $utf8NoBom

$codexCmd = Get-Command codex -ErrorAction SilentlyContinue
if (-not $codexCmd) {
  Write-Error "Official 'codex' CLI was not found in PATH. Install it with: npm install -g @openai/codex"
  exit 127
}

function Invoke-CodexCapture {
  param([string[]]$CodexArgs)
  $prevEap = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    $lines = & codex @CodexArgs 2>&1 | ForEach-Object { $_.ToString() }
    return [PSCustomObject]@{
      ExitCode = $LASTEXITCODE
      Output   = ($lines -join "`n").Trim()
    }
  } finally {
    $ErrorActionPreference = $prevEap
  }
}

function Invoke-CodexStream {
  param(
    [string[]]$CodexArgs,
    [string]$StdinText
  )
  $prevEap = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'
  try {
    if ($null -ne $StdinText -and $StdinText.Length -gt 0) {
      $StdinText | & codex @CodexArgs
    } else {
      & codex @CodexArgs
    }
    $script:LastCodexExitCode = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $prevEap
  }
}

if ($Mode -eq 'status') {
  $verRes = Invoke-CodexCapture -CodexArgs @('--version')
  $loginRes = Invoke-CodexCapture -CodexArgs @('login', 'status')
  $hasApiKey = [bool]($env:CODEX_API_KEY -or $env:OPENAI_API_KEY)

  Write-Output ("codex_path: " + $codexCmd.Source)
  Write-Output ("codex_version: " + $verRes.Output)
  Write-Output ("login_status: " + $loginRes.Output)
  Write-Output ("env_api_key_set: " + $hasApiKey)

  if ($loginRes.ExitCode -ne 0 -and -not $hasApiKey) {
    Write-Error "Codex CLI is not authenticated. Run 'codex login' or set CODEX_API_KEY / OPENAI_API_KEY."
    exit 1
  }
  exit 0
}

# Preflight auth check without touching any credential files
$hasEnvKey = [bool]($env:CODEX_API_KEY -or $env:OPENAI_API_KEY)
if (-not $hasEnvKey) {
  $authCheck = Invoke-CodexCapture -CodexArgs @('login', 'status')
  if ($authCheck.ExitCode -ne 0) {
    Write-Error "Codex CLI is not logged in. Run 'codex login' in a terminal or set CODEX_API_KEY."
    exit 1
  }
}

# Resolve prompt text if supplied
$promptText = $null
if ($PromptFile) {
  if (-not (Test-Path -LiteralPath $PromptFile)) {
    Write-Error "PromptFile not found: $PromptFile"
    exit 2
  }
  $promptText = [System.IO.File]::ReadAllText((Resolve-Path -LiteralPath $PromptFile).Path, $utf8NoBom)
} elseif ($Prompt) {
  $promptText = $Prompt
}

if (-not (Test-Path -LiteralPath $WorkingDir)) {
  Write-Error "WorkingDir not found: $WorkingDir"
  exit 2
}

$resolvedDir = (Resolve-Path -LiteralPath $WorkingDir).Path
$argsList = [System.Collections.Generic.List[string]]::new()

if ($Mode -eq 'review') {
  $argsList.Add('review')

  if ($Model) {
    $argsList.Add('-c')
    $argsList.Add("model=`"$Model`"")
  }
  if ($ReasoningEffort) {
    $argsList.Add('-c')
    $argsList.Add("model_reasoning_effort=`"$ReasoningEffort`"")
  }
  if ($Uncommitted) { $argsList.Add('--uncommitted') }
  if ($BaseBranch)  { $argsList.Add('--base');   $argsList.Add($BaseBranch) }
  if ($CommitSha)   { $argsList.Add('--commit'); $argsList.Add($CommitSha) }
  if ($Title)       { $argsList.Add('--title');  $argsList.Add($Title) }

  if ($promptText) {
    $argsList.Add('-')
  }

  Push-Location -LiteralPath $resolvedDir
  try {
    Invoke-CodexStream -CodexArgs $argsList.ToArray() -StdinText $promptText
    exit $script:LastCodexExitCode
  } finally {
    Pop-Location
  }
}

if ($Mode -eq 'exec') {
  if (-not $promptText) {
    Write-Error "Mode 'exec' requires -Prompt or -PromptFile."
    exit 2
  }

  $argsList.Add('exec')
  $argsList.Add('-C')
  $argsList.Add($resolvedDir)
  $argsList.Add('--sandbox')
  $argsList.Add($Sandbox)
  $argsList.Add('--color')
  $argsList.Add('never')

  if ($Model)           { $argsList.Add('-m'); $argsList.Add($Model) }
  if ($ReasoningEffort) { $argsList.Add('-c'); $argsList.Add("model_reasoning_effort=`"$ReasoningEffort`"") }
  if ($ApproveForMe)    { $argsList.Add('--approve-for-me') }
  if ($Ephemeral)       { $argsList.Add('--ephemeral') }
  if ($Worktree)        { $argsList.Add('--worktree') }
  if ($SkipGitRepoCheck){ $argsList.Add('--skip-git-repo-check') }
  if ($Json)            { $argsList.Add('--json') }
  if ($OutputFile)      { $argsList.Add('-o'); $argsList.Add($OutputFile) }

  $argsList.Add('-')

  Invoke-CodexStream -CodexArgs $argsList.ToArray() -StdinText $promptText
  exit $script:LastCodexExitCode
}

if ($Mode -eq 'resume') {
  if (-not $promptText) {
    Write-Error "Mode 'resume' requires -Prompt or -PromptFile."
    exit 2
  }
  if (-not $Last -and -not $SessionId) {
    Write-Error "Mode 'resume' requires -Last or -SessionId."
    exit 2
  }

  $argsList.Add('exec')
  $argsList.Add('-C')
  $argsList.Add($resolvedDir)
  $argsList.Add('--sandbox')
  $argsList.Add($Sandbox)
  $argsList.Add('--color')
  $argsList.Add('never')
  $argsList.Add('resume')

  if ($Last)            { $argsList.Add('--last') }
  if ($Model)           { $argsList.Add('-m'); $argsList.Add($Model) }
  if ($ReasoningEffort) { $argsList.Add('-c'); $argsList.Add("model_reasoning_effort=`"$ReasoningEffort`"") }
  if ($Ephemeral)       { $argsList.Add('--ephemeral') }
  if ($Worktree)        { $argsList.Add('--worktree') }
  if ($SkipGitRepoCheck){ $argsList.Add('--skip-git-repo-check') }
  if ($Json)            { $argsList.Add('--json') }
  if ($OutputFile)      { $argsList.Add('-o'); $argsList.Add($OutputFile) }
  if ($SessionId -and -not $Last) { $argsList.Add($SessionId) }

  $argsList.Add('-')

  Invoke-CodexStream -CodexArgs $argsList.ToArray() -StdinText $promptText
  exit $script:LastCodexExitCode
}
