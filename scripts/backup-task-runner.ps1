#Requires -Version 5.1
[CmdletBinding()]
param([switch]$DryRun,[switch]$SkipPush)

& (Join-Path $PSScriptRoot 'backup-workspace.ps1') -DryRun:$DryRun -SkipPush:$SkipPush
exit $LASTEXITCODE
