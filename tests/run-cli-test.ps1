# End-to-end test on Windows: Rust CLI -> Emacs server -> DDSKK.
# Same as tests/run-cli-test.sh.
#   powershell -ExecutionPolicy Bypass -File tests\run-cli-test.ps1 DDSKK_DIR
# Needs the MSVC build tools (cargo build) and emacs on PATH.
param([Parameter(Mandatory = $true)][string]$DdskkDir)
. "$PSScriptRoot\test-home.ps1"
$Root = Split-Path $PSScriptRoot -Parent

Push-Location $Root
try {
    # Build before changing HOME (cargo and rustup use it).
    & cargo build -q -p ddskk-ime-cli
    if ($LASTEXITCODE -ne 0) { throw 'cargo build failed' }
    $meta = & cargo metadata -q --format-version 1 --no-deps | ConvertFrom-Json
} finally {
    Pop-Location
}
$cli = Join-Path $meta.target_directory 'debug\ddskk-cli.exe'

# Expected outputs are written with escapes so that this file stays ASCII
# (Windows PowerShell 5.1 reads BOM-less UTF-8 as the ANSI code page).
function U([string]$s) { [regex]::Unescape($s) }
$cases = @(
    @('abc', 'document: "abc"  preedit: ""'),
    @('C-j Kanji SPC RET', (U 'document: "\u6F22\u5B57"  preedit: ""')),
    @('C-j KiNInaru', (U 'document: "\u6C17\u306B\u306A\u308B"  preedit: ""')),
    @('C-j Kanji SPC', (U 'document: ""  preedit: "\u25BC\u6F22\u5B57"')),
    @('C-j kalla C-l ok RET', (U 'document: "\u304B\u3063\u3042ok\\n"  preedit: ""')),
    @('C-j Kanji <left> <left> <delete>', (U 'document: ""  preedit: "\u25BD\u304B\u3058"')),
    @('C-j Kanji SPC <left> <up>', (U 'document: ""  preedit: "\u25BC\u6F22\u5B57"')),
    @('C-j Kanji SPC <escape>', (U 'document: ""  preedit: "\u25BD\u304B\u3093\u3058"')),
    @('C-j Hoge SPC SPC C-l abc <left> <home> <delete>', (U 'document: ""  preedit: "\u25BC\u30DB\u30B2"  registration: [\u8F9E\u66F8\u767B\u9332] \u307B\u3052: |bc')),
    @('C-j Kanji SPC SPC SPC SPC SPC', (U 'document: ""  preedit: "\u25BC"  list: A:\u5BDB\u6CBB S:\u839E\u723E D:\u5B8C\u723E F:\u5B8C\u6CBB J:\u5B98\u5BFA K:\u63DB\u5B57 L:\u51A0\u8F9E [rest 1+]')),
    # Selecting from the list teaches the dictionary: keep this last.
    @('C-j Kanji SPC SPC SPC SPC SPC d', (U 'document: "\u5B8C\u723E"  preedit: ""')),
    @('C-j Hoge SPC SPC Kanji SPC', (U 'document: ""  preedit: "\u25BC\u30DB\u30B2"  registration: [\u8F9E\u66F8\u767B\u9332] \u307B\u3052: \u25BC\u6F22\u5B57|')),
    @('C-j Hoge SPC SPC Kanji SPC RET', (U 'document: "\u6F22\u5B57"  preedit: ""'))
)

$TestHome = New-TestHome $Root (Resolve-Path $DdskkDir).Path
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
        $out = & $cli --lisp-dir (Join-Path $Root 'lisp') $keys 2>$null | Select-Object -Last 1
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
        $out = & $cli --lisp-dir (Join-Path $Root 'lisp') --check-routing $keys 2>&1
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
