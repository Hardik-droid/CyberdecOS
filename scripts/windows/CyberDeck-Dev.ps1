# CyberDeck-Dev.ps1
# Windows 11 development controller wrapper for Phase 14C.1 authenticated USB dev channel.
# Matches ONLY CYBERDECK-DEV (VID_1D6B&PID_0104) — NEVER touches Bluetooth COM ports.
# Delegates protocol crypto/HMAC framing cleanly to scripts/windows/cyberdeck_dev.py.
# ZERO flashing, ADB, fastboot, or internal eMMC operations.

[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [ValidateSet('connect', 'status', 'health', 'logs', 'diagnose', 'list-apps', 'exec', 'restart-service', 'deploy', 'rollback', 'disconnect')]
    [string]$Command,
    [string]$Port = '',
    [string]$KeyFile = '',
    [string]$Target = '',
    [string]$Path = '',
    [switch]$DryRun
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$pyHelper = Join-Path $PSScriptRoot 'cyberdeck_dev.py'
if (-not (Test-Path -LiteralPath $pyHelper -PathType Leaf)) {
    throw "Missing helper script: $pyHelper"
}

if ($Command -eq 'disconnect') {
    Write-Output "Disconnected locally (USB dev channel remains stateless between requests)."
    exit 0
}

$argsList = @('-3', $pyHelper)
if (-not [string]::IsNullOrWhiteSpace($Port)) {
    if ($Port -notmatch '^COM\d+$') {
        throw "Invalid COM port '$Port' (expected COM<digits>)."
    }
    $argsList += @('--port', $Port)
}
if (-not [string]::IsNullOrWhiteSpace($KeyFile)) {
    $argsList += @('--key-file', $KeyFile)
}

switch ($Command) {
    'connect'         { $argsList += @('status') }
    'status'          { $argsList += @('status') }
    'health'          { $argsList += @('health') }
    'logs'            { $argsList += @('logs') }
    'diagnose'        { $argsList += @('diagnose') }
    'list-apps'       { $argsList += @('list-apps') }
    'rollback'        { $argsList += @('rollback') }
    'exec' {
        if ([string]::IsNullOrWhiteSpace($Target)) { throw "-Target required (whoami|uname|free|uptime|ls-drm|ls-input)." }
        $argsList += @('exec', $Target)
    }
    'restart-service' {
        if ([string]::IsNullOrWhiteSpace($Target)) { throw "-Target required (cyberdeck-daemon.service|cyberdeck-desktop-autostart.service)." }
        $argsList += @('restart-service', $Target)
    }
    'deploy' {
        if ([string]::IsNullOrWhiteSpace($Target) -or [string]::IsNullOrWhiteSpace($Path)) {
            throw "-Target and -Path required for deploy."
        }
        $argsList += @('deploy', $Target, $Path)
    }
}

if ($DryRun) {
    [ordered]@{
        mode = 'CDDV_V1_DEV_DRY_RUN'
        command = $Command
        port = $(if ([string]::IsNullOrWhiteSpace($Port)) { 'AUTO_DETECT_CYBERDECK_DEV' } else { $Port })
        python_args = $argsList
        writes_emmc = $false
        flash_allowed = $false
    } | ConvertTo-Json -Depth 4
    exit 0
}

& py @argsList
exit $LASTEXITCODE
