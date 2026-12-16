# Latency of keys through TSF, measured with ddskk-bridge-tsf-harness bench:
# a window that types into itself with the installed DDSKK Bridge, and a
# separate Emacs in a temporary HOME (the user's own server and dictionary
# are not used).
# Usage (from the repository root, as the normal user):
#   powershell -ExecutionPolicy Bypass -File tests\run-tsf-bench.ps1 DDSKK_CHECKOUT_DIR SKK_JISYO_L `
#       [-Rounds 20] [-Gap 30] [-Control edit|richedit] [-Ime ddskk|corvus|msime] [-Emacs PATH]
# -Ime corvus types the same keys through CorvusSKK (installed and in the
# user's input methods), with its mode keys read from its settings, for
# comparison: compare "SendInput -> redrawn (all keys)". CorvusSKK uses
# the user's own settings and dictionaries. -Ime msime types the same
# text through Microsoft IME with keys of its own.
# The installed DLL must be a build that writes the trace (TSF loads the
# registered DLL; see tests\run-tsf-test.ps1 -Install). Do not type or
# click while it runs: the keys go to the focused window, and the run
# stops if that is not the benchmark window. Pass the real emacs.exe as
# -Emacs if `emacs` is a launcher shim (scoop).
#
# Keep this file ASCII: Windows PowerShell 5.1 reads BOM-less UTF-8 as the
# ANSI code page.
param(
    [Parameter(Mandatory)][string]$DdskkDir,
    [Parameter(Mandatory)][string]$Jisyo,
    [int]$Rounds = 20,
    [int]$Gap = 30,
    [ValidateSet('edit', 'richedit')][string]$Control = 'edit',
    [ValidateSet('ddskk', 'corvus', 'msime')][string]$Ime = 'ddskk',
    [string]$Emacs = 'emacs'
)
$ErrorActionPreference = 'Continue'
$Root = Split-Path -Parent $PSScriptRoot
. (Join-Path $Root 'tests\test-home.ps1')
. (Join-Path $Root 'tests\test-server.ps1')
Push-Location $Root
try {
    cmd /c "cargo build -q --release -p ddskk-bridge-tsf-harness -p ddskk-bridge-launcher 2>&1"
    if ($LASTEXITCODE -ne 0) { throw 'build failed' }
    $meta = & cargo metadata -q --format-version 1 --no-deps | ConvertFrom-Json
} finally {
    Pop-Location
}
$release = Join-Path $meta.target_directory 'release'
$h = New-TestHome $Root (Resolve-Path $DdskkDir).Path (Resolve-Path $Jisyo).Path
$server = $null
try {
    $server = Start-TestServer (Join-Path $release 'ddskk-bridge-server.exe') $h (Join-Path $Root 'lisp') $Emacs
    $out = Join-Path $h 'bench-out.txt'
    $err = Join-Path $h 'bench-err.txt'
    $p = Start-Process -FilePath (Join-Path $release 'ddskk-bridge-tsf-harness.exe') -NoNewWindow -Wait -PassThru `
        -ArgumentList @('bench', '--rounds', $Rounds, '--gap', $Gap, '--control', $Control, '--ime', $Ime) `
        -RedirectStandardOutput $out -RedirectStandardError $err
    Get-Content $out -Encoding UTF8
    Get-Content $err -Encoding UTF8
    $e = Get-Process -Id $server.Info.pid -ErrorAction SilentlyContinue
    if ($e) {
        'Emacs after the run: working set {0:N1} MB, private {1:N1} MB, CPU {2:N2} s' -f `
            ($e.WorkingSet64 / 1MB), ($e.PrivateMemorySize64 / 1MB), $e.CPU
    }
    exit $p.ExitCode
} finally {
    Stop-TestServer $server
    Remove-TestHome $h
}
