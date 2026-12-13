# End-to-end test on Windows: Rust CLI -> Emacs server -> DDSKK.
# Same as tests/run-cli-test.sh.
#   powershell -ExecutionPolicy Bypass -File tests\run-cli-test.ps1 DDSKK_DIR [-Emacs PATH]
# Needs the MSVC build tools (cargo build) and emacs on PATH (or -Emacs).
param(
    [Parameter(Mandatory = $true)][string]$DdskkDir,
    [string]$Emacs = 'emacs'
)
. "$PSScriptRoot\test-home.ps1"
$Root = Split-Path $PSScriptRoot -Parent

Push-Location $Root
try {
    # Build before changing HOME (cargo and rustup use it).
    & cargo build -q -p ddskk-bridge-cli
    if ($LASTEXITCODE -ne 0) { throw 'cargo build failed' }
    $meta = & cargo metadata -q --format-version 1 --no-deps | ConvertFrom-Json
} finally {
    Pop-Location
}
$cli = Join-Path $meta.target_directory 'debug\ddskk-cli.exe'

# Shared with the TSF test (tests\run-tsf-test.ps1).
$cases = Get-Content -LiteralPath (Join-Path $Root 'tests\fixtures\e2e-cases.txt') -Encoding UTF8 |
    Where-Object { $_ -and -not $_.StartsWith('#') } |
    ForEach-Object { , ($_ -split "`t", 2) }

$TestHome = New-TestHome $Root (Resolve-Path $DdskkDir).Path '' $Emacs
# From here on, native commands write to stderr; with 'Stop', Windows
# PowerShell 5.1 would treat each such line as a terminating error.
$ErrorActionPreference = 'Continue'
$oldHome = $env:HOME
$oldEncoding = [Console]::OutputEncoding
$failures = 0
try {
    $env:HOME = $TestHome
    [Console]::OutputEncoding = [Text.Encoding]::UTF8
    foreach ($case in $cases) {
        $keys, $expected = $case
        $out = & $cli --emacs $Emacs --lisp-dir (Join-Path $Root 'lisp') $keys 2>$null | Select-Object -Last 1
        if ($out -eq $expected) {
            Write-Output "ok    $keys"
        } else {
            Write-Output "FAIL  $keys"
            Write-Output "  expected: $expected"
            Write-Output "  actual:   $out"
            $failures++
        }
    }
    # Routing (the Rust prediction) must agree with the engine on every key.
    $sequences = Get-Content (Join-Path $Root 'tests\fixtures\routing-sequences.txt') |
        Where-Object { $_ }
    foreach ($keys in $sequences) {
        $out = & $cli --emacs $Emacs --lisp-dir (Join-Path $Root 'lisp') --check-routing $keys 2>&1
        if ($LASTEXITCODE -eq 0) {
            Write-Output "ok    routing: $keys"
        } else {
            Write-Output "FAIL  routing: $keys"
            $out | Select-String -Pattern 'MISMATCH|ddskk-cli:' | ForEach-Object { "  $_" }
            $failures++
        }
    }
} finally {
    $env:HOME = $oldHome
    [Console]::OutputEncoding = $oldEncoding
    Remove-TestHome $TestHome
}
if ($failures -ne 0) { exit 1 }
