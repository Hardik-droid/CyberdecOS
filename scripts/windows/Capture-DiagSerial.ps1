# Capture-DiagSerial.ps1
# Strictly READ-ONLY Windows USB CDC-ACM COM-port log capture utility for
# CyberDeck OS tablet-tbx304l Phase 12I/13 RAM-only diagnostics.
#
# SAFETY CONTRACT:
# - NEVER calls Write/WriteLine on the serial port (strictly receive-only).
# - NEVER invokes adb, fastboot, or any flashing/erasing/tablet-write tool.
# - Auto-detects the write-only CDC-ACM diagnostic gadget (VID_1D6B&PID_0104 / CYBERDECK-DIAG)
#   or accepts an explicit -Port COMx.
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
        writes_to_port = $false
        output_file = $rawPath
        sanitize = [bool]$Sanitize
    }
    $planned | ConvertTo-Json -Depth 4
    exit 0
}

$deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
$selectedPort = $Port

if ([string]::IsNullOrWhiteSpace($selectedPort)) {
    do {
        $matchesList = @(Get-DiagComPorts | Where-Object { $_.IsCyberDeckDiag })
        if ($matchesList.Count -eq 1) {
            $selectedPort = $matchesList[0].Port
            break
        }
        if ($matchesList.Count -gt 1) {
            throw "Multiple CyberDeck diagnostic COM ports detected; specify -Port explicitly."
        }
        if (-not $WaitForDevice) {
            throw "No CyberDeck diagnostic USB CDC-ACM COM port (VID_1D6B&PID_0104) found. Use -WaitForDevice or -Port COMx."
        }
        Start-Sleep -Milliseconds 500
    } while ([DateTime]::UtcNow -lt $deadline)
}

if ([string]::IsNullOrWhiteSpace($selectedPort)) {
    throw "Timed out waiting for CyberDeck diagnostic USB CDC-ACM COM port."
}
if ($selectedPort -notmatch '^COM\d+$') {
    throw "Invalid COM port name '$selectedPort' (expected COM<digits>)."
}

New-Item -ItemType Directory -Force -Path $OutputDir | Out-Null
Write-Output "Opening $selectedPort read-only ($BaudRate 8N1) until $($deadline.ToString('o')) -> $rawPath"

$serial = [System.IO.Ports.SerialPort]::new($selectedPort, $BaudRate, [System.IO.Ports.Parity]::None, 8, [System.IO.Ports.StopBits]::One)
$serial.Handshake = [System.IO.Ports.Handshake]::None
$serial.DtrEnable = $true
$serial.RtsEnable = $false
$serial.ReadTimeout = 500
$serial.Encoding = [System.Text.Encoding]::UTF8

$writer = $null
$bytesReceived = 0
try {
    $serial.Open()
    $writer = [System.IO.StreamWriter]::new($rawPath, $false, [System.Text.UTF8Encoding]::new($false))
    while ([DateTime]::UtcNow -lt $deadline) {
        if (-not $serial.IsOpen) {
            break
        }
        try {
            $chunk = $serial.ReadExisting()
            if (-not [string]::IsNullOrEmpty($chunk)) {
                $writer.Write($chunk)
                $writer.Flush()
                $bytesReceived += [System.Text.Encoding]::UTF8.GetByteCount($chunk)
            } else {
                Start-Sleep -Milliseconds 150
            }
        } catch [System.TimeoutException] {
            continue
        } catch [System.InvalidOperationException] {
            break
        } catch [System.IO.IOException] {
            Write-Output "USB serial device disconnected (capture ended cleanly)."
            break
        }
    }
} finally {
    if ($null -ne $writer) {
        $writer.Dispose()
    }
    if ($serial.IsOpen) {
        $serial.Close()
    }
    $serial.Dispose()
}

Write-Output "Capture complete: $bytesReceived bytes saved to $rawPath (zero bytes sent to device)."

if ($Sanitize) {
    $sanitizer = Join-Path $PSScriptRoot 'Sanitize-Diagnostics.ps1'
    if (Test-Path -LiteralPath $sanitizer -PathType Leaf) {
        & $sanitizer -InputPath $rawPath -OutputPath $sanitizedPath
        Write-Output "Sanitized copy written to $sanitizedPath"
    }
}
exit 0
