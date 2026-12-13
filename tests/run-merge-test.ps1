# End-to-end test of `ddskk-bridge-server --merge-jisyo FILE` on Windows.
#   powershell -ExecutionPolicy Bypass -File tests\run-merge-test.ps1 DDSKK_DIR [-Emacs PATH]
#
# Runs a separate launcher (its own pipe, test HOME and LOCALAPPDATA, see
# test-server.ps1) the way it runs from logon: without --foreground, so
# that --merge-jisyo first has it start Emacs. The personal dictionary is
# UTF-8 with CRLF (as ddskk-bridge used to write it on Windows), the merged
# one EUC-JP with CRLF (as copied from Linux). Afterwards the personal
# dictionary must be tests\fixtures\merge-expected.jisyo, byte for byte
# (UTF-8, LF), with a backup of the original next to it; merging again
# adds nothing.
#
# Keep this file ASCII: Windows PowerShell 5.1 reads BOM-less UTF-8 as the
# ANSI code page.
param(
    [Parameter(Mandatory = $true)][string]$DdskkDir,
    [string]$Emacs = 'emacs'
)
$ErrorActionPreference = 'Stop'
$Root = Split-Path $PSScriptRoot -Parent
# The launcher starts Emacs: a relative path must not depend on its directory.
if (Test-Path -LiteralPath $Emacs) { $Emacs = (Resolve-Path -LiteralPath $Emacs).Path }
. "$PSScriptRoot\test-home.ps1"

Push-Location $Root
try {
    cmd /c "cargo build -q --release -p ddskk-bridge-launcher 2>&1"
    if ($LASTEXITCODE -ne 0) { throw 'build failed' }
    $meta = & cargo metadata -q --format-version 1 --no-deps | ConvertFrom-Json
} finally {
    Pop-Location
}
$launcher = Join-Path $meta.target_directory 'release\ddskk-bridge-server.exe'
$fixtures = Join-Path $Root 'tests\fixtures'
$utf8 = New-Object System.Text.UTF8Encoding $false

function Write-Dict([string]$From, [string]$To, [System.Text.Encoding]$Encoding) {
    # The checkout may have CRLF (core.autocrlf); start from LF.
    $text = ([IO.File]::ReadAllText($From, $utf8) -replace "`r", '') -replace "`n", "`r`n"
    [IO.File]::WriteAllBytes($To, $Encoding.GetBytes($text))
}

# Run --merge-jisyo with standard output redirected (no message box).
function Invoke-Merge([string]$File) {
    $out = Join-Path $h 'merge-out.txt'
    $p = Start-Process -FilePath $launcher -ArgumentList @('--merge-jisyo', "`"$File`"") `
        -RedirectStandardOutput $out -RedirectStandardError (Join-Path $h 'merge-err.txt') `
        -Wait -PassThru -NoNewWindow
    $text = [IO.File]::ReadAllText($out, $utf8) + [IO.File]::ReadAllText((Join-Path $h 'merge-err.txt'), $utf8)
    Write-Host $text
    if ($p.ExitCode -ne 0) { throw "--merge-jisyo failed (exit code $($p.ExitCode))" }
    return $text
}

function Assert-Bytes([string]$Path, [byte[]]$Expected) {
    $actual = [IO.File]::ReadAllBytes($Path)
    if ([Convert]::ToBase64String($actual) -ne [Convert]::ToBase64String($Expected)) {
        Write-Host ([IO.File]::ReadAllText($Path, $utf8))
        throw "$Path is not as expected"
    }
}

$h = New-TestHome $Root (Resolve-Path $DdskkDir).Path '' $Emacs
$saved = @{ HOME = $env:HOME; LOCALAPPDATA = $env:LOCALAPPDATA }
$server = $null
$failed = $false
try {
    $env:HOME = $h
    $env:LOCALAPPDATA = Join-Path $h 'localappdata'
    $env:DDSKK_BRIDGE_LISP = Join-Path $Root 'lisp'
    $env:DDSKK_BRIDGE_EMACS = $Emacs
    $env:DDSKK_BRIDGE_PIPE = '\\.\pipe\ddskk-bridge-test-' + [guid]::NewGuid()

    $userDir = Join-Path $h '.ddskk-bridge\user'
    $jisyo = Join-Path $userDir 'jisyo'
    $theirs = Join-Path $h 'jisyo-from-linux'
    Write-Dict (Join-Path $fixtures 'merge-mine.jisyo') $jisyo $utf8
    Write-Dict (Join-Path $fixtures 'merge-theirs.jisyo') $theirs ([Text.Encoding]::GetEncoding(51932))

    $server = Start-Process -FilePath $launcher -PassThru
    $deadline = (Get-Date).AddSeconds(10)
    while (-not ([IO.Directory]::GetFiles('\\.\pipe\') -contains $env:DDSKK_BRIDGE_PIPE)) {
        if ((Get-Date) -gt $deadline -or $server.HasExited) { throw 'the launcher did not start' }
        Start-Sleep -Milliseconds 100
    }

    $text = Invoke-Merge $theirs
    if ($text -notmatch ': 1\r?\n.*: 4') { throw 'unexpected counts (want 1 entry, 4 candidates)' }
    $expected = $utf8.GetBytes(([IO.File]::ReadAllText((Join-Path $fixtures 'merge-expected.jisyo'), $utf8) -replace "`r", ''))
    Assert-Bytes $jisyo $expected
    $backups = @(Get-ChildItem -LiteralPath $userDir -Filter 'jisyo.*.bak')
    # One backup from the CRLF-to-LF rewrite, one from before the merge.
    if ($backups.Count -ne 2) { throw "want 2 backups, got $($backups.Count)" }
    Write-Host 'ok    merge: EUC-JP CRLF into UTF-8 CRLF'

    $text = Invoke-Merge $theirs
    if ($text -notmatch ': 0\r?\n.*: 0') { throw 'merging again added something' }
    Assert-Bytes $jisyo $expected
    $backups = @(Get-ChildItem -LiteralPath $userDir -Filter 'jisyo.*.bak')
    if ($backups.Count -ne 2) { throw "merging nothing left a backup" }
    Write-Host 'ok    merge: again, nothing new'

    $p = Start-Process -FilePath $launcher -ArgumentList @('--merge-jisyo', "`"$h\missing`"") `
        -RedirectStandardOutput (Join-Path $h 'merge-out.txt') `
        -RedirectStandardError (Join-Path $h 'merge-err.txt') -Wait -PassThru -NoNewWindow
    if ($p.ExitCode -eq 0) { throw 'a missing file was merged' }
    Write-Host 'ok    merge: missing file fails'
} catch {
    Write-Host "FAIL  $_"
    Get-Content (Join-Path $env:LOCALAPPDATA 'ddskk-bridge\emacs.log') -ErrorAction SilentlyContinue
    $failed = $true
} finally {
    # Without --foreground Emacs is in the launcher's job: it goes too.
    if ($server -and -not $server.HasExited) { Stop-Process -Id $server.Id -Force }
    Start-Sleep -Milliseconds 500
    $env:HOME = $saved.HOME
    $env:LOCALAPPDATA = $saved.LOCALAPPDATA
    Remove-Item Env:DDSKK_BRIDGE_LISP, Env:DDSKK_BRIDGE_EMACS, Env:DDSKK_BRIDGE_PIPE -ErrorAction SilentlyContinue
    Remove-TestHome $h
}
if ($failed) { exit 1 }
