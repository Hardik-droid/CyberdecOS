param(
    [switch]$Json,
    [string]$OutputPath = '',
    [string[]]$Require = @(),
    [string]$RepoRoot = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $RepoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
} else {
    $RepoRoot = [System.IO.Path]::GetFullPath($RepoRoot)
}

function Invoke-NativeCapture {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [string]$Arguments = '',
        [int]$TimeoutMs = 5000
    )

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $Arguments
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true

    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        [void]$proc.Start()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $exited = $proc.WaitForExit($TimeoutMs)
        if (-not $exited) {
            try { $proc.Kill() } catch {}
            return [PSCustomObject]@{
                ExitCode = -1
                StdOut   = ''
                StdErr   = ''
                TimedOut = $true
                Error    = "Timed out after ${TimeoutMs}ms"
            }
        }
        $proc.WaitForExit()
        $stdOut = ($outTask.GetAwaiter().GetResult()) -replace "`0", ''
        $stdErr = ($errTask.GetAwaiter().GetResult()) -replace "`0", ''
        return [PSCustomObject]@{
            ExitCode = $proc.ExitCode
            StdOut   = $stdOut.Trim()
            StdErr   = $stdErr.Trim()
            TimedOut = $false
            Error    = $null
        }
    } catch {
        return [PSCustomObject]@{
            ExitCode = -1
            StdOut   = ''
            StdErr   = ''
            TimedOut = $false
            Error    = $_.Exception.Message
        }
    } finally {
        $proc.Dispose()
    }
}

function Get-FirstLine {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) {
        return $null
    }
    foreach ($line in ($Text -split "`r?`n")) {
        $trimmed = $line.Trim()
        if ($trimmed.Length -gt 0) {
            return $trimmed
        }
    }
    return $null
}

function Find-ToolBinary {
    param(
        [AllowEmptyCollection()][string[]]$CommandNames = @(),
        [AllowEmptyCollection()][string[]]$ExplicitPaths = @(),
        [switch]$PreferExplicit
    )

    if ($PreferExplicit) {
        foreach ($path in $ExplicitPaths) {
            if (-not [string]::IsNullOrWhiteSpace($path) -and (Test-Path -LiteralPath $path -PathType Leaf)) {
                return [PSCustomObject]@{ Path = (Resolve-Path -LiteralPath $path).Path; Source = 'explicit_path' }
            }
        }
    }

    foreach ($name in $CommandNames) {
        $cmd = Get-Command -Name $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $cmd -and -not [string]::IsNullOrWhiteSpace($cmd.Source)) {
            if ($cmd.Source -notlike '*\Microsoft\WindowsApps\*') {
                return [PSCustomObject]@{ Path = $cmd.Source; Source = 'PATH' }
            }
        }
    }

    if (-not $PreferExplicit) {
        foreach ($path in $ExplicitPaths) {
            if (-not [string]::IsNullOrWhiteSpace($path) -and (Test-Path -LiteralPath $path -PathType Leaf)) {
                return [PSCustomObject]@{ Path = (Resolve-Path -LiteralPath $path).Path; Source = 'explicit_path' }
            }
        }
    }

    return $null
}

function Test-ToolProbe {
    param(
        [Parameter(Mandatory = $true)][string]$Name,
        [AllowEmptyCollection()][string[]]$CommandNames = @(),
        [AllowEmptyCollection()][string[]]$ExplicitPaths = @(),
        [string]$VersionArgs = '--version',
        [switch]$PreferExplicit,
        [switch]$ReadErrForVersion,
        [string]$Note = '',
        [AllowEmptyCollection()][string[]]$RequiredSet = @()
    )

    $isRequired = $RequiredSet -contains $Name.ToLowerInvariant()
    $found = Find-ToolBinary -CommandNames $CommandNames -ExplicitPaths $ExplicitPaths -PreferExplicit:$PreferExplicit
    if ($null -eq $found) {
        return [ordered]@{
            name      = $Name
            state     = $(if ($isRequired) { 'missing' } else { 'optional' })
            installed = $false
            required  = $isRequired
            path      = $null
            version   = $null
            source    = $null
            note      = $(if ($Note) { $Note } else { $null })
        }
    }

    $ver = $null
    if (-not [string]::IsNullOrWhiteSpace($VersionArgs)) {
        $res = Invoke-NativeCapture -FilePath $found.Path -Arguments $VersionArgs -TimeoutMs 5000
        if ($res.ExitCode -eq 0 -and -not $res.TimedOut) {
            $raw = if ($ReadErrForVersion -and [string]::IsNullOrWhiteSpace($res.StdOut)) { $res.StdErr } else { $res.StdOut }
            if ([string]::IsNullOrWhiteSpace($raw)) { $raw = $res.StdErr }
            $ver = Get-FirstLine -Text $raw
        }
    }

    return [ordered]@{
        name      = $Name
        state     = 'available'
        installed = $true
        required  = $isRequired
        path      = $found.Path
        version   = $ver
        source    = $found.Source
        note      = $(if ($Note) { $Note } else { $null })
    }
}

# Normalize comma-separated values passed via powershell -File.
$requiredList = New-Object System.Collections.Generic.List[string]
foreach ($item in $Require) {
    if ($null -eq $item) { continue }
    foreach ($part in ($item -split ',')) {
        $trimmed = $part.Trim().ToLowerInvariant()
        if ($trimmed.Length -gt 0 -and -not $requiredList.Contains($trimmed)) {
            $requiredList.Add($trimmed)
        }
    }
}
$requiredArray = $requiredList.ToArray()

$osInfo = Get-CimInstance -ClassName Win32_OperatingSystem
$driveRoot = [System.IO.Path]::GetPathRoot($RepoRoot)
$diskInfo = $null
if (-not [string]::IsNullOrWhiteSpace($driveRoot)) {
    try {
        $di = New-Object System.IO.DriveInfo($driveRoot)
        if ($di.IsReady) {
            $diskInfo = [ordered]@{
                drive       = $di.Name
                total_bytes = [int64]$di.TotalSize
                free_bytes  = [int64]$di.TotalFreeSpace
                used_bytes  = [int64]($di.TotalSize - $di.TotalFreeSpace)
            }
        }
    } catch {
        $diskInfo = $null
    }
}

$dDriveInfo = $null
try {
    $dObj = New-Object System.IO.DriveInfo('D:\')
    if ($dObj.IsReady) {
        $dDriveInfo = [ordered]@{
            drive       = $dObj.Name
            total_bytes = [int64]$dObj.TotalSize
            free_bytes  = [int64]$dObj.TotalFreeSpace
            used_bytes  = [int64]($dObj.TotalSize - $dObj.TotalFreeSpace)
        }
    }
} catch {
    $dDriveInfo = $null
}

$cargoBin = Join-Path $env:USERPROFILE '.cargo\bin'
$platformToolsDir = 'D:\tab\platform-tools-latest-windows\platform-tools'
$qemuDirs = @(
    'C:\Program Files\qemu',
    'C:\Program Files (x86)\qemu',
    'D:\qemu'
)
$ghPaths = @(
    'C:\Program Files\GitHub CLI\gh.exe',
    (Join-Path $env:LOCALAPPDATA 'Programs\GitHub CLI\gh.exe')
)

$toolResults = New-Object System.Collections.Generic.List[object]

$toolResults.Add((Test-ToolProbe -Name 'git' -CommandNames @('git.exe', 'git') -VersionArgs '--version' -RequiredSet $requiredArray))
$toolResults.Add((Test-ToolProbe -Name 'ssh' -CommandNames @('ssh.exe', 'ssh') -ExplicitPaths @((Join-Path $env:SystemRoot 'System32\OpenSSH\ssh.exe')) -VersionArgs '-V' -ReadErrForVersion -RequiredSet $requiredArray))
$toolResults.Add((Test-ToolProbe -Name 'scp' -CommandNames @('scp.exe', 'scp') -ExplicitPaths @((Join-Path $env:SystemRoot 'System32\OpenSSH\scp.exe')) -VersionArgs '' -RequiredSet $requiredArray))
$toolResults.Add((Test-ToolProbe -Name 'gh' -CommandNames @('gh.exe', 'gh') -ExplicitPaths $ghPaths -VersionArgs '--version' -Note 'Optional for Phase 00; needed only for GitHub Actions dispatch/artifact retrieval.' -RequiredSet $requiredArray))
$toolResults.Add((Test-ToolProbe -Name 'qemu-system-x86_64' -CommandNames @('qemu-system-x86_64.exe', 'qemu-system-x86_64') -ExplicitPaths ($qemuDirs | ForEach-Object { Join-Path $_ 'qemu-system-x86_64.exe' }) -VersionArgs '--version' -Note 'Optional for Phase 00; needed for local Windows QEMU runs in Phases 03+.' -RequiredSet $requiredArray))
$toolResults.Add((Test-ToolProbe -Name 'qemu-system-aarch64' -CommandNames @('qemu-system-aarch64.exe', 'qemu-system-aarch64') -ExplicitPaths ($qemuDirs | ForEach-Object { Join-Path $_ 'qemu-system-aarch64.exe' }) -VersionArgs '--version' -Note 'Optional; used only for optional virtual-aarch64 userspace checks.' -RequiredSet $requiredArray))
$toolResults.Add((Test-ToolProbe -Name 'qemu-img' -CommandNames @('qemu-img.exe', 'qemu-img') -ExplicitPaths ($qemuDirs | ForEach-Object { Join-Path $_ 'qemu-img.exe' }) -VersionArgs '--version' -Note 'Optional; useful for disposable QCOW2 overlays in Phases 03+.' -RequiredSet $requiredArray))
$toolResults.Add((Test-ToolProbe -Name 'adb' -CommandNames @('adb.exe', 'adb') -ExplicitPaths @((Join-Path $platformToolsDir 'adb.exe')) -PreferExplicit -VersionArgs 'version' -Note 'Version check only; do not interact with the tablet during Phases 00-09.' -RequiredSet $requiredArray))
$toolResults.Add((Test-ToolProbe -Name 'fastboot' -CommandNames @('fastboot.exe', 'fastboot') -ExplicitPaths @((Join-Path $platformToolsDir 'fastboot.exe')) -PreferExplicit -VersionArgs '--version' -Note 'Version check only; do not interact with the tablet during Phases 00-09.' -RequiredSet $requiredArray))
$toolResults.Add((Test-ToolProbe -Name 'rustc' -CommandNames @('rustc.exe', 'rustc') -ExplicitPaths @((Join-Path $cargoBin 'rustc.exe')) -VersionArgs '--version' -RequiredSet $requiredArray))
$toolResults.Add((Test-ToolProbe -Name 'cargo' -CommandNames @('cargo.exe', 'cargo') -ExplicitPaths @((Join-Path $cargoBin 'cargo.exe')) -VersionArgs '--version' -RequiredSet $requiredArray))
$toolResults.Add((Test-ToolProbe -Name 'rustup' -CommandNames @('rustup.exe', 'rustup') -ExplicitPaths @((Join-Path $cargoBin 'rustup.exe')) -VersionArgs '--version' -RequiredSet $requiredArray))

# Detect Python 3 via py launcher first so we never trigger the Microsoft Store python.exe alias.
$pyRequired = $requiredArray -contains 'python3'
$pyLauncher = Find-ToolBinary -CommandNames @('py.exe', 'py')
$pythonEntry = $null
if ($null -ne $pyLauncher) {
    $pyProbe = Invoke-NativeCapture -FilePath $pyLauncher.Path -Arguments '-3 -c "import json, sys; print(json.dumps({\"exe\": sys.executable, \"ver\": sys.version.split()[0]}))"' -TimeoutMs 5000
    if ($pyProbe.ExitCode -eq 0 -and -not $pyProbe.TimedOut -and -not [string]::IsNullOrWhiteSpace($pyProbe.StdOut)) {
        try {
            $parsedPy = $pyProbe.StdOut | ConvertFrom-Json
            $pythonEntry = [ordered]@{
                name      = 'python3'
                state     = 'available'
                installed = $true
                required  = $pyRequired
                path      = [string]$parsedPy.exe
                version   = "Python $($parsedPy.ver)"
                source    = 'py_launcher'
                note      = 'Resolved via py -3 (avoids WindowsApps alias).'
            }
        } catch {
            $pythonEntry = $null
        }
    }
}
if ($null -eq $pythonEntry) {
    $pythonEntry = Test-ToolProbe -Name 'python3' -CommandNames @('python3.exe', 'python.exe') -VersionArgs '--version' -Note 'WindowsApps stubs are skipped.' -RequiredSet $requiredArray
}
$toolResults.Add($pythonEntry)

$toolResults.Add((Test-ToolProbe -Name 'powershell' -CommandNames @() -ExplicitPaths @((Join-Path $PSHOME 'powershell.exe')) -VersionArgs '' -Note "Current host PowerShell $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))." -RequiredSet $requiredArray))
$toolResults.Add((Test-ToolProbe -Name 'pwsh' -CommandNames @('pwsh.exe', 'pwsh') -VersionArgs '--version' -Note 'Optional; scripts target Windows PowerShell 5.1.' -RequiredSet $requiredArray))
$toolResults.Add((Test-ToolProbe -Name 'tar' -CommandNames @('tar.exe', 'tar') -ExplicitPaths @((Join-Path $env:SystemRoot 'System32\tar.exe')) -VersionArgs '--version' -RequiredSet $requiredArray))
$toolResults.Add((Test-ToolProbe -Name 'curl' -CommandNames @('curl.exe') -ExplicitPaths @((Join-Path $env:SystemRoot 'System32\curl.exe')) -VersionArgs '--version' -RequiredSet $requiredArray))
$toolResults.Add((Test-ToolProbe -Name 'shellcheck' -CommandNames @('shellcheck.exe', 'shellcheck') -VersionArgs '--version' -Note 'Optional on Windows; used on Linux CI for bash script checks.' -RequiredSet $requiredArray))

# Read-only WSL status query without installing, repairing, or launching any distro.
$wslExe = Join-Path $env:SystemRoot 'System32\wsl.exe'
$wslInfo = [ordered]@{
    exe_present      = (Test-Path -LiteralPath $wslExe -PathType Leaf)
    path             = $(if (Test-Path -LiteralPath $wslExe -PathType Leaf) { $wslExe } else { $null })
    state            = 'optional'
    required         = $false
    status_exit_code = $null
    status_summary   = $null
    note             = 'WSL is optional and not required; CyberDeck OS does not install, launch, or depend on WSL or Docker Desktop.'
}
if ($wslInfo.exe_present) {
    $wslRes = Invoke-NativeCapture -FilePath $wslExe -Arguments '--status' -TimeoutMs 5000
    $wslInfo.status_exit_code = $wslRes.ExitCode
    if ($wslRes.TimedOut) {
        $wslInfo.status_summary = 'wsl --status timed out'
    } else {
        $combined = (($wslRes.StdOut + "`n" + $wslRes.StdErr) -split "`r?`n") |
            ForEach-Object { $_.Trim() } |
            Where-Object { $_.Length -gt 0 }
        $wslInfo.status_summary = if ($combined) { ($combined -join '; ') } else { $null }
    }
}

$workspaceExists = Test-Path -LiteralPath $RepoRoot -PathType Container
$gitTool = $toolResults | Where-Object { $_.name -eq 'git' } | Select-Object -First 1
$isGitRepo = $false
if ($workspaceExists -and $null -ne $gitTool -and $gitTool.installed) {
    $gitRes = Invoke-NativeCapture -FilePath $gitTool.path -Arguments ('-C "' + ($RepoRoot.TrimEnd('\')) + '" rev-parse --is-inside-work-tree') -TimeoutMs 5000
    if ($gitRes.ExitCode -eq 0 -and $gitRes.StdOut -eq 'true') {
        $isGitRepo = $true
    }
}

# Report any required tool names that were either missing or unrecognized.
$missingRequired = New-Object System.Collections.Generic.List[string]
foreach ($reqName in $requiredArray) {
    $match = $toolResults | Where-Object { $_.name.ToLowerInvariant() -eq $reqName } | Select-Object -First 1
    if ($null -eq $match -or -not $match.installed) {
        $missingRequired.Add($reqName)
    }
}

$overallOk = ($missingRequired.Count -eq 0)

$report = [ordered]@{
    schema_version   = 1
    timestamp_utc    = [DateTimeOffset]::UtcNow.ToString('o')
    ok               = $overallOk
    workspace        = [ordered]@{
        path        = $RepoRoot
        exists      = $workspaceExists
        is_git_repo = $isGitRepo
    }
    windows          = [ordered]@{
        caption      = [string]$osInfo.Caption
        version      = [string]$osInfo.Version
        build_number = [string]$osInfo.BuildNumber
        architecture = [string]$osInfo.OSArchitecture
    }
    powershell       = [ordered]@{
        version = $PSVersionTable.PSVersion.ToString()
        edition = [string]$PSVersionTable.PSEdition
    }
    disk             = [ordered]@{
        workspace_drive = $diskInfo
        d_drive         = $dDriveInfo
    }
    wsl              = $wslInfo
    required_tools   = $requiredArray
    missing_required = $missingRequired.ToArray()
    tools            = $toolResults.ToArray()
}

$jsonText = $report | ConvertTo-Json -Depth 8

if (-not [string]::IsNullOrWhiteSpace($OutputPath)) {
    $resolvedOut = [System.IO.Path]::GetFullPath($OutputPath)
    $outDir = Split-Path -Path $resolvedOut -Parent
    if (-not [string]::IsNullOrWhiteSpace($outDir) -and -not (Test-Path -LiteralPath $outDir)) {
        [void](New-Item -ItemType Directory -Path $outDir -Force)
    }
    [System.IO.File]::WriteAllText($resolvedOut, $jsonText + "`n", (New-Object System.Text.UTF8Encoding($false)))
}

if ($Json) {
    [Console]::Out.WriteLine($jsonText)
} else {
    Write-Output 'CyberDeck OS Host Doctor'
    Write-Output ('Timestamp (UTC): ' + $report.timestamp_utc)
    Write-Output ('Workspace:       ' + $report.workspace.path + ' (exists=' + $report.workspace.exists + ', git_repo=' + $report.workspace.is_git_repo + ')')
    Write-Output ('Windows:         ' + $report.windows.caption + ' (' + $report.windows.version + ', ' + $report.windows.architecture + ')')
    Write-Output ('PowerShell:      ' + $report.powershell.version + ' (' + $report.powershell.edition + ')')
    if ($null -ne $report.disk.d_drive) {
        $freeGiB = [Math]::Round($report.disk.d_drive.free_bytes / 1GB, 2)
        Write-Output ('Drive D: free:   ' + $report.disk.d_drive.free_bytes + ' bytes (' + $freeGiB + ' GiB)')
    }
    Write-Output ('WSL (optional):  exe_present=' + $report.wsl.exe_present + ', exit=' + $report.wsl.status_exit_code + ', summary=' + $report.wsl.status_summary)
    Write-Output ''
    Write-Output 'Tools:'
    foreach ($t in $report.tools) {
        $verText = if ($t.version) { $t.version } else { '-' }
        $pathText = if ($t.path) { $t.path } else { '-' }
        Write-Output ('  [{0,-9}] {1,-20} {2} | {3}' -f $t.state, $t.name, $pathText, $verText)
    }
    if (-not $overallOk) {
        [Console]::Error.WriteLine('ERROR: Missing required tool(s): ' + ($missingRequired -join ', '))
    } else {
        Write-Output ''
        Write-Output 'Result: OK (no required tools missing; optional tools may be absent).'
    }
}

if (-not $overallOk) {
    if ($Json) {
        [Console]::Error.WriteLine('ERROR: Missing required tool(s): ' + ($missingRequired -join ', '))
    }
    exit 2
}
exit 0
