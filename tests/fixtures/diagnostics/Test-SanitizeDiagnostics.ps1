<#
.SYNOPSIS
    Offline verification harness for Phase 10 sanitizer and read-only collector scripts.
.DESCRIPTION
    Checks PowerShell AST syntax for both Phase 10 scripts, validates Sanitize-Diagnostics.ps1
    against synthetic FAKE TEST DATA (verifying zero leaks, raw immutability, UTF-8 without BOM,
    and preservation of benign fields), and tests Collect-DeviceDiagnostics.ps1 -DryRun without
    ever invoking adb.exe or fastboot.exe.
#>
[CmdletBinding()]
param()

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..\..'))
$sanitizer = Join-Path $repoRoot 'scripts\windows\Sanitize-Diagnostics.ps1'
$collector = Join-Path $repoRoot 'scripts\windows\Collect-DeviceDiagnostics.ps1'
$fixture = Join-Path $PSScriptRoot 'synthetic-raw.txt'

$tempDir = Join-Path ([System.IO.Path]::GetTempPath()) ('cyberdeck-phase10-test-' + [Guid]::NewGuid().ToString('N'))
[void](New-Item -ItemType Directory -Path $tempDir -Force)

$failures = New-Object System.Collections.Generic.List[string]

function Assert-True {
    param([bool]$Condition, [string]$Message)
    if (-not $Condition) {
        $failures.Add($Message)
        Write-Output ('[FAIL] ' + $Message)
    } else {
        Write-Output ('[PASS] ' + $Message)
    }
}

try {
    # 1. PowerShell AST syntax checks on both Phase 10 scripts + this test script.
    foreach ($psFile in @($sanitizer, $collector, $MyInvocation.MyCommand.Path)) {
        $tokens = $null
        $parseErrors = $null
        [void][System.Management.Automation.Language.Parser]::ParseFile($psFile, [ref]$tokens, [ref]$parseErrors)
        $errCount = if ($null -eq $parseErrors) { 0 } else { $parseErrors.Count }
        Assert-True ($errCount -eq 0) ('AST syntax check: ' + [System.IO.Path]::GetFileName($psFile) + " (errors=$errCount)")
    }

    # 2. Record raw fixture SHA-256 before sanitization to prove immutability.
    $rawHashBefore = (Get-FileHash -LiteralPath $fixture -Algorithm SHA256).Hash.ToLowerInvariant()
    $outPath = Join-Path $tempDir 'sanitized-out.txt'

    $summaryJsonRaw = & $sanitizer -InputPath $fixture -OutputPath $outPath `
        -KnownSerials @('ZZFAKEEXACT77') `
        -KnownSsids @('FakeInlineNetworkName') `
        -SummaryJson
    $exitCode = $LASTEXITCODE
    Assert-True ($exitCode -eq 0) ("Sanitize-Diagnostics.ps1 exit code == 0 (actual=$exitCode)")

    $rawHashAfter = (Get-FileHash -LiteralPath $fixture -Algorithm SHA256).Hash.ToLowerInvariant()
    Assert-True ($rawHashBefore -eq $rawHashAfter) 'Raw fixture file SHA-256 unchanged after sanitization'

    # 3. Verify UTF-8 without BOM.
    $bytes = [System.IO.File]::ReadAllBytes($outPath)
    $hasUtf8Bom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    Assert-True (-not $hasUtf8Bom) 'Sanitized output is UTF-8 without BOM'

    $summary = ($summaryJsonRaw -join "`n") | ConvertFrom-Json
    Assert-True ($summary.total_redacted -gt 0) ('Redaction count > 0 (total=' + $summary.total_redacted + ')')

    $sanitized = [System.IO.File]::ReadAllText($outPath, [System.Text.Encoding]::UTF8)

    # 4. Assert ZERO fake sensitive patterns survive sanitization.
    $forbiddenTokens = @(
        'FAKE999900001234',
        'FAKEFASTBOOT5566',
        'FAKESER123456789',
        'FAKEBOOTSER9876',
        'FAKECMDLINESER01',
        '0000deadbeef9999',
        'ZZFAKEEXACT77',
        '02:00:00:aa:bb:cc',
        '02-00-00-dd-ee-ff',
        '02:11:22:33:44:55',
        '02:de:ad:be:ef:01',
        '02:ca:fe:ba:be:01',
        '02aa.bbcc.ddee',
        '000000000000000',
        '490154203237518',
        'A1000000FAKE12',
        '001010123456789',
        '89000000000000000000',
        '352099001761481',
        '35-209900-176148-1',
        '192.0.2.42',
        '192.0.2.255',
        '192.168.100.77',
        '10.20.30.40',
        '2001:db8:85a3::8a2e:370:7334',
        'fe80::1234:5678:9abc:def0',
        '::1',
        'Fake Home WiFi 5G',
        'FakeOfficeNet',
        'FakeInlineNetworkName',
        'FakeSuperSecretPassphrase123!',
        'synthetic.user@example.invalid',
        'other.fake@test.invalid',
        'builder@example.invalid',
        'fake.bearer.value.for.testing.only',
        'fake_session=12345abcde',
        'ya29.FAKEACCESS0123456789abcdefghijklmnopqrstuvwxyz',
        'fake_refresh_value_999',
        'FAKE_SIGNATURE_VALUE_12345',
        'ghp_FAKE0123456789abcdefghijklmnop',
        'FAKE_API_KEY_VALUE_00112233',
        'FakePassword#1'
    )

    foreach ($tok in $forbiddenTokens) {
        $survived = $sanitized.IndexOf($tok, [System.StringComparison]::OrdinalIgnoreCase) -ge 0
        Assert-True (-not $survived) ("Sensitive pattern stripped: $tok")
    }

    # Verify summary JSON itself does not leak any sensitive values.
    $summaryStr = $summaryJsonRaw -join "`n"
    Assert-True ($summaryStr.IndexOf('ZZFAKEEXACT77', [System.StringComparison]::OrdinalIgnoreCase) -lt 0) 'Summary JSON does not leak known serial'
    Assert-True ($summaryStr.IndexOf('FakeInlineNetworkName', [System.StringComparison]::OrdinalIgnoreCase) -lt 0) 'Summary JSON does not leak known SSID'

    # 5. Assert benign diagnostic context survives untouched.
    $requiredBenign = @(
        'collected_at_utc=2026-12-21T01:30:00Z',
        'ro.product.model: TB-X304L',
        'ro.board.platform: msm8917',
        'ro.product.cpu.abilist: arm64-v8a,armeabi-v7a,armeabi',
        'MemTotal:        1964528 kB',
        'MemAvailable:    1048576 kB',
        'mmcblk0p1',
        'Linux version 3.18.71-fake'
    )
    foreach ($keep in $requiredBenign) {
        $present = $sanitized.Contains($keep)
        Assert-True $present ("Benign diagnostic line preserved: $keep")
    }

    # 6. Negative test: refuse in-place overwrite (OutputPath == InputPath).
    $prevEap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try {
        $null = & powershell -NoProfile -ExecutionPolicy Bypass -File $sanitizer -InputPath $fixture -OutputPath $fixture 2>&1
        $inPlaceExit = $LASTEXITCODE
    } finally {
        $ErrorActionPreference = $prevEap
    }
    Assert-True ($inPlaceExit -ne 0) ("In-place overwrite refused (exit=$inPlaceExit)")

    # 7. DryRun check on Collect-DeviceDiagnostics.ps1 (must NEVER invoke adb/fastboot).
    $dryJsonRaw = & $collector -DryRun -Json
    $dryExit = $LASTEXITCODE
    Assert-True ($dryExit -eq 0) ("Collect-DeviceDiagnostics.ps1 -DryRun exit == 0 (actual=$dryExit)")
    $dryObj = ($dryJsonRaw -join "`n") | ConvertFrom-Json
    Assert-True ($dryObj.dry_run -eq $true) 'DryRun flag true in plan JSON'
    Assert-True ($dryObj.invoked_device_io -eq $false) 'invoked_device_io is false in DryRun JSON'
    Assert-True ($dryObj.safety_policy.allow_writes_or_flash -eq $false) 'allow_writes_or_flash is false'
    Assert-True ($dryObj.safety_policy.allow_blanket_getprop_or_dumpsys -eq $false) 'allow_blanket_getprop_or_dumpsys is false'
    Assert-True ($dryObj.safety_policy.allow_root_escalation -eq $false) 'allow_root_escalation is false'
    Assert-True ($dryObj.safety_policy.allow_reboot -eq $false) 'allow_reboot is false'

    # 8. Assert collector does not contain blanket getprop/dumpsys or destructive fastboot/adb verbs in command strings.
    $collectorSrc = [System.IO.File]::ReadAllText($collector, [System.Text.Encoding]::UTF8)
    $codeLines = ($collectorSrc -split "`r?`n") | Where-Object { $_.Trim() -notmatch '^#' -and $_ -notmatch 'allow_blanket_getprop_or_dumpsys|no blanket getprop/dumpsys|no root/reboot/writes/blanket getprop/dumpsys' }
    $codeOnly = $codeLines -join "`n"
    Assert-True ($codeOnly -notmatch '\bdumpsys\b') 'Collector executable code contains no dumpsys call'
    Assert-True ($codeOnly -notmatch "'\bflash\b'|'\berase\b'|'\bformat\b'|'reboot'|'unlock'|'relock'|'\bsu\b'|'\bpush\b'|'\binstall\b'") 'Collector contains zero destructive/root fastboot or adb verbs'
    Assert-True ($codeOnly -notmatch "'getprop'\s*\)") 'Collector contains no blanket getprop call (only single-key allowlisted props)'
} finally {
    if (Test-Path -LiteralPath $tempDir) {
        Remove-Item -LiteralPath $tempDir -Recurse -Force -ErrorAction SilentlyContinue
    }
}

Write-Output ''
if ($failures.Count -gt 0) {
    [Console]::Error.WriteLine(('FAIL: ' + $failures.Count + ' assertion(s) failed.'))
    exit 1
}
Write-Output 'ALL PHASE 10 OFFLINE CHECKS PASSED.'
exit 0
