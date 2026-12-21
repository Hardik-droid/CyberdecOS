param(
    [string]$ArtifactDir = '',
    [ValidateSet('console', 'gui')][string]$Mode = 'console',
    [ValidateSet('auto', 'sdl', 'gtk', 'none')][string]$Display = 'auto',
    [string]$SerialLog = '',
    [ValidateSet('stdio-and-log', 'file', 'stdio')][string]$SerialMode = 'stdio-and-log',
    [switch]$DryRun,
    [ValidateRange(256, 16384)][int]$MemoryMB = 2048,
    [ValidateRange(1, 16)][int]$Smp = 2,
    [ValidateSet('tcg', 'whpx', 'kvm')][string]$Accel = 'tcg',
    [ValidateSet('auto', 'copy', 'overlay')][string]$DiskMode = 'auto',
    [string]$WorkDir = '',
    [string]$QemuPath = '',
    [switch]$KeepOverlay,
    [string]$OverlayPath = '',
    [switch]$VerboseConsole,
    [switch]$ConsoleRecovery,
    [ValidateSet('auto', 'virtio-vga', 'std')][string]$GraphicsDevice = 'auto',
    [switch]$ConfigureDevLogin,
    [string]$Resolution = '1280x800',
    [switch]$EnableSmokeArg,
    [string]$SmokeArg = 'cyberdeck.smoke=1'
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# CyberDeck OS Phase 03 Windows QEMU launcher (virtual-x86_64 only).
# - Windows PowerShell 5.1 compatible, StrictMode, spaces-in-path safe.
# - Fails closed if artifact bundle is missing/invalid before launching QEMU.
# - Does NOT install QEMU, Hyper-V, WSL, or Docker Desktop.
# - Does NOT enable external networking by default (-nic none).

function Find-Executable {
    param(
        [string]$ExplicitPath = '',
        [AllowEmptyCollection()][string[]]$CommandNames = @(),
        [AllowEmptyCollection()][string[]]$FallbackPaths = @()
    )

    if (-not [string]::IsNullOrWhiteSpace($ExplicitPath)) {
        if (Test-Path -LiteralPath $ExplicitPath -PathType Leaf) {
            return (Resolve-Path -LiteralPath $ExplicitPath).Path
        }
        return $null
    }

    foreach ($name in $CommandNames) {
        $cmd = Get-Command -Name $name -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($null -ne $cmd -and -not [string]::IsNullOrWhiteSpace($cmd.Source)) {
            if ($cmd.Source -notlike '*\Microsoft\WindowsApps\*') {
                return $cmd.Source
            }
        }
    }

    foreach ($candidate in $FallbackPaths) {
        if (-not [string]::IsNullOrWhiteSpace($candidate) -and (Test-Path -LiteralPath $candidate -PathType Leaf)) {
            return (Resolve-Path -LiteralPath $candidate).Path
        }
    }

    return $null
}

function Find-Python3Command {
    $pyExe = Find-Executable -CommandNames @('py.exe', 'py')
    if ($null -ne $pyExe) {
        # A launcher can exist without a registered Python installation.
        try {
            & $pyExe -3 -V *> $null
            if ($LASTEXITCODE -ne 0) { $pyExe = $null }
        } catch { $pyExe = $null }
    }
    if ($null -ne $pyExe) {
        return [PSCustomObject]@{
            Executable = $pyExe
            PrefixArgs = @('-3')
        }
    }
    $pythonExe = Find-Executable -CommandNames @('python3.exe', 'python.exe')
    if ($null -eq $pythonExe) {
        $installRoot = Join-Path $env:USERPROFILE 'AppData\Local\Programs\Python'
        $pythonExe = Get-ChildItem -LiteralPath $installRoot -Directory -Filter 'Python3*' -ErrorAction SilentlyContinue |
            Sort-Object Name -Descending |
            ForEach-Object { Join-Path $_.FullName 'python.exe' } |
            Where-Object { Test-Path -LiteralPath $_ -PathType Leaf } |
            Select-Object -First 1
    }
    if ($null -ne $pythonExe) {
        return [PSCustomObject]@{
            Executable = $pythonExe
            PrefixArgs = @()
        }
    }
    return $null
}

function Get-DirectoryFileHashes {
    param([Parameter(Mandatory = $true)][string]$DirectoryPath)
    $map = @{}
    $entries = Get-ChildItem -LiteralPath $DirectoryPath -File -Force
    foreach ($entry in $entries) {
        $hashObj = Get-FileHash -Algorithm SHA256 -LiteralPath $entry.FullName
        $map[$entry.Name] = $hashObj.Hash.ToLowerInvariant()
    }
    return $map
}

function Format-ArgForDisplay {
    param([Parameter(Mandatory = $true)][string]$Value)
    if ($Value -match '[\s"]') {
        $escaped = $Value -replace '"', '\"'
        return '"' + $escaped + '"'
    }
    return $Value
}

function Convert-SecureStringToUtf8Bytes {
    param([Parameter(Mandatory = $true)][System.Security.SecureString]$Value)
    $bstr = [IntPtr]::Zero
    $chars = $null
    try {
        $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($Value)
        $len = $Value.Length
        $chars = New-Object char[] $len
        for ($i = 0; $i -lt $len; $i++) {
            $chars[$i] = [char]([Runtime.InteropServices.Marshal]::ReadInt16($bstr, $i * 2) -band 0xffff)
        }
        # Preserve the byte[] so the caller can clear the original buffer.
        return ,([System.Text.UTF8Encoding]::new($false, $true).GetBytes($chars))
    } finally {
        if ($bstr -ne [IntPtr]::Zero) {
            [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        }
        if ($null -ne $chars) {
            [Array]::Clear($chars, 0, $chars.Length)
        }
    }
}

function Test-ByteArraysEqual {
    param(
        [Parameter(Mandatory = $true)][byte[]]$Left,
        [Parameter(Mandatory = $true)][byte[]]$Right
    )
    if ($Left.Length -ne $Right.Length) {
        return $false
    }
    $diff = 0
    for ($i = 0; $i -lt $Left.Length; $i++) {
        $diff = $diff -bor ($Left[$i] -bxor $Right[$i])
    }
    return ($diff -eq 0)
}

function New-DevAuthHashFromPrompt {
    param([Parameter(Mandatory = $true)][string]$OpenSslPath)

    $pw1 = Read-Host -Prompt 'Enter dev login password for user cyber (minimum 8 characters)' -AsSecureString
    $pw2 = Read-Host -Prompt 'Confirm dev login password for user cyber' -AsSecureString
    if ($null -eq $pw1 -or $null -eq $pw2) {
        throw 'Password entry was cancelled.'
    }

    $pw1Bytes = $null
    $pw2Bytes = $null
    $stdinBytes = $null
    $proc = $null
    try {
        if ($pw1.Length -lt 8 -or $pw2.Length -lt 8) {
            throw 'Password must be at least 8 characters long.'
        }
        $pw1Bytes = Convert-SecureStringToUtf8Bytes -Value $pw1
        $pw2Bytes = Convert-SecureStringToUtf8Bytes -Value $pw2
        if ($pw1Bytes.Length -gt 255) {
            throw 'Password exceeds 255 UTF-8 bytes.'
        }
        if (-not (Test-ByteArraysEqual -Left $pw1Bytes -Right $pw2Bytes)) {
            throw 'Passwords do not match.'
        }
        foreach ($b in $pw1Bytes) {
            if ($b -eq 0 -or $b -eq 10 -or $b -eq 13) {
                throw 'Password must not contain control characters (NUL, CR, or LF).'
            }
        }

        $stdinBytes = New-Object byte[] ($pw1Bytes.Length + 1)
        [Array]::Copy($pw1Bytes, 0, $stdinBytes, 0, $pw1Bytes.Length)
        $stdinBytes[$pw1Bytes.Length] = 10

        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $OpenSslPath
        $psi.Arguments = 'passwd -6 -stdin'
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $psi.RedirectStandardInput = $true
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true

        $proc = [System.Diagnostics.Process]::Start($psi)
        if ($null -eq $proc) {
            throw 'Failed to start openssl.exe process.'
        }
        $stderrTask = $proc.StandardError.ReadToEndAsync()
        $proc.StandardInput.BaseStream.Write($stdinBytes, 0, $stdinBytes.Length)
        $proc.StandardInput.BaseStream.Flush()
        $proc.StandardInput.BaseStream.Close()

        $stdoutTask = $proc.StandardOutput.ReadToEndAsync()
        if (-not $proc.WaitForExit(15000)) {
            try {
                $proc.Kill()
            } catch {
                # Best effort cleanup of timed-out process.
            }
            throw 'openssl passwd -6 -stdin timed out.'
        }
        $hashOut = $stdoutTask.GetAwaiter().GetResult().Trim()
        $null = $stderrTask.GetAwaiter().GetResult()
        if ($proc.ExitCode -ne 0) {
            throw ('openssl passwd -6 -stdin failed (exit ' + $proc.ExitCode + ').')
        }
        if ($hashOut -notmatch '^\$6\$[A-Za-z0-9./]{1,16}\$[A-Za-z0-9./]{86}\z') {
            throw 'openssl produced an unexpected password hash format.'
        }
        return $hashOut
    } finally {
        if ($null -ne $pw1Bytes) {
            [Array]::Clear($pw1Bytes, 0, $pw1Bytes.Length)
        }
        if ($null -ne $pw2Bytes) {
            [Array]::Clear($pw2Bytes, 0, $pw2Bytes.Length)
        }
        if ($null -ne $stdinBytes) {
            [Array]::Clear($stdinBytes, 0, $stdinBytes.Length)
        }
        if ($null -ne $proc) {
            $proc.Dispose()
        }
        if ($null -ne $pw1) {
            $pw1.Dispose()
        }
        if ($null -ne $pw2) {
            $pw2.Dispose()
        }
    }
}

function Write-DevAuthDiskImage {
    param(
        [Parameter(Mandatory = $true)][string]$Path,
        [Parameter(Mandatory = $true)][string]$PasswordHash
    )
    if ($PasswordHash -notmatch '^\$6\$[A-Za-z0-9./]{1,16}\$[A-Za-z0-9./]{86}\z') {
        throw 'Refusing to write invalid password hash format.'
    }
    $payloadText = "CYBERDECK_DEV_AUTH_V1`ncyber:" + $PasswordHash + "`n"
    $payloadBytes = [System.Text.Encoding]::ASCII.GetBytes($payloadText)
    if ($payloadBytes.Length -gt 4096) {
        [Array]::Clear($payloadBytes, 0, $payloadBytes.Length)
        throw 'Dev auth payload exceeded 4096-byte header bound.'
    }

    $imageBytes = $null
    try {
        $emptyStream = [System.IO.File]::Open($Path, [System.IO.FileMode]::CreateNew, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        $emptyStream.Dispose()

        $currentSid = [System.Security.Principal.WindowsIdentity]::GetCurrent().User.Value
        $prevEap = $ErrorActionPreference
        try {
            $ErrorActionPreference = 'Continue'
            $null = & icacls.exe $Path /inheritance:r /grant:r ('*' + $currentSid + ':(R,W,D)') 2>&1
            $aclExit = $LASTEXITCODE
        } finally {
            $ErrorActionPreference = $prevEap
        }
        if ($aclExit -ne 0) {
            throw ('Failed to restrict ACL on dev-auth.raw via icacls (exit ' + $aclExit + ').')
        }

        $imageBytes = New-Object byte[] 1048576
        [Array]::Copy($payloadBytes, 0, $imageBytes, 0, $payloadBytes.Length)
        [System.IO.File]::WriteAllBytes($Path, $imageBytes)
    } finally {
        [Array]::Clear($payloadBytes, 0, $payloadBytes.Length)
        if ($null -ne $imageBytes) {
            [Array]::Clear($imageBytes, 0, $imageBytes.Length)
        }
    }
}

function Remove-DevAuthDiskImage {
    param([string]$Path = '')
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path -LiteralPath $Path)) {
        return
    }
    try {
        $zeroBuf = New-Object byte[] 4096
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
        try {
            $fs.Write($zeroBuf, 0, $zeroBuf.Length)
            $fs.Flush()
        } finally {
            $fs.Dispose()
        }
    } catch {
        # Proceed to unconditional removal.
    }
    Remove-Item -LiteralPath $Path -Force -ErrorAction SilentlyContinue
    if (Test-Path -LiteralPath $Path) {
        [Console]::Error.WriteLine(('WARNING: Failed to remove temporary dev-auth file: ' + $Path))
    }
}

if ([string]::IsNullOrWhiteSpace($ArtifactDir)) {
    [Console]::Error.WriteLine('ERROR: -ArtifactDir is required. Specify the path to artifacts\virtual-x86_64\<build-id>.')
    exit 2
}

try {
    $resolvedArtifactDir = [System.IO.Path]::GetFullPath($ArtifactDir)
} catch {
    [Console]::Error.WriteLine(('ERROR: Invalid -ArtifactDir path: ' + $_.Exception.Message))
    exit 2
}

if (-not (Test-Path -LiteralPath $resolvedArtifactDir -PathType Container)) {
    [Console]::Error.WriteLine(('ERROR: Artifact directory does not exist: ' + $resolvedArtifactDir))
    exit 2
}

if ($SmokeArg -notmatch '^[A-Za-z0-9._=-]{1,128}$') {
    [Console]::Error.WriteLine(('ERROR: Unsafe -SmokeArg value rejected: ' + $SmokeArg))
    exit 2
}

$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
$verifierScript = Join-Path $repoRoot 'scripts\ci\qemu_smoke.py'
if (-not (Test-Path -LiteralPath $verifierScript -PathType Leaf)) {
    [Console]::Error.WriteLine(('ERROR: Missing artifact verifier script: ' + $verifierScript))
    exit 2
}

$pythonCmd = Find-Python3Command
if ($null -eq $pythonCmd) {
    [Console]::Error.WriteLine('ERROR: Python 3 is required to run pre-flight artifact verification (qemu_smoke.py --verify-only). Refusing to launch unverified artifacts.')
    exit 2
}

# Pre-flight validation using scripts/ci/qemu_smoke.py (fails closed before launch).
$verifyArgs = New-Object System.Collections.Generic.List[string]
foreach ($prefix in $pythonCmd.PrefixArgs) {
    $verifyArgs.Add($prefix)
}
$verifyArgs.Add($verifierScript)
$verifyArgs.Add('--verify-only')
$verifyArgs.Add('--artifact-dir')
$verifyArgs.Add($resolvedArtifactDir)
$verifyArgs.Add('--json')

$prevEap = $ErrorActionPreference
try {
    # PowerShell 5.1 can wrap native stderr lines as ErrorRecord when 2>&1 is used under Stop.
    $ErrorActionPreference = 'Continue'
    $verifyOutput = & $pythonCmd.Executable @verifyArgs 2>&1
    $verifyExit = $LASTEXITCODE
} finally {
    $ErrorActionPreference = $prevEap
}
if ($verifyExit -ne 0) {
    [Console]::Error.WriteLine(('ERROR: Artifact bundle failed pre-flight verification (exit ' + $verifyExit + '):'))
    foreach ($line in $verifyOutput) {
        [Console]::Error.WriteLine([string]$line)
    }
    exit 2
}

$qemuDirs = @(
    'C:\Program Files\qemu',
    'C:\Program Files (x86)\qemu',
    'D:\qemu'
)
$qemuExe = Find-Executable -ExplicitPath $QemuPath -CommandNames @('qemu-system-x86_64.exe', 'qemu-system-x86_64') -FallbackPaths ($qemuDirs | ForEach-Object { Join-Path $_ 'qemu-system-x86_64.exe' })
$qemuImgExe = Find-Executable -CommandNames @('qemu-img.exe', 'qemu-img') -FallbackPaths ($qemuDirs | ForEach-Object { Join-Path $_ 'qemu-img.exe' })

$effectiveDiskMode = $DiskMode
if ($effectiveDiskMode -eq 'auto') {
    if ($null -ne $qemuImgExe) {
        $effectiveDiskMode = 'overlay'
    } else {
        $effectiveDiskMode = 'copy'
    }
}
if ($effectiveDiskMode -eq 'overlay' -and $null -eq $qemuImgExe) {
    [Console]::Error.WriteLine('ERROR: -DiskMode overlay requested, but qemu-img.exe was not found. Use -DiskMode copy or install QEMU manually.')
    exit 3
}

$effectiveDisplay = $Display
if ($effectiveDisplay -eq 'auto') {
    $effectiveDisplay = if ($Mode -eq 'gui') { 'sdl' } else { 'none' }
}

$effectiveGraphics = $GraphicsDevice
if ($effectiveGraphics -eq 'auto') {
    $effectiveGraphics = if ($Mode -eq 'gui' -or $effectiveDisplay -ne 'none') { 'virtio-vga' } else { 'none' }
}

$opensslExe = $null
if ($ConfigureDevLogin) {
    $opensslExe = Find-Executable -FallbackPaths @('C:\Program Files\Git\mingw64\bin\openssl.exe', 'C:\Program Files\Git\usr\bin\openssl.exe')
    if ($null -eq $opensslExe) {
        $opensslExe = Find-Executable -CommandNames @('openssl.exe', 'openssl')
    }
}

$resolvedSerialLog = ''
if ($SerialMode -ne 'stdio' -and -not [string]::IsNullOrWhiteSpace($SerialLog)) {
    try {
        $resolvedSerialLog = [System.IO.Path]::GetFullPath($SerialLog)
    } catch {
        [Console]::Error.WriteLine(('ERROR: Invalid -SerialLog path: ' + $_.Exception.Message))
        exit 2
    }
    if ($resolvedSerialLog -match '[\r\n\x00]') {
        [Console]::Error.WriteLine('ERROR: Unsafe control character rejected in -SerialLog path.')
        exit 2
    }
}

if ($Resolution -notmatch '^\d{3,4}x\d{3,4}$') {
    [Console]::Error.WriteLine(('ERROR: Invalid -Resolution format (expected WxH e.g. 1280x800): ' + $Resolution))
    exit 2
}
$resParts = $Resolution.Split('x')
$resWidth = $resParts[0]
$resHeight = $resParts[1]

$driveFormat = if ($effectiveDiskMode -eq 'overlay') { 'qcow2' } else { 'raw' }
if ($Mode -eq 'gui') {
    $appendArgs = 'root=/dev/vda rw rootwait console=ttyS0 console=tty0'
    if (-not $EnableSmokeArg -and -not $VerboseConsole) {
        $appendArgs = $appendArgs + ' loglevel=3 quiet systemd.show_status=auto'
    }
    $appendArgs = $appendArgs + ' video=' + $Resolution
} else {
    $appendArgs = 'root=/dev/vda rw rootwait console=ttyS0'
}
if ($ConsoleRecovery) {
    $appendArgs = $appendArgs + ' cyberdeck.console=1'
}
if ($ConfigureDevLogin) {
    $appendArgs = $appendArgs + ' cyberdeck.dev_login=1'
}
if ($EnableSmokeArg) {
    $appendArgs = $appendArgs + ' ' + $SmokeArg
}

function New-QemuArgList {
    param(
        [Parameter(Mandatory = $true)][string]$KernelPath,
        [Parameter(Mandatory = $true)][string]$InitrdPath,
        [Parameter(Mandatory = $true)][string]$DrivePath,
        [Parameter(Mandatory = $true)][string]$Format,
        [Parameter(Mandatory = $true)][string]$DisplayBackend,
        [Parameter(Mandatory = $true)][string]$GraphicsBackend,
        [Parameter(Mandatory = $true)][string]$SerialBackend,
        [string]$SerialLogPath = '',
        [string]$DevAuthPath = ''
    )

    $escapedDrive = $DrivePath.Replace(',', ',,')
    $list = New-Object System.Collections.Generic.List[string]
    $list.Add('-machine')
    $list.Add('q35')
    $list.Add('-accel')
    $list.Add($Accel)
    $list.Add('-m')
    $list.Add([string]$MemoryMB)
    $list.Add('-smp')
    $list.Add([string]$Smp)
    $list.Add('-kernel')
    $list.Add($KernelPath)
    $list.Add('-initrd')
    $list.Add($InitrdPath)
    $list.Add('-drive')
    # Explicitly create the OS device first. Implicit virtio drives can be
    # enumerated after the read-only password disk, breaking root=/dev/vda.
    $list.Add(('file=' + $escapedDrive + ',format=' + $Format + ',if=none,id=cdroot'))
    $list.Add('-device')
    $list.Add('virtio-blk-pci,drive=cdroot')
    if (-not [string]::IsNullOrWhiteSpace($DevAuthPath)) {
        $escapedDevAuth = $DevAuthPath.Replace(',', ',,')
        $list.Add('-drive')
        $list.Add(('file=' + $escapedDevAuth + ',format=raw,if=none,id=cddevauth0,readonly=on'))
        $list.Add('-device')
        $list.Add('virtio-blk-pci,drive=cddevauth0,serial=cddevauth')
    }
    $list.Add('-append')
    $list.Add($appendArgs)
    if ($GraphicsBackend -eq 'virtio-vga') {
        $list.Add('-device')
        $list.Add(('virtio-vga,edid=on,xres=' + $resWidth + ',yres=' + $resHeight))
    } elseif ($GraphicsBackend -eq 'std') {
        $list.Add('-vga')
        $list.Add('std')
    }
    $list.Add('-display')
    $list.Add($DisplayBackend)

    if ($SerialBackend -eq 'stdio-and-log') {
        if ([string]::IsNullOrWhiteSpace($SerialLogPath)) {
            throw 'SerialLogPath is required when SerialMode is stdio-and-log.'
        }
        $escapedLog = $SerialLogPath.Replace(',', ',,')
        $list.Add('-chardev')
        $list.Add(('stdio,id=cdserial0,logfile=' + $escapedLog + ',signal=off'))
        $list.Add('-serial')
        $list.Add('chardev:cdserial0')
    } elseif ($SerialBackend -eq 'file') {
        if ([string]::IsNullOrWhiteSpace($SerialLogPath)) {
            throw 'SerialLogPath is required when SerialMode is file.'
        }
        # Use -chardev file (QemuOpts with doubled-comma escaping) rather than -serial file:
        # so paths with spaces and commas stay consistent across QEMU backends.
        $escapedLog = $SerialLogPath.Replace(',', ',,')
        $list.Add('-chardev')
        $list.Add(('file,id=cdserial0,path=' + $escapedLog))
        $list.Add('-serial')
        $list.Add('chardev:cdserial0')
    } else {
        $list.Add('-serial')
        $list.Add('stdio')
    }

    $list.Add('-monitor')
    $list.Add('none')
    $list.Add('-nic')
    $list.Add('none')
    $list.Add('-no-reboot')
    return $list.ToArray()
}

if ($DryRun) {
    $displayQemu = if ($null -ne $qemuExe) { $qemuExe } else { 'qemu-system-x86_64.exe' }
    $plannedDrive = if ($driveFormat -eq 'qcow2') { '<temp-run-dir>\rootfs-overlay.qcow2' } else { '<temp-run-dir>\rootfs.ext4' }
    $plannedDevAuth = if ($ConfigureDevLogin) { '<temp-run-dir>\dev-auth.raw' } else { '' }
    $plannedSerialLog = if ($SerialMode -eq 'stdio') {
        ''
    } elseif (-not [string]::IsNullOrWhiteSpace($resolvedSerialLog)) {
        $resolvedSerialLog
    } else {
        '<temp-run-dir>\serial.log'
    }
    $plannedArgs = New-QemuArgList -KernelPath '<temp-run-dir>\kernel' -InitrdPath '<temp-run-dir>\initramfs' -DrivePath $plannedDrive -Format $driveFormat -DisplayBackend $effectiveDisplay -GraphicsBackend $effectiveGraphics -SerialBackend $SerialMode -SerialLogPath $plannedSerialLog -DevAuthPath $plannedDevAuth

    Write-Output ('DryRun: Mode=' + $Mode + ', Display=' + $effectiveDisplay + ', GraphicsDevice=' + $effectiveGraphics + ', SerialMode=' + $SerialMode + ', DiskMode=' + $effectiveDiskMode + ', Format=' + $driveFormat + ', Accel=' + $Accel + ', ConfigureDevLogin=' + [bool]$ConfigureDevLogin + ', ConsoleRecovery=' + [bool]$ConsoleRecovery + ', VerboseConsole=' + [bool]$VerboseConsole + ', Networking=disabled (-nic none)')
    Write-Output ('Verified ArtifactDir: ' + $resolvedArtifactDir)
    Write-Output ('QEMU Found: ' + ($null -ne $qemuExe))
    if ($null -ne $qemuExe) {
        Write-Output ('QEMU Path: ' + $qemuExe)
    }
    if ($ConfigureDevLogin) {
        Write-Output ('OpenSSL Found: ' + ($null -ne $opensslExe) + ' (no prompt in -DryRun)')
    }
    if (-not [string]::IsNullOrWhiteSpace($plannedSerialLog)) {
        Write-Output ('Serial Log: ' + $plannedSerialLog)
    }
    Write-Output ('Planned Command: ' + (Format-ArgForDisplay $displayQemu) + ' ' + (($plannedArgs | ForEach-Object { Format-ArgForDisplay $_ }) -join ' '))

    if ($null -eq $qemuExe) {
        [Console]::Error.WriteLine('ERROR: qemu-system-x86_64.exe was not found on PATH or in C:\Program Files\qemu, C:\Program Files (x86)\qemu, or D:\qemu. CyberDeck OS will not install QEMU, Hyper-V, or WSL.')
        exit 3
    }
    exit 0
}

if ($null -eq $qemuExe) {
    [Console]::Error.WriteLine('ERROR: qemu-system-x86_64.exe was not found on PATH or in C:\Program Files\qemu, C:\Program Files (x86)\qemu, or D:\qemu.')
    [Console]::Error.WriteLine('Install QEMU for Windows manually or pass -QemuPath. This script does not install QEMU, Hyper-V, WSL, or Docker Desktop.')
    exit 3
}

$devAuthHash = ''
if ($ConfigureDevLogin) {
    if ($null -eq $opensslExe) {
        [Console]::Error.WriteLine('ERROR: -ConfigureDevLogin requires openssl.exe (expected at C:\Program Files\Git\usr\bin\openssl.exe or on PATH).')
        exit 3
    }
    try {
        $devAuthHash = New-DevAuthHashFromPrompt -OpenSslPath $opensslExe
    } catch {
        [Console]::Error.WriteLine(('ERROR: Failed to configure dev login password: ' + $_.Exception.Message))
        exit 2
    }
}

$baseWorkDir = if ([string]::IsNullOrWhiteSpace($WorkDir)) {
    Join-Path $repoRoot 'work\vm-runs'
} else {
    [System.IO.Path]::GetFullPath($WorkDir)
}
$runId = 'run-' + [DateTimeOffset]::UtcNow.ToString('yyyyMMddTHHmmssZ') + '-' + ([Guid]::NewGuid().ToString('N').Substring(0, 8))
$runDir = Join-Path $baseWorkDir $runId

$hashesBefore = Get-DirectoryFileHashes -DirectoryPath $resolvedArtifactDir
$effectiveSerialLog = ''
$devAuthPath = ''
$qemuExit = 1

try {
    [void](New-Item -ItemType Directory -Path $runDir -Force)

    if ($ConfigureDevLogin) {
        $devAuthPath = Join-Path $runDir 'dev-auth.raw'
        Write-DevAuthDiskImage -Path $devAuthPath -PasswordHash $devAuthHash
        $devAuthHash = ''
    }

    $kernelSrc = Join-Path $resolvedArtifactDir 'kernel'
    $initrdSrc = Join-Path $resolvedArtifactDir 'initramfs'
    $rootfsSrc = Join-Path $resolvedArtifactDir 'rootfs.ext4'

    $kernelDst = Join-Path $runDir 'kernel'
    $initrdDst = Join-Path $runDir 'initramfs'
    Copy-Item -LiteralPath $kernelSrc -Destination $kernelDst -Force
    Copy-Item -LiteralPath $initrdSrc -Destination $initrdDst -Force

    if ($effectiveDiskMode -eq 'overlay') {
        if (-not [string]::IsNullOrWhiteSpace($OverlayPath)) {
            $driveDst = [System.IO.Path]::GetFullPath($OverlayPath)
            $overlayParent = Split-Path -Path $driveDst -Parent
            if (-not [string]::IsNullOrWhiteSpace($overlayParent) -and -not (Test-Path -LiteralPath $overlayParent)) {
                [void](New-Item -ItemType Directory -Path $overlayParent -Force)
            }
            if (-not (Test-Path -LiteralPath $driveDst -PathType Leaf)) {
                $imgArgs = @('create', '-f', 'qcow2', '-F', 'raw', '-b', $rootfsSrc, $driveDst)
                & $qemuImgExe @imgArgs
                if ($LASTEXITCODE -ne 0) {
                    throw ('qemu-img failed to create persistent QCOW2 overlay (exit ' + $LASTEXITCODE + ').')
                }
            }
        } else {
            $driveDst = Join-Path $runDir 'rootfs-overlay.qcow2'
            $imgArgs = @('create', '-f', 'qcow2', '-F', 'raw', '-b', $rootfsSrc, $driveDst)
            & $qemuImgExe @imgArgs
            if ($LASTEXITCODE -ne 0) {
                throw ('qemu-img failed to create QCOW2 overlay (exit ' + $LASTEXITCODE + ').')
            }
        }
    } else {
        $driveDst = Join-Path $runDir 'rootfs.ext4'
        Copy-Item -LiteralPath $rootfsSrc -Destination $driveDst -Force
    }

    $effectiveSerialLog = ''
    if ($SerialMode -ne 'stdio') {
        if (-not [string]::IsNullOrWhiteSpace($resolvedSerialLog)) {
            $effectiveSerialLog = $resolvedSerialLog
        } else {
            $effectiveSerialLog = Join-Path $runDir 'serial.log'
        }
        $serialLogParent = Split-Path -Path $effectiveSerialLog -Parent
        if (-not [string]::IsNullOrWhiteSpace($serialLogParent) -and -not (Test-Path -LiteralPath $serialLogParent)) {
            [void](New-Item -ItemType Directory -Path $serialLogParent -Force)
        }
    }

    $qemuArgs = New-QemuArgList -KernelPath $kernelDst -InitrdPath $initrdDst -DrivePath $driveDst -Format $driveFormat -DisplayBackend $effectiveDisplay -GraphicsBackend $effectiveGraphics -SerialBackend $SerialMode -SerialLogPath $effectiveSerialLog -DevAuthPath $devAuthPath
    Write-Output ('Launching CyberDeck OS virtual-x86_64 (mode=' + $Mode + ', display=' + $effectiveDisplay + ', graphics=' + $effectiveGraphics + ', serial=' + $SerialMode + ', disk=' + $effectiveDiskMode + ', dev_login=' + [bool]$ConfigureDevLogin + ', -nic none)...')
    Write-Output ('Disposable run dir: ' + $runDir)
    if (-not [string]::IsNullOrWhiteSpace($effectiveSerialLog)) {
        Write-Output ('Serial log: ' + $effectiveSerialLog)
    }

    & $qemuExe @qemuArgs
    $qemuExit = $LASTEXITCODE
} finally {
    # Always wipe and delete dev-auth.raw, even when -KeepOverlay is set.
    Remove-DevAuthDiskImage -Path $devAuthPath
    $devAuthHash = ''

    $hashesAfter = Get-DirectoryFileHashes -DirectoryPath $resolvedArtifactDir
    $tampered = New-Object System.Collections.Generic.List[string]
    foreach ($key in $hashesBefore.Keys) {
        if (-not $hashesAfter.ContainsKey($key) -or $hashesAfter[$key] -ne $hashesBefore[$key]) {
            $tampered.Add($key)
        }
    }
    foreach ($key in $hashesAfter.Keys) {
        if (-not $hashesBefore.ContainsKey($key)) {
            $tampered.Add($key)
        }
    }

    $runDirSerial = Join-Path $runDir 'serial.log'
    if (-not $KeepOverlay -and (Test-Path -LiteralPath $runDir)) {
        $keepForSerialLog = ($SerialMode -ne 'stdio' -and -not [string]::IsNullOrWhiteSpace($effectiveSerialLog) -and ([System.IO.Path]::GetFullPath($effectiveSerialLog) -ieq [System.IO.Path]::GetFullPath($runDirSerial)) -and (Test-Path -LiteralPath $runDirSerial))
        if ($keepForSerialLog) {
            foreach ($item in (Get-ChildItem -LiteralPath $runDir -Force)) {
                if ($item.FullName -ine $runDirSerial) {
                    Remove-Item -LiteralPath $item.FullName -Recurse -Force
                }
            }
        } else {
            Remove-Item -LiteralPath $runDir -Recurse -Force
        }
    }

    if ($tampered.Count -gt 0) {
        [Console]::Error.WriteLine(('ERROR: Source artifact integrity changed after QEMU run: ' + ($tampered -join ', ')))
        exit 4
    }
}

exit $qemuExit
