<#
Installs a git-agents release on Windows into <Prefix> (default
%LOCALAPPDATA%\Programs\git-agents), checked against the release's
SHA256SUMS, puts <Prefix>\bin on the user's Path, and adds
update-git-agents, which updates it with the same prefix. -Uninstall
removes all of it again; the agent refs in your repositories stay.

  irm https://raw.githubusercontent.com/kaans/git-agent/master/install.ps1 | iex
  & ([scriptblock]::Create((irm https://raw.githubusercontent.com/kaans/git-agent/master/install.ps1))) -Version 0.1.0
  .\install.ps1 -From zig-out\release -Version 0.1.0      # local archives
  .\install.ps1 -Uninstall                                 # or: update-git-agents -Uninstall

When a plain download fails (GitHub's rate limit, a private fork), the
GitHub CLI is used instead if it is installed and signed in.

Runs in Windows PowerShell 5.1 and PowerShell 7. It never calls `exit`, so
piped into `iex` it can't close your shell.
#>
param(
    [string]$Version = '',
    [string]$Prefix = '',
    [string]$From = '',
    # Skips the checksum check, for this run only.
    [switch]$NoVerify,
    [switch]$Uninstall,
    # Leaves the user's Path alone.
    [switch]$NoPath
)

function Install-GitAgents {
    param(
        [string]$Version,
        [string]$Prefix,
        [string]$From,
        [bool]$NoVerify,
        [bool]$Uninstall,
        [bool]$NoPath
    )
    $ErrorActionPreference = 'Stop'
    # Invoke-WebRequest in Windows PowerShell 5.1 is very slow with its
    # progress bar, and may not offer TLS 1.2 by default.
    $ProgressPreference = 'SilentlyContinue'
    if ($PSVersionTable.PSVersion.Major -lt 6) {
        [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    }

    $repo = 'kaans/git-agent'
    # What this script installed, one path per line relative to the prefix.
    # -Uninstall removes exactly these.
    $manifestName = 'git-agents-install.txt'

    if (-not $Prefix) {
        if (-not $env:LOCALAPPDATA) { throw 'LOCALAPPDATA is not set; give -Prefix' }
        $Prefix = Join-Path $env:LOCALAPPDATA 'Programs\git-agents'
    }
    # Relative to PowerShell's location, which .NET's current directory
    # need not be.
    $Prefix = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Prefix)
    $bin = Join-Path $Prefix 'bin'
    $onWindows = $env:OS -eq 'Windows_NT'

    function Have-Gh { [bool](Get-Command gh -ErrorAction SilentlyContinue) }

    # The user's Path, as stored, without expanding %VARIABLES%.
    function Get-UserPath {
        $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment')
        if (-not $key) { return '' }
        try { [string]$key.GetValue('Path', '', [Microsoft.Win32.RegistryValueOptions]::DoNotExpandEnvironmentNames) }
        finally { $key.Close() }
    }

    function Set-UserPath([string[]]$entries) {
        $value = ($entries | Where-Object { $_ }) -join ';'
        # Into the registry with the kind it had: [Environment]'s setter
        # would store REG_SZ and break entries like %USERPROFILE%\...
        $key = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey('Environment', $true)
        try {
            $kind = [Microsoft.Win32.RegistryValueKind]::ExpandString
            if ($key.GetValueNames() -contains 'Path' -and $key.GetValueKind('Path') -eq [Microsoft.Win32.RegistryValueKind]::String) {
                $kind = [Microsoft.Win32.RegistryValueKind]::String
            }
            $key.SetValue('Path', $value, $kind)
        } finally { $key.Close() }
        # Setting a variable through .NET tells open programs (Explorer, new
        # terminals) that the environment changed.
        [Environment]::SetEnvironmentVariable('GIT_AGENTS_INSTALL', '1', 'User')
        [Environment]::SetEnvironmentVariable('GIT_AGENTS_INSTALL', $null, 'User')
    }

    # What an update renamed because it was running.
    function Remove-Leftovers {
        if (Test-Path -LiteralPath $bin) {
            Get-ChildItem -LiteralPath $bin -Filter 'git-agents.exe.old-*' -File |
                Remove-Item -Force -ErrorAction SilentlyContinue
        }
    }

    function Same-Dir([string]$a, [string]$b) {
        $a.TrimEnd('\', '/') -ieq $b.TrimEnd('\', '/')
    }

    function Remove-All {
        $manifest = Join-Path $Prefix $manifestName
        if (-not (Test-Path -LiteralPath $manifest)) {
            throw "nothing to uninstall: there is no $manifest"
        }
        # Run through update-git-agents.cmd, that file must outlive this
        # script: cmd.exe reads it again when the script returns, and a
        # deleted batch file makes it fail.
        $runningCmd = $null
        if ($env:GIT_AGENTS_UPDATER) { $runningCmd = Join-Path $bin 'update-git-agents.cmd' }
        foreach ($rel in Get-Content -LiteralPath $manifest) {
            if (-not $rel) { continue }
            $path = Join-Path $Prefix $rel
            if ($runningCmd -and (Same-Dir $path $runningCmd)) { continue }
            if (Test-Path -LiteralPath $path) { Remove-Item -LiteralPath $path -Force }
        }
        Remove-Item -LiteralPath $manifest -Force
        Remove-Leftovers
        # Only folders this left empty.
        foreach ($dir in @($bin, $Prefix)) {
            if ((Test-Path -LiteralPath $dir) -and -not (Get-ChildItem -LiteralPath $dir -Force)) {
                Remove-Item -LiteralPath $dir -Force
            }
        }
        if ($runningCmd -and (Test-Path -LiteralPath $runningCmd)) {
            # Deleted by a detached cmd.exe once the calling one has exited,
            # with the folders if they are empty then.
            $later = "/d /c ping -n 4 127.0.0.1 >nul & del /f /q `"$runningCmd`" & rd `"$bin`" 2>nul & rd `"$Prefix`" 2>nul"
            Start-Process -FilePath cmd.exe -ArgumentList $later -WindowStyle Hidden
        }
        if ($onWindows -and -not $NoPath) {
            $entries = @((Get-UserPath) -split ';' | Where-Object { $_ -and -not (Same-Dir $_ $bin) })
            Set-UserPath $entries
        }
        Write-Host "Uninstalled git-agents from $Prefix; the agent refs in your repositories stay"
    }

    # A release file into $tmp, from -From or the release page.
    function Get-ReleaseFile([string]$name) {
        $dest = Join-Path $tmp $name
        if ($From) {
            Copy-Item -LiteralPath (Join-Path $From $name) -Destination $dest
            return
        }
        try {
            Invoke-WebRequest -UseBasicParsing -Uri "https://github.com/$repo/releases/download/v$Version/$name" -OutFile $dest
            return
        } catch {
            if (-not (Have-Gh)) {
                throw "could not download $name for $Version (with the GitHub CLI signed in, it is tried too)"
            }
        }
        & gh release download "v$Version" --repo $repo --pattern $name --dir $tmp --clobber
        if ($LASTEXITCODE -ne 0) { throw "could not download $name for $Version" }
    }

    function Get-LatestVersion {
        try {
            $release = Invoke-RestMethod -UseBasicParsing -Uri "https://api.github.com/repos/$repo/releases/latest"
            return ([string]$release.tag_name).TrimStart('v')
        } catch {
            if (-not (Have-Gh)) { throw 'could not find the latest release; give -Version' }
        }
        $tag = & gh release view --repo $repo --json tagName --jq .tagName
        if ($LASTEXITCODE -ne 0 -or -not $tag) { throw 'could not find the latest release; give -Version' }
        return ([string]$tag).Trim().TrimStart('v')
    }

    function Test-Checksum([string]$archive) {
        if ($NoVerify) {
            Write-Warning 'checksum verification is disabled: nothing was checked; the download is trusted on TLS alone.'
            return
        }
        Get-ReleaseFile 'SHA256SUMS'
        $expected = $null
        foreach ($line in Get-Content -LiteralPath (Join-Path $tmp 'SHA256SUMS')) {
            $parts = $line -split '\s+', 2
            if ($parts.Count -eq 2 -and $parts[1].TrimStart('*') -eq $archive) { $expected = $parts[0] }
        }
        if (-not $expected) { throw "$archive is not in SHA256SUMS; refusing to install it" }
        $actual = (Get-FileHash -LiteralPath (Join-Path $tmp $archive) -Algorithm SHA256).Hash
        if ($actual -ine $expected) { throw "$archive does not match SHA256SUMS; refusing to install it" }
    }

    # A file that may be running (git-agents.exe in a TUI): Windows can't
    # delete it, but it can rename it out of the way.
    function Remove-Busy([string]$path) {
        if (-not (Test-Path -LiteralPath $path)) { return }
        try {
            Remove-Item -LiteralPath $path -Force
        } catch {
            $old = "$path.old-$([Guid]::NewGuid().ToString('N').Substring(0, 8))"
            Move-Item -LiteralPath $path -Destination $old -Force
        }
    }

    function Write-Updater {
        $ps1 = @'
# Updates git-agents with the current install.ps1, keeping the prefix.
# The options are install.ps1's: -Version, -NoVerify, -Uninstall, -NoPath.
param([string]$Version = '', [switch]$NoVerify, [switch]$Uninstall, [switch]$NoPath)
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
if ($PSVersionTable.PSVersion.Major -lt 6) {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
}
$repo = 'kaans/git-agent'
# This script is in the prefix, next to bin\.
$prefix = $PSScriptRoot
try {
    $script = (Invoke-WebRequest -UseBasicParsing -Uri "https://raw.githubusercontent.com/$repo/master/install.ps1").Content
} catch {
    $script = (& gh api "repos/$repo/contents/install.ps1" -H 'Accept: application/vnd.github.raw') -join "`n"
    if ($LASTEXITCODE -ne 0 -or -not $script) { throw 'could not download install.ps1' }
}
$options = @{ Prefix = $prefix; Version = $Version; NoVerify = $NoVerify; Uninstall = $Uninstall; NoPath = $NoPath }
# Tells install.ps1 that update-git-agents.cmd is running.
$env:GIT_AGENTS_UPDATER = '1'
& ([scriptblock]::Create($script)) @options
'@
        # Only the .cmd is on Path: PowerShell would pick a .ps1 there over
        # it, and the default execution policy refuses to run scripts. One
        # line, ending in `exit /b` (which keeps the exit code): cmd reads a
        # batch file as it goes, and -Uninstall deletes this one.
        $cmd = "@powershell -NoProfile -ExecutionPolicy Bypass -File `"%~dp0..\update-git-agents.ps1`" %* & exit /b`r`n"
        [IO.File]::WriteAllText((Join-Path $Prefix 'update-git-agents.ps1'), $ps1.Replace("`r`n", "`n").Replace("`n", "`r`n"))
        [IO.File]::WriteAllText((Join-Path $bin 'update-git-agents.cmd'), $cmd)
    }

    $tmp = Join-Path ([IO.Path]::GetTempPath()) ("git-agents-install-" + [Guid]::NewGuid().ToString('N'))
    New-Item -ItemType Directory -Path $tmp | Out-Null
    try {
        if ($Uninstall) { Remove-All; return }

        # The machine's, not this process's: x64 PowerShell also runs on ARM64.
        try {
            $arch = [string][Runtime.InteropServices.RuntimeInformation]::OSArchitecture
        } catch {
            # .NET Framework before 4.7.1 lacks RuntimeInformation.
            $arch = $env:PROCESSOR_ARCHITEW6432
            if (-not $arch) { $arch = $env:PROCESSOR_ARCHITECTURE }
            if ($arch -eq 'AMD64') { $arch = 'X64' }
        }
        switch ($arch) {
            'X64' { $cpu = 'x86_64' }
            # switch compares without case: also ARM64.
            'Arm64' { $cpu = 'aarch64' }
            default { throw "no release for $arch; see README.md" }
        }

        $Version = $Version.TrimStart('v')
        if (-not $Version) {
            if ($From) { throw '-From needs -Version' }
            $Version = Get-LatestVersion
        }
        $name = "git-agents-$Version-$cpu-windows"
        $archive = "$name.zip"

        Get-ReleaseFile $archive
        Test-Checksum $archive

        $unpacked = Join-Path $tmp 'unpacked'
        Expand-Archive -LiteralPath (Join-Path $tmp $archive) -DestinationPath $unpacked
        $top = Join-Path $unpacked $name
        if (-not (Test-Path -LiteralPath (Join-Path $top 'bin\git-agents.exe'))) {
            throw "$archive has no bin\git-agents.exe"
        }

        New-Item -ItemType Directory -Path $bin -Force | Out-Null
        Remove-Leftovers
        $installed = New-Object System.Collections.Generic.List[string]
        Push-Location -LiteralPath $top
        try {
            foreach ($file in Get-ChildItem -LiteralPath . -Recurse -File) {
                $rel = (Resolve-Path -LiteralPath $file.FullName -Relative) -replace '^\.[\\/]', ''
                $dest = Join-Path $Prefix $rel
                New-Item -ItemType Directory -Path (Split-Path -Parent $dest) -Force | Out-Null
                Remove-Busy $dest
                Copy-Item -LiteralPath $file.FullName -Destination $dest
                $installed.Add($rel)
            }
        } finally { Pop-Location }
        Write-Updater
        $installed.Add('update-git-agents.ps1')
        $installed.Add('bin\update-git-agents.cmd')
        [IO.File]::WriteAllLines((Join-Path $Prefix $manifestName), $installed)

        $exe = Join-Path $bin 'git-agents.exe'
        if ($onWindows) {
            Write-Host "Installed $(& $exe version) into $Prefix"
        } else {
            Write-Host "Installed git-agents $Version into $Prefix"
        }
        Write-Host 'update-git-agents updates it with the same prefix'

        $onPath = @($env:Path -split ';' | Where-Object { $_ -and (Same-Dir $_ $bin) }).Count -gt 0
        if ($onWindows -and -not $NoPath) {
            $entries = @((Get-UserPath) -split ';' | Where-Object { $_ })
            if (-not @($entries | Where-Object { Same-Dir $_ $bin }).Count) {
                Set-UserPath ($entries + $bin)
                Write-Host "Added $bin to your Path; open a new terminal, then ``git agents`` works in every repository"
            }
            if (-not $onPath) { $env:Path = "$env:Path;$bin" }
        } elseif (-not $onPath) {
            Write-Host "Add $bin to Path; then ``git agents`` works in every repository"
        }
    } finally {
        Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
}

# Everything runs from here, on the last line: a download cut off midway
# never gets here.
Install-GitAgents -Version $Version -Prefix $Prefix -From $From -NoVerify:$NoVerify.IsPresent -Uninstall:$Uninstall.IsPresent -NoPath:$NoPath.IsPresent
