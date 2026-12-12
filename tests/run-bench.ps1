# Latency of keys sent to DDSKK, measured with ddskk-cli --bench.
# Usage (from the repository root):
#   powershell -ExecutionPolicy Bypass -File tests\run-bench.ps1 DDSKK_CHECKOUT_DIR SKK_JISYO_L [-Rounds 200] [-Emacs PATH]
# A temporary HOME is used, so the real personal dictionary is not
# touched. Pass the real emacs.exe as -Emacs if `emacs` is a launcher
# shim (scoop): the shim leaves Emacs running when the CLI stops it.
param(
    [Parameter(Mandatory)][string]$DdskkDir,
    [Parameter(Mandatory)][string]$Jisyo,
    [int]$Rounds = 200,
    [string]$Emacs = 'emacs'
)
# 'Stop' would turn the CLI's stderr lines into errors.
$ErrorActionPreference = 'Continue'
$Root = Split-Path -Parent $PSScriptRoot
. (Join-Path $Root 'tests\test-home.ps1')
Push-Location $Root
try {
    cmd /c "cargo build -q --release -p ddskk-ime-cli 2>&1"
    $meta = & cargo metadata -q --format-version 1 --no-deps | ConvertFrom-Json
} finally {
    Pop-Location
}
$cli = Join-Path $meta.target_directory 'release\ddskk-cli.exe'
$h = New-TestHome $Root (Resolve-Path $DdskkDir).Path (Resolve-Path $Jisyo).Path
try {
    $env:HOME = $h
    # Through files, not a pipeline: PowerShell 5.1 waits on pipes that a
    # child of the CLI may still hold.
    $out = Join-Path $h 'bench-out.txt'
    $err = Join-Path $h 'bench-err.txt'
    $p = Start-Process -FilePath $cli -NoNewWindow -Wait -PassThru `
        -ArgumentList @('--emacs', $Emacs, '--lisp-dir', (Join-Path $Root 'lisp'), '--bench', $Rounds) `
        -RedirectStandardOutput $out -RedirectStandardError $err
    Get-Content $out -Encoding UTF8
    Get-Content $err -Encoding UTF8
    exit $p.ExitCode
} finally {
    Remove-TestHome $h
}
