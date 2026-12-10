# Installs a published release with install.ps1, updates it with
# update-git-agents and uninstalls it through that, as a user would.
# Failures become GitHub annotations, which are readable without the log.
param([Parameter(Mandatory)][string]$Version)
$ErrorActionPreference = 'Stop'
$step = 'start'
try {
    function Check($ok, $what) { if (-not $ok) { throw "failed: $what" } }
    $prefix = Join-Path $env:RUNNER_TEMP 'git-agents-release'

    $step = 'install.ps1'
    & (Join-Path $PSScriptRoot '..\..\install.ps1') -Version $Version -Prefix $prefix
    $step = 'git agents version'
    $v = git agents version
    Check ($v -eq "git-agents version $Version") "git agents version: $v"

    $step = 'update-git-agents'
    & "$prefix\bin\update-git-agents.cmd" -Version $Version
    Check ($LASTEXITCODE -eq 0) "update-git-agents exited $LASTEXITCODE"
    $v = & "$prefix\bin\git-agents.exe" version
    Check ($v -eq "git-agents version $Version") "version after update: $v"

    $step = 'update-git-agents -Uninstall'
    & "$prefix\bin\update-git-agents.cmd" -Uninstall
    $code = $LASTEXITCODE
    # The .cmd itself is deleted a few seconds later.
    for ($i = 0; $i -lt 20 -and (Test-Path $prefix); $i++) { Start-Sleep -Milliseconds 500 }
    $left = if (Test-Path $prefix) { (Get-ChildItem -Recurse -Force -Name $prefix) -join ', ' } else { 'nothing' }
    Check ($code -eq 0) "update-git-agents -Uninstall exited $code; left: $left"
    Check (-not (Test-Path $prefix)) "left after uninstall: $left"
    Write-Output "::notice title=install-release::passed, LASTEXITCODE=$LASTEXITCODE"
} catch {
    # Workflow commands need %, CR and LF escaped.
    $msg = "$step`: $($_.Exception.Message)" -replace '%', '%25' -replace "`r", '%0D' -replace "`n", '%0A'
    Write-Output "::error title=install-release::$msg"
    throw
}
