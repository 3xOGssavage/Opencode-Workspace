#Requires -Version 5.1
[CmdletBinding()]
param([switch]$DryRun,[switch]$SkipPush)

Write-Warning 'This legacy publishing command is retired. Use scripts\backup-local.ps1 -Mode Backup.'
exit 2
