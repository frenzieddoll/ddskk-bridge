# Dot-sourced by tests/*.ps1. Creates a throwaway HOME with ~/.ddskk-ime/
# (the Windows counterpart of test-home.sh).
#   . "$PSScriptRoot\test-home.ps1"
#   $TestHome = New-TestHome $Root $DdskkDir [$Jisyo]
#   ...
#   Remove-TestHome $TestHome
#
# Keep this file ASCII: Windows PowerShell 5.1 reads BOM-less UTF-8 as the
# ANSI code page.
#
# DDSKK is copied, not linked: Remove-Item -Recurse in Windows PowerShell 5.1
# may delete the contents of a junction's target.

$ErrorActionPreference = 'Stop'

function New-TestHome([string]$Root, [string]$DdskkDir, [string]$Jisyo = '') {
    $testHome = Join-Path ([IO.Path]::GetTempPath()) ('ddskk-ime-test-' + [guid]::NewGuid())
    $base = Join-Path $testHome '.ddskk-ime'
    # No .ddskk-ime\user: the server settings must create it (first start).
    New-Item -ItemType Directory -Path $base | Out-Null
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
        & emacs -Q --batch -l (Join-Path $Root 'tests\convert-jisyo.el') `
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
