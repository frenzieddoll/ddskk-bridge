# Run the tests on Windows; the counterpart of tests/run-all.sh.
#   powershell -ExecutionPolicy Bypass -File tests\run-all.ps1 [DDSKK_DIR] [-E2e] [-Tsf] [-Emacs PATH]
# Without DDSKK_DIR, the pinned commit is fetched into target\ddskk.
# -E2e leaves out fmt, clippy and cargo test.
# -Tsf also runs tests\run-tsf-test.ps1, last and alone: it types into a
# window with the INSTALLED DDSKK Bridge, so do not touch the keyboard
# and the mouse for some minutes. It needs a desktop session.
# The others run at the same time; a list comes at the end. All output
# stays in target\test-logs. The user's own settings and dictionary are
# not touched. Pass the real emacs.exe as -Emacs if `emacs` is a launcher
# shim (scoop).
#
# Keep this file ASCII: Windows PowerShell 5.1 reads BOM-less UTF-8 as the
# ANSI code page.
param(
    [string]$DdskkDir = '',
    [string]$Emacs = 'emacs',
    [switch]$E2e,
    [switch]$Tsf
)
$ErrorActionPreference = 'Stop'
$Root = Split-Path $PSScriptRoot -Parent
if (Test-Path -LiteralPath $Emacs) { $Emacs = (Resolve-Path -LiteralPath $Emacs).Path }
if (-not (Get-Command $Emacs -ErrorAction SilentlyContinue)) { throw "no Emacs: $Emacs" }

# For git and cargo: 'Stop' would turn their stderr lines into errors.
function Invoke-Checked([string]$Command) {
    cmd /c "$Command 2>&1"
    if ($LASTEXITCODE -ne 0) { throw "failed: $Command" }
}

if ($DdskkDir) {
    $DdskkDir = (Resolve-Path -LiteralPath $DdskkDir).Path
} else {
    $line = Select-String -LiteralPath (Join-Path $Root 'installer\build-package.ps1') -Pattern "^\`$DdskkCommit = '([0-9a-f]+)'"
    $commit = $line.Matches[0].Groups[1].Value
    $DdskkDir = Join-Path $Root 'target\ddskk'
    if (-not (Test-Path -LiteralPath (Join-Path $DdskkDir '.git'))) {
        Invoke-Checked "git init -q `"$DdskkDir`""
    }
    $head = cmd /c "git -C `"$DdskkDir`" rev-parse -q --verify HEAD 2>nul"
    if ($head -ne $commit) {
        Invoke-Checked "git -C `"$DdskkDir`" fetch -q --depth 1 https://github.com/skk-dev/ddskk.git $commit"
        # As in the repository: no CRLF.
        Invoke-Checked "git -C `"$DdskkDir`" -c core.autocrlf=false checkout -q $commit"
    }
}
if (-not (Test-Path -LiteralPath (Join-Path $DdskkDir 'skk.el'))) { throw "no DDSKK in $DdskkDir" }

$logs = Join-Path $Root 'target\test-logs'
New-Item -ItemType Directory -Force -Path $logs | Out-Null
Get-ChildItem -LiteralPath $logs -Filter '*.log' | Remove-Item -Force

# Each test is a process of its own, with its output in files.
function Start-Test([string]$Name, [string]$Command) {
    $out = Join-Path $logs "$Name.log"
    # cmd merges both streams into one file, in order.
    $p = Start-Process -FilePath 'cmd.exe' -ArgumentList "/d /s /c `"$Command > `"$out`" 2>&1`"" `
        -WorkingDirectory $Root -NoNewWindow -PassThru
    # Without this, ExitCode is empty once the process is gone.
    $null = $p.Handle
    @{ Name = $Name; Process = $p; Log = $out }
}
function Get-Script([string]$File, [string]$More = '') {
    "powershell -NoProfile -ExecutionPolicy Bypass -File `"$(Join-Path $PSScriptRoot $File)`" `"$DdskkDir`" -Emacs `"$Emacs`" $More"
}

$tests = @()
Push-Location $Root
try {
    # Build first, so that the tests do not wait for each other's builds.
    'building...'
    Invoke-Checked 'cargo build -q -p ddskk-bridge-cli'
    Invoke-Checked 'cargo build -q --release -p ddskk-bridge-launcher'
    $tests += Start-Test 'ert' (Get-Script 'run-tests.ps1')
    $tests += Start-Test 'cli' (Get-Script 'run-cli-test.ps1')
    $tests += Start-Test 'cli-dump' (Get-Script 'run-cli-test.ps1' '-Dump')
    $tests += Start-Test 'merge' (Get-Script 'run-merge-test.ps1')
    if (-not $E2e) {
        $tests += Start-Test 'fmt' 'cargo fmt --all --check'
        # One after the other: cargo locks the build directory.
        $tests += Start-Test 'rust' 'cargo clippy --workspace --all-targets -- -D warnings && cargo test --workspace'
    }
    "running: $(($tests | ForEach-Object { $_.Name }) -join ' ')"
    foreach ($t in $tests) { $t.Process.WaitForExit() }
    if ($Tsf) {
        'running: tsf (do not touch the keyboard and the mouse)'
        $t = Start-Test 'tsf' (Get-Script 'run-tsf-test.ps1')
        $t.Process.WaitForExit()
        $tests += $t
    }
} finally {
    Pop-Location
}

''
$failed = @()
foreach ($t in $tests) {
    $ok = $t.Process.ExitCode -eq 0
    if (-not $ok) { $failed += $t }
    $seconds = [int]($t.Process.ExitTime - $t.Process.StartTime).TotalSeconds
    '{0,-5} {1,-10} {2,4}s' -f $(if ($ok) { 'ok' } else { 'FAIL' }), $t.Name, $seconds
}
if (-not $Tsf) { 'SKIP  tsf        (-Tsf runs it, with the installed DDSKK Bridge)' }
foreach ($t in $failed) {
    ''
    "=== $($t.Name) ($($t.Log))"
    $lines = Get-Content -LiteralPath $t.Log -Encoding UTF8
    $cases = $lines | Select-String -Pattern '^ *FAIL' -Context 0, 2
    if ($cases) { $cases | ForEach-Object { $_.Line; $_.Context.PostContext } }
    else { $lines | Select-Object -Last 40 }
}
if ($failed.Count -gt 0) { exit 1 }
