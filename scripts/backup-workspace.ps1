#Requires -Version 5.1
<#
.SYNOPSIS
  Backs up the opencode workspace state to a dated branch on the GitHub remote.

.DESCRIPTION
  Creates a branch named chore/auto-backup-YYYY-MM-DD from current HEAD, stages all
  untracked/modified files, commits, and pushes to origin. On success, writes a
  .last-backup marker (gitignored) and an Information Event Log entry. On failure,
  writes an Error Event Log entry and exits non-zero. GitHub username is parsed
  from `git remote get-url origin` so this script is repo-agnostic.

.PARAMETER DryRun
  Print every step without writing, pushing, creating the marker, or writing to
  the Event Log.

.PARAMETER SkipPush
  Commit locally but do not push to origin. Useful for testing.

.EXAMPLE
  pwsh -File scripts\backup-workspace.ps1
  pwsh -File scripts\backup-workspace.ps1 -DryRun
  pwsh -File scripts\backup-workspace.ps1 -SkipPush
#>
[CmdletBinding()]
param(
    [switch]$DryRun,
    [switch]$SkipPush
)

$ErrorActionPreference = "Stop"
$WorkspaceRoot = (Get-Item -Path $PSScriptRoot).Parent.FullName
Set-Location $WorkspaceRoot

function Step([string]$desc, [scriptblock]$action) {
    if ($DryRun) {
        Write-Host "[DryRun] would: $desc" -ForegroundColor Yellow
    } else {
        Write-Host "  $desc" -ForegroundColor Green
        & $action
    }
}

try {
    Write-Host "=== opencode-workspace backup ==="
    if ($DryRun) { Write-Host "(DRY RUN - no changes will be made)" -ForegroundColor Cyan }
    Write-Host ""

    # 1. Pre-flight: detect uncommitted changes (these are what we're backing up).
    #    Empty status = nothing to backup = early exit, NOT an error.
    $dirty = git status --porcelain
    if (-not $dirty) {
        Write-Host "Pre-flight: nothing to backup (working tree clean)" -ForegroundColor Yellow
        # ponytail: no Event Log entry on no-op - nothing was backed up, no event worth recording.
        return
    }
    $fileCount = ($dirty | Measure-Object -Line).Lines
    Write-Host "Pre-flight: $fileCount uncommitted change(s) to backup" -ForegroundColor Green

    # 2. Parse GitHub username from origin remote (keeps script repo-agnostic)
    $remoteUrl = git remote get-url origin
    if (-not $remoteUrl) { throw "No 'origin' git remote configured" }
    $ghUser = ($remoteUrl -split '/')[-2]
    Write-Host "Parsed GitHub user from origin: $ghUser"

    # 3. Create dated backup branch — always from main, never from whatever state was left behind
    $date = Get-Date -Format "yyyy-MM-dd"
    $branchName = "chore/auto-backup-$date"
    $existing = git for-each-ref --format='%(refname:short)' "refs/heads/$branchName"
    if ($existing) {
        Write-Host "Backup branch $branchName already exists locally - reusing" -ForegroundColor Yellow
    } else {
        Step "create backup branch $branchName (from main)" { git checkout -b $branchName main | Out-Null }
    }

    # 4. Stage ONLY allowlisted config paths (never the whole floor). First clear the
    #    index: an interrupted previous run can leave hundreds of foreign files staged.
    Step "clear stale index entries (interrupted-run safety)" { git reset -q }
    Step "stage allowlisted config paths" {
        $allow = @('AGENTS.md','README.md','ONBOARDING.md','SECURITY.md','CODEOWNERS',
                   'skills-lock.json','opencode.json','.gitignore','.gitattributes','.ignore',
                   '.opencode','scripts','docs','evals','global-config','guardrails',
                   '.github','.githooks','Projects/.gitignore','Projects/.gitkeep')
        foreach ($p in $allow) { if (Test-Path $p) { git add -- $p } }
    }

    # 4b. Force-include the gitignored memory file (workspace state that matters)
    #     .opencode/memory.jsonl is intentionally gitignored in main, but the
    #     backup branch is a snapshot — losing memory across backups defeats the
    #     purpose. Force-add only for this branch's commit.
    $memoryFile = Join-Path $WorkspaceRoot ".opencode\memory.jsonl"
    if (Test-Path $memoryFile) {
        Step "force-add memory file to this backup only" { git add -f $memoryFile | Out-Null }
    }

    # 4c. Deny-check: even the allowlist could one day contain a fat-fingered path.
    #     Refuse to snapshot anything matching known junk/secret patterns.
    $stagedPaths = git diff --cached --name-only
    $badStaged = $stagedPaths | Where-Object { $_ -match '(^|/)tmp_|^smoke-|(^|/)check_.*\.py$|jwts|\.tmp$' }
    if ($badStaged) {
        throw "Refusing to backup: staged paths match junk patterns -> $($badStaged -join ', ')"
    }

    # 5. Commit if there's anything to commit
    $stagedCount = (git diff --cached --numstat | Measure-Object -Line).Lines
    if ($stagedCount -eq 0) {
        Write-Host "Nothing to commit - no backup needed" -ForegroundColor Yellow
        if (-not $DryRun) {
            git checkout main | Out-Null
            # Clean up the empty backup branch we just created
            $orphan = git for-each-ref --format='%(refname:short)' "refs/heads/$branchName"
            if ($orphan -eq $branchName) { git branch -D $branchName | Out-Null }
        }
        # ponytail: no Event Log entry on no-op — nothing was backed up, so no event worth recording.
        return
    }
    $commitMsg = "chore(backup): auto-snapshot $date"
    Step "commit ($stagedCount files)" { git commit -m $commitMsg | Out-Null }

    # 6. Push
    if (-not $SkipPush) {
        Step "push $branchName to origin" {
            $pat = $env:GITHUB_PERSONAL_ACCESS_TOKEN
            $prevEAP = $ErrorActionPreference
            $ErrorActionPreference = "Continue"
            try {
                if ($pat) {
                    $helper = "!f() { echo username=$ghUser; echo password=$pat; }; f"
                    $pushOut = git -c credential.helper= -c credential.helper="!$helper" push -u origin $branchName 2>&1 | Out-String
                } else {
                    $pushOut = git push -u origin $branchName 2>&1 | Out-String
                }
                if ($LASTEXITCODE -ne 0) {
                    # ponytail: never print credentials - redact PAT defensively before echoing push output
                    $safeOut = if ($pat) { $pushOut.Replace($pat, "[REDACTED]") } else { $pushOut }
                    Write-Host $safeOut
                    throw "git push failed (exit $LASTEXITCODE)"
                }
            } finally {
                $ErrorActionPreference = $prevEAP
            }
        }
    } else {
        Write-Host "  (-SkipPush: skipping push)" -ForegroundColor Yellow
    }

    # 7. Capture commit hash for marker + event log
    $commitHash = (git rev-parse HEAD).Substring(0, 12)

    # 8. Write .last-backup marker (gitignored - local only)
    if (-not $DryRun) {
        # Compute SHA256 of memory file (if present) as integrity check
        $memoryChecksum = "n/a"
        if (Test-Path $memoryFile) {
            try {
                $memoryChecksum = (Get-FileHash -LiteralPath $memoryFile -Algorithm SHA256 -ErrorAction Stop).Hash
                Write-Host "Memory file SHA256: $memoryChecksum" -ForegroundColor Green
            } catch {
                $memoryChecksum = "error: $($_.Exception.Message)"
            }
        }

        $marker = Join-Path $WorkspaceRoot "scripts\.last-backup"
        "lastBackupDate: $(Get-Date -Format o)"   | Set-Content $marker
        "lastBackupBranch: $branchName"           | Add-Content $marker
        "lastBackupCommit: $commitHash"           | Add-Content $marker
        "memoryFileChecksum: $memoryChecksum"     | Add-Content $marker
        Write-Host "Wrote marker: $marker" -ForegroundColor Green
    }

    # 9. Return to main
    Step "checkout main" { git checkout main | Out-Null }

    # 9b. Restore the working tree from the snapshot (Nov-1 lesson: the
    #     checkout above replaces tracked files with main's older content,
    #     silently discarding the in-progress work this run just archived.
    #     Put the desk back exactly as found - staged, so it is visible
    #     and loss-proof. Untracked files were never touched throughout.)
    Step "restore working tree from snapshot $branchName" { git restore --source=$branchName --staged --worktree -- . | Out-Null }
    if (-not $DryRun) {
        Write-Host "  Working tree restored from $branchName - in-progress work is back (staged); review with git status" -ForegroundColor Green
    }

    # 10. Event Log success entry (best-effort: skip silently if source isn't registered).
    #      "Windows PowerShell" source is registered by PS itself on first use, but if Event Log
    #      is locked or source missing, backup already succeeded (marker + push done) - don't fail.
    if (-not $DryRun) {
        try {
            Write-EventLog -LogName Application -Source 'Windows PowerShell' `
                -EventId 100 -EntryType Information `
                -Message "opencode-workspace backup OK (branch $branchName, commit $commitHash)"
            Write-Host "Event Log: success entry written (EventId 100)" -ForegroundColor Green
        } catch {
            Write-Host "Event Log: skipped (source not writable - backup still succeeded): $($_.Exception.Message)" -ForegroundColor Yellow
        }
    }

    Write-Host ""
    Write-Host "=== backup complete ===" -ForegroundColor Green
    if (-not $DryRun -and -not $SkipPush) {
        Write-Host "Branch:  $branchName"
        Write-Host "Commit:  $commitHash"
        Write-Host "Remote:  https://github.com/$ghUser/Opencode-Workspace/pulls"
    }
}
catch {
    if (-not $DryRun) {
        try {
            Write-EventLog -LogName Application -Source 'Windows PowerShell' `
                -EventId 101 -EntryType Error `
                -Message "opencode-workspace backup FAILED: $($_.Exception.Message)"
        } catch {}
    }
    Write-Host "ERROR: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
