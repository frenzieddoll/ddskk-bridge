# End-to-end test on Windows: Rust CLI -> Emacs server -> DDSKK.
# Same as tests/run-cli-test.sh.
#   powershell -ExecutionPolicy Bypass -File tests\run-cli-test.ps1 DDSKK_DIR [-Emacs PATH] [-Dump]
# Needs the MSVC build tools (cargo build) and emacs on PATH (or -Emacs).
# -Dump makes a pdmp as the installer does (lisp\ddskk-bridge-dump.el), in
# another HOME, and starts Emacs from it.
param(
    [Parameter(Mandatory = $true)][string]$DdskkDir,
    [string]$Emacs = 'emacs',
    [switch]$Dump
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
function Read-Cases([string]$Name) {
    Get-Content -LiteralPath (Join-Path $Root "tests\fixtures\$Name") -Encoding UTF8 |
        Where-Object { $_ -and -not $_.StartsWith('#') } |
        ForEach-Object { , ($_ -split "`t", 2) }
}

$TestHome = New-TestHome $Root (Resolve-Path $DdskkDir).Path '' $Emacs
# From here on, native commands write to stderr; with 'Stop', Windows
# PowerShell 5.1 would treat each such line as a terminating error.
$ErrorActionPreference = 'Continue'
$oldHome = $env:HOME
$oldEncoding = [Console]::OutputEncoding
$failures = 0
$dumpArgs = @()
$dumpHome = $null
try {
    if ($Dump) {
        $dumpHome = New-TestHome $Root (Resolve-Path $DdskkDir).Path '' $Emacs
        $pdmp = Join-Path $TestHome 'test.pdmp'
        $env:HOME = $dumpHome
        $log = & $Emacs -Q --batch -L (Join-Path $Root 'lisp') -l ddskk-bridge-dump -f ddskk-bridge-dump $pdmp 2>&1
        if ($LASTEXITCODE -ne 0) { $log; throw 'cannot make the pdmp' }
        # Nothing of the user's is made in the HOME of the dump.
        if (Test-Path -LiteralPath (Join-Path $dumpHome '.ddskk-bridge\user\jisyo')) {
            throw 'the dump made a personal dictionary'
        }
        $dumpArgs = @('--dump-file', $pdmp)
    }
    $env:HOME = $TestHome
    [Console]::OutputEncoding = [Text.Encoding]::UTF8
    $sets = @(@('e2e-cases.txt', 'routing-sequences.txt'),
              @('keys-cases.txt', 'keys-routing-sequences.txt'))
    foreach ($set in $sets) {
        if ($set[0] -eq 'keys-cases.txt') {
            # The personal settings change the keys the IME takes.
            $init = Join-Path $TestHome '.ddskk-bridge\user\init.el'
            $more = [IO.File]::ReadAllText((Join-Path $Root 'tests\fixtures\keys-init.el'))
            [IO.File]::AppendAllText($init, $more)
        }
        foreach ($case in (Read-Cases $set[0])) {
            $keys, $expected = $case
            $out = & $cli --emacs $Emacs --lisp-dir (Join-Path $Root 'lisp') @dumpArgs ($keys -replace '\\$', '\\') 2>$null | Select-Object -Last 1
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
        $sequences = Get-Content (Join-Path $Root "tests\fixtures\$($set[1])") |
            Where-Object { $_ }
        foreach ($keys in $sequences) {
            $out = & $cli --emacs $Emacs --lisp-dir (Join-Path $Root 'lisp') @dumpArgs --check-routing $keys 2>&1
            if ($LASTEXITCODE -eq 0) {
                Write-Output "ok    routing: $keys"
            } else {
                Write-Output "FAIL  routing: $keys"
                $out | Select-String -Pattern 'MISMATCH|ddskk-cli:' | ForEach-Object { "  $_" }
                $failures++
            }
        }
    }
    # DDSKK's features that need settings: new personal settings and
    # dictionary for each (see the comment in features-cases.txt).
    $base = Join-Path $TestHome '.ddskk-bridge'
    $utf8 = New-Object Text.UTF8Encoding $false
    foreach ($line in [IO.File]::ReadAllLines((Join-Path $Root 'tests\fixtures\features-cases.txt'))) {
        if (-not $line -or $line.StartsWith('#')) { continue }
        if ($line.StartsWith('[')) {
            Write-Output $line
            $clipboard = ''
            foreach ($d in 'user', 'jisyo') {
                $dir = Join-Path $base $d
                if (Test-Path -LiteralPath $dir) { Remove-Item -LiteralPath $dir -Recurse -Force }
                New-Item -ItemType Directory -Path $dir | Out-Null
            }
            [IO.File]::WriteAllText((Join-Path $base 'user\init.el'), ";;; -*- lexical-binding: t; -*-`n", $utf8)
        } elseif ($line -match '^clipboard: (.*)$') {
            $clipboard = $Matches[1] -replace '\\r', "`r" -replace '\\n', "`n"
        } elseif ($line -match '^(init|jisyo|extra): (.*)$') {
            $file = @{ init = 'user\init.el'; jisyo = 'user\jisyo'; extra = 'jisyo\extra' }[$Matches[1]]
            [IO.File]::AppendAllText((Join-Path $base $file), $Matches[2] + "`n", $utf8)
        } else {
            $keys, $expected = $line -split "`t", 2
            $clipArgs = if ($clipboard) { @('--clipboard', "`"$clipboard`"") } else { @() }
            $out = & $cli --emacs $Emacs --lisp-dir (Join-Path $Root 'lisp') @dumpArgs @clipArgs ($keys -replace '\\$', '\\') 2>$null | Select-Object -Last 1
            if ($out -eq $expected) {
                Write-Output "ok    $keys"
            } else {
                Write-Output "FAIL  $keys"
                Write-Output "  expected: $expected"
                Write-Output "  actual:   $out"
                $failures++
            }
        }
    }
} finally {
    $env:HOME = $oldHome
    [Console]::OutputEncoding = $oldEncoding
    Remove-TestHome $TestHome
    if ($dumpHome) { Remove-TestHome $dumpHome }
}
if ($failures -ne 0) { exit 1 }
