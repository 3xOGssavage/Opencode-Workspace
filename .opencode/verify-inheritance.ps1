# verify-inheritance.ps1
# Verifies opencode config inheritance setup.
# Confirms OPENCODE_CONFIG + OPENCODE_CONFIG_DIR env vars are set correctly
# and child project configs don't override inherited blocks.
#
# Usage: powershell -ExecutionPolicy Bypass -File .opencode/verify-inheritance.ps1
# Or:    pwsh .opencode/verify-inheritance.ps1
#
# Exits 0 if all checks pass, 1 if any check fails.
# Paths are auto-detected from $PSScriptRoot (cross-platform; works on any clone path).
#
# Member mode skips the HCNSEC key check (standard members never hold it).

param([switch]$Member)

$ErrorActionPreference = "Stop"

# ponytail: derive paths relative to this script so the file works on any clone path
$WorkspaceRoot  = Split-Path $PSScriptRoot -Parent
$EXPECTED_OC    = Join-Path $WorkspaceRoot 'opencode.json'
$EXPECTED_OCD   = $PSScriptRoot
$PROJECTS_ROOT  = 'F:\CD\Projects'  # shared home (post-move; was workspace-local 'Projects')

$failures = 0

Write-Host "=====================================" -ForegroundColor Cyan
Write-Host " Opencode Config Inheritance Check" -ForegroundColor Cyan
Write-Host " $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" -ForegroundColor Cyan
Write-Host "=====================================" -ForegroundColor Cyan
Write-Host ""

# Check 1: OPENCODE_CONFIG env var
Write-Host "[1] Checking OPENCODE_CONFIG env var..." -ForegroundColor Yellow
$oc = [System.Environment]::GetEnvironmentVariable("OPENCODE_CONFIG", "User")
if (-not $oc) { $oc = [System.Environment]::GetEnvironmentVariable("OPENCODE_CONFIG", "Process") }
if ($oc -eq $EXPECTED_OC) {
    Write-Host "    [OK] OPENCODE_CONFIG = $oc" -ForegroundColor Green
} else {
    Write-Host "    [FAIL] OPENCODE_CONFIG = '$oc' (expected '$EXPECTED_OC')" -ForegroundColor Red
    $failures++
}

# Check 2: OPENCODE_CONFIG_DIR env var
Write-Host "[2] Checking OPENCODE_CONFIG_DIR env var..." -ForegroundColor Yellow
$ocd = [System.Environment]::GetEnvironmentVariable("OPENCODE_CONFIG_DIR", "User")
if (-not $ocd) { $ocd = [System.Environment]::GetEnvironmentVariable("OPENCODE_CONFIG_DIR", "Process") }
if ($ocd -eq $EXPECTED_OCD) {
    Write-Host "    [OK] OPENCODE_CONFIG_DIR = $ocd" -ForegroundColor Green
} else {
    Write-Host "    [FAIL] OPENCODE_CONFIG_DIR = '$ocd' (expected '$EXPECTED_OCD')" -ForegroundColor Red
    $failures++
}

# Check 3: Param file exists
Write-Host "[3] Checking parent opencode.json exists..." -ForegroundColor Yellow
if (Test-Path $EXPECTED_OC) {
    Write-Host "    [OK] parent opencode.json found" -ForegroundColor Green
} else {
    Write-Host "    [FAIL] parent opencode.json MISSING" -ForegroundColor Red
    $failures++
}

# Check 4: Parent .opencode directory exists
Write-Host "[4] Checking parent .opencode directory exists..." -ForegroundColor Yellow
if (Test-Path $EXPECTED_OCD) {
    Write-Host "    [OK] parent .opencode found" -ForegroundColor Green
} else {
    Write-Host "    [FAIL] parent .opencode MISSING" -ForegroundColor Red
    $failures++
}

# Check 5: Parent config parseable + has hcnsec provider
Write-Host "[5] Checking parent config + hcnsec provider..." -ForegroundColor Yellow
try {
    $parent = Get-Content $EXPECTED_OC -Raw | ConvertFrom-Json
    if ($null -ne $parent.provider.hcnsec) {
        $modelCount = (Get-Member -InputObject $parent.provider.hcnsec.models -MemberType NoteProperty).Count
        Write-Host "    [OK] hcnsec provider present ($modelCount models)" -ForegroundColor Green
    } else {
        Write-Host "    [FAIL] hcnsec provider MISSING" -ForegroundColor Red
        $failures++
    }
} catch {
    Write-Host "    [FAIL] parent JSON parse error: $_" -ForegroundColor Red
    $failures++
}

# Check 6: Parent config MCP count
Write-Host "[6] Checking parent config MCP servers..." -ForegroundColor Yellow
if ($parent.mcp) {
    $mcpCount = (Get-Member -InputObject $parent.mcp -MemberType NoteProperty).Count
    Write-Host "    [OK] $mcpCount MCP servers defined" -ForegroundColor Green
} else {
    Write-Host "    [FAIL] no MCP servers in parent config" -ForegroundColor Red
    $failures++
}

# Check 7: Parent config agents count
Write-Host "[7] Checking parent config agents..." -ForegroundColor Yellow
if ($parent.agent) {
    $agentCount = (Get-Member -InputObject $parent.agent -MemberType NoteProperty).Count
    Write-Host "    [OK] $agentCount agents defined" -ForegroundColor Green
} else {
    Write-Host "    [WARN] no agents in parent config" -ForegroundColor Yellow
}

# Check 8: Parent skills.paths exist
Write-Host "[8] Checking parent skills.paths..." -ForegroundColor Yellow
if ($parent.skills.paths) {
    $missingPaths = @()
    foreach ($p in $parent.skills.paths) {
        if (-not (Test-Path $p)) { $missingPaths += $p }
    }
    if ($missingPaths.Count -gt 0) {
        Write-Host "    [WARN] $($parent.skills.paths.Count) paths, $($missingPaths.Count) missing:" -ForegroundColor Yellow
        foreach ($m in $missingPaths) { Write-Host "           - $m" -ForegroundColor Yellow }
    } else {
        Write-Host "    [OK] $($parent.skills.paths.Count) skill paths all resolvable" -ForegroundColor Green
    }
}

# Check 9: Child configs don't override inherited blocks
Write-Host "[9] Scanning child project configs..." -ForegroundColor Yellow
$inheritanceBlocks = @('provider','mcp','permission','lsp','formatter','plugin','skills','tool_output','compaction')
$childFailures = 0
if (Test-Path $PROJECTS_ROOT) {
    Get-ChildItem $PROJECTS_ROOT -Directory | ForEach-Object {
        $proj = $_.Name
        $configPath = Join-Path $_.FullName "opencode.json"
        if (Test-Path $configPath) {
            try {
                $c = Get-Content $configPath -Raw | ConvertFrom-Json
                $bad = $inheritanceBlocks | Where-Object { $c.PSObject.Properties.Name -contains $_ }
                if ($bad) {
                    Write-Host "    [$proj] [WARN] overrides parent: $($bad -join ', ')" -ForegroundColor Yellow
                } else {
                    Write-Host "    [$proj] [OK] no inheritance-breaking overrides" -ForegroundColor Green
                }
            } catch {
                Write-Host "    [$proj] [FAIL] JSON parse error: $_" -ForegroundColor Red
                $childFailures++
            }
        } else {
            Write-Host "    [$proj] [INFO] no opencode.json (inherits all)" -ForegroundColor Cyan
        }
    }
}
if ($childFailures -gt 0) { $failures += $childFailures }

# Check 9b: Child configs don't pin dead models (denylist; WARN only, never fails)
# Denylist (update source: docs/model-audit.md DO-NOT-WORK table). Deliberately NOT
# an allowlist: parent declares 2 providers but live seats use 5+ (built-ins),
# so unknown != dead. Flags top-level model/small_model + agent.*.model values.
# small_model is always flagged: the field was removed upstream (v2 ignores it).
Write-Host "[9b] Scanning child configs for dead model pins..." -ForegroundColor Yellow
$deadModels = @("ollama-cloud/minimax-m3", "opencode-go/glm-5.2")
if (Test-Path $PROJECTS_ROOT) {
    Get-ChildItem $PROJECTS_ROOT -Directory | ForEach-Object {
        $proj = $_.Name
        $configPath = Join-Path $_.FullName "opencode.json"
        if (Test-Path $configPath) {
            try {
                $c = Get-Content $configPath -Raw | ConvertFrom-Json
                $pins = @()
                if ($c.PSObject.Properties.Name -contains "small_model") { $pins += "small_model key present (field removed upstream)" }
                if (($c.PSObject.Properties.Name -contains "model") -and ($deadModels -contains $c.model)) { $pins += "model=$($c.model)" }
                if ($c.agent) {
                    foreach ($an in $c.agent.PSObject.Properties.Name) {
                        $am = $c.agent.$an.model
                        if ($am -and ($deadModels -contains $am)) { $pins += "agent.$an.model=$am" }
                    }
                }
                if ($pins) { Write-Host "    [$proj] [WARN] dead model pin: $($pins -join ', ')" -ForegroundColor Yellow }
                else { Write-Host "    [$proj] [OK] no dead model pins" -ForegroundColor Green }
            } catch {
                Write-Host "    [$proj] [INFO] skipped (parse handled by Check 9)" -ForegroundColor DarkGray
            }
        }
    }
}

# Check 10: Parent .opencode directory has agents/commands/skills
Write-Host "[10] Checking parent .opencode contents..." -ForegroundColor Yellow
$criticalDirs = @('agents','commands','skills')
foreach ($sub in $criticalDirs) {
    $path = Join-Path $EXPECTED_OCD $sub
    if (Test-Path $path) {
        $count = (Get-ChildItem $path | Measure-Object).Count
        Write-Host "    [OK] $sub/ ($count items)" -ForegroundColor Green
    } else {
        Write-Host "    [WARN] $sub/ MISSING" -ForegroundColor Yellow
    }
}

# Check 11: HCNSEC_API_KEY env var (needed for hcnsec provider; skipped in member mode)
Write-Host "[11] Checking HCNSEC_API_KEY env var..." -ForegroundColor Yellow
if ($Member) {
    Write-Host "    (member mode: HCNSEC check skipped-by-design)" -ForegroundColor DarkGray
} else {
$hcnKey = [System.Environment]::GetEnvironmentVariable("HCNSEC_API_KEY", "User")
if (-not $hcnKey) { $hcnKey = [System.Environment]::GetEnvironmentVariable("HCNSEC_API_KEY", "Process") }
if ($hcnKey) {
    Write-Host "    [OK] HCNSEC_API_KEY is set ($($hcnKey.Length) chars)" -ForegroundColor Green
} else {
    Write-Host "    [WARN] HCNSEC_API_KEY missing - hcnsec provider won't authenticate" -ForegroundColor Yellow
}
}

# Summary
Write-Host ""
Write-Host "=====================================" -ForegroundColor Cyan
if ($failures -eq 0) {
    Write-Host " RESULT: ALL CHECKS PASSED" -ForegroundColor Green
    Write-Host " Config inheritance is correctly configured." -ForegroundColor Green
    Write-Host " All child project sessions will inherit parent settings:" -ForegroundColor Green
    Write-Host "   - hcnsec provider ($modelCount models) - visible in model picker" -ForegroundColor Green
    Write-Host "   - $mcpCount MCP servers - active per session" -ForegroundColor Green
    Write-Host "   - Parent agents/commands/skills - available everywhere" -ForegroundColor Green
} else {
    Write-Host " RESULT: $failures CHECKS FAILED" -ForegroundColor Red
    Write-Host " Resolve the failures above before relying on inheritance." -ForegroundColor Red
}
Write-Host "=====================================" -ForegroundColor Cyan

if ($failures -gt 0) {
    exit 1
}
exit 0
