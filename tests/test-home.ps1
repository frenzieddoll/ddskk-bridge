# Dot-sourced by tests/*.ps1. Creates a throwaway HOME with ~/.ddskk-bridge/
# (the Windows counterpart of test-home.sh).
#   . "$PSScriptRoot\test-home.ps1"
#   $TestHome = New-TestHome $Root $DdskkDir [$Jisyo] [$Emacs]
#   ...
#   Remove-TestHome $TestHome
#
# Keep this file ASCII: Windows PowerShell 5.1 reads BOM-less UTF-8 as the
# ANSI code page.
#
# DDSKK is copied, not linked: Remove-Item -Recurse in Windows PowerShell 5.1
# may delete the contents of a junction's target.

$ErrorActionPreference = 'Stop'

function New-TestHome([string]$Root, [string]$DdskkDir, [string]$Jisyo = '',
                      [string]$Emacs = 'emacs') {
    $testHome = Join-Path ([IO.Path]::GetTempPath()) ('ddskk-bridge-test-' + [guid]::NewGuid())
    $base = Join-Path $testHome '.ddskk-bridge'
    # Personal settings: the author's example (the tests rely on its
    # romaji rules). No user dictionary yet: the server settings make it.
    New-Item -ItemType Directory -Path (Join-Path $base 'user') | Out-Null
    Copy-Item -LiteralPath (Join-Path $Root 'examples\user-init.el') `
        -Destination (Join-Path $base 'user\init.el')
    $ddskk = Join-Path $base 'ddskk'
    New-Item -ItemType Directory -Path $ddskk | Out-Null
    Get-ChildItem -LiteralPath $DdskkDir -Force |
        Where-Object { $_.Name -ne '.git' } |
        Copy-Item -Destination $ddskk -Recurse
    $target = Join-Path $base 'SKK-JISYO.L'
    if ($Jisyo) {
        Copy-Item -LiteralPath $Jisyo -Destination $target
    } else {
        # No double quotes in native arguments: PowerShell 5.1 drops them.
        # 'Stop' would turn any stderr line of a native command into an error.
        $ErrorActionPreference = 'Continue'
        & $Emacs -Q --batch -l (Join-Path $Root 'tests\convert-jisyo.el') `
            (Join-Path $Root 'tests\fixtures\SKK-JISYO.test') $target 2>&1 | Out-Null
        if ($LASTEXITCODE -ne 0) { throw 'cannot convert the test dictionary' }
    }
    return $testHome
}

function Remove-TestHome([string]$TestHome) {
    if ($TestHome -and (Test-Path -LiteralPath $TestHome)) {
        Remove-Item -LiteralPath $TestHome -Recurse -Force
    }
}
