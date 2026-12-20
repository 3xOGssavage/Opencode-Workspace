#Requires -Version 5.1
[CmdletBinding()]
param([ValidateSet('Prepare','Schedule')][string]$Phase = 'Prepare')

$ErrorActionPreference = 'Stop'
$private = 'F:\CD\Neocoder-Private'
$snapshotRoot = Join-Path $private 'backups'
$runtime = Join-Path $private 'backup-runtime'
$backupName = 'opencode-local-backup'
$verifyName = 'opencode-backup-verify'
$ps = Join-Path $PSHOME 'powershell.exe'
$identity = [Security.Principal.WindowsIdentity]::GetCurrent()
$user = $identity.User
$allowed = @($user.Value,'S-1-5-18','S-1-5-32-544')
$touched = @()

function Assert-Restricted([string]$Path, [switch]$Inherited) {
    if ((Get-Item -LiteralPath $Path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) {
        throw 'Backup setup found a redirected path.'
    }
    $acl = Get-Acl -LiteralPath $Path
    $sid = [Security.Principal.SecurityIdentifier]
    $rules = @($acl.GetAccessRules($true,$true,$sid))
    if ((-not $Inherited -and -not $acl.AreAccessRulesProtected) -or $acl.GetOwner($sid).Value -ne $user.Value -or
        $rules.Count -ne $allowed.Count -or @($rules | Where-Object { $_.IdentityReference.Value -notin $allowed -or
        $_.AccessControlType -ne 'Allow' }).Count -or @($rules.IdentityReference.Value | Sort-Object -Unique).Count -ne $allowed.Count) {
        throw 'Backup setup found an unrestricted or unexpected access rule.'
    }
}

function Assert-NoScheduledPublisher {
    $publishers = @(Get-ScheduledTask | Where-Object { $_.Settings.Enabled -and @($_.Actions | Where-Object {
        $_.Arguments -match '(?i)(?:backup-task-runner|backup-workspace)\.ps1\b'
    }).Count })
    if ($publishers.Count) { throw 'A legacy backup publishing task is enabled. Pause it before scheduling the replacement.' }
}

function New-LocalAction([string]$Runner, [string]$Mode) {
    $arguments = '-NoProfile -NonInteractive -File "{0}" -Mode {1} -Scheduled' -f $Runner,$Mode
    return New-ScheduledTaskAction -Execute $ps -WorkingDirectory $runtime -Argument $arguments
}

function Assert-Task([string]$Name, $Action, [string]$Time) {
    $task = Get-ScheduledTask -TaskPath '\' -TaskName $Name
    $actions = @($task.Actions)
    $triggers = @($task.Triggers)
    if ($actions.Count -ne 1 -or $actions[0].Execute -ine $Action.Execute -or
        $actions[0].Arguments -cne $Action.Arguments -or $actions[0].WorkingDirectory -ine $runtime -or
        $task.Principal.UserId -notin @($identity.Name,$env:USERNAME,$user.Value) -or $task.Principal.LogonType -ne 'Interactive' -or
        $task.Principal.RunLevel -ne 'Limited' -or $triggers.Count -ne 1 -or -not $triggers[0].Enabled -or
        $triggers[0].DaysOfWeek -ne 1 -or $triggers[0].WeeksInterval -ne 1 -or
        ([DateTimeOffset]$triggers[0].StartBoundary).ToLocalTime().ToString('HH:mm',[Globalization.CultureInfo]::InvariantCulture) -ne $Time) {
        throw "Task definition did not verify: $Name."
    }
    return $task
}

function Save-KnownTask($Task) {
    $actions = @($Task.Actions)
    if ([string]$Task.State -in @('Running','Queued') -or $actions.Count -ne 1 -or
        $Task.Principal.UserId -notin @($identity.Name,$env:USERNAME,$user.Value) -or
        $Task.Principal.LogonType -ne 'Interactive' -or $Task.Principal.RunLevel -ne 'Limited') {
        throw "The existing task is busy or has unexpected settings: $($Task.TaskName)."
    }
    $runtimePattern = '(?i)"' + [regex]::Escape($runtime) + '\\backup-local-[0-9a-f]{16}\.ps1"\s+-Mode\s+'
    $mode = if ($Task.TaskName -eq $backupName) { 'Backup' } else { 'Verify' }
    $legacyChecker = $Task.TaskName -eq $verifyName -and $actions[0].WorkingDirectory -ieq 'F:\CD\Opencode' -and
        $actions[0].Arguments -match '(?i)F:\\CD\\Opencode\\scripts\\backup-verify\.ps1(?=[\s"'']|$)'
    if (-not $legacyChecker -and $actions[0].Arguments -notmatch ($runtimePattern + $mode + '\s+-Scheduled\s*$')) {
        throw "Refusing to replace an unknown task action: $($Task.TaskName)."
    }
    $xml = Export-ScheduledTask -InputObject $Task
    if ([string]::IsNullOrWhiteSpace($xml)) { throw 'Could not save the previous task definition.' }
    $receipt = Join-Path $runtime ($Task.TaskName + '-before-' + [Guid]::NewGuid().ToString('N') + '.xml')
    [IO.File]::WriteAllText($receipt,$xml,[Text.Encoding]::Unicode)
    Assert-Restricted $receipt -Inherited
    if ([IO.File]::ReadAllText($receipt) -cne $xml) { throw 'The saved task definition could not be verified.' }
}

try {
    foreach ($path in @('F:\','F:\CD',$private)) {
        if (-not (Test-Path -LiteralPath $path -PathType Container) -or
            ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) -or
            (Test-Path -LiteralPath (Join-Path $path '.git'))) { throw 'The private backup root is missing, redirected, or inside a repository.' }
    }
    $drive = [IO.DriveInfo]::new('F:\')
    if ($drive.DriveType -ne 'Fixed' -or $drive.DriveFormat -ne 'NTFS') { throw 'Backup setup requires a fixed NTFS F: drive.' }
    Assert-Restricted $private
    Assert-NoScheduledPublisher
    $acl = Get-Acl -LiteralPath $private
    foreach ($folder in @($snapshotRoot,$runtime)) {
        if (-not (Test-Path -LiteralPath $folder)) { [IO.Directory]::CreateDirectory($folder,$acl) | Out-Null }
        Assert-Restricted $folder
        if (-not (Test-Path -LiteralPath $folder -PathType Container)) { throw 'A private deployment directory is missing.' }
    }
    $source = Join-Path $PSScriptRoot 'backup-local.ps1'
    $digest = (Get-FileHash -LiteralPath $source).Hash
    $installed = Join-Path $runtime ('backup-local-' + $digest.Substring(0,16) + '.ps1')
    if (-not (Test-Path -LiteralPath $installed)) { [IO.File]::Copy($source,$installed,$false) }
    Assert-Restricted $installed -Inherited
    if ((Get-FileHash -LiteralPath $installed).Hash -cne $digest) { throw 'Deployed script hash does not match the reviewed script.' }
    Write-Host "Prepared local runner: $installed"
    if ($Phase -eq 'Prepare') { exit 0 }

    & $ps -NoProfile -NonInteractive -File $installed -Mode RestoreCheck
    if ($LASTEXITCODE -ne 0) { throw 'A successful scratch restore from a recent local snapshot is required before scheduling.' }
    $backupAction = New-LocalAction $installed Backup
    $verifyAction = New-LocalAction $installed Verify
    $existing = @(Get-ScheduledTask -TaskPath '\' | Where-Object { $_.TaskName -in @($backupName,$verifyName) })
    foreach ($task in $existing) { Save-KnownTask $task }
    $principal = New-ScheduledTaskPrincipal -UserId $identity.Name -LogonType Interactive -RunLevel Limited
    $settings = New-ScheduledTaskSettingsSet -Disable -StartWhenAvailable -WakeToRun -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 15)
    $verifySettings = New-ScheduledTaskSettingsSet -Disable -StartWhenAvailable -AllowStartIfOnBatteries `
        -DontStopIfGoingOnBatteries -MultipleInstances IgnoreNew -ExecutionTimeLimit (New-TimeSpan -Minutes 15)
    $sunday = [DateTime]::Today.AddDays((7 - [int][DateTime]::Today.DayOfWeek) % 7)
    if ($sunday.AddHours(16) -le [DateTime]::Now) { $sunday = $sunday.AddDays(7) }
    $backupTrigger = New-ScheduledTaskTrigger -Weekly -WeeksInterval 1 -DaysOfWeek Sunday -At ($sunday.AddHours(16))
    $verifyTrigger = New-ScheduledTaskTrigger -Weekly -WeeksInterval 1 -DaysOfWeek Sunday -At ($sunday.AddHours(16.5))
    foreach ($task in $existing) {
        if ($task.Settings.Enabled) {
            if ([string](Get-ScheduledTask -TaskPath '\' -TaskName $task.TaskName).State -in @('Running','Queued')) {
                throw 'An existing task started during setup.'
            }
            $touched += $task.TaskName
            Disable-ScheduledTask -TaskName $task.TaskName -TaskPath '\' | Out-Null
        }
    }
    $touched += $backupName
    Register-ScheduledTask -TaskPath '\' -TaskName $backupName -Action $backupAction -Trigger $backupTrigger `
        -Settings $settings -Principal $principal -Description 'Weekly private local OpenCode snapshot' -Force | Out-Null
    $touched += $verifyName
    Register-ScheduledTask -TaskPath '\' -TaskName $verifyName -Action $verifyAction -Trigger $verifyTrigger `
        -Settings $verifySettings -Principal $principal -Description 'Verify the weekly private local OpenCode snapshot' -Force | Out-Null
    foreach ($task in @((Assert-Task $backupName $backupAction '16:00'),(Assert-Task $verifyName $verifyAction '16:30'))) {
        if ($task.Settings.Enabled -or [string]$task.State -ne 'Disabled') { throw 'Expected both replacement tasks to be disabled during setup.' }
    }
    Assert-NoScheduledPublisher
    Enable-ScheduledTask -TaskName $backupName -TaskPath '\' | Out-Null
    Enable-ScheduledTask -TaskName $verifyName -TaskPath '\' | Out-Null
    foreach ($task in @((Assert-Task $backupName $backupAction '16:00'),(Assert-Task $verifyName $verifyAction '16:30'))) {
        if (-not $task.Settings.Enabled) { throw 'A local backup task was not enabled.' }
        $info = Get-ScheduledTaskInfo -InputObject $task
        Write-Host ("{0}: enabled, next run {1:yyyy-MM-dd HH:mm}" -f $task.TaskName,$info.NextRunTime)
    }
    Assert-NoScheduledPublisher
    exit 0
} catch {
    Write-Host "Local backup setup failed: $($_.Exception.Message)" -ForegroundColor Red
    foreach ($name in ($touched | Sort-Object -Unique)) {
        Disable-ScheduledTask -TaskPath '\' -TaskName $name -ErrorAction SilentlyContinue | Out-Null
    }
    exit 2
}
