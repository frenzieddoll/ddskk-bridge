# Install or uninstall the ddskk-ime TSF DLL (text input processor).
#
# Build first, as your normal user (not elevated):
#   cargo build --release -p ddskk-ime-tsf
# Then, from an elevated PowerShell in the repository:
#   powershell -ExecutionPolicy Bypass -File installer\install.ps1
#   powershell -ExecutionPolicy Bypass -File installer\install.ps1 -Uninstall
#
# The DLL is copied to "C:\Program Files\ddskk-ime" under a new name on
# every install: applications that use the IME keep the DLL they loaded
# open, so it cannot be overwritten. Older copies are deleted when no
# process uses them any more (otherwise on the next install/uninstall).
# Program Files is also readable from sandboxed (AppContainer) apps.
#
# Keep this file ASCII: Windows PowerShell 5.1 reads BOM-less UTF-8 as the
# ANSI code page.
param(
    [switch]$Uninstall,
    # The DLL to install. Default: target\release of this workspace.
    [string]$Dll = ''
)
$ErrorActionPreference = 'Stop'

$principal = New-Object Security.Principal.WindowsPrincipal(
    [Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this script from an elevated PowerShell (Run as administrator).'
}

$InstallDir = Join-Path $env:ProgramFiles 'ddskk-ime'
$Pattern = 'ddskk_ime_tsf*.dll'

function Invoke-Regsvr32([string[]]$Arguments) {
    $p = Start-Process -FilePath "$env:SystemRoot\System32\regsvr32.exe" `
        -ArgumentList $Arguments -Wait -PassThru
    if ($p.ExitCode -ne 0) {
        throw "regsvr32 $($Arguments -join ' ') failed (exit code $($p.ExitCode))"
    }
}

function Get-InstalledCopies {
    if (Test-Path -LiteralPath $InstallDir) {
        Get-ChildItem -LiteralPath $InstallDir -Filter $Pattern |
            Sort-Object LastWriteTime -Descending
    }
}

# Delete copies except $Keep; report the ones still in use.
function Remove-OldCopies([string]$Keep = '') {
    foreach ($f in Get-InstalledCopies) {
        if ($f.FullName -eq $Keep) { continue }
        try {
            Remove-Item -LiteralPath $f.FullName -Force
        } catch {
            Write-Host "In use, left for later: $($f.FullName)"
        }
    }
}

if ($Uninstall) {
    $copies = @(Get-InstalledCopies)
    if ($copies.Count -eq 0) {
        Write-Host "Nothing installed in $InstallDir"
        exit 0
    }
    # Every copy has the same CLSID; unregistering one removes the IME.
    Invoke-Regsvr32 @('/s', '/u', "`"$($copies[0].FullName)`"")
    Write-Host 'Unregistered DDSKK IME.'
    Remove-OldCopies
    if (-not (Get-InstalledCopies)) {
        Remove-Item -LiteralPath $InstallDir -Force -ErrorAction SilentlyContinue
    }
    exit 0
}

if (-not $Dll) {
    $root = Split-Path $PSScriptRoot -Parent
    Push-Location $root
    try {
        $meta = & cargo metadata -q --format-version 1 --no-deps | ConvertFrom-Json
    } finally {
        Pop-Location
    }
    $Dll = Join-Path $meta.target_directory 'release\ddskk_ime_tsf.dll'
}
if (-not (Test-Path -LiteralPath $Dll)) {
    throw "DLL not found: $Dll (build it with: cargo build --release -p ddskk-ime-tsf)"
}

New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
$stamp = Get-Date -Format 'yyyyMMddHHmmss'
$target = Join-Path $InstallDir "ddskk_ime_tsf-$stamp.dll"
Copy-Item -LiteralPath $Dll -Destination $target
Invoke-Regsvr32 @('/s', "`"$target`"")
Write-Host "Registered DDSKK IME: $target"
Remove-OldCopies $target
