# Latency of keys through TSF, measured with ddskk-ime-tsf-bench: a window
# that types into itself with the installed DDSKK IME, and a separate
# Emacs in a temporary HOME (the user's own server and dictionary are not
# used).
# Usage (from the repository root, as the normal user):
#   powershell -ExecutionPolicy Bypass -File tests\run-tsf-bench.ps1 DDSKK_CHECKOUT_DIR SKK_JISYO_L `
#       [-Rounds 20] [-Gap 30] [-Control edit|richedit] [-Emacs PATH]
# The installed DLL must be a build that writes the trace (TSF loads the
# registered DLL; install with installer\install.ps1). Do not type or
# click while it runs: the keys go to the focused window, and the run
# stops if that is not the benchmark window. Pass the real emacs.exe as -Emacs if `emacs` is a
# launcher shim (scoop).
#
# Keep this file ASCII: Windows PowerShell 5.1 reads BOM-less UTF-8 as the
# ANSI code page.
param(
    [Parameter(Mandatory)][string]$DdskkDir,
    [Parameter(Mandatory)][string]$Jisyo,
    [int]$Rounds = 20,
    [int]$Gap = 30,
    [ValidateSet('edit', 'richedit')][string]$Control = 'edit',
    [string]$Emacs = 'emacs'
)
$ErrorActionPreference = 'Continue'
$Root = Split-Path -Parent $PSScriptRoot
. (Join-Path $Root 'tests\test-home.ps1')
Push-Location $Root
try {
    cmd /c "cargo build -q --release -p ddskk-ime-tsf-bench -p ddskk-ime-launcher 2>&1"
    if ($LASTEXITCODE -ne 0) { throw 'build failed' }
    $meta = & cargo metadata -q --format-version 1 --no-deps | ConvertFrom-Json
} finally {
    Pop-Location
}
$release = Join-Path $meta.target_directory 'release'
$h = New-TestHome $Root (Resolve-Path $DdskkDir).Path (Resolve-Path $Jisyo).Path
$saved = @{ HOME = $env:HOME; LOCALAPPDATA = $env:LOCALAPPDATA }
$launcher = $null
$info = $null
try {
    # The launcher writes the discovery file under LOCALAPPDATA, where the
    # DLL in the benchmark process looks: the user's own server is not used.
    $env:HOME = $h
    $env:LOCALAPPDATA = Join-Path $h 'localappdata'
    $env:DDSKK_IME_LISP = Join-Path $Root 'lisp'
    $env:DDSKK_IME_EMACS = $Emacs
    $discovery = Join-Path $env:LOCALAPPDATA 'ddskk-ime\server.json'
    $launcher = Start-Process -FilePath (Join-Path $release 'ddskk-ime-server.exe') `
        -ArgumentList '--foreground' -PassThru
    $deadline = (Get-Date).AddSeconds(60)
    while (-not (Test-Path -LiteralPath $discovery)) {
        if ((Get-Date) -gt $deadline -or $launcher.HasExited) {
            Get-Content (Join-Path $env:LOCALAPPDATA 'ddskk-ime\emacs.log') -ErrorAction SilentlyContinue
            throw 'Emacs did not start'
        }
        Start-Sleep -Milliseconds 100
    }
    $info = Get-Content -LiteralPath $discovery -Raw | ConvertFrom-Json

    $out = Join-Path $h 'bench-out.txt'
    $err = Join-Path $h 'bench-err.txt'
    $p = Start-Process -FilePath (Join-Path $release 'ddskk-ime-tsf-bench.exe') -NoNewWindow -Wait -PassThru `
        -ArgumentList @('--rounds', $Rounds, '--gap', $Gap, '--control', $Control) `
        -RedirectStandardOutput $out -RedirectStandardError $err
    Get-Content $out -Encoding UTF8
    Get-Content $err -Encoding UTF8
    $e = Get-Process -Id $info.pid -ErrorAction SilentlyContinue
    if ($e) {
        'Emacs after the run: working set {0:N1} MB, private {1:N1} MB, CPU {2:N2} s' -f `
            ($e.WorkingSet64 / 1MB), ($e.PrivateMemorySize64 / 1MB), $e.CPU
    }
    exit $p.ExitCode
} finally {
    if ($info) { Stop-Process -Id $info.pid -Force -ErrorAction SilentlyContinue }
    if ($launcher -and -not $launcher.HasExited) { Stop-Process -Id $launcher.Id -Force -ErrorAction SilentlyContinue }
    Start-Sleep -Milliseconds 500
    $env:HOME = $saved.HOME
    $env:LOCALAPPDATA = $saved.LOCALAPPDATA
    Remove-TestHome $h
}
