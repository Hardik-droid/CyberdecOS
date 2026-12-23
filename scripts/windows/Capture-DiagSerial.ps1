# Capture-DiagSerial.ps1
# Strictly READ-ONLY Windows USB CDC-ACM COM-port log capture utility for
# CyberDeck OS tablet-tbx304l Phase 12I/13 RAM-only diagnostics.
#
# SAFETY CONTRACT:
# - NEVER calls Write/WriteLine/BaseStream.Write on the serial port (strictly receive-only).
# - NEVER invokes adb, fastboot, or any flashing/erasing/tablet-write tool.
# - Auto-detects the write-only CDC-ACM diagnostic gadget (VID_1D6B&PID_0104 / CYBERDECK-DIAG)
#   or accepts an explicit -Port COMx.
# - Reads raw bytes directly via BaseStream.Read into a FileStream (zero UTF-8 split corruption,
#   exact wire byte count), asserts DTR+RTS (receive-only control lines), emits periodic progress,
#   and retries/reconnects cleanly on late attachment or USB re-enumeration until deadline.
# - Writes captured logs only inside diagnostics/ (gitignored) and supports optional sanitization.

[CmdletBinding()]
param(
    [switch]$ListPorts,
    [string]$Port = '',
    [int]$BaudRate = 115200,
    [int]$TimeoutSeconds = 150,
    [switch]$WaitForDevice,
    [string]$OutputDir = '',
    [switch]$Sanitize,
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ($TimeoutSeconds -lt 5 -or $TimeoutSeconds -gt 900) {
    throw "TimeoutSeconds must be between 5 and 900 (got $TimeoutSeconds)."
}
if ($BaudRate -lt 9600 -or $BaudRate -gt 3000000) {
    throw "BaudRate out of supported range: $BaudRate"
}

function Get-DiagComPorts {
    $results = @()
    try {
        $pnp = Get-CimInstance -ClassName Win32_PnPEntity -Filter "Name LIKE '%(COM%'" -ErrorAction Stop
        foreach ($dev in $pnp) {
            if ($dev.Name -match '\((COM\d+)\)') {
                $comName = $Matches[1]
                $pnpId = [string]$dev.PNPDeviceID
                $isCyberDeck = ($pnpId -match 'VID_1D6B&PID_0104') -or ($pnpId -match 'CYBERDECK-DIAG') -or ($dev.Name -match 'CYBERDECK-DIAG')
                $results += [PSCustomObject]@{
                    Port = $comName
                    Name = [string]$dev.Name
                    IsCyberDeckDiag = [bool]$isCyberDeck
                }
            }
        }
    } catch {
        foreach ($p in [System.IO.Ports.SerialPort]::GetPortNames()) {
            $results += [PSCustomObject]@{
                Port = [string]$p
                Name = [string]$p
                IsCyberDeckDiag = $false
            }
        }
    }
    return $results
}

function Resolve-TargetPort {
    param(
        [string]$ExplicitPort
    )
    if (-not [string]::IsNullOrWhiteSpace($ExplicitPort)) {
        if ($ExplicitPort -notmatch '^COM\d+$') {
            throw "Invalid COM port name '$ExplicitPort' (expected COM<digits>)."
        }
        return $ExplicitPort
    }
    $matchesList = @(Get-DiagComPorts | Where-Object { $_.IsCyberDeckDiag })
    if ($matchesList.Count -eq 1) {
        return $matchesList[0].Port
    }
    if ($matchesList.Count -gt 1) {
        throw "Multiple CyberDeck diagnostic COM ports detected; specify -Port explicitly."
    }
    return ''
}

if ($ListPorts) {
    $ports = @(Get-DiagComPorts)
    if ($ports.Count -eq 0) {
        Write-Output "No COM ports detected."
    } else {
        $ports | Format-Table -AutoSize
    }
    exit 0
}

$repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
if ([string]::IsNullOrWhiteSpace($OutputDir)) {
    $stamp = [DateTime]::UtcNow.ToString('yyyyMMddTHHmmssZ', [System.Globalization.CultureInfo]::InvariantCulture)
    $OutputDir = Join-Path $repoRoot "diagnostics\usb-diag-$stamp"
}
$rawPath = Join-Path $OutputDir 'usb-diag-raw.log'
$sanitizedPath = Join-Path $OutputDir 'usb-diag-sanitized.log'

if ($DryRun) {
    $planned = [ordered]@{
        mode = 'READ_ONLY_CAPTURE_DRY_RUN'
        port = $(if ([string]::IsNullOrWhiteSpace($Port)) { 'AUTO_DETECT_VID_1D6B_PID_0104' } else { $Port })
        baud_rate = $BaudRate
        timeout_seconds = $TimeoutSeconds
        wait_for_device = [bool]$WaitForDevice
        dtr_enable = $true
        rts_enable = $true
        read_mode = 'raw_basestream_bytes'
        reconnect_until_deadline = $true
        progress_interval_seconds = 10
        writes_to_port = $false
        output_file = $rawPath
        sanitize = [bool]$Sanitize
    }
    $planned | ConvertTo-Json -Depth 4
    exit 0
}

if (-not [string]::IsNullOrWhiteSpace($Port) -and $Port -notmatch '^COM\d+$') {
    throw "Invalid COM port name '$Port' (expected COM<digits>)."
}

$startUtc = [DateTime]::UtcNow
$deadline = $startUtc.AddSeconds($TimeoutSeconds)
$nextProgressUtc = $startUtc.AddSeconds(10)
$progressIntervalSeconds = 10
$lastRxUtc = $null
$bytesReceived = 0L
$connectAttempts = 0
$reconnects = 0
$selectedPort = $Port
$state = 'WAITING_FOR_PORT'

if ([string]::IsNullOrWhiteSpace($selectedPort)) {
    do {
        $selectedPort = Resolve-TargetPort -ExplicitPort ''
        if (-not [string]::IsNullOrWhiteSpace($selectedPort)) {
            break
        }
        if (-not $WaitForDevice) {
            throw "No CyberDeck diagnostic USB CDC-ACM COM port (VID_1D6B&PID_0104) found. Use -WaitForDevice or -Port COMx."
        }
        if ([DateTime]::UtcNow -ge $nextProgressUtc) {
            $elapsed = [int]([DateTime]::UtcNow - $startUtc).TotalSeconds
            Write-Output ("[progress] elapsed={0}s bytes=0 last_rx=never port=none state=WAITING_FOR_PORT" -f $elapsed)
            $nextProgressUtc = [DateTime]::UtcNow.AddSeconds($progressIntervalSeconds)
        }
        Start-Sleep -Milliseconds 500
    } while ([DateTime]::UtcNow -lt $deadline)
}

if ([string]::IsNullOrWhiteSpace($selectedPort)) {
    throw "Timed out waiting for CyberDeck diagnostic USB CDC-ACM COM port."
}

New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null
Write-Output "Capturing $selectedPort read-only ($BaudRate 8N1, DTR=1 RTS=1, raw bytes) until $($deadline.ToString('o')) -> $rawPath"

$readBuffer = New-Object byte[] 4096
$fileStream = $null

try {
    $fileStream = [System.IO.FileStream]::new(
        $rawPath,
        [System.IO.FileMode]::Append,
        [System.IO.FileAccess]::Write,
        [System.IO.FileShare]::Read
    )

    while ([DateTime]::UtcNow -lt $deadline) {
        $activePort = Resolve-TargetPort -ExplicitPort $Port
        if ([string]::IsNullOrWhiteSpace($activePort)) {
            $state = 'WAITING_FOR_PORT'
            $nowUtc = [DateTime]::UtcNow
            if ($nowUtc -ge $nextProgressUtc) {
                $elapsed = [int]($nowUtc - $startUtc).TotalSeconds
                $lastRxText = $(if ($null -eq $lastRxUtc) { 'never' } else { $lastRxUtc.ToString('HH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture) })
                Write-Output ("[progress] elapsed={0}s bytes={1} last_rx={2} port=none state={3}" -f $elapsed, $bytesReceived, $lastRxText, $state)
                $nextProgressUtc = $nowUtc.AddSeconds($progressIntervalSeconds)
            }
            Start-Sleep -Milliseconds 1000
            continue
        }

        $selectedPort = $activePort
        $connectAttempts++
        if ($connectAttempts -gt 1) {
            $reconnects++
        }

        $serial = $null
        try {
            $serial = [System.IO.Ports.SerialPort]::new($selectedPort, $BaudRate, [System.IO.Ports.Parity]::None, 8, [System.IO.Ports.StopBits]::One)
            $serial.Handshake = [System.IO.Ports.Handshake]::None
            $serial.DtrEnable = $true
            $serial.RtsEnable = $true
            $serial.ReadTimeout = 500
            $serial.Open()
            $baseStream = $serial.BaseStream
            $baseStream.ReadTimeout = 500
            $state = 'OPEN_LISTENING'
            if ($connectAttempts -eq 1) {
                Write-Output "Opened $selectedPort successfully (attempt=$connectAttempts, DTR=1, RTS=1, read-only)."
            } else {
                Write-Output "Reconnected to $selectedPort (attempt=$connectAttempts, reconnects=$reconnects)."
            }

            while ([DateTime]::UtcNow -lt $deadline -and $serial.IsOpen) {
                try {
                    $readCount = $baseStream.Read($readBuffer, 0, $readBuffer.Length)
                    if ($readCount -gt 0) {
                        $fileStream.Write($readBuffer, 0, $readCount)
                        $fileStream.Flush()
                        $bytesReceived += $readCount
                        $lastRxUtc = [DateTime]::UtcNow
                        $state = 'RECEIVING'
                    }
                } catch [System.TimeoutException] {
                    # Expected idle poll interval
                } catch [System.IO.IOException] {
                    if ($_.Exception.InnerException -is [System.TimeoutException] -or $_.Exception.Message -match 'timed out') {
                        # Some .NET Framework SerialStream implementations wrap read timeout in IOException
                    } else {
                        $state = 'RECONNECTING'
                        Write-Output "Serial I/O disconnect on $selectedPort ($($_.Exception.Message)); retrying until deadline."
                        break
                    }
                } catch [System.InvalidOperationException] {
                    $state = 'RECONNECTING'
                    Write-Output "Serial port closed on $selectedPort ($($_.Exception.Message)); retrying until deadline."
                    break
                }

                $nowUtc = [DateTime]::UtcNow
                if ($nowUtc -ge $nextProgressUtc) {
                    $elapsed = [int]($nowUtc - $startUtc).TotalSeconds
                    $lastRxText = $(if ($null -eq $lastRxUtc) { 'never' } else { $lastRxUtc.ToString('HH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture) })
                    Write-Output ("[progress] elapsed={0}s bytes={1} last_rx={2} port={3} state={4}" -f $elapsed, $bytesReceived, $lastRxText, $selectedPort, $state)
                    $nextProgressUtc = $nowUtc.AddSeconds($progressIntervalSeconds)
                }
            }
        } catch [System.IO.IOException] {
            $state = 'RECONNECTING'
            $nowUtc = [DateTime]::UtcNow
            if ($nowUtc -ge $nextProgressUtc) {
                $elapsed = [int]($nowUtc - $startUtc).TotalSeconds
                $lastRxText = $(if ($null -eq $lastRxUtc) { 'never' } else { $lastRxUtc.ToString('HH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture) })
                Write-Output ("[progress] elapsed={0}s bytes={1} last_rx={2} port={3} state={4} err={5}" -f $elapsed, $bytesReceived, $lastRxText, $selectedPort, $state, $_.Exception.Message)
                $nextProgressUtc = $nowUtc.AddSeconds($progressIntervalSeconds)
            }
        } catch [System.InvalidOperationException] {
            $state = 'RECONNECTING'
        } catch [System.UnauthorizedAccessException] {
            $state = 'PORT_BUSY_RETRYING'
            $nowUtc = [DateTime]::UtcNow
            if ($nowUtc -ge $nextProgressUtc) {
                $elapsed = [int]($nowUtc - $startUtc).TotalSeconds
                $lastRxText = $(if ($null -eq $lastRxUtc) { 'never' } else { $lastRxUtc.ToString('HH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture) })
                Write-Output ("[progress] elapsed={0}s bytes={1} last_rx={2} port={3} state={4} err={5}" -f $elapsed, $bytesReceived, $lastRxText, $selectedPort, $state, $_.Exception.Message)
                $nextProgressUtc = $nowUtc.AddSeconds($progressIntervalSeconds)
            }
        } finally {
            if ($null -ne $serial) {
                try {
                    if ($serial.IsOpen) {
                        $serial.Close()
                    }
                } catch {
                    # Ignore close errors during reconnect teardown
                }
                $serial.Dispose()
            }
        }

        if ([DateTime]::UtcNow -lt $deadline) {
            Start-Sleep -Milliseconds 1000
        }
    }
} finally {
    if ($null -ne $fileStream) {
        $fileStream.Flush()
        $fileStream.Dispose()
    }
}

Write-Output "Capture complete: $bytesReceived bytes saved to $rawPath (attempts=$connectAttempts, reconnects=$reconnects, zero bytes sent to device)."

if ($Sanitize) {
    $sanitizer = Join-Path $PSScriptRoot 'Sanitize-Diagnostics.ps1'
    if (Test-Path -LiteralPath $sanitizer -PathType Leaf) {
        & $sanitizer -InputPath $rawPath -OutputPath $sanitizedPath
        Write-Output "Sanitized copy written to $sanitizedPath"
    }
}
exit 0
