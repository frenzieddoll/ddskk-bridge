# Install or uninstall ddskk-ime: the TSF DLL, the launcher
# (ddskk-ime-server.exe) and the Emacs Lisp files.
#
# Build first, as your normal user (not elevated):
#   cargo build --release -p ddskk-ime-tsf -p ddskk-ime-launcher
# Then, from an elevated PowerShell in the repository:
#   powershell -ExecutionPolicy Bypass -File installer\install.ps1
#   powershell -ExecutionPolicy Bypass -File installer\install.ps1 -Uninstall
#
# Files go to "C:\Program Files\ddskk-ime" (readable from sandboxed apps).
# The DLL is copied under a new name on every install: applications that
# use the IME keep the DLL they loaded open, so it cannot be overwritten.
# Older copies are deleted when no process uses them any more (otherwise
# on the next install/uninstall).
#
# The launcher is started at logon (HKCU Run) and, after installing, right
# away through Explorer so that it runs as the normal (not elevated)
# user: applications must be able to signal it and read what it writes.
# Stopping the launcher also stops the Emacs it started.
#
# Keep this file ASCII: Windows PowerShell 5.1 reads BOM-less UTF-8 as the
# ANSI code page.
param(
    [switch]$Uninstall,
    # Directory with the built DLL and launcher. Default: target\release
    # of this workspace.
    [string]$BuildDir = ''
)
$ErrorActionPreference = 'Stop'

$principal = New-Object Security.Principal.WindowsPrincipal(
    [Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this script from an elevated PowerShell (Run as administrator).'
}

$Root = Split-Path $PSScriptRoot -Parent
$InstallDir = Join-Path $env:ProgramFiles 'ddskk-ime'
$Pattern = 'ddskk_ime_tsf*.dll'
$Launcher = Join-Path $InstallDir 'ddskk-ime-server.exe'
$LispDir = Join-Path $InstallDir 'lisp'
$RunKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$RunName = 'ddskk-ime-server'
# CLSID_TEXT_SERVICE in crates/windows-tsf/src/tip/mod.rs.
$TipClsid = '{F496280C-36C8-4EEB-8559-173078E759E5}'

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

# Delete DLL copies except $Keep; report the ones still in use.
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

# Tell which applications still run an older copy of the DLL: they keep
# the old behaviour until they are restarted (some, like browsers, keep
# running in the background after their windows are closed).
function Show-StaleUsers([string]$Current) {
    $currentName = Split-Path $Current -Leaf
    $stale = foreach ($p in Get-Process) {
        try {
            foreach ($m in $p.Modules) {
                if ($m.ModuleName -like $Pattern -and $m.ModuleName -ne $currentName) {
                    '{0} (pid {1})' -f $p.ProcessName, $p.Id
                    break
                }
            }
        } catch {
            # Processes we may not inspect.
        }
    }
    if ($stale) {
        Write-Host 'These applications still use an older DLL; quit them completely'
        Write-Host '(or sign out) to use the new one:'
        $stale | Sort-Object | ForEach-Object { Write-Host "  $_" }
    }
}

function Stop-Launcher {
    $running = @(Get-Process -Name 'ddskk-ime-server' -ErrorAction SilentlyContinue)
    if ($running.Count -gt 0) {
        $running | Stop-Process -Force
        $running | Wait-Process -Timeout 10 -ErrorAction SilentlyContinue
        Write-Host 'Stopped the running launcher (and its Emacs).'
    }
}

if ($Uninstall) {
    Stop-Launcher
    Remove-ItemProperty -Path $RunKey -Name $RunName -ErrorAction SilentlyContinue
    $copies = @(Get-InstalledCopies)
    if ($copies.Count -gt 0) {
        # Every copy has the same CLSID; unregistering one removes the IME.
        Invoke-Regsvr32 @('/s', '/u', "`"$($copies[0].FullName)`"")
        Write-Host 'Unregistered DDSKK IME.'
    }
    # TSF leaves the IME's emptied keys behind (and the per-user one it
    # made when the IME was turned on). Only our CLSID is touched.
    foreach ($key in @("HKLM:\SOFTWARE\Microsoft\CTF\TIP\$TipClsid",
                       "HKCU:\Software\Microsoft\CTF\TIP\$TipClsid")) {
        if (Test-Path -LiteralPath $key) {
            Remove-Item -LiteralPath $key -Recurse -Force
            Write-Host "Removed $key"
        }
    }
    Remove-OldCopies
    Remove-Item -LiteralPath $Launcher -Force -ErrorAction SilentlyContinue
    Remove-Item -LiteralPath $LispDir -Recurse -Force -ErrorAction SilentlyContinue
    if (-not (Get-ChildItem -LiteralPath $InstallDir -ErrorAction SilentlyContinue)) {
        Remove-Item -LiteralPath $InstallDir -Force -ErrorAction SilentlyContinue
    }
    exit 0
}

if (-not $BuildDir) {
    Push-Location $Root
    try {
        $meta = & cargo metadata -q --format-version 1 --no-deps | ConvertFrom-Json
    } finally {
        Pop-Location
    }
    $BuildDir = Join-Path $meta.target_directory 'release'
}
$Dll = Join-Path $BuildDir 'ddskk_ime_tsf.dll'
$Exe = Join-Path $BuildDir 'ddskk-ime-server.exe'
foreach ($f in @($Dll, $Exe)) {
    if (-not (Test-Path -LiteralPath $f)) {
        throw "Not found: $f (build with: cargo build --release -p ddskk-ime-tsf -p ddskk-ime-launcher)"
    }
}

Stop-Launcher
New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
New-Item -ItemType Directory -Force -Path $LispDir | Out-Null
Copy-Item -LiteralPath $Exe -Destination $Launcher -Force
Copy-Item -Path (Join-Path $Root 'lisp\*.el') -Destination $LispDir -Force
$stamp = Get-Date -Format 'yyyyMMddHHmmss'
$target = Join-Path $InstallDir "ddskk_ime_tsf-$stamp.dll"
Copy-Item -LiteralPath $Dll -Destination $target
Invoke-Regsvr32 @('/s', "`"$target`"")
Write-Host "Registered DDSKK IME: $target"
Remove-OldCopies $target
Show-StaleUsers $target

Set-ItemProperty -Path $RunKey -Name $RunName -Value "`"$Launcher`""
# Explorer starts it unelevated, as the logged-on user.
Start-Process -FilePath "$env:SystemRoot\explorer.exe" -ArgumentList "`"$Launcher`""
Write-Host "Started $Launcher (also starts at logon)."
