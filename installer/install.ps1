# Install or uninstall ddskk-bridge: the TSF DLL, the launcher
# (ddskk-bridge-server.exe) and the Emacs Lisp files.
#
# Build first, as your normal user (not elevated):
#   cargo build --release -p ddskk-bridge-tsf -p ddskk-bridge-launcher
#   cargo build --release --target i686-pc-windows-msvc -p ddskk-bridge-tsf
# The second DLL is the 32-bit one, for 32-bit applications: a process
# loads only DLLs of its own bitness. Both are registered under the same
# CLSID (the 32-bit one in the registry's 32-bit view).
# Then, from an elevated PowerShell in the repository:
#   powershell -ExecutionPolicy Bypass -File installer\install.ps1
#   powershell -ExecutionPolicy Bypass -File installer\install.ps1 -Uninstall
#
# Files go to "C:\Program Files\ddskk-bridge" (readable from sandboxed apps).
# The DLLs are copied under a new name on every install: applications that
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
    [string]$BuildDir = '',
    # Directory with the built 32-bit DLL. Default:
    # target\i686-pc-windows-msvc\release of this workspace.
    [string]$BuildDir32 = ''
)
$ErrorActionPreference = 'Stop'

$principal = New-Object Security.Principal.WindowsPrincipal(
    [Security.Principal.WindowsIdentity]::GetCurrent())
if (-not $principal.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this script from an elevated PowerShell (Run as administrator).'
}

$Root = Split-Path $PSScriptRoot -Parent
$InstallDir = Join-Path $env:ProgramFiles 'ddskk-bridge'
$Pattern = 'ddskk_bridge_tsf*.dll'
# One entry per bitness: the installed name's prefix and the regsvr32
# that loads that DLL (SysWOW64 holds the 32-bit one). The 64-bit DLL is
# registered last: the TSF profile records the path of the DLL that
# registered it.
$Arches = @(
    @{ Name = 'x86'; Prefix = 'ddskk_bridge_tsf32-'; Regsvr32 = "$env:SystemRoot\SysWOW64\regsvr32.exe" },
    @{ Name = 'x64'; Prefix = 'ddskk_bridge_tsf-'; Regsvr32 = "$env:SystemRoot\System32\regsvr32.exe" }
)
$Launcher = Join-Path $InstallDir 'ddskk-bridge-server.exe'
$LispDir = Join-Path $InstallDir 'lisp'
$RunKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Run'
$RunName = 'ddskk-bridge-server'
# CLSID_TEXT_SERVICE in crates/windows-tsf/src/tip/mod.rs.
$TipClsid = '{F496280C-36C8-4EEB-8559-173078E759E5}'

function Invoke-Regsvr32([string]$Regsvr32, [string[]]$Arguments) {
    $p = Start-Process -FilePath $Regsvr32 -ArgumentList $Arguments -Wait -PassThru
    if ($p.ExitCode -ne 0) {
        throw "$Regsvr32 $($Arguments -join ' ') failed (exit code $($p.ExitCode))"
    }
}

# Installed DLL copies, newest first; with $Prefix, only those of one
# bitness.
function Get-InstalledCopies([string]$Prefix = '') {
    if (Test-Path -LiteralPath $InstallDir) {
        $filter = if ($Prefix) { "$Prefix*.dll" } else { $Pattern }
        Get-ChildItem -LiteralPath $InstallDir -Filter $filter |
            Sort-Object LastWriteTime -Descending
    }
}

# Delete DLL copies except those in $Keep; report the ones still in use.
function Remove-OldCopies([string[]]$Keep = @()) {
    foreach ($f in Get-InstalledCopies) {
        if ($Keep -contains $f.FullName) { continue }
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
function Show-StaleUsers([string[]]$Current) {
    $currentNames = @($Current | ForEach-Object { Split-Path $_ -Leaf })
    # Get-Process from this 64-bit PowerShell lists the modules of 32-bit
    # processes too.
    $stale = foreach ($p in Get-Process) {
        try {
            foreach ($m in $p.Modules) {
                if ($m.ModuleName -like $Pattern -and $currentNames -notcontains $m.ModuleName) {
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
    $running = @(Get-Process -Name 'ddskk-bridge-server' -ErrorAction SilentlyContinue)
    if ($running.Count -gt 0) {
        $running | Stop-Process -Force
        $running | Wait-Process -Timeout 10 -ErrorAction SilentlyContinue
        Write-Host 'Stopped the running launcher (and its Emacs).'
    }
}

if ($Uninstall) {
    Stop-Launcher
    Remove-ItemProperty -Path $RunKey -Name $RunName -ErrorAction SilentlyContinue
    foreach ($a in $Arches) {
        $copies = @(Get-InstalledCopies $a.Prefix)
        if ($copies.Count -gt 0) {
            # Every copy of a bitness has the same CLSID; unregistering one
            # removes that bitness's registration.
            Invoke-Regsvr32 $a.Regsvr32 @('/s', '/u', "`"$($copies[0].FullName)`"")
            Write-Host "Unregistered DDSKK Bridge ($($a.Name))."
        }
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
    if (-not $BuildDir32) {
        $BuildDir32 = Join-Path $meta.target_directory 'i686-pc-windows-msvc\release'
    }
}
if (-not $BuildDir32) {
    throw 'With -BuildDir, also give -BuildDir32 (the directory of the 32-bit DLL).'
}
$Exe = Join-Path $BuildDir 'ddskk-bridge-server.exe'
$Arches[0].Dll = Join-Path $BuildDir32 'ddskk_bridge_tsf.dll'
$Arches[1].Dll = Join-Path $BuildDir 'ddskk_bridge_tsf.dll'
foreach ($f in @($Exe) + @($Arches | ForEach-Object { $_.Dll })) {
    if (-not (Test-Path -LiteralPath $f)) {
        throw "Not found: $f (build with the commands at the top of $PSCommandPath)"
    }
}

Stop-Launcher
New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
New-Item -ItemType Directory -Force -Path $LispDir | Out-Null
Copy-Item -LiteralPath $Exe -Destination $Launcher -Force
Copy-Item -Path (Join-Path $Root 'lisp\*.el') -Destination $LispDir -Force
$stamp = Get-Date -Format 'yyyyMMddHHmmss'
$targets = foreach ($a in $Arches) {
    $target = Join-Path $InstallDir "$($a.Prefix)$stamp.dll"
    Copy-Item -LiteralPath $a.Dll -Destination $target
    Invoke-Regsvr32 $a.Regsvr32 @('/s', "`"$target`"")
    Write-Host "Registered DDSKK Bridge ($($a.Name)): $target"
    $target
}
Remove-OldCopies $targets
Show-StaleUsers $targets

Set-ItemProperty -Path $RunKey -Name $RunName -Value "`"$Launcher`""
# Explorer starts it unelevated, as the logged-on user.
Start-Process -FilePath "$env:SystemRoot\explorer.exe" -ArgumentList "`"$Launcher`""
Write-Host "Started $Launcher (also starts at logon)."
