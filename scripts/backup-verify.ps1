#Requires -Version 5.1
[CmdletBinding()]
param([ValidateRange(1,365)][int]$MaxAgeDays = 7)

& (Join-Path $PSHOME 'powershell.exe') -NoProfile -NonInteractive -File (Join-Path $PSScriptRoot 'backup-local.ps1') `
    -Mode Verify -Scheduled -MaxAgeHours ($MaxAgeDays * 24)
exit $LASTEXITCODE
