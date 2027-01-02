# Run all the tests Windows can run; the counterpart of tests/run-all.sh.
#   powershell -ExecutionPolicy Bypass -File tests\run-all.ps1 [DDSKK_DIR] [-E2e] [-NoTsf] [-Share] [-Emacs PATH]
# Without DDSKK_DIR, the pinned commit is fetched into target\ddskk.
# -E2e leaves out fmt, clippy and cargo test.
# With DDSKK Bridge installed, tests\run-tsf-test.ps1 comes last and alone
# (then again in an AppContainer and in a 32-bit window): it types into a
# window with the INSTALLED DLL, so do not touch the keyboard and the mouse
# from then on (many minutes). It needs a desktop session. -NoTsf leaves it
# out.
# The others run at the same time; a list comes at the end. All output
# stays in target\test-logs. The results also go to
# target\test-results\windows.txt; with the linux.txt of tests/run-all.sh
# next to it, both are shown side by side. -Share pushes them to the branch
# test-results of origin, and gets those of the other systems. The user's own settings and dictionary are
# not touched. Pass the real emacs.exe as -Emacs if `emacs` is a launcher
# shim (scoop).
#
# Keep this file ASCII: Windows PowerShell 5.1 reads BOM-less UTF-8 as the
# ANSI code page.
param(
    [string]$DdskkDir = '',
    [string]$Emacs = 'emacs',
    [switch]$E2e,
    [switch]$NoTsf,
    [switch]$Share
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
Get-ChildItem -LiteralPath $logs | Where-Object { $_.Extension -in '.log', '.result' } | Remove-Item -Force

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

# The CLSID of the text service (crates\windows-tsf\src\tip\mod.rs).
$tsfSkip = ''
if ($NoTsf) { $tsfSkip = '-NoTsf' }
elseif (-not (Test-Path -LiteralPath 'HKLM:\SOFTWARE\Classes\CLSID\{F496280C-36C8-4EEB-8559-173078E759E5}\InprocServer32')) {
    $tsfSkip = 'DDSKK Bridge is not installed'
}
$tests = @()
Push-Location $Root
try {
    # Build first, so that the tests do not wait for each other's builds.
    'building...'
    Invoke-Checked 'cargo build -q -p ddskk-bridge-cli -p ddskk-bridge-test-report'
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
    if (-not $tsfSkip) {
        'running: tsf (do not touch the keyboard and the mouse until the list comes)'
        foreach ($run in @(@('tsf', ''), @('tsf-appcontainer', '-AppContainer'), @('tsf-x86', '-Arch x86'))) {
            $t = Start-Test $run[0] (Get-Script 'run-tsf-test.ps1' $run[1])
            $t.Process.WaitForExit()
            $tests += $t
        }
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
    Set-Content -LiteralPath (Join-Path $logs "$($t.Name).result") -Value "$($t.Process.ExitCode) $seconds" -Encoding ASCII
    '{0,-5} {1,-16} {2,4}s' -f $(if ($ok) { 'ok' } else { 'FAIL' }), $t.Name, $seconds
}
if ($tsfSkip) {
    Set-Content -LiteralPath (Join-Path $logs 'tsf.result') -Value "skip $tsfSkip" -Encoding ASCII
    "SKIP  tsf ($tsfSkip)"
}
foreach ($t in $failed) {
    ''
    "=== $($t.Name) ($($t.Log))"
    $lines = Get-Content -LiteralPath $t.Log -Encoding UTF8
    $cases = $lines | Select-String -Pattern '^ *FAIL' -Context 0, 2
    if ($cases) { $cases | ForEach-Object { $_.Line; $_.Context.PostContext } }
    else { $lines | Select-Object -Last 40 }
}

# The results, in the same form on both OSes.
$results = Join-Path $Root 'target\test-results'
Push-Location $Root
try {
    $commit = cmd /c 'git rev-parse --short HEAD 2>nul'
    if (-not $commit) { $commit = 'unknown' }
    elseif (cmd /c 'git status --porcelain --untracked-files=no 2>nul') { $commit = "$commit+" }
    $version = @(& $Emacs --version)[0] -replace '^GNU Emacs ', ''
    $meta = cmd /c 'cargo metadata -q --format-version 1 --no-deps 2>nul' | ConvertFrom-Json
    $report = Join-Path $meta.target_directory 'debug\ddskk-bridge-test-report.exe'
    & $report collect --os windows --logs $logs --fixtures 'tests\fixtures' --out (Join-Path $results 'windows.txt') `
        --info "commit=$commit" --info "date=$(Get-Date -Format 'yyyy-MM-dd')" --info "emacs=$version"
    if ($LASTEXITCODE -ne 0) { throw 'cannot collect the results' }
    $shareFailed = $false
    if ($Share) {
        ''
        & $report share (Join-Path $results 'windows.txt')
        $shareFailed = $LASTEXITCODE -ne 0
    }
    ''
    $files = @('linux.txt', 'windows.txt') | ForEach-Object { Join-Path $results $_ } |
        Where-Object { Test-Path -LiteralPath $_ }
    & $report show $files
    ''
    'target\test-results\windows.txt'
} finally {
    Pop-Location
}
if ($failed.Count -gt 0 -or $shareFailed) { exit 1 }
