# Verify-TabletRelease.ps1
# Strictly READ-ONLY offline fail-closed release-manifest and preflight verifier
# for CyberDeck OS target tablet-tbx304l (Lenovo TB-X304L / MSM8917 / arm64).
#
# SAFETY CONTRACT:
# - Never invokes adb, fastboot, wsl, docker, or any flashing/erasing/unlocking/
#   relocking/formatting/raw-block-write utility.
# - Never modifies files on disk or communicates with any device or network.
# - Fails closed (nonzero exit + explicit error code and reason on stderr) on
#   any missing, malformed, duplicate-key, unsafe, stale, or mismatched field.
# - Never emits device serial numbers or sensitive fields in stdout or stderr.
# - PASS means offline manifest checks succeeded; it does NOT perform or
#   authorize any physical device write.

[CmdletBinding()]
param(
    [string]$ManifestPath = '',
    [string]$BundleDir = '',
    [switch]$Json,
    [int]$MaxConsentAgeHours = 24
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# ---- Constants ----
$EXPECTED_SCHEMA_VERSION = [long]1
$EXPECTED_TARGET = 'tablet-tbx304l'
$EXPECTED_ARCH = 'aarch64'
$EXPECTED_DEBIAN_ARCH = 'arm64'
$EXPECTED_DEVICE_MODEL = 'TB-X304L'
$MAX_MANIFEST_BYTES = [long]1048576
$MAX_JSON_DEPTH = 32
$SAFE_PARTITION_PATTERN = '^[a-z0-9][a-z0-9_-]{0,63}$'
$HEX64_LOWER_PATTERN = '^[0-9a-f]{64}$'
$ISO_UTC_PATTERN = '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,7})?(Z|\+00:00)$'

$FORBIDDEN_PARTITIONS = [System.Collections.Generic.HashSet[string]]::new(
    [string[]]@(
        'primary-bootloader',
        'bootloader',
        'aboot',
        'abootbak',
        'sbl1',
        'sbl1bak',
        'rpm',
        'rpmbak',
        'tz',
        'tzbak',
        'trustzone',
        'hyp',
        'hypbak',
        'modem',
        'efs',
        'fsg',
        'fsc',
        'modemst1',
        'modemst2',
        'gpt',
        'pgpt',
        'sgpt',
        'primary-gpt',
        'backup-gpt',
        'persist',
        'key-storage',
        'keymaster',
        'keymasterbak',
        'persistent-calibration',
        'radio',
        'non-hlos',
        'dsp',
        'apdp',
        'msadp',
        'dpo',
        'sec',
        'cmnlib',
        'cmnlib64',
        'config',
        'devinfo'
    ),
    [System.StringComparer]::OrdinalIgnoreCase
)

$FORBIDDEN_PARTITION_PREFIX_PATTERN = '^(primary-bootloader|bootloader|aboot|sbl|rpm|tz|trustzone|hyp|modem|efs|fsg|fsc|pgpt|sgpt|gpt|persist|key-storage|keymaster|persistent-calibration|radio|non-hlos|dsp|cmnlib)'

$SENSITIVE_KEY_PATTERN = '^(device_?serial|serial(_?number)?|adb_?serial|fastboot_?serial|imei|meid|imsi|iccid|eid|bssid|mac(_?address)?|ip_?address|password|passphrase|psk|private_?key|api_?key|access_?token|auth_?token|secret)$'

$ALLOWED_MODES = [System.Collections.Generic.HashSet[string]]::new(
    [string[]]@('fastboot', 'recovery'),
    [System.StringComparer]::Ordinal
)

# ---- Rejection collector ----
$reasons = [System.Collections.ArrayList]::new()

function Add-Rejection {
    param(
        [Parameter(Mandatory = $true)][string]$Code,
        [Parameter(Mandatory = $true)][string]$Message
    )
    $cleanMessage = ($Message -replace '[\x00-\x1F\x7F]', ' ')
    if ($cleanMessage.Length -gt 240) {
        $cleanMessage = $cleanMessage.Substring(0, 240) + '...'
    }
    [void]$reasons.Add([ordered]@{
        code = $Code
        message = $cleanMessage
    })
}

function Format-SafeToken {
    param([object]$Value)
    if ($null -eq $Value) {
        return '<null>'
    }
    $text = [string]$Value
    $text = ($text -replace '[^A-Za-z0-9._:/\-]', '_')
    if ($text.Length -gt 64) {
        $text = $text.Substring(0, 64) + '...'
    }
    return $text
}

function Emit-ResultAndExit {
    param(
        [Parameter(Mandatory = $true)][string]$Verdict,
        [Parameter(Mandatory = $true)][int]$ExitCode,
        [string]$VerificationMode = 'OFFLINE_PREFLIGHT_VERIFICATION_ONLY',
        [bool]$AllowFlashFlagPresent = $false,
        [Nullable[bool]]$AllowFlashValue = $null,
        [bool]$IsSyntheticFixture = $false,
        [string]$CheckedTarget = '',
        [string]$CheckedBuildId = '',
        [int]$VerifiedImageCount = 0
    )

    $reasonList = @()
    foreach ($r in $reasons) {
        $reasonList += [ordered]@{
            code = [string]$r['code']
            message = [string]$r['message']
        }
    }

    if ($Verdict -ne 'PASS') {
        foreach ($r in $reasonList) {
            [Console]::Error.WriteLine("REFUSED [$($r['code'])]: $($r['message'])")
        }
    }

    if ($Json) {
        $payload = [ordered]@{
            schema_version = 1
            verdict = $Verdict
            exit_code = $ExitCode
            verification_mode = $VerificationMode
            read_only = $true
            writes_executed = $false
            flash_authorized = $false
            synthetic_fixture = $IsSyntheticFixture
            target = $(if ([string]::IsNullOrEmpty($CheckedTarget)) { $null } else { $CheckedTarget })
            build_id = $(if ([string]::IsNullOrEmpty($CheckedBuildId)) { $null } else { $CheckedBuildId })
            allow_flash_present = $AllowFlashFlagPresent
            allow_flash = $(if ($null -eq $AllowFlashValue) { $null } else { [bool]$AllowFlashValue })
            verified_image_count = $VerifiedImageCount
            checked_at_utc = [DateTime]::UtcNow.ToString('yyyy-MM-ddTHH:mm:ssZ', [System.Globalization.CultureInfo]::InvariantCulture)
            rejection_count = $reasonList.Count
            reasons = $reasonList
        }
        $jsonText = $payload | ConvertTo-Json -Depth 6
        Write-Output $jsonText
    } else {
        if ($Verdict -eq 'PASS') {
            $modeNote = if ($IsSyntheticFixture) { ' (SYNTHETIC_FIXTURE_NOT_REAL_FIRMWARE)' } else { '' }
            Write-Output "PASS: Offline manifest verification succeeded$modeNote."
            Write-Output "Mode: $VerificationMode; read_only=true; writes_executed=false; flash_authorized=false."
            Write-Output "Verified images: $VerifiedImageCount."
        } else {
            Write-Output "REFUSED: $($reasonList.Count) fail-closed rejection(s). No device operation performed."
        }
    }

    exit $ExitCode
}

# ---- Strict RFC 8259 JSON parser (detects duplicate keys case-insensitively) ----
function ConvertFrom-StrictJson {
    param([Parameter(Mandatory = $true)][string]$Text)

    $state = @{
        s = $Text
        i = 0
        n = $Text.Length
        dups = [System.Collections.ArrayList]::new()
    }

    function Skip-Ws {
        while ($state.i -lt $state.n) {
            $ch = $state.s[$state.i]
            if ($ch -eq ' ' -or $ch -eq "`t" -or $ch -eq "`r" -or $ch -eq "`n") {
                $state.i++
            } else {
                break
            }
        }
    }

    function Read-JsonString {
        if ($state.i -ge $state.n -or $state.s[$state.i] -ne '"') {
            throw 'Expected opening quote for JSON string.'
        }
        $state.i++
        $sb = [System.Text.StringBuilder]::new()
        while ($state.i -lt $state.n) {
            $ch = $state.s[$state.i]
            $code = [int][char]$ch
            if ($ch -eq '"') {
                $state.i++
                return $sb.ToString()
            }
            if ($code -lt 0x20) {
                throw 'Unescaped control character in JSON string.'
            }
            if ($ch -eq '\') {
                $state.i++
                if ($state.i -ge $state.n) {
                    throw 'Unterminated escape sequence in JSON string.'
                }
                $esc = $state.s[$state.i]
                $state.i++
                switch -CaseSensitive ($esc) {
                    '"'  { [void]$sb.Append('"') }
                    '\'  { [void]$sb.Append('\') }
                    '/'  { [void]$sb.Append('/') }
                    'b'  { [void]$sb.Append([char]0x08) }
                    'f'  { [void]$sb.Append([char]0x0C) }
                    'n'  { [void]$sb.Append("`n") }
                    'r'  { [void]$sb.Append("`r") }
                    't'  { [void]$sb.Append("`t") }
                    'u'  {
                        if (($state.i + 4) -gt $state.n) {
                            throw 'Truncated unicode escape in JSON string.'
                        }
                        $hex = $state.s.Substring($state.i, 4)
                        if ($hex -notmatch '^[0-9a-fA-F]{4}$') {
                            throw 'Invalid unicode escape in JSON string.'
                        }
                        $cp = [System.Convert]::ToInt32($hex, 16)
                        $state.i += 4
                        [void]$sb.Append([char]$cp)
                    }
                    default {
                        throw "Invalid escape character in JSON string."
                    }
                }
            } else {
                [void]$sb.Append($ch)
                $state.i++
            }
        }
        throw 'Unterminated JSON string.'
    }

    function Read-JsonNumber {
        $start = $state.i
        $isFloat = $false

        if ($state.i -lt $state.n -and $state.s[$state.i] -eq '-') {
            $state.i++
        }
        if ($state.i -ge $state.n) {
            throw 'Invalid JSON number.'
        }
        if ($state.s[$state.i] -eq '0') {
            $state.i++
            if ($state.i -lt $state.n -and [char]::IsDigit($state.s[$state.i])) {
                throw 'Leading zero not permitted in JSON number.'
            }
        } elseif ($state.s[$state.i] -ge '1' -and $state.s[$state.i] -le '9') {
            while ($state.i -lt $state.n -and [char]::IsDigit($state.s[$state.i])) {
                $state.i++
            }
        } else {
            throw 'Invalid JSON number.'
        }

        if ($state.i -lt $state.n -and $state.s[$state.i] -eq '.') {
            $isFloat = $true
            $state.i++
            if ($state.i -ge $state.n -or -not [char]::IsDigit($state.s[$state.i])) {
                throw 'Invalid fractional part in JSON number.'
            }
            while ($state.i -lt $state.n -and [char]::IsDigit($state.s[$state.i])) {
                $state.i++
            }
        }

        if ($state.i -lt $state.n -and ($state.s[$state.i] -eq 'e' -or $state.s[$state.i] -eq 'E')) {
            $isFloat = $true
            $state.i++
            if ($state.i -lt $state.n -and ($state.s[$state.i] -eq '+' -or $state.s[$state.i] -eq '-')) {
                $state.i++
            }
            if ($state.i -ge $state.n -or -not [char]::IsDigit($state.s[$state.i])) {
                throw 'Invalid exponent in JSON number.'
            }
            while ($state.i -lt $state.n -and [char]::IsDigit($state.s[$state.i])) {
                $state.i++
            }
        }

        $raw = $state.s.Substring($start, $state.i - $start)
        if ($isFloat) {
            $dVal = [double]0
            if (-not [double]::TryParse($raw, [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$dVal)) {
                throw 'JSON floating-point number out of range.'
            }
            return $dVal
        }
        $lVal = [long]0
        if (-not [long]::TryParse($raw, [System.Globalization.NumberStyles]::AllowLeadingSign, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$lVal)) {
            throw 'JSON integer number out of Int64 range.'
        }
        return $lVal
    }

    function Read-JsonValue {
        param(
            [int]$Depth,
            [string]$Path
        )
        if ($Depth -gt $MAX_JSON_DEPTH) {
            throw "JSON nesting exceeds maximum depth of $MAX_JSON_DEPTH."
        }
        Skip-Ws
        if ($state.i -ge $state.n) {
            throw 'Unexpected end of JSON input.'
        }
        $ch = $state.s[$state.i]
        if ($ch -eq '{') {
            $state.i++
            $obj = [ordered]@{}
            $seen = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
            Skip-Ws
            if ($state.i -lt $state.n -and $state.s[$state.i] -eq '}') {
                $state.i++
                return $obj
            }
            while ($true) {
                Skip-Ws
                if ($state.i -ge $state.n -or $state.s[$state.i] -ne '"') {
                    throw 'Expected string key in JSON object.'
                }
                $key = Read-JsonString
                $keyPath = if ([string]::IsNullOrEmpty($Path)) { $key } else { "$Path.$key" }
                if (-not $seen.Add($key)) {
                    [void]$state.dups.Add($keyPath)
                }
                Skip-Ws
                if ($state.i -ge $state.n -or $state.s[$state.i] -ne ':') {
                    throw 'Expected colon after JSON object key.'
                }
                $state.i++
                $val = Read-JsonValue -Depth ($Depth + 1) -Path $keyPath
                $obj[$key] = $val
                Skip-Ws
                if ($state.i -ge $state.n) {
                    throw 'Unterminated JSON object.'
                }
                $sep = $state.s[$state.i]
                if ($sep -eq ',') {
                    $state.i++
                    continue
                }
                if ($sep -eq '}') {
                    $state.i++
                    return $obj
                }
                throw 'Expected comma or closing brace in JSON object.'
            }
        }
        if ($ch -eq '[') {
            $state.i++
            $arr = [System.Collections.ArrayList]::new()
            Skip-Ws
            if ($state.i -lt $state.n -and $state.s[$state.i] -eq ']') {
                $state.i++
                return ,$arr
            }
            $idx = 0
            while ($true) {
                $itemPath = "$Path[$idx]"
                $item = Read-JsonValue -Depth ($Depth + 1) -Path $itemPath
                [void]$arr.Add($item)
                $idx++
                Skip-Ws
                if ($state.i -ge $state.n) {
                    throw 'Unterminated JSON array.'
                }
                $sep = $state.s[$state.i]
                if ($sep -eq ',') {
                    $state.i++
                    continue
                }
                if ($sep -eq ']') {
                    $state.i++
                    return ,$arr
                }
                throw 'Expected comma or closing bracket in JSON array.'
            }
        }
        if ($ch -eq '"') {
            return (Read-JsonString)
        }
        if ($ch -eq 't') {
            if (($state.i + 4) -le $state.n -and $state.s.Substring($state.i, 4) -eq 'true') {
                $state.i += 4
                return $true
            }
            throw 'Invalid JSON literal.'
        }
        if ($ch -eq 'f') {
            if (($state.i + 5) -le $state.n -and $state.s.Substring($state.i, 5) -eq 'false') {
                $state.i += 5
                return $false
            }
            throw 'Invalid JSON literal.'
        }
        if ($ch -eq 'n') {
            if (($state.i + 4) -le $state.n -and $state.s.Substring($state.i, 4) -eq 'null') {
                $state.i += 4
                return $null
            }
            throw 'Invalid JSON literal.'
        }
        if ($ch -eq '-' -or [char]::IsDigit($ch)) {
            return (Read-JsonNumber)
        }
        throw 'Unexpected token in JSON input.'
    }

    $root = Read-JsonValue -Depth 0 -Path ''
    Skip-Ws
    if ($state.i -ne $state.n) {
        throw 'Unexpected trailing content after JSON root value.'
    }
    return [ordered]@{
        value = $root
        duplicates = $state.dups
    }
}

# ---- Helper functions ----
function Test-IsJsonObject {
    param([object]$Obj)
    return ($null -ne $Obj -and $Obj -is [System.Collections.IDictionary])
}

function Test-HasKey {
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Dict,
        [Parameter(Mandatory = $true)][string]$Key
    )
    foreach ($k in $Dict.Keys) {
        if ([string]::Equals([string]$k, $Key, [System.StringComparison]::Ordinal)) {
            return $true
        }
    }
    return $false
}

function Get-ExactValue {
    param(
        [Parameter(Mandatory = $true)][System.Collections.IDictionary]$Dict,
        [Parameter(Mandatory = $true)][string]$Key
    )
    foreach ($k in $Dict.Keys) {
        if ([string]::Equals([string]$k, $Key, [System.StringComparison]::Ordinal)) {
            return $Dict[$k]
        }
    }
    return $null
}

function Test-IsExactInt64 {
    param([object]$Val)
    return ($null -ne $Val -and ($Val -is [long] -or $Val -is [int]))
}

function Test-IsExactBool {
    param([object]$Val)
    return ($null -ne $Val -and $Val -is [bool])
}

function Test-IsNonEmptyString {
    param([object]$Val)
    return ($null -ne $Val -and $Val -is [string] -and -not [string]::IsNullOrWhiteSpace($Val))
}

function Find-SensitiveKeys {
    param(
        [object]$Node,
        [string]$Path
    )
    if ($null -eq $Node) {
        return
    }
    if ($Node -is [System.Collections.IDictionary]) {
        foreach ($k in $Node.Keys) {
            $ks = [string]$k
            $kp = if ([string]::IsNullOrEmpty($Path)) { $ks } else { "$Path.$ks" }
            if ($ks -match $SENSITIVE_KEY_PATTERN) {
                Add-Rejection -Code 'SENSITIVE_FIELD_FORBIDDEN' -Message "Manifest contains forbidden sensitive key at '$kp' (value withheld)."
            }
            Find-SensitiveKeys -Node $Node[$k] -Path $kp
        }
    } elseif ($Node -is [System.Collections.IList] -and -not ($Node -is [string])) {
        $idx = 0
        foreach ($item in $Node) {
            Find-SensitiveKeys -Node $item -Path "$Path[$idx]"
            $idx++
        }
    }
}

function Test-ReparsePointInPath {
    param(
        [Parameter(Mandatory = $true)][string]$RootDir,
        [Parameter(Mandatory = $true)][string]$TargetPath
    )
    $fullRoot = [System.IO.Path]::GetFullPath($RootDir).TrimEnd('\', '/')
    $fullTarget = [System.IO.Path]::GetFullPath($TargetPath)

    if (-not $fullTarget.StartsWith($fullRoot + [System.IO.Path]::DirectorySeparatorChar, [System.StringComparison]::OrdinalIgnoreCase)) {
        return $true
    }

    $current = $fullRoot
    $rootItem = [System.IO.File]::GetAttributes($current)
    if (($rootItem -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
        return $true
    }

    $relative = $fullTarget.Substring($fullRoot.Length + 1)
    $parts = $relative.Split([char[]]@('\', '/'), [System.StringSplitOptions]::RemoveEmptyEntries)
    foreach ($part in $parts) {
        $current = [System.IO.Path]::Combine($current, $part)
        if (-not ([System.IO.File]::Exists($current) -or [System.IO.Directory]::Exists($current))) {
            return $false
        }
        $attrs = [System.IO.File]::GetAttributes($current)
        if (($attrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
            return $true
        }
    }
    return $false
}

function Get-FileSha256Lower {
    param([Parameter(Mandatory = $true)][string]$FilePath)
    $sha = [System.Security.Cryptography.SHA256]::Create()
    $stream = $null
    try {
        $stream = [System.IO.File]::Open($FilePath, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        $hashBytes = $sha.ComputeHash($stream)
        return ([System.BitConverter]::ToString($hashBytes).Replace('-', '').ToLowerInvariant())
    } finally {
        if ($null -ne $stream) {
            $stream.Dispose()
        }
        $sha.Dispose()
    }
}

function Test-SafeRelativeImageName {
    param([Parameter(Mandatory = $true)][string]$Name)
    if ([string]::IsNullOrWhiteSpace($Name)) {
        return 'Image name is empty.'
    }
    if ($Name -match '[\x00-\x1F\x7F]') {
        return 'Image name contains control characters.'
    }
    if ($Name.StartsWith('/') -or $Name.StartsWith('\')) {
        return 'Image name must not be an absolute or rooted path.'
    }
    if ($Name -match '^[A-Za-z]:' -or $Name.Contains(':')) {
        return 'Image name must not contain drive letters or colons.'
    }
    if ($Name.StartsWith('\\')) {
        return 'Image name must not be a UNC path.'
    }
    if ($Name.EndsWith('/') -or $Name.EndsWith('\')) {
        return 'Image name must not end with a directory separator.'
    }
    if ($Name -match '[*?<>|"]') {
        return 'Image name contains invalid wildcard or reserved characters.'
    }
    $segments = $Name.Split([char[]]@('/', '\'))
    foreach ($seg in $segments) {
        if ([string]::IsNullOrEmpty($seg)) {
            return 'Image name contains an empty path segment.'
        }
        if ($seg -eq '.' -or $seg -eq '..') {
            return 'Image name contains path traversal segment.'
        }
        if ($seg.EndsWith(' ') -or $seg.EndsWith('.')) {
            return 'Image name segment ends with trailing space or dot.'
        }
    }
    return $null
}

# ---- Step 1: Parameter and file existence validation ----
if ($MaxConsentAgeHours -lt 1 -or $MaxConsentAgeHours -gt 24) {
    Add-Rejection -Code 'INVALID_PARAMETER' -Message "MaxConsentAgeHours must be between 1 and 24."
    Emit-ResultAndExit -Verdict 'REFUSED' -ExitCode 2
}

if ([string]::IsNullOrWhiteSpace($ManifestPath)) {
    Add-Rejection -Code 'MANIFEST_PATH_MISSING' -Message 'ManifestPath parameter is required.'
    Emit-ResultAndExit -Verdict 'REFUSED' -ExitCode 2
}

$resolvedManifestPath = ''
try {
    $resolvedManifestPath = [System.IO.Path]::GetFullPath($ManifestPath)
} catch {
    Add-Rejection -Code 'MANIFEST_PATH_INVALID' -Message 'ManifestPath could not be resolved.'
    Emit-ResultAndExit -Verdict 'REFUSED' -ExitCode 2
}

if (-not (Test-Path -LiteralPath $resolvedManifestPath -PathType Leaf)) {
    Add-Rejection -Code 'MANIFEST_MISSING' -Message 'Manifest file does not exist or is not a regular file.'
    Emit-ResultAndExit -Verdict 'REFUSED' -ExitCode 2
}

$manifestAttrs = [System.IO.File]::GetAttributes($resolvedManifestPath)
if (($manifestAttrs -band [System.IO.FileAttributes]::ReparsePoint) -ne 0) {
    Add-Rejection -Code 'MANIFEST_SYMLINK_FORBIDDEN' -Message 'Manifest file must not be a symlink or reparse point.'
    Emit-ResultAndExit -Verdict 'REFUSED' -ExitCode 2
}

$manifestInfo = [System.IO.FileInfo]::new($resolvedManifestPath)
if ($manifestInfo.Length -le 0) {
    Add-Rejection -Code 'MANIFEST_EMPTY' -Message 'Manifest file is empty.'
    Emit-ResultAndExit -Verdict 'REFUSED' -ExitCode 2
}
if ($manifestInfo.Length -gt $MAX_MANIFEST_BYTES) {
    Add-Rejection -Code 'MANIFEST_TOO_LARGE' -Message "Manifest file exceeds maximum allowed size ($MAX_MANIFEST_BYTES bytes)."
    Emit-ResultAndExit -Verdict 'REFUSED' -ExitCode 2
}

$resolvedBundleDir = ''
if ([string]::IsNullOrWhiteSpace($BundleDir)) {
    $resolvedBundleDir = [System.IO.Path]::GetDirectoryName($resolvedManifestPath)
} else {
    try {
        $resolvedBundleDir = [System.IO.Path]::GetFullPath($BundleDir)
    } catch {
        Add-Rejection -Code 'BUNDLE_DIR_INVALID' -Message 'BundleDir could not be resolved.'
        Emit-ResultAndExit -Verdict 'REFUSED' -ExitCode 2
    }
}

if ([string]::IsNullOrWhiteSpace($resolvedBundleDir) -or -not (Test-Path -LiteralPath $resolvedBundleDir -PathType Container)) {
    Add-Rejection -Code 'BUNDLE_DIR_MISSING' -Message 'Bundle directory does not exist.'
    Emit-ResultAndExit -Verdict 'REFUSED' -ExitCode 2
}

# ---- Step 2: Strict UTF-8 read and RFC 8259 JSON parse ----
$rawBytes = [System.IO.File]::ReadAllBytes($resolvedManifestPath)
$utf8Strict = [System.Text.UTF8Encoding]::new($false, $true)
$rawText = ''
try {
    $offset = 0
    $count = $rawBytes.Length
    if ($count -ge 3 -and $rawBytes[0] -eq 0xEF -and $rawBytes[1] -eq 0xBB -and $rawBytes[2] -eq 0xBF) {
        $offset = 3
        $count = $count - 3
    }
    $rawText = $utf8Strict.GetString($rawBytes, $offset, $count)
} catch {
    Add-Rejection -Code 'MANIFEST_INVALID_UTF8' -Message 'Manifest file is not valid UTF-8.'
    Emit-ResultAndExit -Verdict 'REFUSED' -ExitCode 2
}

$parsedResult = $null
try {
    $parsedResult = ConvertFrom-StrictJson -Text $rawText
} catch {
    Add-Rejection -Code 'MANIFEST_INVALID_JSON' -Message "Manifest JSON parse error: $($_.Exception.Message)"
    Emit-ResultAndExit -Verdict 'REFUSED' -ExitCode 2
}

$dupKeys = $parsedResult['duplicates']
if ($dupKeys.Count -gt 0) {
    foreach ($dk in $dupKeys) {
        Add-Rejection -Code 'MANIFEST_DUPLICATE_KEY' -Message "Duplicate JSON key detected (case-insensitive): $(Format-SafeToken $dk)."
    }
}

$manifest = $parsedResult['value']
if (-not (Test-IsJsonObject $manifest)) {
    Add-Rejection -Code 'MANIFEST_ROOT_NOT_OBJECT' -Message 'Manifest JSON root must be an object.'
    Emit-ResultAndExit -Verdict 'REFUSED' -ExitCode 2
}

# ---- Step 3: Sensitive key check ----
Find-SensitiveKeys -Node $manifest -Path ''

# ---- Step 4: Metadata, target, architecture, and boot-method checks ----
$checkedTarget = ''
$checkedBuildId = ''
$isSyntheticFixture = $false
$allowFlashPresent = $false
$allowFlashValue = $null
$verificationMode = 'OFFLINE_PREFLIGHT_VERIFICATION_ONLY'

if ((Test-HasKey -Dict $manifest -Key 'fixture_marker')) {
    $fm = Get-ExactValue -Dict $manifest -Key 'fixture_marker'
    if ($fm -is [string] -and [string]::Equals($fm, 'SYNTHETIC_FIXTURE_NOT_REAL_FIRMWARE', [System.StringComparison]::Ordinal)) {
        $isSyntheticFixture = $true
    }
}

if (-not (Test-HasKey -Dict $manifest -Key 'schema_version')) {
    Add-Rejection -Code 'SCHEMA_VERSION_MISSING' -Message 'Missing required field schema_version.'
} else {
    $sv = Get-ExactValue -Dict $manifest -Key 'schema_version'
    if (-not (Test-IsExactInt64 $sv) -or [long]$sv -ne $EXPECTED_SCHEMA_VERSION) {
        Add-Rejection -Code 'SCHEMA_VERSION_INVALID' -Message "schema_version must be integer $EXPECTED_SCHEMA_VERSION."
    }
}

if (-not (Test-HasKey -Dict $manifest -Key 'build_id')) {
    Add-Rejection -Code 'BUILD_ID_MISSING' -Message 'Missing required field build_id.'
} else {
    $bid = Get-ExactValue -Dict $manifest -Key 'build_id'
    if (-not (Test-IsNonEmptyString $bid) -or ($bid -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$')) {
        Add-Rejection -Code 'BUILD_ID_INVALID' -Message 'build_id must be a safe non-empty identifier (1-64 chars, [A-Za-z0-9._-]).'
    } else {
        $checkedBuildId = [string]$bid
    }
}

if (-not (Test-HasKey -Dict $manifest -Key 'target')) {
    Add-Rejection -Code 'TARGET_MISSING' -Message 'Missing required field target.'
} else {
    $tgt = Get-ExactValue -Dict $manifest -Key 'target'
    if (-not ($tgt -is [string]) -or -not [string]::Equals($tgt, $EXPECTED_TARGET, [System.StringComparison]::Ordinal)) {
        Add-Rejection -Code 'TARGET_MISMATCH' -Message "target must be exactly '$EXPECTED_TARGET'; got '$(Format-SafeToken $tgt)'."
    } else {
        $checkedTarget = [string]$tgt
    }
}

if (-not (Test-HasKey -Dict $manifest -Key 'architecture')) {
    Add-Rejection -Code 'ARCH_MISSING' -Message 'Missing required field architecture.'
} else {
    $arch = Get-ExactValue -Dict $manifest -Key 'architecture'
    if (-not ($arch -is [string]) -or -not [string]::Equals($arch, $EXPECTED_ARCH, [System.StringComparison]::Ordinal)) {
        Add-Rejection -Code 'ARCH_MISMATCH' -Message "architecture must be exactly '$EXPECTED_ARCH'; got '$(Format-SafeToken $arch)'."
    }
}

if (-not (Test-HasKey -Dict $manifest -Key 'debian_arch')) {
    Add-Rejection -Code 'DEBIAN_ARCH_MISSING' -Message 'Missing required field debian_arch.'
} else {
    $darch = Get-ExactValue -Dict $manifest -Key 'debian_arch'
    if (-not ($darch -is [string]) -or -not [string]::Equals($darch, $EXPECTED_DEBIAN_ARCH, [System.StringComparison]::Ordinal)) {
        Add-Rejection -Code 'DEBIAN_ARCH_MISMATCH' -Message "debian_arch must be exactly '$EXPECTED_DEBIAN_ARCH'; got '$(Format-SafeToken $darch)'."
    }
}

if (-not (Test-HasKey -Dict $manifest -Key 'boot_method')) {
    Add-Rejection -Code 'BOOT_METHOD_MISSING' -Message 'Missing required field boot_method.'
} else {
    $bm = Get-ExactValue -Dict $manifest -Key 'boot_method'
    if (-not (Test-IsNonEmptyString $bm)) {
        Add-Rejection -Code 'BOOT_METHOD_INVALID' -Message 'boot_method must be a non-empty string.'
    } else {
        $bmLower = ([string]$bm).ToLowerInvariant()
        if ($bmLower -eq 'qemu-direct-linux' -or $bmLower.Contains('qemu') -or $bmLower.Contains('virtual') -or $bmLower -eq 'iso' -or $bmLower.Contains('generic-efi')) {
            Add-Rejection -Code 'BOOT_METHOD_INVALID' -Message "boot_method '$(Format-SafeToken $bm)' is not valid for target '$EXPECTED_TARGET'."
        }
    }
}

# ---- Step 5: allow_flash and preflight_verified checks ----
$preflightVerified = $false
if (-not (Test-HasKey -Dict $manifest -Key 'preflight_verified')) {
    Add-Rejection -Code 'PREFLIGHT_NOT_VERIFIED' -Message 'Missing required boolean field preflight_verified.'
} else {
    $pv = Get-ExactValue -Dict $manifest -Key 'preflight_verified'
    if (-not (Test-IsExactBool $pv) -or -not [bool]$pv) {
        Add-Rejection -Code 'PREFLIGHT_NOT_VERIFIED' -Message 'preflight_verified must be boolean true.'
    } else {
        $preflightVerified = $true
    }
}

if (-not (Test-HasKey -Dict $manifest -Key 'allow_flash')) {
    Add-Rejection -Code 'ALLOW_FLASH_MISSING' -Message 'Missing required boolean field allow_flash.'
} else {
    $af = Get-ExactValue -Dict $manifest -Key 'allow_flash'
    if (-not (Test-IsExactBool $af)) {
        Add-Rejection -Code 'ALLOW_FLASH_INVALID' -Message 'allow_flash must be a JSON boolean (true or false).'
    } else {
        $allowFlashPresent = $true
        $allowFlashValue = [bool]$af
        if ($allowFlashValue -and -not $preflightVerified) {
            Add-Rejection -Code 'ALLOW_FLASH_UNVERIFIED' -Message 'allow_flash is true without preflight_verified=true.'
        }
        if (-not $allowFlashValue) {
            $verificationMode = 'OFFLINE_DRY_RUN_FLASH_DISABLED'
        }
    }
}

# ---- Step 6: Device state checks (never emit any serial) ----
if (-not (Test-HasKey -Dict $manifest -Key 'device') -or -not (Test-IsJsonObject (Get-ExactValue -Dict $manifest -Key 'device'))) {
    Add-Rejection -Code 'DEVICE_SECTION_MISSING' -Message 'Missing required object section: device.'
} else {
    $dev = Get-ExactValue -Dict $manifest -Key 'device'

    if (-not (Test-HasKey -Dict $dev -Key 'bootloader_unlocked')) {
        Add-Rejection -Code 'BOOTLOADER_STATUS_MISSING' -Message 'device.bootloader_unlocked is required.'
    } else {
        $unlocked = Get-ExactValue -Dict $dev -Key 'bootloader_unlocked'
        if (-not (Test-IsExactBool $unlocked) -or -not [bool]$unlocked) {
            Add-Rejection -Code 'BOOTLOADER_LOCKED' -Message 'device.bootloader_unlocked must be boolean true.'
        }
    }

    if (-not (Test-HasKey -Dict $dev -Key 'device_count')) {
        Add-Rejection -Code 'DEVICE_COUNT_MISSING' -Message 'device.device_count is required.'
    } else {
        $dc = Get-ExactValue -Dict $dev -Key 'device_count'
        if (-not (Test-IsExactInt64 $dc) -or [long]$dc -ne 1) {
            Add-Rejection -Code 'DEVICE_COUNT_INVALID' -Message "device.device_count must be integer 1; got '$(Format-SafeToken $dc)'."
        }
    }

    if (-not (Test-HasKey -Dict $dev -Key 'device_model_verified')) {
        Add-Rejection -Code 'DEVICE_MODEL_MISSING' -Message 'device.device_model_verified is required.'
    } else {
        $dm = Get-ExactValue -Dict $dev -Key 'device_model_verified'
        if (-not ($dm -is [string]) -or -not [string]::Equals($dm, $EXPECTED_DEVICE_MODEL, [System.StringComparison]::Ordinal)) {
            Add-Rejection -Code 'DEVICE_MODEL_MISMATCH' -Message "device.device_model_verified must be exactly '$EXPECTED_DEVICE_MODEL'; got '$(Format-SafeToken $dm)'."
        }
    }

    if (-not (Test-HasKey -Dict $dev -Key 'current_mode')) {
        Add-Rejection -Code 'DEVICE_MODE_MISSING' -Message 'device.current_mode is required.'
    } else {
        $mode = Get-ExactValue -Dict $dev -Key 'current_mode'
        if (-not ($mode -is [string]) -or -not $ALLOWED_MODES.Contains($mode)) {
            Add-Rejection -Code 'DEVICE_MODE_INVALID' -Message "device.current_mode must be 'fastboot' or 'recovery'; got '$(Format-SafeToken $mode)'."
        }
    }
}

# ---- Step 7: Recovery plan checks ----
if (-not (Test-HasKey -Dict $manifest -Key 'recovery') -or -not (Test-IsJsonObject (Get-ExactValue -Dict $manifest -Key 'recovery'))) {
    Add-Rejection -Code 'RECOVERY_SECTION_MISSING' -Message 'Missing required object section: recovery.'
} else {
    $rec = Get-ExactValue -Dict $manifest -Key 'recovery'

    if (-not (Test-HasKey -Dict $rec -Key 'recovery_plan_verified')) {
        Add-Rejection -Code 'RECOVERY_PLAN_UNVERIFIED' -Message 'recovery.recovery_plan_verified is required.'
    } else {
        $rpv = Get-ExactValue -Dict $rec -Key 'recovery_plan_verified'
        if (-not (Test-IsExactBool $rpv) -or -not [bool]$rpv) {
            Add-Rejection -Code 'RECOVERY_PLAN_UNVERIFIED' -Message 'recovery.recovery_plan_verified must be boolean true.'
        }
    }

    if (-not (Test-HasKey -Dict $rec -Key 'recovery_reference') -or -not (Test-IsNonEmptyString (Get-ExactValue -Dict $rec -Key 'recovery_reference'))) {
        Add-Rejection -Code 'RECOVERY_REFERENCE_MISSING' -Message 'recovery.recovery_reference must be a non-empty string.'
    }
}

# ---- Step 8: Consent freshness and approval checks ----
$nowUtc = [DateTimeOffset]::UtcNow
if (-not (Test-HasKey -Dict $manifest -Key 'consent') -or -not (Test-IsJsonObject (Get-ExactValue -Dict $manifest -Key 'consent'))) {
    Add-Rejection -Code 'CONSENT_SECTION_MISSING' -Message 'Missing required object section: consent.'
} else {
    $con = Get-ExactValue -Dict $manifest -Key 'consent'

    if (-not (Test-HasKey -Dict $con -Key 'explicit_write_approved')) {
        Add-Rejection -Code 'CONSENT_APPROVAL_MISSING' -Message 'consent.explicit_write_approved is required.'
    } else {
        $ewa = Get-ExactValue -Dict $con -Key 'explicit_write_approved'
        if (-not (Test-IsExactBool $ewa) -or -not [bool]$ewa) {
            Add-Rejection -Code 'CONSENT_APPROVAL_MISSING' -Message 'consent.explicit_write_approved must be boolean true.'
        }
    }

    if (-not (Test-HasKey -Dict $con -Key 'consent_timestamp_utc')) {
        Add-Rejection -Code 'CONSENT_TIMESTAMP_MISSING' -Message 'consent.consent_timestamp_utc is required.'
    } else {
        $tsRaw = Get-ExactValue -Dict $con -Key 'consent_timestamp_utc'
        if (-not ($tsRaw -is [string]) -or ($tsRaw -notmatch $ISO_UTC_PATTERN)) {
            Add-Rejection -Code 'CONSENT_TIMESTAMP_INVALID' -Message 'consent.consent_timestamp_utc must be an ISO-8601 UTC timestamp ending in Z or +00:00.'
        } else {
            $parsedTs = [DateTimeOffset]::MinValue
            $okTs = [DateTimeOffset]::TryParse(
                [string]$tsRaw,
                [System.Globalization.CultureInfo]::InvariantCulture,
                [System.Globalization.DateTimeStyles]::AssumeUniversal -bor [System.Globalization.DateTimeStyles]::AdjustToUniversal,
                [ref]$parsedTs
            )
            if (-not $okTs) {
                Add-Rejection -Code 'CONSENT_TIMESTAMP_INVALID' -Message 'consent.consent_timestamp_utc could not be parsed as a valid UTC date/time.'
            } elseif ($parsedTs -gt $nowUtc) {
                Add-Rejection -Code 'CONSENT_TIMESTAMP_FUTURE' -Message 'consent.consent_timestamp_utc is in the future.'
            } else {
                $ageHours = ($nowUtc - $parsedTs).TotalHours
                if ($ageHours -gt [double]$MaxConsentAgeHours) {
                    Add-Rejection -Code 'CONSENT_TIMESTAMP_STALE' -Message "consent.consent_timestamp_utc is older than $MaxConsentAgeHours hours."
                }
            }
        }
    }
}

# ---- Step 9: Image entries, partition safety, path traversal, capacity, size, and SHA-256 ----
$verifiedImageCount = 0
if (-not (Test-HasKey -Dict $manifest -Key 'images')) {
    Add-Rejection -Code 'IMAGES_MISSING' -Message 'Missing required array field: images.'
} else {
    $images = Get-ExactValue -Dict $manifest -Key 'images'
    if (-not ($images -is [System.Collections.IList]) -or ($images -is [string]) -or $images.Count -eq 0) {
        Add-Rejection -Code 'IMAGES_EMPTY' -Message 'images must be a non-empty JSON array.'
    } else {
        $seenNames = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $seenPartitions = [System.Collections.Generic.HashSet[string]]::new([System.StringComparer]::OrdinalIgnoreCase)
        $bundleRootWithSep = $resolvedBundleDir.TrimEnd('\', '/') + [System.IO.Path]::DirectorySeparatorChar
        $idx = 0

        foreach ($entry in $images) {
            $prefix = "images[$idx]"
            $idx++

            if (-not (Test-IsJsonObject $entry)) {
                Add-Rejection -Code 'IMAGE_ENTRY_INVALID' -Message "$prefix must be a JSON object."
                continue
            }

            $entryOk = $true

            # Image name & path safety
            $resolvedImgPath = $null
            if (-not (Test-HasKey -Dict $entry -Key 'name') -or -not ($entry['name'] -is [string])) {
                Add-Rejection -Code 'IMAGE_NAME_INVALID' -Message "$prefix.name must be a non-empty string."
                $entryOk = $false
            } else {
                $imgName = [string](Get-ExactValue -Dict $entry -Key 'name')
                $nameErr = Test-SafeRelativeImageName -Name $imgName
                if ($null -ne $nameErr) {
                    Add-Rejection -Code 'IMAGE_PATH_TRAVERSAL' -Message "$prefix.name rejected: $nameErr"
                    $entryOk = $false
                } else {
                    $normalizedKey = $imgName.Replace('\', '/')
                    if (-not $seenNames.Add($normalizedKey)) {
                        Add-Rejection -Code 'IMAGE_DUPLICATE_NAME' -Message "$prefix.name duplicates an earlier image entry."
                        $entryOk = $false
                    }
                    try {
                        $candidate = [System.IO.Path]::GetFullPath([System.IO.Path]::Combine($resolvedBundleDir, $imgName.Replace('/', [string][System.IO.Path]::DirectorySeparatorChar)))
                        if (-not $candidate.StartsWith($bundleRootWithSep, [System.StringComparison]::OrdinalIgnoreCase)) {
                            Add-Rejection -Code 'IMAGE_PATH_TRAVERSAL' -Message "$prefix.name escapes BundleDir."
                            $entryOk = $false
                        } else {
                            $resolvedImgPath = $candidate
                        }
                    } catch {
                        Add-Rejection -Code 'IMAGE_PATH_INVALID' -Message "$prefix.name could not be resolved safely."
                        $entryOk = $false
                    }
                }
            }

            # Destination partition safety
            if (-not (Test-HasKey -Dict $entry -Key 'destination_partition') -or -not (Test-IsNonEmptyString (Get-ExactValue -Dict $entry -Key 'destination_partition'))) {
                Add-Rejection -Code 'PARTITION_MISSING' -Message "$prefix.destination_partition is required."
                $entryOk = $false
            } else {
                $partRaw = ([string](Get-ExactValue -Dict $entry -Key 'destination_partition')).Trim()
                $partLower = $partRaw.ToLowerInvariant()
                if ($partLower -notmatch $SAFE_PARTITION_PATTERN) {
                    Add-Rejection -Code 'PARTITION_INVALID' -Message "$prefix.destination_partition '$(Format-SafeToken $partRaw)' contains invalid characters."
                    $entryOk = $false
                } elseif ($FORBIDDEN_PARTITIONS.Contains($partLower) -or ($partLower -match $FORBIDDEN_PARTITION_PREFIX_PATTERN)) {
                    Add-Rejection -Code 'PARTITION_FORBIDDEN' -Message "$prefix.destination_partition '$(Format-SafeToken $partRaw)' is a forbidden protected partition."
                    $entryOk = $false
                } elseif (-not $seenPartitions.Add($partLower)) {
                    Add-Rejection -Code 'PARTITION_DUPLICATE' -Message "$prefix.destination_partition '$(Format-SafeToken $partRaw)' is targeted more than once."
                    $entryOk = $false
                }
            }

            # Partition capacity check (must be verified positive Int64, never null)
            $capacityBytes = [long]0
            $capacityValid = $false
            if (-not (Test-HasKey -Dict $entry -Key 'partition_capacity_bytes')) {
                Add-Rejection -Code 'PARTITION_CAPACITY_UNVERIFIED' -Message "$prefix.partition_capacity_bytes is required."
                $entryOk = $false
            } else {
                $capRaw = Get-ExactValue -Dict $entry -Key 'partition_capacity_bytes'
                if (-not (Test-IsExactInt64 $capRaw) -or [long]$capRaw -le 0) {
                    Add-Rejection -Code 'PARTITION_CAPACITY_UNVERIFIED' -Message "$prefix.partition_capacity_bytes must be a positive integer (null/unverified rejected)."
                    $entryOk = $false
                } else {
                    $capacityBytes = [long]$capRaw
                    $capacityValid = $true
                }
            }

            # Declared image size check
            $declaredSize = [long]0
            $declaredSizeValid = $false
            if (-not (Test-HasKey -Dict $entry -Key 'size_bytes')) {
                Add-Rejection -Code 'IMAGE_SIZE_INVALID' -Message "$prefix.size_bytes is required."
                $entryOk = $false
            } else {
                $szRaw = Get-ExactValue -Dict $entry -Key 'size_bytes'
                if (-not (Test-IsExactInt64 $szRaw) -or [long]$szRaw -le 0) {
                    Add-Rejection -Code 'IMAGE_SIZE_INVALID' -Message "$prefix.size_bytes must be a positive integer."
                    $entryOk = $false
                } else {
                    $declaredSize = [long]$szRaw
                    $declaredSizeValid = $true
                    if ($capacityValid -and $declaredSize -gt $capacityBytes) {
                        Add-Rejection -Code 'IMAGE_EXCEEDS_CAPACITY' -Message "$prefix declared size_bytes ($declaredSize) exceeds partition_capacity_bytes ($capacityBytes)."
                        $entryOk = $false
                    }
                }
            }

            # Declared SHA-256 format check
            $declaredSha = ''
            $declaredShaValid = $false
            if (-not (Test-HasKey -Dict $entry -Key 'sha256')) {
                Add-Rejection -Code 'IMAGE_SHA256_INVALID' -Message "$prefix.sha256 is required."
                $entryOk = $false
            } else {
                $shaRaw = Get-ExactValue -Dict $entry -Key 'sha256'
                if (-not ($shaRaw -is [string]) -or ($shaRaw -notmatch $HEX64_LOWER_PATTERN)) {
                    Add-Rejection -Code 'IMAGE_SHA256_INVALID' -Message "$prefix.sha256 must be 64 lowercase hexadecimal characters."
                    $entryOk = $false
                } else {
                    $declaredSha = [string]$shaRaw
                    $declaredShaValid = $true
                }
            }

            # On-disk existence, reparse-point, size, capacity, and SHA-256 checks
            if ($null -ne $resolvedImgPath) {
                if (Test-ReparsePointInPath -RootDir $resolvedBundleDir -TargetPath $resolvedImgPath) {
                    Add-Rejection -Code 'IMAGE_SYMLINK_FORBIDDEN' -Message "$prefix resolves through a symlink or reparse point."
                    $entryOk = $false
                } elseif (-not (Test-Path -LiteralPath $resolvedImgPath -PathType Leaf)) {
                    Add-Rejection -Code 'IMAGE_FILE_MISSING' -Message "$prefix file is missing or not a regular file."
                    $entryOk = $false
                } else {
                    $actualInfo = [System.IO.FileInfo]::new($resolvedImgPath)
                    $actualSize = [long]$actualInfo.Length
                    if ($declaredSizeValid -and $actualSize -ne $declaredSize) {
                        Add-Rejection -Code 'IMAGE_SIZE_MISMATCH' -Message "$prefix actual size ($actualSize) does not match declared size_bytes ($declaredSize)."
                        $entryOk = $false
                    }
                    if ($capacityValid -and $actualSize -gt $capacityBytes) {
                        Add-Rejection -Code 'IMAGE_EXCEEDS_CAPACITY' -Message "$prefix actual file size ($actualSize) exceeds partition_capacity_bytes ($capacityBytes)."
                        $entryOk = $false
                    }
                    if ($declaredShaValid) {
                        try {
                            $actualSha = Get-FileSha256Lower -FilePath $resolvedImgPath
                            if (-not [string]::Equals($actualSha, $declaredSha, [System.StringComparison]::Ordinal)) {
                                Add-Rejection -Code 'IMAGE_SHA256_MISMATCH' -Message "$prefix SHA-256 digest mismatch."
                                $entryOk = $false
                            }
                        } catch {
                            Add-Rejection -Code 'IMAGE_READ_ERROR' -Message "$prefix could not be read to compute SHA-256."
                            $entryOk = $false
                        }
                    }
                }
            }

            if ($entryOk) {
                $verifiedImageCount++
            }
        }
    }
}

# ---- Step 10: Final fail-closed verdict ----
if ($reasons.Count -gt 0) {
    Emit-ResultAndExit `
        -Verdict 'REFUSED' `
        -ExitCode 1 `
        -VerificationMode $verificationMode `
        -AllowFlashFlagPresent $allowFlashPresent `
        -AllowFlashValue $allowFlashValue `
        -IsSyntheticFixture $isSyntheticFixture `
        -CheckedTarget $checkedTarget `
        -CheckedBuildId $checkedBuildId `
        -VerifiedImageCount $verifiedImageCount
}

Emit-ResultAndExit `
    -Verdict 'PASS' `
    -ExitCode 0 `
    -VerificationMode $verificationMode `
    -AllowFlashFlagPresent $allowFlashPresent `
    -AllowFlashValue $allowFlashValue `
    -IsSyntheticFixture $isSyntheticFixture `
    -CheckedTarget $checkedTarget `
    -CheckedBuildId $checkedBuildId `
    -VerifiedImageCount $verifiedImageCount
