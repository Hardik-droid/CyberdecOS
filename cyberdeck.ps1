param(
    [Parameter(Position = 0)]
    [string]$Command = 'help',

    [Parameter(ValueFromRemainingArguments = $true)]
    [string[]]$RemainingArgs = @()
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$repoRoot = [System.IO.Path]::GetFullPath($PSScriptRoot)
$doctorScript = Join-Path $repoRoot 'scripts\windows\Doctor.ps1'
$validateScript = Join-Path $repoRoot 'scripts\windows\Validate-Project.ps1'

function Write-Usage {
    param([System.IO.TextWriter]$Writer)
    $Writer.WriteLine('Usage: powershell -NoProfile -File .\cyberdeck.ps1 <command> [options]')
    $Writer.WriteLine('')
    $Writer.WriteLine('Implemented commands (Phase 00):')
    $Writer.WriteLine('  doctor [-Json] [-OutputPath <path>] [-Require <tool1,tool2>] [-RepoRoot <path>]')
    $Writer.WriteLine('      Inspect host capabilities, disk space, and tool availability.')
    $Writer.WriteLine('  status [-Json] [-RepoRoot <path>]')
    $Writer.WriteLine('      Validate STATE.json and config/targets/*.toml, then show project status.')
    $Writer.WriteLine('  help')
    $Writer.WriteLine('      Show this help message.')
}

$futureCommands = @(
    'build', 'verify', 'boot', 'vm', 'smoke', 'package',
    'collect-diagnostics', 'flash', 'release', 'drift', 'clean'
)

$normalized = $Command.Trim().ToLowerInvariant()

switch ($normalized) {
    'help' {
        if ($RemainingArgs.Count -gt 0) {
            [Console]::Error.WriteLine("ERROR: Unexpected argument(s) for 'help': $($RemainingArgs -join ' ')")
            Write-Usage -Writer ([Console]::Error)
            exit 2
        }
        Write-Usage -Writer ([Console]::Out)
        exit 0
    }

    'doctor' {
        $asJson = $false
        $outputPath = ''
        $requireList = New-Object System.Collections.Generic.List[string]
        $targetRepoRoot = $repoRoot

        $i = 0
        while ($i -lt $RemainingArgs.Count) {
            $arg = $RemainingArgs[$i]
            switch ($arg.ToLowerInvariant()) {
                '-json' { $asJson = $true }
                '-outputpath' {
                    $i++
                    if ($i -ge $RemainingArgs.Count) {
                        [Console]::Error.WriteLine('ERROR: -OutputPath requires a file path.')
                        exit 2
                    }
                    $outputPath = $RemainingArgs[$i]
                }
                '-require' {
                    $i++
                    if ($i -ge $RemainingArgs.Count) {
                        [Console]::Error.WriteLine('ERROR: -Require requires one or more tool names.')
                        exit 2
                    }
                    foreach ($part in ($RemainingArgs[$i] -split ',')) {
                        $trimmed = $part.Trim()
                        if ($trimmed.Length -gt 0) {
                            $requireList.Add($trimmed)
                        }
                    }
                }
                '-reporoot' {
                    $i++
                    if ($i -ge $RemainingArgs.Count) {
                        [Console]::Error.WriteLine('ERROR: -RepoRoot requires a directory path.')
                        exit 2
                    }
                    $targetRepoRoot = $RemainingArgs[$i]
                }
                default {
                    [Console]::Error.WriteLine("ERROR: Unknown option for 'doctor': $arg")
                    Write-Usage -Writer ([Console]::Error)
                    exit 2
                }
            }
            $i++
        }

        if (-not (Test-Path -LiteralPath $doctorScript -PathType Leaf)) {
            [Console]::Error.WriteLine("ERROR: Doctor script missing: $doctorScript")
            exit 2
        }

        $doctorParams = @{
            RepoRoot = $targetRepoRoot
        }
        if ($asJson) { $doctorParams['Json'] = $true }
        if (-not [string]::IsNullOrWhiteSpace($outputPath)) { $doctorParams['OutputPath'] = $outputPath }
        if ($requireList.Count -gt 0) { $doctorParams['Require'] = $requireList.ToArray() }

        & $doctorScript @doctorParams
        exit $LASTEXITCODE
    }

    'status' {
        $asJson = $false
        $targetRepoRoot = $repoRoot

        $i = 0
        while ($i -lt $RemainingArgs.Count) {
            $arg = $RemainingArgs[$i]
            switch ($arg.ToLowerInvariant()) {
                '-json' { $asJson = $true }
                '-reporoot' {
                    $i++
                    if ($i -ge $RemainingArgs.Count) {
                        [Console]::Error.WriteLine('ERROR: -RepoRoot requires a directory path.')
                        exit 2
                    }
                    $targetRepoRoot = $RemainingArgs[$i]
                }
                default {
                    [Console]::Error.WriteLine("ERROR: Unknown option for 'status': $arg")
                    Write-Usage -Writer ([Console]::Error)
                    exit 2
                }
            }
            $i++
        }

        if (-not (Test-Path -LiteralPath $validateScript -PathType Leaf)) {
            [Console]::Error.WriteLine("ERROR: Validator script missing: $validateScript")
            exit 2
        }

        $rawJson = & $validateScript -Json -RepoRoot $targetRepoRoot
        $validateExit = $LASTEXITCODE
        $validationText = ($rawJson | Out-String).Trim()

        if ($asJson) {
            if (-not [string]::IsNullOrWhiteSpace($validationText)) {
                [Console]::Out.WriteLine($validationText)
            }
            exit $validateExit
        }

        if ($validateExit -ne 0) {
            try {
                $parsedErr = $validationText | ConvertFrom-Json
                foreach ($err in $parsedErr.errors) {
                    [Console]::Error.WriteLine("ERROR: $err")
                }
            } catch {
                if (-not [string]::IsNullOrWhiteSpace($validationText)) {
                    [Console]::Error.WriteLine($validationText)
                }
            }
            exit $validateExit
        }

        $parsed = $validationText | ConvertFrom-Json
        $st = $parsed.state
        $activeKey = [string]$st.active_phase
        $activePhaseStatus = 'NOT_STARTED'
        if ($st.phases.PSObject.Properties.Name -contains $activeKey) {
            $activePhaseStatus = [string]$st.phases.$activeKey.status
        }
        $commitText = if ($null -eq $st.last_verified_commit) { 'null' } else { [string]$st.last_verified_commit }

        Write-Output 'CyberDeck OS Project Status'
        Write-Output ('Project:              ' + $st.project + ' (schema v' + $st.schema_version + ')')
        Write-Output ('Active phase:         ' + $activeKey + ' (' + $activePhaseStatus + ')')
        Write-Output ('Last verified commit: ' + $commitText)
        Write-Output ('Blockers:             ' + $st.blockers.Count)
        Write-Output ''
        Write-Output 'Targets:'
        foreach ($prop in $st.targets.PSObject.Properties) {
            $tid = $prop.Name
            $ts = $prop.Value
            $cfg = $parsed.targets | Where-Object { $_.target_id -eq $tid } | Select-Object -First 1
            $archLabel = if ($null -ne $cfg) { "$($cfg.debian_arch) / $($cfg.kernel_strategy) kernel / boot=$($cfg.boot_method)" } else { 'config missing' }
            Write-Output ('  - {0}: build={1}, boot={2}, gui={3} ({4})' -f $tid, $ts.build, $ts.boot, $ts.gui, $archLabel)
        }
        Write-Output ''
        Write-Output 'Validation: OK (STATE.json and target configs passed)'
        exit 0
    }

    default {
        if ($futureCommands -contains $normalized) {
            [Console]::Error.WriteLine("ERROR: Subcommand '$Command' is not implemented in Phase 00.")
        } else {
            [Console]::Error.WriteLine("ERROR: Unknown subcommand '$Command'.")
        }
        Write-Usage -Writer ([Console]::Error)
        exit 2
    }
}
