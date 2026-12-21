<#
.SYNOPSIS
    Read-only Phase 10 diagnostic collector for the Lenovo Tab 4 10 LTE (TB-X304L).
.DESCRIPTION
    Windows PowerShell 5.1 compatible, StrictMode-safe read-only collector targeting
    D:\tab\platform-tools-latest-windows\platform-tools (adb.exe, fastboot.exe).
    Safety guarantees:
      - FAILS CLOSED if 0 or >1 devices are detected.
      - Uses -s <serial> routing internally without printing/logging raw serials.
      - NO root escalation, NO reboot, NO writes, NO blanket getprop/dumpsys.
      - Strict allowlist of read-only queries with per-command subprocess timeouts.
      - Writes raw logs ONLY to gitignored diagnostics/ and auto-runs Sanitize-Diagnostics.ps1.
      - Use -DryRun to inspect the exact read-only plan without invoking adb.exe or fastboot.exe.
#>
[CmdletBinding()]
param(
    [ValidateSet('Auto', 'Adb', 'Fastboot')]
    [string]$Mode = 'Auto',

    [string]$ToolsDir = 'D:\tab\platform-tools-latest-windows\platform-tools',

    [string]$OutputRoot = '',

    [string]$SanitizerPath = '',

    [string]$LocalFirmwareDir = '',

    [ValidateRange(1000, 60000)]
    [int]$TimeoutMs = 10000,

    [switch]$DryRun,

    [switch]$Json
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
if ([string]::IsNullOrWhiteSpace($OutputRoot)) {
    $OutputRoot = Join-Path $repoRoot 'diagnostics'
} else {
    $OutputRoot = [System.IO.Path]::GetFullPath($OutputRoot)
}

if ([string]::IsNullOrWhiteSpace($SanitizerPath)) {
    $SanitizerPath = Join-Path $PSScriptRoot 'Sanitize-Diagnostics.ps1'
} else {
    $SanitizerPath = [System.IO.Path]::GetFullPath($SanitizerPath)
}

$toolsDirFull = [System.IO.Path]::GetFullPath($ToolsDir)
$adbPath = Join-Path $toolsDirFull 'adb.exe'
$fastbootPath = Join-Path $toolsDirFull 'fastboot.exe'

# Exact Phase 10 allowlist - no blanket getprop, no dumpsys, no root escalation, no writes.
$allowlistedAdbProps = @(
    'ro.product.model',
    'ro.product.device',
    'ro.build.display.id',
    'ro.product.cpu.abilist',
    'ro.board.platform'
)

$allowlistedAdbShellCommands = @(
    [PSCustomObject]@{ Label = 'kernel_uname'; Args = @('uname', '-a') },
    [PSCustomObject]@{ Label = 'proc_cpuinfo'; Args = @('cat', '/proc/cpuinfo') },
    [PSCustomObject]@{ Label = 'proc_meminfo'; Args = @('cat', '/proc/meminfo') },
    [PSCustomObject]@{ Label = 'proc_partitions'; Args = @('cat', '/proc/partitions') },
    [PSCustomObject]@{ Label = 'proc_cmdline'; Args = @('cat', '/proc/cmdline') },
    [PSCustomObject]@{ Label = 'dt_model'; Args = @('cat', '/proc/device-tree/model') },
    [PSCustomObject]@{ Label = 'dt_compatible'; Args = @('cat', '/proc/device-tree/compatible') },
    [PSCustomObject]@{ Label = 'proc_mounts'; Args = @('cat', '/proc/mounts') },
    [PSCustomObject]@{ Label = 'by_name_bootdevice'; Args = @('ls', '-l', '/dev/block/bootdevice/by-name') },
    [PSCustomObject]@{ Label = 'by_name_root'; Args = @('ls', '-l', '/dev/block/by-name') },
    [PSCustomObject]@{ Label = 'sys_power_supply'; Args = @('ls', '-la', '/sys/class/power_supply') },
    [PSCustomObject]@{ Label = 'sys_graphics'; Args = @('ls', '-la', '/sys/class/graphics') },
    [PSCustomObject]@{ Label = 'sys_input'; Args = @('ls', '-la', '/sys/class/input') },
    [PSCustomObject]@{ Label = 'sys_net'; Args = @('ls', '-la', '/sys/class/net') },
    [PSCustomObject]@{ Label = 'proc_input_devices'; Args = @('cat', '/proc/bus/input/devices') }
)

$allowlistedFastbootVars = @(
    'product',
    'unlocked',
    'secure',
    'variant',
    'max-download-size',
    'partition-type:boot',
    'partition-size:boot',
    'partition-type:recovery',
    'partition-size:recovery',
    'partition-type:system',
    'partition-size:system',
    'partition-type:userdata',
    'partition-size:userdata'
)

function Format-WindowsArgument {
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
    foreach ($ch in $Arg.ToCharArray()) {
        if ($ch -eq '\') {
            $backslashes++
        } elseif ($ch -eq '"') {
            if ($backslashes -gt 0) {
                [void]$sb.Append('\', $backslashes * 2)
                $backslashes = 0
            }
            [void]$sb.Append('\"')
        } else {
            if ($backslashes -gt 0) {
                [void]$sb.Append('\', $backslashes)
                $backslashes = 0
            }
            [void]$sb.Append($ch)
        }
    }
    if ($backslashes -gt 0) {
        [void]$sb.Append('\', $backslashes * 2)
    }
    [void]$sb.Append('"')
    return $sb.ToString()
}

function Assert-ReadOnlyCommand {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('adb', 'fastboot')][string]$Tool,
        [Parameter(Mandatory = $true)][string[]]$ArgList
    )

    if ($ArgList.Count -eq 0) {
        throw 'Empty command argument list rejected.'
    }

    $idx = 0
    if ($ArgList.Count -ge 2 -and $ArgList[0] -eq '-s') {
        $idx = 2
    }
    if ($idx -ge $ArgList.Count) {
        throw 'Command missing verb after -s serial selector.'
    }

    $verb = $ArgList[$idx]
    if ($Tool -eq 'adb') {
        if ($verb -eq 'devices') {
            if (($ArgList.Count - $idx) -eq 2 -and $ArgList[$idx + 1] -eq '-l') { return }
            throw 'Only "adb devices -l" is allowlisted for discovery.'
        }
        if ($verb -eq 'shell') {
            $rem = @($ArgList[($idx + 1)..($ArgList.Count - 1)])
            if ($rem.Count -eq 2 -and $rem[0] -eq 'getprop' -and ($allowlistedAdbProps -contains $rem[1])) {
                return
            }
            $joined = ($rem -join ' ')
            foreach ($allowed in $allowlistedAdbShellCommands) {
                if ($joined -eq ($allowed.Args -join ' ')) {
                    return
                }
            }
            throw "Blocked non-allowlisted adb shell command: $joined"
        }
        throw "Blocked non-allowlisted adb verb: $verb"
    }

    if ($Tool -eq 'fastboot') {
        if ($verb -eq 'devices' -and ($ArgList.Count - $idx) -eq 1) { return }
        if ($verb -eq 'getvar' -and ($ArgList.Count - $idx) -eq 2) {
            if ($allowlistedFastbootVars -contains $ArgList[$idx + 1]) {
                return
            }
            throw ('Blocked non-allowlisted fastboot variable: ' + $ArgList[$idx + 1])
        }
        throw "Blocked non-allowlisted fastboot verb: $verb"
    }
}

function Invoke-BoundedProcess {
    param(
        [Parameter(Mandatory = $true)][string]$FilePath,
        [Parameter(Mandatory = $true)][string[]]$ArgList,
        [Parameter(Mandatory = $true)][int]$CommandTimeoutMs
    )

    $argString = ($ArgList | ForEach-Object { Format-WindowsArgument -Arg $_ }) -join ' '
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $argString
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
        $exited = $proc.WaitForExit($CommandTimeoutMs)
        if (-not $exited) {
            try { $proc.Kill() } catch {}
            return [PSCustomObject]@{
                ExitCode = -1
                StdOut   = ''
                StdErr   = ''
                TimedOut = $true
                Error    = "Timed out after ${CommandTimeoutMs}ms"
            }
        }
        $proc.WaitForExit()
        $stdOut = ($outTask.GetAwaiter().GetResult()) -replace "`0", ' '
        $stdErr = ($errTask.GetAwaiter().GetResult()) -replace "`0", ' '
        return [PSCustomObject]@{
            ExitCode = $proc.ExitCode
            StdOut   = $stdOut
            StdErr   = $stdErr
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

function Parse-AdbDevices {
    param([string]$OutputText)
    $devices = New-Object System.Collections.Generic.List[object]
    if ([string]::IsNullOrWhiteSpace($OutputText)) {
        return $devices
    }
    foreach ($rawLine in ($OutputText -split "`r?`n")) {
        $line = $rawLine.Trim()
        if ($line.Length -eq 0) { continue }
        if ($line -match '^List of devices attached') { continue }
        if ($line -match '^\*') { continue }
        if ($line -match '^(\S+)\s+(\S+)(?:\s+(.*))?$') {
            $devices.Add([PSCustomObject]@{
                Mode   = 'adb'
                Serial = $Matches[1]
                State  = $Matches[2]
            })
        }
    }
    return $devices
}

function Parse-FastbootDevices {
    param([string]$OutputText)
    $devices = New-Object System.Collections.Generic.List[object]
    if ([string]::IsNullOrWhiteSpace($OutputText)) {
        return $devices
    }
    foreach ($rawLine in ($OutputText -split "`r?`n")) {
        $line = $rawLine.Trim()
        if ($line.Length -eq 0) { continue }
        if ($line -match '^(\S+)\s+(\S+)') {
            $devices.Add([PSCustomObject]@{
                Mode   = 'fastboot'
                Serial = $Matches[1]
                State  = $Matches[2]
            })
        }
    }
    return $devices
}

function Get-LocalFirmwareInventory {
    param([string]$DirectoryPath)
    $items = New-Object System.Collections.Generic.List[object]
    if ([string]::IsNullOrWhiteSpace($DirectoryPath)) {
        return $items
    }
    $resolvedDir = [System.IO.Path]::GetFullPath($DirectoryPath)
    if (-not (Test-Path -LiteralPath $resolvedDir -PathType Container)) {
        throw "LocalFirmwareDir does not exist or is not a directory: $resolvedDir"
    }
    $allowedExt = @('.img', '.zip', '.bin', '.mbn', '.elf')
    $files = Get-ChildItem -LiteralPath $resolvedDir -File | Where-Object {
        $allowedExt -contains $_.Extension.ToLowerInvariant()
    } | Sort-Object -Property Name

    foreach ($file in $files) {
        $hashObj = Get-FileHash -LiteralPath $file.FullName -Algorithm SHA256
        $items.Add([ordered]@{
            filename   = $file.Name
            size_bytes = [int64]$file.Length
            sha256     = $hashObj.Hash.ToLowerInvariant()
            provenance = 'UNVERIFIED_LOCAL_FILE'
        })
    }
    return $items
}

# Build declarative dry-run / execution plan.
$plannedAdbActions = New-Object System.Collections.Generic.List[string]
if ($Mode -in @('Auto', 'Adb')) {
    $plannedAdbActions.Add('adb devices -l (fail closed if count != 1)')
    foreach ($prop in $allowlistedAdbProps) {
        $plannedAdbActions.Add("adb -s <REDACTED_SERIAL> shell getprop $prop")
    }
    foreach ($cmd in $allowlistedAdbShellCommands) {
        $plannedAdbActions.Add('adb -s <REDACTED_SERIAL> shell ' + ($cmd.Args -join ' '))
    }
}

$plannedFastbootActions = New-Object System.Collections.Generic.List[string]
if ($Mode -in @('Auto', 'Fastboot')) {
    $plannedFastbootActions.Add('fastboot devices (fail closed if count != 1)')
    foreach ($var in $allowlistedFastbootVars) {
        $plannedFastbootActions.Add("fastboot -s <REDACTED_SERIAL> getvar $var")
    }
}

if ($DryRun) {
    $plan = [ordered]@{
        schema_version      = 1
        mode                = $Mode
        dry_run             = $true
        invoked_device_io   = $false
        tools_dir           = $toolsDirFull
        adb_present         = (Test-Path -LiteralPath $adbPath -PathType Leaf)
        fastboot_present    = (Test-Path -LiteralPath $fastbootPath -PathType Leaf)
        sanitizer_path      = $SanitizerPath
        sanitizer_present   = (Test-Path -LiteralPath $SanitizerPath -PathType Leaf)
        output_root         = $OutputRoot
        timeout_ms          = $TimeoutMs
        local_firmware_dir  = $(if ([string]::IsNullOrWhiteSpace($LocalFirmwareDir)) { $null } else { $LocalFirmwareDir })
        safety_policy       = [ordered]@{
            fail_closed_if_zero_or_multiple = $true
            serial_redacted_in_output       = $true
            allow_root_escalation           = $false
            allow_reboot                    = $false
            allow_writes_or_flash           = $false
            allow_blanket_getprop_or_dumpsys = $false
        }
        planned_adb_actions      = $plannedAdbActions.ToArray()
        planned_fastboot_actions = $plannedFastbootActions.ToArray()
        post_collection          = 'Write raw output to gitignored diagnostics/ and invoke Sanitize-Diagnostics.ps1 (UTF-8 without BOM).'
    }

    if ($Json) {
        Write-Output ($plan | ConvertTo-Json -Depth 6)
    } else {
        Write-Output 'CyberDeck OS Phase 10 Collector - DRY RUN (no adb/fastboot invoked, no files written)'
        Write-Output ('Mode:              ' + $plan.mode)
        Write-Output ('Tools directory:   ' + $plan.tools_dir)
        Write-Output ('adb.exe present:   ' + $plan.adb_present)
        Write-Output ('fastboot.exe present: ' + $plan.fastboot_present)
        Write-Output ('Sanitizer present: ' + $plan.sanitizer_present + ' (' + $plan.sanitizer_path + ')')
        Write-Output ('Output root:       ' + $plan.output_root + ' (gitignored)')
        Write-Output ('Timeout (ms):      ' + $plan.timeout_ms)
        Write-Output 'Safety policy:     read-only allowlist; fail closed if 0 or >1 devices; no root/reboot/writes/blanket getprop/dumpsys'
        if ($plannedAdbActions.Count -gt 0) {
            Write-Output ''
            Write-Output ('Planned ADB read-only actions (' + $plannedAdbActions.Count + '):')
            foreach ($a in $plannedAdbActions) {
                Write-Output ('  - ' + $a)
            }
        }
        if ($plannedFastbootActions.Count -gt 0) {
            Write-Output ''
            Write-Output ('Planned Fastboot read-only actions (' + $plannedFastbootActions.Count + '):')
            foreach ($a in $plannedFastbootActions) {
                Write-Output ('  - ' + $a)
            }
        }
        if (-not [string]::IsNullOrWhiteSpace($LocalFirmwareDir)) {
            Write-Output ''
            Write-Output ('Planned local firmware SHA-256 inventory (read-only): ' + $LocalFirmwareDir)
        }
        Write-Output ''
        Write-Output ('Post-collection:   ' + $plan.post_collection)
    }
    exit 0
}

# Live read-only mode starts here (ONLY execute when user explicitly runs without -DryRun).
if (-not (Test-Path -LiteralPath $SanitizerPath -PathType Leaf)) {
    [Console]::Error.WriteLine("ERROR: Sanitizer script not found: $SanitizerPath")
    exit 2
}

$needAdb = $Mode -in @('Auto', 'Adb')
$needFastboot = $Mode -in @('Auto', 'Fastboot')

if ($needAdb -and -not (Test-Path -LiteralPath $adbPath -PathType Leaf)) {
    [Console]::Error.WriteLine("ERROR: adb.exe not found at: $adbPath")
    exit 2
}
if ($needFastboot -and -not (Test-Path -LiteralPath $fastbootPath -PathType Leaf)) {
    [Console]::Error.WriteLine("ERROR: fastboot.exe not found at: $fastbootPath")
    exit 2
}

$detected = New-Object System.Collections.Generic.List[object]

if ($needAdb) {
    $adbDiscArgs = @('devices', '-l')
    Assert-ReadOnlyCommand -Tool 'adb' -ArgList $adbDiscArgs
    $adbRes = Invoke-BoundedProcess -FilePath $adbPath -ArgList $adbDiscArgs -CommandTimeoutMs $TimeoutMs
    if ($adbRes.TimedOut) {
        [Console]::Error.WriteLine('ERROR: adb devices -l timed out; failing closed.')
        exit 5
    }
    if ($adbRes.ExitCode -ne 0) {
        [Console]::Error.WriteLine(('ERROR: adb devices -l failed with exit code ' + $adbRes.ExitCode + '; failing closed.'))
        exit 5
    }
    foreach ($d in (Parse-AdbDevices -OutputText $adbRes.StdOut)) {
        $detected.Add($d)
    }
}

if ($needFastboot) {
    $fbDiscArgs = @('devices')
    Assert-ReadOnlyCommand -Tool 'fastboot' -ArgList $fbDiscArgs
    $fbRes = Invoke-BoundedProcess -FilePath $fastbootPath -ArgList $fbDiscArgs -CommandTimeoutMs $TimeoutMs
    if ($fbRes.TimedOut) {
        [Console]::Error.WriteLine('ERROR: fastboot devices timed out; failing closed.')
        exit 5
    }
    if ($fbRes.ExitCode -ne 0) {
        [Console]::Error.WriteLine(('ERROR: fastboot devices failed with exit code ' + $fbRes.ExitCode + '; failing closed.'))
        exit 5
    }
    foreach ($d in (Parse-FastbootDevices -OutputText ($fbRes.StdOut + "`n" + $fbRes.StdErr))) {
        $detected.Add($d)
    }
}

if ($detected.Count -eq 0) {
    [Console]::Error.WriteLine('ERROR: No target devices detected (count=0). Failing closed; no commands executed.')
    exit 3
}

if ($detected.Count -gt 1) {
    [Console]::Error.WriteLine(('ERROR: Multiple devices detected (count=' + $detected.Count + '). Failing closed; connect exactly one target tablet.'))
    exit 4
}

$target = $detected[0]
$targetSerial = [string]$target.Serial
$targetMode = [string]$target.Mode
$targetState = [string]$target.State

$stamp = [DateTimeOffset]::UtcNow.ToString('yyyyMMddTHHmmssZ')
$runDir = Join-Path $OutputRoot ("phase10-" + $stamp)
if (-not (Test-Path -LiteralPath $runDir)) {
    [void](New-Item -ItemType Directory -Path $runDir -Force)
}

$rawPath = Join-Path $runDir 'raw-diagnostics.txt'
$sanitizedPath = Join-Path $runDir 'sanitized-diagnostics.txt'
$sb = New-Object System.Text.StringBuilder

[void]$sb.AppendLine('CyberDeck OS Phase 10 Read-Only Device Diagnostics (LOCAL RAW)')
[void]$sb.AppendLine('collected_at_utc=' + [DateTimeOffset]::UtcNow.ToString('o'))
[void]$sb.AppendLine('transport_mode=' + $targetMode)
[void]$sb.AppendLine('device_state=' + $targetState)
[void]$sb.AppendLine('')

if ($targetMode -eq 'adb') {
    if ($targetState -notin @('device', 'recovery', 'sideload')) {
        [Console]::Error.WriteLine(('ERROR: Single ADB device is in unusable state (' + $targetState + '). Failing closed.'))
        exit 6
    }

    foreach ($prop in $allowlistedAdbProps) {
        $argList = @('-s', $targetSerial, 'shell', 'getprop', $prop)
        Assert-ReadOnlyCommand -Tool 'adb' -ArgList $argList
        $r = Invoke-BoundedProcess -FilePath $adbPath -ArgList $argList -CommandTimeoutMs $TimeoutMs
        [void]$sb.AppendLine("=== getprop:$prop (exit=$($r.ExitCode), timed_out=$($r.TimedOut)) ===")
        if (-not [string]::IsNullOrWhiteSpace($r.StdOut)) { [void]$sb.AppendLine($r.StdOut.TrimEnd()) }
        if (-not [string]::IsNullOrWhiteSpace($r.StdErr)) { [void]$sb.AppendLine('[stderr] ' + $r.StdErr.TrimEnd()) }
        [void]$sb.AppendLine('')
    }

    foreach ($cmd in $allowlistedAdbShellCommands) {
        $argList = @('-s', $targetSerial, 'shell') + $cmd.Args
        Assert-ReadOnlyCommand -Tool 'adb' -ArgList $argList
        $r = Invoke-BoundedProcess -FilePath $adbPath -ArgList $argList -CommandTimeoutMs $TimeoutMs
        [void]$sb.AppendLine("=== $($cmd.Label) (exit=$($r.ExitCode), timed_out=$($r.TimedOut)) ===")
        if (-not [string]::IsNullOrWhiteSpace($r.StdOut)) { [void]$sb.AppendLine($r.StdOut.TrimEnd()) }
        if (-not [string]::IsNullOrWhiteSpace($r.StdErr)) { [void]$sb.AppendLine('[stderr] ' + $r.StdErr.TrimEnd()) }
        [void]$sb.AppendLine('')
    }
} elseif ($targetMode -eq 'fastboot') {
    foreach ($var in $allowlistedFastbootVars) {
        $argList = @('-s', $targetSerial, 'getvar', $var)
        Assert-ReadOnlyCommand -Tool 'fastboot' -ArgList $argList
        $r = Invoke-BoundedProcess -FilePath $fastbootPath -ArgList $argList -CommandTimeoutMs $TimeoutMs
        [void]$sb.AppendLine("=== fastboot_getvar:$var (exit=$($r.ExitCode), timed_out=$($r.TimedOut)) ===")
        if (-not [string]::IsNullOrWhiteSpace($r.StdOut)) { [void]$sb.AppendLine($r.StdOut.TrimEnd()) }
        if (-not [string]::IsNullOrWhiteSpace($r.StdErr)) { [void]$sb.AppendLine($r.StdErr.TrimEnd()) }
        [void]$sb.AppendLine('')
    }
}

if (-not [string]::IsNullOrWhiteSpace($LocalFirmwareDir)) {
    $fwItems = Get-LocalFirmwareInventory -DirectoryPath $LocalFirmwareDir
    [void]$sb.AppendLine('=== local_firmware_inventory ===')
    foreach ($fw in $fwItems) {
        [void]$sb.AppendLine(('file={0} size_bytes={1} sha256={2} provenance={3}' -f $fw.filename, $fw.size_bytes, $fw.sha256, $fw.provenance))
    }
    [void]$sb.AppendLine('')
}

$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
[System.IO.File]::WriteAllText($rawPath, $sb.ToString(), $utf8NoBom)

# Run sanitizer immediately, passing the exact in-memory serial so it cannot leak even if unlabeled.
$sanitizerSummaryRaw = & $SanitizerPath -InputPath $rawPath -OutputPath $sanitizedPath -KnownSerials @($targetSerial) -SummaryJson
if ($LASTEXITCODE -ne 0) {
    [Console]::Error.WriteLine('ERROR: Sanitization failed; do NOT share any file in ' + $runDir)
    exit 7
}

$summaryObj = ($sanitizerSummaryRaw -join "`n") | ConvertFrom-Json
$outReport = [ordered]@{
    schema_version  = 1
    transport_mode  = $targetMode
    device_state    = $targetState
    raw_path        = $rawPath
    sanitized_path  = $sanitizedPath
    total_redacted  = $summaryObj.total_redacted
    redaction_counts = $summaryObj.counts
    note            = 'Raw file remains local-only in gitignored diagnostics/. Review sanitized output before sharing.'
}

if ($Json) {
    Write-Output ($outReport | ConvertTo-Json -Depth 6)
} else {
    Write-Output 'Phase 10 read-only diagnostics collected and sanitized.'
    Write-Output ('Mode/State:     ' + $targetMode + ' / ' + $targetState)
    Write-Output ('Raw (LOCAL):    ' + $rawPath)
    Write-Output ('Sanitized:      ' + $sanitizedPath)
    Write-Output ('Total redacted: ' + $outReport.total_redacted)
    Write-Output ('Note:           ' + $outReport.note)
}
exit 0
