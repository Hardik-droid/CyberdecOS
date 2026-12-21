param(
    [switch]$Json,
    [string]$RepoRoot = '',
    [string]$StatePath = '',
    [string]$TargetsDir = ''
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($RepoRoot)) {
    $RepoRoot = [System.IO.Path]::GetFullPath((Join-Path $PSScriptRoot '..\..'))
} else {
    $RepoRoot = [System.IO.Path]::GetFullPath($RepoRoot)
}

if ([string]::IsNullOrWhiteSpace($StatePath)) {
    $StatePath = Join-Path $RepoRoot 'STATE.json'
} else {
    $StatePath = [System.IO.Path]::GetFullPath($StatePath)
}

if ([string]::IsNullOrWhiteSpace($TargetsDir)) {
    $TargetsDir = Join-Path $RepoRoot 'config\targets'
} else {
    $TargetsDir = [System.IO.Path]::GetFullPath($TargetsDir)
}

$validatorPy = Join-Path $PSScriptRoot 'validate_configs.py'
if (-not (Test-Path -LiteralPath $validatorPy -PathType Leaf)) {
    [Console]::Error.WriteLine("ERROR: Validator script not found: $validatorPy")
    exit 2
}

$pyLauncher = Get-Command -Name 'py.exe' -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
if ($null -eq $pyLauncher) {
    [Console]::Error.WriteLine('ERROR: Python launcher (py.exe) is required to parse TOML target configs with stdlib tomllib.')
    exit 2
}

$pyArgs = @(
    '-3',
    $validatorPy,
    '--state', $StatePath,
    '--targets-dir', $TargetsDir
)
if ($Json) {
    $pyArgs += '--json'
}

& $pyLauncher.Source @pyArgs
exit $LASTEXITCODE
