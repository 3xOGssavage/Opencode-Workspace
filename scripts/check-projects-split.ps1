#Requires -Version 5.1
<#
.SYNOPSIS
  Verifies the workspace/Projects split: workspace git never stages project
  content (allowlist-only), and the shared home exists once created.
  Pre-move it expects: new home absent (INFO), old Projects/ populated.
  Post-move it expects: new home populated, old location read-only/removed.
  Exit 0 = pass-or-expected-state, 1 = violation needing a human.
#>
[CmdletBinding()]
param()
$ErrorActionPreference = 'Stop'
$fail = $false

# 1. No staged project content outside the allowlist.
$allowStaged = @('Projects/.gitignore', 'Projects/.gitkeep')
$staged = @(git status --porcelain | ForEach-Object { $_.Substring(3).Trim('"') } | Where-Object { $_ -like 'Projects/*' })
foreach ($s in $staged) {
    if ($allowStaged -notcontains $s) {
        Write-Host "VIOLATION: staged Projects path outside allowlist: $s" -ForegroundColor Red
        $fail = $true
    }
}
if (-not $fail) { Write-Host "OK: no staged Projects content outside allowlist." -ForegroundColor Green }

# 2. New shared home state.
$newHome = 'F:\CD\Projects'
if (-not (Test-Path -LiteralPath $newHome)) {
    Write-Host "INFO: new shared home absent (expected before pilot day)." -ForegroundColor Yellow
} else {
    $count = @(Get-ChildItem -LiteralPath $newHome -Force -ErrorAction SilentlyContinue).Count
    if ($count -eq 0) { Write-Host "ALERT: new shared home exists but is EMPTY." -ForegroundColor Red; $fail = $true }
    else { Write-Host "OK: new shared home present ($count entries)." -ForegroundColor Green }
}

# 3. Old location state (informational only).
$oldHome = Join-Path (Split-Path -Parent $PSScriptRoot) 'Projects'
if (Test-Path -LiteralPath $oldHome) {
    $n = @(Get-ChildItem -LiteralPath $oldHome -Directory -Force -ErrorAction SilentlyContinue).Count
    Write-Host "INFO: old Projects/ present with $n subfolders."
} else {
    Write-Host "INFO: old Projects/ absent (expected after cleanup)."
}

if ($fail) { exit 1 }
Write-Host "SPLIT CHECK PASS."
