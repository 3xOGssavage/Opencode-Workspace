#Requires -Version 5.1
[CmdletBinding()]
param(
    [string]$CaseDir = (Join-Path $PSScriptRoot 'cases'),
    [string]$OutputFile,
    [string]$Case,
    [ValidateRange(1, 3600)][int]$Timeout = 300,
    [switch]$Fixture,
    [string]$LabRoot,
    [string]$OpenCodeExe,
    [string]$Model,
    [string]$Variant
)

$ErrorActionPreference = 'Stop'
$started = [DateTimeOffset]::Now
$repo = Split-Path -Parent $PSScriptRoot
$utf8 = [Text.UTF8Encoding]::new($false, $true)
$overrideTimeout = $PSBoundParameters.ContainsKey('Timeout')
$results = @()
$selectedCount = 0
$complete = $false
$receipt = $null
$work = $null
$problem = $null
$exitCode = 2

function Test-InPath([string]$Path, [string]$Parent) {
    if (-not $Parent) { return $false }
    $prefix = $Parent.TrimEnd('\') + '\'
    return ($Path -ieq $Parent.TrimEnd('\')) -or $Path.StartsWith($prefix, [StringComparison]::OrdinalIgnoreCase)
}

function Get-LocalItem([string]$Path, [bool]$Directory) {
    $item = Get-Item -LiteralPath $Path -Force
    if ($item.FullName -notmatch '^[A-Za-z]:\\' -or $item.PSIsContainer -ne $Directory -or
        [IO.DriveInfo]::new([IO.Path]::GetPathRoot($item.FullName)).DriveType -ne [IO.DriveType]::Fixed) {
        throw 'A regular file or folder on a fixed local drive is required.'
    }
    for ($entry = $item; $entry; $entry = $(if ($entry.PSIsContainer) { $entry.Parent } else { $entry.Directory })) {
        if ($entry.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Redirected paths are not supported for evals.' }
    }
    return $item
}

function Read-Scalar([string]$Raw) {
    $value = $Raw.Trim()
    if ($value -cmatch '^"(?:[^"\\]|\\.)*"$') {
        $value = (ConvertFrom-Json -InputObject ('{"value":' + $value + '}')).value
    } elseif ($value -cmatch "^'(?:[^']|'')*'$") {
        $value = $value.Substring(1, $value.Length - 2).Replace("''", "'")
    } elseif ($value -notmatch '^[A-Za-z0-9][^\[\]{}#"'']*$' -or $value -match ':\s') {
        throw 'Unsupported scalar in the eval case.'
    }
    if ([string]::IsNullOrWhiteSpace($value)) { throw 'Eval case values must not be blank.' }
    return $value
}

function Read-Case([IO.FileInfo]$File) {
    if ($File.BaseName -notmatch '^[a-z0-9][a-z0-9_-]{0,79}$' -or $File.Length -gt 65536) {
        throw 'Invalid eval case name or size.'
    }
    $null = Get-LocalItem $File.FullName $false
    $fields = @{}
    $lists = @('expected_outputs', 'forbidden_outputs')
    $section = ''
    foreach ($line in [IO.File]::ReadAllLines($File.FullName, $utf8)) {
        if ($line -match '^\s*(?:#.*)?$') { continue }
        if ($line -cmatch '^(skill|prompt|description|timeout_seconds|expected_outputs|forbidden_outputs):[ \t]*(.*)$') {
            $section = $Matches[1]
            $raw = $Matches[2].Trim()
            if ($fields.ContainsKey($section)) { throw 'Duplicate key in the eval case.' }
            if ($section -in $lists) {
                if ($raw -and $raw -ne '[]') { throw 'Use an indented list in the eval case.' }
                $fields[$section] = @()
                if ($raw -eq '[]') { $section = '' }
            } elseif ($section -eq 'description' -and $raw -in @('>', '|')) {
                $fields[$section] = ''
            } else {
                $fields[$section] = Read-Scalar $raw
                $section = ''
            }
        } elseif ($section -eq 'description' -and $line -match '^ +\S') {
            continue
        } elseif ($section -in $lists -and $line -match '^ +- +(.+)$') {
            $fields[$section] += Read-Scalar $Matches[1]
        } else { throw 'Unsupported structure in the eval case.' }
    }
    if (-not $fields.skill -or $fields.skill -notmatch '^[a-z0-9_-]{1,80}$' -or -not $fields.prompt -or
        -not $fields.ContainsKey('expected_outputs') -or $fields.expected_outputs.Count -eq 0) {
        throw 'An eval case requires a skill, prompt, and at least one expected output.'
    }
    $limit = $Timeout
    if ($fields.ContainsKey('timeout_seconds')) {
        $seconds = 0
        if ($fields.timeout_seconds -notmatch '^[0-9]+$' -or -not [int]::TryParse($fields.timeout_seconds, [ref]$seconds) -or
            $seconds -lt 1 -or $seconds -gt 3600) { throw 'Invalid timeout in the eval case.' }
        if (-not $overrideTimeout) { $limit = $seconds }
    }
    return [pscustomobject]@{ Name = $File.BaseName; Skill = $fields.skill; Prompt = $fields.prompt; Timeout = $limit;
        Expected = $fields.expected_outputs; Forbidden = $fields.forbidden_outputs }
}

function Get-Answer([string]$Output) {
    $session = $null
    $message = $null
    $finish = $null
    $parts = [Collections.Specialized.OrderedDictionary]::new([StringComparer]::Ordinal)
    foreach ($line in ($Output -split '\r?\n')) {
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try { $event = ConvertFrom-Json -InputObject $line } catch { throw 'invalid_event_stream' }
        if (-not $line.TrimStart().StartsWith('{') -or $event.type -isnot [string] -or
            [string]::IsNullOrWhiteSpace($event.type) -or $event.sessionID -isnot [string] -or
            [string]::IsNullOrWhiteSpace($event.sessionID)) { throw 'invalid_event_stream' }
        if (-not $session) { $session = $event.sessionID }
        if ($event.sessionID -cne $session) { continue }
        if ($event.type -ceq 'error') { throw 'session_error' }
        if ($event.type -cnotin @('step_start', 'text', 'step_finish')) { continue }
        $part = $event.part
        if ($part.sessionID -and $part.sessionID -cne $session) { continue }
        if ($part.sessionID -cne $session -or $part.messageID -isnot [string] -or
            [string]::IsNullOrWhiteSpace($part.messageID) -or $part.type -cne ($event.type -replace '_', '-')) {
            throw 'invalid_event_stream'
        }
        if ($event.type -ceq 'step_start') {
            $message = $part.messageID
            $parts.Clear()
            $finish = $null
            continue
        }
        if ($part.messageID -cne $message -or $finish) { throw 'incomplete_response' }
        if ($event.type -ceq 'step_finish') {
            if ($part.reason -isnot [string] -or -not $part.reason) { throw 'invalid_event_stream' }
            $finish = $part.reason
        } else {
            if ($part.id -isnot [string] -or -not $part.id -or $part.text -isnot [string] -or
                ($part.time.end -isnot [int] -and $part.time.end -isnot [long]) -or $part.time.end -lt 0) {
                throw 'invalid_event_stream'
            }
            $parts[$part.id] = $part.text
        }
    }
    if ($finish -cne 'stop') { throw 'incomplete_response' }
    $answer = $parts.Values -join "`n"
    if ([string]::IsNullOrWhiteSpace($answer)) { throw 'empty_answer' }
    return $answer
}

try {
    $stage = 'output_path'
    $parent = Get-LocalItem (Join-Path $env:LOCALAPPDATA 'Temp\opencode') $true
    $work = Join-Path $parent.FullName ('eval-' + [Guid]::NewGuid().ToString('N'))
    $null = [IO.Directory]::CreateDirectory($work)
    $destination = if ($OutputFile) { [IO.Path]::GetFullPath($OutputFile) } else { Join-Path $work 'summary.json' }
    $null = Get-LocalItem (Split-Path -Parent $destination) $true
    if ((Test-InPath $destination $repo) -or $destination -notmatch '^[A-Za-z]:\\[^:]+\.json$' -or
        (Test-Path -LiteralPath $destination)) { throw 'Use a new JSON receipt path outside the workspace.' }
    $receipt = $destination

    $stage = 'invalid_case'
    $dir = Get-LocalItem $CaseDir $true
    $files = @(Get-ChildItem -LiteralPath $dir.FullName -File -Filter '*.yaml' | Where-Object { -not $Case -or $_.BaseName -eq $Case } | Sort-Object Name)
    $selectedCount = $files.Count
    if ($selectedCount -eq 0) { $stage = 'no_cases'; throw 'No eval cases were selected.' }
    $cases = @(foreach ($file in $files) { Read-Case $file })

    $stage = 'route_required'
    $environment = [Collections.Generic.Dictionary[string,string]]::new([StringComparer]::OrdinalIgnoreCase)
    foreach ($key in @('SystemRoot', 'SystemDrive', 'WINDIR', 'COMSPEC')) {
        $value = [Environment]::GetEnvironmentVariable($key)
        if ($value) { $environment[$key] = $value }
    }
    $environment['PATH'] = "$PSHOME;$env:SystemRoot\System32;$env:SystemRoot"
    $environment['TEMP'] = $work
    $environment['TMP'] = $work
    if ($Fixture) {
        if ($LabRoot -or $OpenCodeExe -or $Model -or $Variant -or -not $PSBoundParameters.ContainsKey('CaseDir')) {
            throw 'Fixture mode needs an explicit fixture case folder and no live route options.'
        }
        $executable = Join-Path $PSHOME 'powershell.exe'
        $argumentList = @('-NoProfile', '-NonInteractive', '-File', (Join-Path $PSScriptRoot 'tests\fake-opencode.ps1'))
    } else {
        if (-not $LabRoot -or -not $OpenCodeExe -or $Model -notmatch '^[a-z0-9][a-z0-9_.-]*/[a-z0-9][a-z0-9_./:@+-]*$' -or
            ($Variant -and $Variant -notmatch '^[a-z0-9][a-z0-9_-]*$')) {
            throw 'A live run requires an isolated lab, an explicit OpenCode executable, and provider/model.'
        }
        $stage = 'invalid_lab'
        $lab = (Get-LocalItem $LabRoot $true).FullName
        foreach ($protected in @($repo, $env:USERPROFILE)) {
            if ((Test-InPath $lab $protected) -or (Test-InPath $protected $lab)) { throw 'The lab overlaps a live directory.' }
        }
        $executable = (Get-LocalItem $OpenCodeExe $false).FullName
        if ([IO.Path]::GetFileName($executable) -ine 'opencode.exe') { throw 'Use the direct OpenCode executable.' }
        foreach ($key in @('HOME', 'USERPROFILE', 'APPDATA', 'LOCALAPPDATA', 'OPENCODE_TEST_HOME')) { $environment[$key] = $lab }
        foreach ($part in @('config', 'data', 'cache', 'state')) {
            $path = Join-Path $lab $part
            if (Test-Path -LiteralPath $path) { $null = Get-LocalItem $path $true }
            $environment['XDG_' + $part.ToUpperInvariant() + '_HOME'] = $path
        }
        $environment['OPENCODE_DISABLE_PROJECT_CONFIG'] = '1'
        $environment['OPENCODE_DISABLE_AUTOUPDATE'] = '1'
        $environment['OPENCODE_CONFIG_CONTENT'] = '{"share":"disabled"}'
        $environment['OPENCODE_PERMISSION'] = '{"*":"deny","skill":"allow"}'
        $argumentList = @('run', '--pure', '--format', 'json', '--model', $Model)
        if ($Variant) { $argumentList += @('--variant', $Variant) }
    }

    $stage = 'runner_error'
    if (-not ('Neocoder.Evals.BoundedProcess' -as [type])) { Add-Type -Path (Join-Path $PSScriptRoot 'BoundedProcess.cs') }
    foreach ($item in $cases) {
        $caseWork = Join-Path $work $item.Name
        $null = [IO.Directory]::CreateDirectory($caseWork)
        $argsForCase = $argumentList
        if (-not $Fixture) { $argsForCase += @('--dir', $caseWork) }
        $child = [Neocoder.Evals.BoundedProcess]::Run($executable, $argsForCase, $caseWork, $environment, $item.Prompt, $item.Timeout)
        $pass = 0
        $fail = 0
        $reason = $child.Failure
        if (-not $reason -and $child.ExitCode -ne 0) { $reason = 'process_exit' }
        if (-not $reason) {
            try { $answer = Get-Answer $child.Output }
            catch {
                $reason = $_.Exception.Message
                if ($reason -cnotin @('invalid_event_stream', 'session_error', 'incomplete_response', 'empty_answer')) { throw }
            }
            if (-not $reason) {
                foreach ($term in $item.Expected) {
                    if ($answer.IndexOf($term, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $pass++ } else { $fail++ }
                }
                foreach ($term in $item.Forbidden) {
                    if ($answer.IndexOf($term, [StringComparison]::OrdinalIgnoreCase) -lt 0) { $pass++ } else { $fail++ }
                }
                if ($fail) { $reason = 'assertion_mismatch' }
            }
        }
        $status = if ($reason) { 'failed' } else { 'passed' }
        $results += [ordered]@{
            case = $item.Name; skill = $item.Skill; deterministic_passed = $pass; deterministic_failed = $fail
            llm_judge_score = $null; exit_code = $(if ($child.Failure) { $null } else { $child.ExitCode })
            elapsed_ms = $child.ElapsedMilliseconds; timeout_seconds = $item.Timeout; status = $status
            failure_reason = $reason; timestamp = [DateTimeOffset]::Now.ToString('o')
        }
        Write-Host "$($item.Name): $status $reason"
    }
    $complete = $results.Count -eq $selectedCount -and $selectedCount -gt 0
    if ($complete) { $exitCode = if (@($results | Where-Object status -eq 'failed').Count) { 1 } else { 0 } }
} catch {
    $problem = $stage
    Write-Host "Eval could not complete: $problem. See evals/README.md for inputs and exit codes."
}

if ($receipt) {
    $summary = [ordered]@{
        run_timestamp = $started.ToString('o'); mode = $(if ($Fixture) { 'fixture' } else { 'live' })
        requested_model = $Model; requested_variant = $Variant; complete = $complete; error = $problem
        selected_cases = $selectedCount; total_cases = $results.Count
        passed = @($results | Where-Object status -eq 'passed').Count
        failed = @($results | Where-Object status -eq 'failed').Count
        skipped = 0; results = $results; work_dir = $work
    }
    try {
        $bytes = $utf8.GetBytes(($summary | ConvertTo-Json -Depth 6))
        $stream = [IO.File]::Open($receipt, 'CreateNew', 'Write', 'None')
        try { $stream.Write($bytes, 0, $bytes.Length); $stream.Flush($true) } finally { $stream.Dispose() }
        Write-Host "$($summary.passed) passed, $($summary.failed) failed. Receipt: $receipt"
    } catch {
        Write-Host 'Could not write a new eval receipt.'
        exit 2
    }
}
exit $exitCode
