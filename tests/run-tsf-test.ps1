# End-to-end test through TSF: ddskk-bridge-tsf-harness types the cases of
# tests\fixtures\e2e-cases.txt (shared with run-cli-test) into its own
# window with the installed DDSKK Bridge (in an EDIT and a RichEdit, then
# e2e-tsf-cases.txt: Emacs stopping), and those of
# e2e-password-cases.txt into a password field, against a separate Emacs in a test
# HOME with the test dictionary (the user's own server and dictionary are
# not used). -Control lifetime (also part of all, but not with
# -AppContainer) switches input methods and exits applications while the
# IME has state, and checks that nothing is left behind (COM lifetime).
# -Control features (also part of all, but not with -AppContainer or -Arch
# x86) types features-cases.txt into an EDIT: the features that need
# settings. It starts Emacs again for each of some 150 cases, which takes
# many minutes. -Only TEXT leaves only those with TEXT in the keys or the name
# of the feature; -Control features-richedit types them into a RichEdit.
# With -Settings keys (also part of all), it types keys-cases.txt and
# keys-tsf-cases.txt with the personal settings of keys-init.el, which
# change the keys the IME takes (EDIT and RichEdit only).
# Usage (from the repository root, as the normal user):
#   powershell -ExecutionPolicy Bypass -File tests\run-tsf-test.ps1 DDSKK_CHECKOUT_DIR `
#       [-Control edit|richedit|password|lifetime|features|features-richedit|all] [-Only TEXT] [-Gap 30] [-Emacs PATH] [-Install] [-AppContainer]
#       [-Arch x64|x86] [-Settings default|keys|all]
# The installed DLL must be a build that writes the trace (TSF loads the
# registered DLL). -Install builds and installs it first, which asks for
# administrator rights (UAC). Do not type or click while it runs: the
# keys go to the focused window, and the run stops if that is not the
# test window. Pass the real emacs.exe as -Emacs if `emacs` is a launcher
# shim (scoop). -AppContainer runs the test window inside an AppContainer,
# like a sandboxed (packaged) application. -Arch x86 runs a 32-bit test
# window, which loads the 32-bit DLL (the launcher and Emacs stay 64-bit).
#
# Keep this file ASCII: Windows PowerShell 5.1 reads BOM-less UTF-8 as the
# ANSI code page.
param(
    [Parameter(Mandatory)][string]$DdskkDir,
    [ValidateSet('edit', 'richedit', 'password', 'lifetime', 'features', 'features-richedit', 'all')][string]$Control = 'all',
    [string]$Only = '',
    [int]$Gap = 30,
    [string]$Emacs = 'emacs',
    [switch]$Install,
    [switch]$AppContainer,
    [ValidateSet('x64', 'x86')][string]$Arch = 'x64',
    [ValidateSet('default', 'keys', 'all')][string]$Settings = 'all'
)
$ErrorActionPreference = 'Continue'
$Root = Split-Path -Parent $PSScriptRoot
. (Join-Path $Root 'tests\test-home.ps1')
. (Join-Path $Root 'tests\test-server.ps1')
Push-Location $Root
try {
    $packages = '-p ddskk-bridge-tsf-harness -p ddskk-bridge-launcher'
    if ($Install) { $packages += ' -p ddskk-bridge-tsf' }
    cmd /c "cargo build -q --release $packages 2>&1"
    if ($LASTEXITCODE -ne 0) { throw 'build failed' }
    # The installer takes both DLLs; the 32-bit harness hosts the 32-bit one.
    $packages32 = @()
    if ($Install) { $packages32 += '-p ddskk-bridge-tsf' }
    if ($Arch -eq 'x86') { $packages32 += '-p ddskk-bridge-tsf-harness' }
    if ($packages32.Count -gt 0) {
        cmd /c "cargo build -q --release --target i686-pc-windows-msvc $($packages32 -join ' ') 2>&1"
        if ($LASTEXITCODE -ne 0) { throw 'build failed (i686)' }
    }
    $meta = & cargo metadata -q --format-version 1 --no-deps | ConvertFrom-Json
} finally {
    Pop-Location
}
$release = Join-Path $meta.target_directory 'release'
$release32 = Join-Path $meta.target_directory 'i686-pc-windows-msvc\release'
$harness = if ($Arch -eq 'x86') { Join-Path $release32 'ddskk-bridge-tsf-harness.exe' }
           else { Join-Path $release 'ddskk-bridge-tsf-harness.exe' }
if ($Install) {
    $p = Start-Process -FilePath 'powershell.exe' -Verb RunAs -Wait -PassThru -ArgumentList @(
        '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File',
        "`"$(Join-Path $Root 'installer\install.ps1')`"", '-BuildDir', "`"$release`"",
        '-BuildDir32', "`"$release32`"")
    if ($p.ExitCode -ne 0) { throw "install failed (exit code $($p.ExitCode))" }
}

$h = New-TestHome $Root (Resolve-Path $DdskkDir).Path '' $Emacs
$controls = if ($Control -ne 'all') { @($Control) }
            elseif ($AppContainer) { @('edit', 'richedit', 'password') }
            elseif ($Arch -eq 'x86') { @('edit', 'richedit', 'password', 'lifetime') }
            else { @('edit', 'richedit', 'password', 'lifetime', 'features') }
# The lifetime test asks the server for its connections (with the token of
# the discovery file) and runs itself again: not from inside an AppContainer.
if ($AppContainer -and $controls -contains 'lifetime') { throw '-Control lifetime cannot run with -AppContainer' }
if ($AppContainer -and $Control -like 'features*') { throw '-Control features cannot run with -AppContainer' }
$runs = @()
if ($Settings -ne 'keys') { $runs += @($controls | ForEach-Object { @{ Control = $_; Keys = $false } }) }
if ($Settings -ne 'default') {
    $runs += @($controls | Where-Object { $_ -in 'edit', 'richedit' } |
        ForEach-Object { @{ Control = $_; Keys = $true } })
}
if ($runs.Count -eq 0) { throw "-Settings keys has no test for -Control $Control" }
$failed = $false
# The names of the features are Japanese; tests\run-all.ps1 reads UTF-8.
$oldEncoding = [Console]::OutputEncoding
if ([Console]::IsOutputRedirected) { [Console]::OutputEncoding = [Text.Encoding]::UTF8 }
try {
    foreach ($run in $runs) {
        $c = $run.Control
        # Headings as in tests/run-desktop-test.sh, for ddskk-bridge-test-report.
        $features = $c -like 'features*'
        $window = if ($c -eq 'features') { 'edit' } else { $c -replace '^features-', '' }
        if ($features) { "[$window-features]" }
        elseif ($run.Keys) { "[$c-keys]" }
        else { "[$c-default]" }
        # A fresh server per control: the cases teach the dictionary.
        Remove-Item -LiteralPath (Join-Path $h '.ddskk-bridge\user') -Recurse -Force -ErrorAction SilentlyContinue
        New-Item -ItemType Directory -Path (Join-Path $h '.ddskk-bridge\user') | Out-Null
        Copy-Item -LiteralPath (Join-Path $Root 'examples\user-init.el') `
            -Destination (Join-Path $h '.ddskk-bridge\user\init.el')
        if ($run.Keys) {
            'settings: keys-init.el'
            $more = [IO.File]::ReadAllText((Join-Path $Root 'tests\fixtures\keys-init.el'))
            [IO.File]::AppendAllText((Join-Path $h '.ddskk-bridge\user\init.el'), $more)
        }
        $server = Start-TestServer (Join-Path $release 'ddskk-bridge-server.exe') $h (Join-Path $Root 'lisp') $Emacs
        try {
            # Through files, not a pipeline: PowerShell 5.1 waits on pipes
            # that a child may still hold.
            $out = Join-Path $h 'out.txt'
            $err = Join-Path $h 'err.txt'
            # Emacs cannot be killed from inside an AppContainer.
            $cases = if ($run.Keys -and $AppContainer) { @('keys-cases.txt') }
                     elseif ($run.Keys) { @('keys-cases.txt', 'keys-tsf-cases.txt') }
                     elseif ($features) { @('features-cases.txt') }
                     elseif ($c -eq 'password') { @('e2e-password-cases.txt') }
                     elseif ($AppContainer) { @('e2e-cases.txt') }
                     else { @('e2e-cases.txt', 'e2e-tsf-cases.txt') }
            $harnessArgs = if ($c -eq 'lifetime') { @('lifetime', '--gap', $Gap) }
                           else { @('test') + @($cases | ForEach-Object { "`"$(Join-Path $Root "tests\fixtures\$_")`"" }) +
                                  @('--control', $window, '--gap', $Gap) }
            if ($features) { $harnessArgs += '--features' }
            if ($features -and $Only) { $harnessArgs += @('--only', "`"$Only`"") }
            # C-l does not return to ASCII input with these settings.
            if ($run.Keys) { $harnessArgs += @('--reset', '"<escape> <escape> <escape> <escape> <muhenkan>"') }
            if ($AppContainer) { $harnessArgs = @('--appcontainer') + $harnessArgs }
            $p = Start-Process -FilePath $harness -NoNewWindow -Wait -PassThru `
                -ArgumentList $harnessArgs `
                -RedirectStandardOutput $out -RedirectStandardError $err
            Get-Content $out -Encoding UTF8
            Get-Content $err -Encoding UTF8
            if ($p.ExitCode -ne 0) { $failed = $true }
        } finally {
            Stop-TestServer $server
        }
    }
} finally {
    [Console]::OutputEncoding = $oldEncoding
    Remove-TestHome $h
}
if ($failed) { exit 1 }
