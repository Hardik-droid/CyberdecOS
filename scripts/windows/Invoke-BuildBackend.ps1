<#
.SYNOPSIS
    CyberDeck OS Windows build-backend orchestrator (Phase 01).
.DESCRIPTION
    Dispatches or executes virtual-x86_64 Linux builds via either an authorized
    GitHub Actions workflow (gh CLI) or an explicitly configured Remote SSH Linux
    host alias. Fails closed without -Authorized, missing tools/config, or
    unverified config/sources.lock.json for build stages.
    Never requires WSL or Docker Desktop. Never publishes repositories, logs in,
    disables SSH host-key checking, or interacts with physical tablet hardware.
#>
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('GitHub', 'Remote')]
    [string]$Backend,

    [Parameter(Mandatory = $true)]
    [ValidateSet('virtual-x86_64')]
    [string]$Target,

    [Parameter(Mandatory = $true)]
    [ValidateSet('doctor', 'validate', 'build', 'build-and-smoke', 'fetch-artifact')]
    [string]$Stage,

    [ValidateSet('console')]
    [string]$Profile = 'console',

    [string]$RemoteHostAlias = '',
    [string]$RemoteWorkDir = '',
    [string]$RunId = '',
    [string]$BuildId = '',
    [ValidateRange(30, 600)]
    [int]$TimeoutSeconds = 180,
    [ValidateRange(5, 120)]
    [int]$SshConnectTimeoutSeconds = 15,
    [switch]$Authorized,
    [switch]$DryRun,
    [string]$RepoRoot = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $RepoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
} else {
    $RepoRoot = [System.IO.Path]::GetFullPath($RepoRoot)
}

function Write-Err {
    param([Parameter(Mandatory = $true)][string]$Message)
    [Console]::Error.WriteLine('ERROR: ' + $Message)
}

function Quote-WinArg {
    param([Parameter(Mandatory = $true)][AllowEmptyString()][string]$Arg)
    if ($Arg.Length -eq 0) {
        return '""'
    }
    if ($Arg -notmatch '[\s"]') {
        return $Arg
    }
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.Append('"')
    $backslashes = 0
    for ($i = 0; $i -lt $Arg.Length; $i++) {
        $ch = $Arg[$i]
        if ($ch -eq '\') {
            $backslashes++
        } elseif ($ch -eq '"') {
            [void]$sb.Append(('\' * ($backslashes * 2 + 1)))
            [void]$sb.Append('"')
            $backslashes = 0
        } else {
            if ($backslashes -gt 0) {
                [void]$sb.Append(('\' * $backslashes))
                $backslashes = 0
            }
            [void]$sb.Append($ch)
        }
    }
    if ($backslashes -gt 0) {
        [void]$sb.Append(('\' * ($backslashes * 2)))
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Invoke-NativeArray {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][string[]]$ArgArray,
        [int]$TimeoutMs = 60000
    )
    $quoted = ($ArgArray | ForEach-Object { Quote-WinArg -Arg $_ }) -join ' '
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $quoted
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
                ExitCode = 124
                StdOut   = ''
                StdErr   = "Command timed out after ${TimeoutMs}ms"
                TimedOut = $true
            }
        }
        $proc.WaitForExit()
        return [PSCustomObject]@{
            ExitCode = $proc.ExitCode
            StdOut   = ($outTask.GetAwaiter().GetResult())
            StdErr   = ($errTask.GetAwaiter().GetResult())
            TimedOut = $false
        }
    } finally {
        $proc.Dispose()
    }
}

function Find-Executable {
    param(
        [Parameter(Mandatory = $true)][string[]]$Names,
        [string[]]$FallbackPaths = @()
    )
    foreach ($n in $Names) {
        $cmd = Get-Command -Name $n -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $cmd -and -not [string]::IsNullOrWhiteSpace($cmd.Source)) {
            if ($cmd.Source -notlike '*\Microsoft\WindowsApps\*') {
                return $cmd.Source
            }
        }
    }
    foreach ($p in $FallbackPaths) {
        if (-not [string]::IsNullOrWhiteSpace($p) -and (Test-Path -LiteralPath $p -PathType Leaf)) {
            return (Resolve-Path -LiteralPath $p).Path
        }
    }
    return $null
}

function Test-SafeId {
    param([string]$Value)
    return ($Value -cmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$')
}

function Test-SafeRemoteAlias {
    param([string]$Value)
    return ($Value -cmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')
}

function Test-SafeRemotePosixDir {
    param([string]$Value)
    if ([string]::IsNullOrWhiteSpace($Value)) {
        return $false
    }
    if ($Value -cnotmatch '^/[A-Za-z0-9._/-]+$') {
        return $false
    }
    if ($Value -match '(^|/)\.\.(/|$)' -or $Value -match '//') {
        return $false
    }
    $trimmed = $Value.TrimEnd('/')
    $segments = @($trimmed -split '/' | Where-Object { $_.Length -gt 0 })
    if ($segments.Count -lt 2) {
        return $false
    }
    $blockedRoots = @('/bin', '/boot', '/dev', '/etc', '/lib', '/lib64', '/proc', '/root', '/run', '/sbin', '/sys', '/usr', '/var')
    foreach ($b in $blockedRoots) {
        if ($trimmed -eq $b -or $trimmed.StartsWith($b + '/')) {
            return $false
        }
    }
    return $true
}

function Test-SshConfigHasAlias {
    param([Parameter(Mandatory = $true)][string]$Alias)
    $configPath = Join-Path $env:USERPROFILE '.ssh\config'
    if (-not (Test-Path -LiteralPath $configPath -PathType Leaf)) {
        return $false
    }
    $lines = Get-Content -LiteralPath $configPath -ErrorAction SilentlyContinue
    foreach ($line in $lines) {
        if ($line -match '^\s*Host\s+(.+)$') {
            $patterns = $Matches[1] -split '\s+'
            foreach ($pat in $patterns) {
                if ($pat -eq $Alias) {
                    return $true
                }
            }
        }
    }
    return $false
}

function Test-SourceLockVerified {
    param([Parameter(Mandatory = $true)][string]$LockPath)
    if (-not (Test-Path -LiteralPath $LockPath -PathType Leaf)) {
        return [PSCustomObject]@{ Ok = $false; Reason = "Missing source lock file: $LockPath" }
    }
    try {
        $lock = Get-Content -LiteralPath $LockPath -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        return [PSCustomObject]@{ Ok = $false; Reason = "Malformed JSON in source lock: $($_.Exception.Message)" }
    }
    if ($lock.schema_version -ne 1) {
        return [PSCustomObject]@{ Ok = $false; Reason = "Unsupported schema_version in sources.lock.json" }
    }
    if ($lock.lock_ready_for_build -ne $true -or $lock.verification_status -ne 'VERIFIED') {
        return [PSCustomObject]@{ Ok = $false; Reason = "sources.lock.json is not VERIFIED (verification_status=$($lock.verification_status), lock_ready_for_build=$($lock.lock_ready_for_build))" }
    }
    return [PSCustomObject]@{ Ok = $true; Reason = 'VERIFIED' }
}

function Test-ArtifactBundleStrict {
    param(
        [Parameter(Mandatory = $true)][string]$BundleDir,
        [Parameter(Mandatory = $true)][string]$ExpectedTarget,
        [string]$ExpectedBuildId = ''
    )
    $requiredFiles = @(
        'kernel',
        'initramfs',
        'rootfs.ext4',
        'manifest.json',
        'SHA256SUMS',
        'boot-instructions.md',
        'build.log',
        'package-manifest.txt'
    )
    $allowedOptional = @('vm-serial.log')
    $allAllowed = $requiredFiles + $allowedOptional

    if (-not (Test-Path -LiteralPath $BundleDir -PathType Container)) {
        return [PSCustomObject]@{ Ok = $false; Reason = "Bundle directory missing: $BundleDir"; BuildId = $null }
    }

    $entries = @(Get-ChildItem -LiteralPath $BundleDir -Force)
    foreach ($entry in $entries) {
        if ($entry.PSIsContainer) {
            return [PSCustomObject]@{ Ok = $false; Reason = "Unexpected subdirectory in artifact bundle: $($entry.Name)"; BuildId = $null }
        }
        if ($allAllowed -notcontains $entry.Name) {
            return [PSCustomObject]@{ Ok = $false; Reason = "Unexpected file in artifact bundle: $($entry.Name)"; BuildId = $null }
        }
    }
    foreach ($req in $requiredFiles) {
        if (-not (Test-Path -LiteralPath (Join-Path $BundleDir $req) -PathType Leaf)) {
            return [PSCustomObject]@{ Ok = $false; Reason = "Missing required artifact file: $req"; BuildId = $null }
        }
    }

    try {
        $manifest = Get-Content -LiteralPath (Join-Path $BundleDir 'manifest.json') -Raw -Encoding UTF8 | ConvertFrom-Json
    } catch {
        return [PSCustomObject]@{ Ok = $false; Reason = "Malformed manifest.json: $($_.Exception.Message)"; BuildId = $null }
    }

    if ($manifest.schema_version -ne 1 -or
        $manifest.target -ne $ExpectedTarget -or
        $manifest.architecture -ne 'x86_64' -or
        $manifest.debian_arch -ne 'amd64' -or
        $manifest.distribution -ne 'debian' -or
        $manifest.debian_release -ne '13' -or
        $manifest.suite -ne 'trixie' -or
        $manifest.boot_method -ne 'qemu-direct-linux') {
        return [PSCustomObject]@{ Ok = $false; Reason = "Manifest identity mismatch for target $ExpectedTarget"; BuildId = $null }
    }

    $actualBuildId = [string]$manifest.build_id
    if (-not (Test-SafeId -Value $actualBuildId)) {
        return [PSCustomObject]@{ Ok = $false; Reason = "Invalid manifest build_id: $actualBuildId"; BuildId = $null }
    }
    if (-not [string]::IsNullOrWhiteSpace($ExpectedBuildId) -and $actualBuildId -ne $ExpectedBuildId) {
        return [PSCustomObject]@{ Ok = $false; Reason = "Manifest build_id '$actualBuildId' does not match requested '$ExpectedBuildId'"; BuildId = $null }
    }

    $seenNames = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    foreach ($f in $manifest.files) {
        $name = [string]$f.name
        if ([string]::IsNullOrWhiteSpace($name) -or $name -match '[/\\]' -or $name -eq '..' -or $name -eq '.') {
            return [PSCustomObject]@{ Ok = $false; Reason = "Unsafe path in manifest.json: $name"; BuildId = $null }
        }
        if (-not $seenNames.Add($name)) {
            return [PSCustomObject]@{ Ok = $false; Reason = "Duplicate file entry in manifest.json: $name"; BuildId = $null }
        }
        $fp = Join-Path $BundleDir $name
        if (-not (Test-Path -LiteralPath $fp -PathType Leaf)) {
            return [PSCustomObject]@{ Ok = $false; Reason = "Manifest file missing on disk: $name"; BuildId = $null }
        }
        $info = Get-Item -LiteralPath $fp
        if ($info.Length -ne [int64]$f.size_bytes) {
            return [PSCustomObject]@{ Ok = $false; Reason = "Size mismatch for $name"; BuildId = $null }
        }
        $hash = (Get-FileHash -LiteralPath $fp -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($hash -ne ([string]$f.sha256).ToLowerInvariant()) {
            return [PSCustomObject]@{ Ok = $false; Reason = "SHA-256 mismatch for $name"; BuildId = $null }
        }
    }

    foreach ($payload in @('kernel', 'initramfs', 'rootfs.ext4')) {
        if (-not $seenNames.Contains($payload)) {
            return [PSCustomObject]@{ Ok = $false; Reason = "Required payload missing from manifest.json files[]: $payload"; BuildId = $null }
        }
    }

    $sumLines = @(Get-Content -LiteralPath (Join-Path $BundleDir 'SHA256SUMS') -Encoding UTF8 | Where-Object { -not [string]::IsNullOrWhiteSpace($_) })
    $sumSeen = New-Object 'System.Collections.Generic.HashSet[string]' ([System.StringComparer]::Ordinal)
    foreach ($line in $sumLines) {
        if ($line -notmatch '^([0-9a-fA-F]{64}) [ *](.+)$') {
            return [PSCustomObject]@{ Ok = $false; Reason = "Malformed line in SHA256SUMS"; BuildId = $null }
        }
        $expectedHash = $Matches[1].ToLowerInvariant()
        $entryName = $Matches[2]
        if ($entryName -match '[/\\]' -or $entryName -eq '..' -or $entryName -eq '.') {
            return [PSCustomObject]@{ Ok = $false; Reason = "Unsafe path in SHA256SUMS: $entryName"; BuildId = $null }
        }
        if (-not $sumSeen.Add($entryName)) {
            return [PSCustomObject]@{ Ok = $false; Reason = "Duplicate entry in SHA256SUMS: $entryName"; BuildId = $null }
        }
        $fp = Join-Path $BundleDir $entryName
        if (-not (Test-Path -LiteralPath $fp -PathType Leaf)) {
            return [PSCustomObject]@{ Ok = $false; Reason = "File referenced by SHA256SUMS missing: $entryName"; BuildId = $null }
        }
        $actualHash = (Get-FileHash -LiteralPath $fp -Algorithm SHA256).Hash.ToLowerInvariant()
        if ($actualHash -ne $expectedHash) {
            return [PSCustomObject]@{ Ok = $false; Reason = "SHA256SUMS digest mismatch for $entryName"; BuildId = $null }
        }
    }
    foreach ($payload in @('kernel', 'initramfs', 'rootfs.ext4')) {
        if (-not $sumSeen.Contains($payload)) {
            return [PSCustomObject]@{ Ok = $false; Reason = "Required payload missing from SHA256SUMS: $payload"; BuildId = $null }
        }
    }

    return [PSCustomObject]@{ Ok = $true; Reason = 'OK'; BuildId = $actualBuildId }
}

# --- Input Validation ---
if (-not [string]::IsNullOrWhiteSpace($BuildId) -and -not (Test-SafeId -Value $BuildId)) {
    Write-Err "Invalid -BuildId '$BuildId'. Must match ^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$"
    exit 2
}

$lockCheck = Test-SourceLockVerified -LockPath (Join-Path $RepoRoot 'config\sources.lock.json')
if (($Stage -eq 'build' -or $Stage -eq 'build-and-smoke') -and -not $lockCheck.Ok -and -not $DryRun) {
    Write-Err "Refusing build stage before source lock is verified: $($lockCheck.Reason)"
    exit 4
}

# Source exclusions for Remote transfer (never copy private data, artifacts, or .git).
$tarExcludes = @(
    'artifacts',
    'work',
    'diagnostics',
    'recovery',
    '.git',
    'target',
    '__pycache__',
    '.pytest_cache',
    '*.pyc',
    '*.log',
    '*.tmp',
    '.env',
    '.env.*',
    '*.pem',
    '*.key',
    '*.ppk',
    '*.pfx',
    '*.p12',
    'id_rsa',
    'id_ed25519',
    'id_ecdsa',
    'known_hosts',
    '*.img',
    '*.ext4',
    '*.qcow2',
    '*.iso',
    '*.raw'
)

if ($Backend -eq 'GitHub') {
    if ($Stage -eq 'fetch-artifact') {
        if ($RunId -cnotmatch '^[0-9]+$') {
            Write-Err "GitHub fetch-artifact requires an explicit numeric -RunId (never selects arbitrary newest artifact)."
            exit 2
        }
    }

    $ghPaths = @(
        'C:\Program Files\GitHub CLI\gh.exe',
        (Join-Path $env:LOCALAPPDATA 'Programs\GitHub CLI\gh.exe')
    )
    $ghBin = Find-Executable -Names @('gh.exe', 'gh') -FallbackPaths $ghPaths

    if ($Stage -eq 'validate') {
        $plannedArgs = @('workflow', 'run', 'validate.yml', '-f', 'check_builder_tools=true')
    } elseif ($Stage -eq 'fetch-artifact') {
        $plannedArgs = @('run', 'download', $RunId, '--dir', (Join-Path $RepoRoot ('work\gh-download-' + $RunId)))
    } else {
        $plannedArgs = @(
            'workflow', 'run', 'build-virtual.yml',
            '-f', ('target=' + $Target),
            '-f', ('profile=' + $Profile),
            '-f', ('stage=' + $Stage),
            '-f', ('timeout_seconds=' + $TimeoutSeconds)
        )
        if (-not [string]::IsNullOrWhiteSpace($BuildId)) {
            $plannedArgs += @('-f', ('build_id=' + $BuildId))
        }
    }

    if ($DryRun) {
        Write-Output 'DRY-RUN: Backend=GitHub'
        Write-Output ('Target:      ' + $Target)
        Write-Output ('Stage:       ' + $Stage)
        Write-Output ('Authorized:  ' + $Authorized.IsPresent)
        Write-Output ('gh binary:   ' + $(if ($ghBin) { $ghBin } else { 'MISSING' }))
        Write-Output ('Source lock: ' + $lockCheck.Reason)
        Write-Output ('Planned cmd: gh ' + (($plannedArgs | ForEach-Object { Quote-WinArg -Arg $_ }) -join ' '))
        exit 0
    }

    if (-not $Authorized) {
        Write-Err 'Refusing GitHub Actions dispatch/download without explicit -Authorized switch (no silent publication or remote CI execution).'
        exit 3
    }
    if ($null -eq $ghBin) {
        Write-Err 'GitHub CLI (gh) is not installed. Pure-Git alternative (no gh required): push to main for validate.yml, or push a tag matching virtual-build-* for build-virtual.yml (only after explicit authorization).'
        exit 2
    }

    $authRes = Invoke-NativeArray -FilePath $ghBin -ArgArray @('auth', 'status') -TimeoutMs 15000
    if ($authRes.ExitCode -ne 0) {
        Write-Err 'GitHub CLI is not authenticated. Authenticate explicitly before retrying (this script will not log in or publish).'
        exit 3
    }

    if ($Stage -eq 'fetch-artifact') {
        $stagingDir = Join-Path $RepoRoot ('work\gh-download-' + $RunId)
        if (Test-Path -LiteralPath $stagingDir) {
            Remove-Item -LiteralPath $stagingDir -Recurse -Force
        }
        [void](New-Item -ItemType Directory -Path $stagingDir -Force)
        $dlRes = Invoke-NativeArray -FilePath $ghBin -ArgArray @('run', 'download', $RunId, '--dir', $stagingDir) -TimeoutMs 300000
        if ($dlRes.ExitCode -ne 0) {
            Write-Err ('gh run download failed (exit ' + $dlRes.ExitCode + '): ' + $dlRes.StdErr.Trim())
            exit $dlRes.ExitCode
        }
        $subDirs = @(Get-ChildItem -LiteralPath $stagingDir -Directory)
        $bundleCandidate = if ($subDirs.Count -eq 1 -and (Test-Path -LiteralPath (Join-Path $subDirs[0].FullName 'manifest.json') -PathType Leaf)) {
            $subDirs[0].FullName
        } else {
            $stagingDir
        }
        $ver = Test-ArtifactBundleStrict -BundleDir $bundleCandidate -ExpectedTarget $Target -ExpectedBuildId $BuildId
        if (-not $ver.Ok) {
            Write-Err ('Downloaded artifact verification FAILED (refusing copy into artifacts/): ' + $ver.Reason)
            exit 5
        }
        $destDir = Join-Path $RepoRoot ('artifacts\' + $Target + '\' + $ver.BuildId)
        if (Test-Path -LiteralPath $destDir) {
            Write-Err ('Destination artifact directory already exists (refusing overwrite): ' + $destDir)
            exit 5
        }
        [void](New-Item -ItemType Directory -Path (Split-Path -Path $destDir -Parent) -Force)
        Copy-Item -LiteralPath $bundleCandidate -Destination $destDir -Recurse
        Write-Output ('Verified and delivered artifact bundle to: ' + $destDir)
        exit 0
    }

    $dispatchRes = Invoke-NativeArray -FilePath $ghBin -ArgArray $plannedArgs -TimeoutMs 60000
    if ($dispatchRes.ExitCode -ne 0) {
        Write-Err ('gh workflow dispatch failed (exit ' + $dispatchRes.ExitCode + '): ' + $dispatchRes.StdErr.Trim())
        exit $dispatchRes.ExitCode
    }
    Write-Output $dispatchRes.StdOut.Trim()
    exit 0
}

# --- Remote SSH Backend ---
if ($Stage -eq 'fetch-artifact') {
    Write-Err 'Stage fetch-artifact is supported only on -Backend GitHub; use Remote stage outputs explicitly.'
    exit 2
}
if ([string]::IsNullOrWhiteSpace($RemoteHostAlias) -or -not (Test-SafeRemoteAlias -Value $RemoteHostAlias)) {
    Write-Err 'Remote backend requires a strict SSH config alias via -RemoteHostAlias (^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$).'
    exit 2
}
if ([string]::IsNullOrWhiteSpace($RemoteWorkDir)) {
    Write-Err 'Remote backend requires an explicit native Linux path via -RemoteWorkDir (e.g., /srv/cyberdeck-build).'
    exit 2
}
if (-not (Test-SafeRemotePosixDir -Value $RemoteWorkDir)) {
    Write-Err "Unsafe or invalid -RemoteWorkDir '$RemoteWorkDir'."
    exit 2
}

$sshBin = Find-Executable -Names @('ssh.exe', 'ssh') -FallbackPaths @((Join-Path $env:SystemRoot 'System32\OpenSSH\ssh.exe'))
$tarBin = Find-Executable -Names @('tar.exe', 'tar') -FallbackPaths @((Join-Path $env:SystemRoot 'System32\tar.exe'))
$hasAlias = Test-SshConfigHasAlias -Alias $RemoteHostAlias

$sshBaseArgs = @(
    '-o', 'BatchMode=yes',
    '-o', 'StrictHostKeyChecking=yes',
    '-o', 'PasswordAuthentication=no',
    '-o', 'KbdInteractiveAuthentication=no',
    '-o', ('ConnectTimeout=' + $SshConnectTimeoutSeconds),
    '-o', 'ServerAliveInterval=15',
    '-o', 'ServerAliveCountMax=3',
    '--', $RemoteHostAlias
)

$remoteWorkTrim = $RemoteWorkDir.TrimEnd('/')
if ($Stage -eq 'doctor') {
    $remoteCmd = 'cd ' + $remoteWorkTrim + '/src && bash scripts/linux/doctor.sh --workspace ' + $remoteWorkTrim + '/work'
} elseif ($Stage -eq 'validate') {
    $remoteCmd = 'cd ' + $remoteWorkTrim + '/src && shopt -s nullglob && for s in scripts/linux/*.sh distro/init/*.sh; do bash -n "$s"; done && bash scripts/linux/doctor.sh --workspace ' + $remoteWorkTrim + '/work'
} elseif ($Stage -eq 'build') {
    $buildFlag = if (-not [string]::IsNullOrWhiteSpace($BuildId)) { ' --build-id ' + $BuildId } else { '' }
    $remoteCmd = 'cd ' + $remoteWorkTrim + '/src && bash scripts/linux/doctor.sh --workspace ' + $remoteWorkTrim + '/work --require-lock && bash scripts/linux/build-virtual.sh --profile ' + $Profile + ' --out ' + $remoteWorkTrim + '/out --workspace ' + $remoteWorkTrim + '/work' + $buildFlag + ' && bash scripts/linux/verify-artifacts.sh ' + $remoteWorkTrim + '/out'
} else {
    $buildFlag = if (-not [string]::IsNullOrWhiteSpace($BuildId)) { ' --build-id ' + $BuildId } else { '' }
    $remoteCmd = 'cd ' + $remoteWorkTrim + '/src && bash scripts/linux/doctor.sh --workspace ' + $remoteWorkTrim + '/work --require-lock && bash scripts/linux/build-virtual.sh --profile ' + $Profile + ' --out ' + $remoteWorkTrim + '/out --workspace ' + $remoteWorkTrim + '/work' + $buildFlag + ' && bash scripts/linux/verify-artifacts.sh ' + $remoteWorkTrim + '/out && python3 scripts/ci/qemu_smoke.py --artifact-dir ' + $remoteWorkTrim + '/out --timeout ' + $TimeoutSeconds
}

if ($DryRun) {
    Write-Output 'DRY-RUN: Backend=Remote'
    Write-Output ('Target:          ' + $Target)
    Write-Output ('Stage:           ' + $Stage)
    Write-Output ('Authorized:      ' + $Authorized.IsPresent)
    Write-Output ('SSH alias:       ' + $RemoteHostAlias + ' (in ssh config=' + $hasAlias + ')')
    Write-Output ('Remote work dir: ' + $remoteWorkTrim)
    Write-Output ('ssh binary:      ' + $(if ($sshBin) { $sshBin } else { 'MISSING' }))
    Write-Output ('tar binary:      ' + $(if ($tarBin) { $tarBin } else { 'MISSING' }))
    Write-Output ('Source lock:     ' + $lockCheck.Reason)
    Write-Output ('Excludes count:  ' + $tarExcludes.Count + ' (includes artifacts, work, diagnostics, recovery, .git)')
    Write-Output ('Planned ssh:     ssh ' + (($sshBaseArgs | ForEach-Object { Quote-WinArg -Arg $_ }) -join ' ') + ' <remote-cmd>')
    Write-Output ('Planned remote:  ' + $remoteCmd)
    exit 0
}

if (-not $Authorized) {
    Write-Err 'Refusing remote SSH connection without explicit -Authorized switch.'
    exit 3
}
if ($null -eq $sshBin -or $null -eq $tarBin) {
    Write-Err 'Both ssh.exe and tar.exe are required for -Backend Remote.'
    exit 2
}
if (-not $hasAlias) {
    Write-Err "SSH config alias '$RemoteHostAlias' not found in ~/.ssh/config. Configure the host and verified known_hosts entry manually before retrying."
    exit 3
}

# Create bounded source tarball inside work/ excluding private/generated dirs and .git.
$stageTemp = Join-Path $RepoRoot 'work\remote-stage'
[void](New-Item -ItemType Directory -Path $stageTemp -Force)
$tarPath = Join-Path $stageTemp 'cyberdeck-src.tar.gz'
try {
    $tarArgs = @('-czf', $tarPath)
    foreach ($ex in $tarExcludes) {
        $tarArgs += @('--exclude', $ex)
    }
    $tarArgs += @('-C', $RepoRoot, '.')
    $tarRes = Invoke-NativeArray -FilePath $tarBin -ArgArray $tarArgs -TimeoutMs 120000
    if ($tarRes.ExitCode -ne 0) {
        Write-Err ('Source archive creation failed (exit ' + $tarRes.ExitCode + '): ' + $tarRes.StdErr.Trim())
        exit $tarRes.ExitCode
    }

    $prepArgs = $sshBaseArgs + @('mkdir -p ' + $remoteWorkTrim + '/src ' + $remoteWorkTrim + '/work ' + $remoteWorkTrim + '/out && tar -xzf - -C ' + $remoteWorkTrim + '/src')
    # Stream archive via stdin using cmd-free ProcessStartInfo.
    $quotedPrep = ($prepArgs | ForEach-Object { Quote-WinArg -Arg $_ }) -join ' '
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $sshBin
    $psi.Arguments = $quotedPrep
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.CreateNoWindow = $true
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try {
        [void]$proc.Start()
        $outTask = $proc.StandardOutput.ReadToEndAsync()
        $errTask = $proc.StandardError.ReadToEndAsync()
        $fs = [System.IO.File]::OpenRead($tarPath)
        try {
            $fs.CopyTo($proc.StandardInput.BaseStream)
        } catch [System.IO.IOException] {
            # Remote side closed stdin early; collect exit code and stderr below.
        } finally {
            $fs.Dispose()
            try { $proc.StandardInput.Close() } catch {}
        }
        $waitMs = [Math]::Max(60000, $SshConnectTimeoutSeconds * 4000)
        if (-not $proc.WaitForExit($waitMs)) {
            try { $proc.Kill() } catch {}
            Write-Err 'Remote source upload timed out.'
            exit 124
        }
        $proc.WaitForExit()
        if ($proc.ExitCode -ne 0) {
            Write-Err ('Remote source upload failed (exit ' + $proc.ExitCode + '): ' + $errTask.GetAwaiter().GetResult().Trim())
            exit $proc.ExitCode
        }
    } finally {
        $proc.Dispose()
    }

    $execTimeoutMs = [Math]::Max(60000, ($TimeoutSeconds + 600) * 1000)
    $runRes = Invoke-NativeArray -FilePath $sshBin -ArgArray ($sshBaseArgs + @('timeout --signal=TERM --kill-after=10 ' + ($TimeoutSeconds + 300) + ' bash -lc ' + ("'" + $remoteCmd.Replace("'", "'\''") + "'"))) -TimeoutMs $execTimeoutMs
    if (-not [string]::IsNullOrWhiteSpace($runRes.StdOut)) {
        Write-Output $runRes.StdOut.TrimEnd()
    }
    if (-not [string]::IsNullOrWhiteSpace($runRes.StdErr)) {
        [Console]::Error.WriteLine($runRes.StdErr.TrimEnd())
    }
    exit $runRes.ExitCode
} finally {
    if (Test-Path -LiteralPath $tarPath -PathType Leaf) {
        Remove-Item -LiteralPath $tarPath -Force -ErrorAction SilentlyContinue
    }
}
