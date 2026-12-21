<#
.SYNOPSIS
    Redacts sensitive device, network, and account identifiers from raw CyberDeck OS diagnostics.
.DESCRIPTION
    Windows PowerShell 5.1 compatible, StrictMode-safe sanitizer for Phase 10 read-only tablet
    diagnostics. Strips/redacts device serials, IMEI/MEID/IMSI/ICCID, MAC/BSSID addresses,
    IPv4/IPv6 addresses, Wi-Fi SSIDs/passphrases, email addresses, and account/auth tokens.
    Never modifies the raw input file. Writes sanitized output as UTF-8 without BOM.
#>
[CmdletBinding(DefaultParameterSetName = 'File')]
param(
    [Parameter(Mandatory = $true, ParameterSetName = 'File')]
    [ValidateNotNullOrEmpty()]
    [string]$InputPath,

    [Parameter(Mandatory = $true, ParameterSetName = 'Text')]
    [AllowEmptyString()]
    [string]$Text,

    [Parameter(Mandatory = $false)]
    [string]$OutputPath = '',

    [Parameter(Mandatory = $false)]
    [AllowEmptyCollection()]
    [string[]]$KnownSerials = @(),

    [Parameter(Mandatory = $false)]
    [AllowEmptyCollection()]
    [string[]]$KnownSsids = @(),

    [Parameter(Mandatory = $false)]
    [switch]$SummaryJson,

    [Parameter(Mandatory = $false)]
    [switch]$PassThru
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

function Replace-Counted {
    param(
        [Parameter(Mandatory = $true)][AllowEmptyString()][string]$InputText,
        [Parameter(Mandatory = $true)][string]$Pattern,
        [Parameter(Mandatory = $true)][object]$Evaluator,
        [Parameter(Mandatory = $true)][string]$Category,
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Counts,
        [System.Text.RegularExpressions.RegexOptions]$Options = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase
    )

    if ([string]::IsNullOrEmpty($InputText)) {
        return $InputText
    }

    $regex = New-Object System.Text.RegularExpressions.Regex($Pattern, $Options)
    $localCount = 0
    $matchEval = [System.Text.RegularExpressions.MatchEvaluator]{
        param([System.Text.RegularExpressions.Match]$m)
        $script:__sanitizerMatchDelta++
        if ($Evaluator -is [string]) {
            return $m.Result($Evaluator)
        }
        return (& $Evaluator $m)
    }

    $script:__sanitizerMatchDelta = 0
    $result = $regex.Replace($InputText, $matchEval)
    $localCount = $script:__sanitizerMatchDelta
    if ($localCount -gt 0) {
        if ($Counts.Contains($Category)) {
            $Counts[$Category] = [int]$Counts[$Category] + $localCount
        } else {
            $Counts[$Category] = $localCount
        }
    }
    return $result
}

function Invoke-DiagnosticsSanitization {
    param(
        [AllowEmptyString()][string]$RawText,
        [AllowEmptyCollection()][string[]]$ExtraSerials = @(),
        [AllowEmptyCollection()][string[]]$ExtraSsids = @()
    )

    $counts = [ordered]@{
        serial   = 0
        imei_id  = 0
        mac_bssid = 0
        ipv4     = 0
        ipv6     = 0
        ssid     = 0
        email    = 0
        token    = 0
    }

    if ([string]::IsNullOrEmpty($RawText)) {
        return [PSCustomObject]@{
            SanitizedText = ''
            Counts        = $counts
            TotalRedacted = 0
        }
    }

    $s = $RawText

    # 1. Exact caller-supplied device serials (longest first to avoid partial leftovers).
    $cleanSerials = @(
        $ExtraSerials |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
            ForEach-Object { $_.Trim() } |
            Select-Object -Unique |
            Sort-Object -Property Length -Descending
    )
    foreach ($serialVal in $cleanSerials) {
        $escaped = [System.Text.RegularExpressions.Regex]::Escape($serialVal)
        $s = Replace-Counted -InputText $s -Pattern $escaped -Evaluator '[REDACTED_SERIAL]' -Category 'serial' -Counts $counts
    }

    # 2. Exact caller-supplied Wi-Fi SSIDs (longest first).
    $cleanSsids = @(
        $ExtraSsids |
            Where-Object { -not [string]::IsNullOrWhiteSpace($_) } |
            ForEach-Object { $_.Trim() } |
            Select-Object -Unique |
            Sort-Object -Property Length -Descending
    )
    foreach ($ssidVal in $cleanSsids) {
        $escaped = [System.Text.RegularExpressions.Regex]::Escape($ssidVal)
        $s = Replace-Counted -InputText $s -Pattern $escaped -Evaluator '[REDACTED_SSID]' -Category 'ssid' -Counts $counts
    }

    # 3. `adb devices -l` and `fastboot devices` leading serial column lines.
    $multilineIgnore = [System.Text.RegularExpressions.RegexOptions]::IgnoreCase -bor [System.Text.RegularExpressions.RegexOptions]::Multiline
    $s = Replace-Counted -InputText $s `
        -Pattern '(?m)^([ \t]*)(?!\[REDACTED_SERIAL\])([A-Za-z0-9][A-Za-z0-9._:\-]{5,39})([ \t]+(?:device|offline|unauthorized|recovery|fastboot|bootloader|sideload|rescue)\b)' `
        -Evaluator '$1[REDACTED_SERIAL]$3' -Category 'serial' -Counts $counts -Options $multilineIgnore

    # 4. Authorization / Cookie headers (must run before generic token rules).
    $s = Replace-Counted -InputText $s `
        -Pattern '(?m)\b(Authorization|Proxy-Authorization)\s*:\s*(?:Bearer|Basic|Token|Digest)\s+[^\r\n]+' `
        -Evaluator '$1: [REDACTED_TOKEN]' -Category 'token' -Counts $counts -Options $multilineIgnore
    $s = Replace-Counted -InputText $s `
        -Pattern '(?m)\b(Cookie|Set-Cookie)\s*:\s*[^\r\n]+' `
        -Evaluator '$1: [REDACTED_TOKEN]' -Category 'token' -Counts $counts -Options $multilineIgnore

    # 5. Labeled secrets, account identifiers, and tokens (key=val, key: val, JSON "key": "val").
    $tokenKeyPattern = '(?:access_token|refresh_token|id_token|auth_token|oauth_token|session_token|session_id|api_key|apikey|client_secret|wpa_psk|passphrase|password|passwd|pwd|secret|token|gaia_id|gsf_id|account_token|bearer_token)'
    $s = Replace-Counted -InputText $s `
        -Pattern ('("' + $tokenKeyPattern + '"\s*:\s*")([^"\r\n]+)(")') `
        -Evaluator '$1[REDACTED_TOKEN]$3' -Category 'token' -Counts $counts
    $s = Replace-Counted -InputText $s `
        -Pattern ('(\b' + $tokenKeyPattern + '\b\s*[:=]\s*")([^"\r\n]+)(")') `
        -Evaluator '$1[REDACTED_TOKEN]$3' -Category 'token' -Counts $counts
    $s = Replace-Counted -InputText $s `
        -Pattern ('(\b' + $tokenKeyPattern + '\b\s*[:=]\s*)''([^''\r\n]+)('')') `
        -Evaluator '$1''[REDACTED_TOKEN]''$3' -Category 'token' -Counts $counts
    $s = Replace-Counted -InputText $s `
        -Pattern ('(\b' + $tokenKeyPattern + '\b\s*[:=]\s*)(?!\[REDACTED_)([^\s,;}\]"''\r\n]+)') `
        -Evaluator '$1[REDACTED_TOKEN]' -Category 'token' -Counts $counts

    # Labeled Wi-Fi PSK key (standalone `psk=...` or `psk "..."`).
    $s = Replace-Counted -InputText $s `
        -Pattern '(\bpsk\b\s*[:=]\s*"?)([^"\s,;}\]\r\n]+)("?)' `
        -Evaluator '$1[REDACTED_TOKEN]$3' -Category 'token' -Counts $counts

    # Known token formats (JWT, GitHub/GitLab/Google/AWS/Slack/generic API tokens).
    $s = Replace-Counted -InputText $s `
        -Pattern '\beyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{5,}\b' `
        -Evaluator '[REDACTED_TOKEN]' -Category 'token' -Counts $counts -Options ([System.Text.RegularExpressions.RegexOptions]::None)
    $s = Replace-Counted -InputText $s `
        -Pattern '\b(?:ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|gho_[A-Za-z0-9]{20,}|ghs_[A-Za-z0-9]{20,}|glpat-[A-Za-z0-9_\-]{20,}|ya29\.[A-Za-z0-9_\-\.]{20,}|AIza[0-9A-Za-z_\-]{30,}|AKIA[0-9A-Z]{16}|xox[baprs]-[A-Za-z0-9\-]{10,}|sk-[A-Za-z0-9_\-]{20,})\b' `
        -Evaluator '[REDACTED_TOKEN]' -Category 'token' -Counts $counts -Options ([System.Text.RegularExpressions.RegexOptions]::None)

    # 6. Labeled SSID / Wi-Fi network names (supports quoted values with spaces and unquoted comma-delimited values).
    $ssidKeyPattern = '(?:wifi\.ssid|network_name|ap_name|essid|ssid)'
    $s = Replace-Counted -InputText $s `
        -Pattern ('("' + $ssidKeyPattern + '"\s*:\s*")([^"\r\n]+)(")') `
        -Evaluator '$1[REDACTED_SSID]$3' -Category 'ssid' -Counts $counts
    $s = Replace-Counted -InputText $s `
        -Pattern ('(\b' + $ssidKeyPattern + '\b\s*[:=]\s*")([^"\r\n]+)(")') `
        -Evaluator '$1[REDACTED_SSID]$3' -Category 'ssid' -Counts $counts
    $s = Replace-Counted -InputText $s `
        -Pattern ('(\b' + $ssidKeyPattern + '\b\s*[:=]\s*)''([^''\r\n]+)('')') `
        -Evaluator '$1''[REDACTED_SSID]''$3' -Category 'ssid' -Counts $counts
    $s = Replace-Counted -InputText $s `
        -Pattern ('(\b' + $ssidKeyPattern + '\b\s*[:=]\s*)(?!\[REDACTED_)([^,;}\]\r\n]+)') `
        -Evaluator {
            param([System.Text.RegularExpressions.Match]$m)
            $prefix = $m.Groups[1].Value
            return ($prefix + '[REDACTED_SSID]')
        } -Category 'ssid' -Counts $counts

    # 7. Labeled BSSID / MAC fields (including unseparated 12-hex strings).
    $macKeyPattern = '(?:ro\.boot\.wifimacaddr|ro\.boot\.btmacaddr|ap_bssid|wifi_mac|bt_mac|macaddr|mac_addr|hwaddr|bdaddr|bssid)'
    $s = Replace-Counted -InputText $s `
        -Pattern ('(\[?' + $macKeyPattern + '\]?\s*[:=]\s*\[?)(?!\[REDACTED_)([0-9A-Fa-f:\-\.]{12,17})(\]?)') `
        -Evaluator '$1[REDACTED_BSSID]$3' -Category 'mac_bssid' -Counts $counts

    # 8. Labeled IMEI / MEID / IMSI / ICCID / EID.
    $imeiKeyPattern = '(?:ro\.ril\.oem\.imei\d?|persist\.radio\.imei\d?|ro\.boot\.meid|ro\.ril\.oem\.meid|imei\d?|meid|imsi|iccid|eid)'
    $s = Replace-Counted -InputText $s `
        -Pattern ('(\[?' + $imeiKeyPattern + '\]?\s*[:=]\s*\[?"?)(?!\[REDACTED_)([0-9A-Fa-f][0-9A-Fa-f\-\s]{7,23}[0-9A-Fa-f])("?\]?)') `
        -Evaluator '$1[REDACTED_IMEI]$3' -Category 'imei_id' -Counts $counts

    # 9. Labeled device serials & Android IDs (cmdline, getprop, fastboot getvar, /proc/cpuinfo).
    $serialKeyPattern = '(?:androidboot\.serialno|ro\.boot\.serialno|ro\.serialno|ro\.boot\.em\.did|ro\.ril\.oem\.sno|ril\.serialnumber|gsm\.serial|product_serial|serial_number|serialno|iSerial|android_id|serial)'
    $s = Replace-Counted -InputText $s `
        -Pattern ('(\[?' + $serialKeyPattern + '\]?\s*[:=]\s*\[?"?)(?!\[REDACTED_)([^\s,;}\]"''\r\n]+)') `
        -Evaluator '$1[REDACTED_SERIAL]' -Category 'serial' -Counts $counts
    $s = Replace-Counted -InputText $s `
        -Pattern '(?m)^(Serial[ \t]*:[ \t]*)(?!\[REDACTED_)(\S+)' `
        -Evaluator '$1[REDACTED_SERIAL]' -Category 'serial' -Counts $counts -Options $multilineIgnore

    # 10. Labeled account names / email addresses.
    $s = Replace-Counted -InputText $s `
        -Pattern '\b[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}\b' `
        -Evaluator '[REDACTED_EMAIL]' -Category 'email' -Counts $counts
    $s = Replace-Counted -InputText $s `
        -Pattern '(\b(?:account_name|account_email|google_account|user_email|owner_email)\b\s*[:=]\s*"?)(?!\[REDACTED_)([^,;}\]"''\r\n]+)' `
        -Evaluator '$1[REDACTED_EMAIL]' -Category 'email' -Counts $counts

    # 11. Unlabeled MAC addresses (colon/hyphen 6-octet and Cisco dot 3x4-hex).
    $s = Replace-Counted -InputText $s `
        -Pattern '\b(?:[0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}\b' `
        -Evaluator '[REDACTED_MAC]' -Category 'mac_bssid' -Counts $counts
    $s = Replace-Counted -InputText $s `
        -Pattern '\b[0-9A-Fa-f]{4}\.[0-9A-Fa-f]{4}\.[0-9A-Fa-f]{4}\b' `
        -Evaluator '[REDACTED_MAC]' -Category 'mac_bssid' -Counts $counts

    # 12. IPv6 addresses (full, compressed ::, zone id, optional /prefix).
    # Avoid matching time strings (HH:MM:SS), ISO timestamps, or redacted placeholders.
    $ipv6Pattern = '(?<![A-Za-z0-9:])(?:' +
        '(?:[0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}|' +
        '(?:[0-9A-Fa-f]{1,4}:){1,7}:|' +
        '(?:[0-9A-Fa-f]{1,4}:){1,6}:[0-9A-Fa-f]{1,4}|' +
        '(?:[0-9A-Fa-f]{1,4}:){1,5}(?::[0-9A-Fa-f]{1,4}){1,2}|' +
        '(?:[0-9A-Fa-f]{1,4}:){1,4}(?::[0-9A-Fa-f]{1,4}){1,3}|' +
        '(?:[0-9A-Fa-f]{1,4}:){1,3}(?::[0-9A-Fa-f]{1,4}){1,4}|' +
        '(?:[0-9A-Fa-f]{1,4}:){1,2}(?::[0-9A-Fa-f]{1,4}){1,5}|' +
        '[0-9A-Fa-f]{1,4}:(?:(?::[0-9A-Fa-f]{1,4}){1,6})|' +
        ':(?:(?::[0-9A-Fa-f]{1,4}){1,7}|:)' +
        ')(?:%[0-9A-Za-z_.\-]+)?(?:/(?:12[0-8]|1[01]\d|\d{1,2}))?(?![A-Za-z0-9:])'
    $s = Replace-Counted -InputText $s -Pattern $ipv6Pattern -Evaluator '[REDACTED_IPV6]' -Category 'ipv6' -Counts $counts

    # 13. IPv4 addresses (optional /CIDR prefix).
    $ipv4Pattern = '(?<![0-9.])(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)(?:/(?:3[0-2]|[12]?\d))?(?![0-9.])'
    $s = Replace-Counted -InputText $s -Pattern $ipv4Pattern -Evaluator '[REDACTED_IPV4]' -Category 'ipv4' -Counts $counts

    # 14. Unlabeled IMEI/IMSI/ICCID-like digit runs (14-20 digits, or grouped 2-6-6-1 IMEI format).
    # 13-digit Unix millisecond timestamps and smaller /proc/meminfo sizes are intentionally untouched.
    $s = Replace-Counted -InputText $s `
        -Pattern '(?<![0-9A-Za-z])\d{2}[-\s]\d{6}[-\s]\d{6}[-\s]\d(?![0-9A-Za-z])' `
        -Evaluator '[REDACTED_IMEI]' -Category 'imei_id' -Counts $counts
    $s = Replace-Counted -InputText $s `
        -Pattern '(?<![0-9A-Fa-fxX])\d{14,20}(?![0-9A-Fa-f])' `
        -Evaluator '[REDACTED_IMEI]' -Category 'imei_id' -Counts $counts

    $total = 0
    foreach ($k in $counts.Keys) {
        $total += [int]$counts[$k]
    }

    return [PSCustomObject]@{
        SanitizedText = $s
        Counts        = $counts
        TotalRedacted = $total
    }
}

$script:__sanitizerMatchDelta = 0
$resolvedInput = $null

if ($PSCmdlet.ParameterSetName -eq 'File') {
    $resolvedInput = [System.IO.Path]::GetFullPath($InputPath)
    if (-not (Test-Path -LiteralPath $resolvedInput -PathType Leaf)) {
        [Console]::Error.WriteLine("ERROR: Input file not found: $resolvedInput")
        exit 2
    }
    $rawContent = [System.IO.File]::ReadAllText($resolvedInput, [System.Text.Encoding]::UTF8)
} else {
    $rawContent = $Text
}

$resolvedOutput = $null
if (-not [string]::IsNullOrWhiteSpace($OutputPath)) {
    $resolvedOutput = [System.IO.Path]::GetFullPath($OutputPath)
    if ($null -ne $resolvedInput -and [string]::Equals($resolvedInput, $resolvedOutput, [System.StringComparison]::OrdinalIgnoreCase)) {
        [Console]::Error.WriteLine('ERROR: OutputPath must not equal InputPath; raw diagnostics must never be modified in place.')
        exit 2
    }
}

$result = Invoke-DiagnosticsSanitization -RawText $rawContent -ExtraSerials $KnownSerials -ExtraSsids $KnownSsids

if ($null -ne $resolvedOutput) {
    $outDir = Split-Path -Path $resolvedOutput -Parent
    if (-not [string]::IsNullOrWhiteSpace($outDir) -and -not (Test-Path -LiteralPath $outDir)) {
        [void](New-Item -ItemType Directory -Path $outDir -Force)
    }
    $utf8NoBom = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($resolvedOutput, $result.SanitizedText, $utf8NoBom)
}

if ($SummaryJson) {
    $summary = [ordered]@{
        schema_version = 1
        output_path    = $resolvedOutput
        total_redacted = $result.TotalRedacted
        counts         = $result.Counts
        encoding       = 'utf-8-no-bom'
    }
    Write-Output ($summary | ConvertTo-Json -Depth 5)
} elseif ($PassThru -or $null -eq $resolvedOutput) {
    Write-Output $result.SanitizedText
}

exit 0
