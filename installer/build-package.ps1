# Build the ddskk-bridge installer (setup.exe): the TSF DLLs (64- and
# 32-bit), the launcher, the Emacs Lisp files, DDSKK, SKK-JISYO.L and a
# trimmed copy of GNU Emacs for Windows, with their licenses.
#
# Usage (from the repository, as the normal user; needs git, the MSVC
# build tools and Inno Setup 6):
#   powershell -ExecutionPolicy Bypass -File installer\build-package.ps1 [-Iscc PATH] [-NoSetup] [-Sources]
#
# Output: target\package\stage (the installed tree) and
# target\package\ddskk-bridge-VERSION-setup.exe. Downloads are kept in
# target\package\cache and checked against the pinned hashes below.
# -NoSetup stops after the tree (no Inno Setup needed); tests can then
# run against it, e.g.
#   tests\run-cli-test.ps1 target\package\stage\ddskk -Emacs target\package\stage\emacs\bin\emacs.exe
# -Sources also puts the source archives of Emacs and its two DLLs (about
# 110 MB) in target\package\sources. They are attached to each release
# next to setup.exe (GPLv3 section 6d), so that the source stays available
# as long as the binaries do, whatever happens to other servers.
#
# Keep this file ASCII: Windows PowerShell 5.1 reads BOM-less UTF-8 as the
# ANSI code page.
param(
    [string]$Iscc = '',
    [switch]$NoSetup,
    [switch]$Sources
)
# Cmdlets stop on errors; native tools are judged by their exit code
# (Invoke-Native), not by what they write to stderr (with 'Stop',
# Windows PowerShell 5.1 would end the script at their first such line).
$ErrorActionPreference = 'Continue'
$PSDefaultParameterValues = @{ '*:ErrorAction' = 'Stop' }

# Pinned inputs. Update together with the plan (ddskk-windows-ime-plan.org).
$EmacsVersion = '31.1'
$EmacsUrl = "https://ftp.gnu.org/gnu/emacs/windows/emacs-31/emacs-$EmacsVersion.zip"
# GNU's mirror redirector first (ftp.gnu.org itself is often slow or
# unreachable); the hash makes any mirror as good as the original.
$EmacsUrls = @("https://ftpmirror.gnu.org/emacs/windows/emacs-31/emacs-$EmacsVersion.zip", $EmacsUrl)
$EmacsSha256 = '96a1018e9de877e77768ca884007f1a9df44889e9ae81ae3ca3d904b5681b8b6'
$DdskkRepo = 'https://github.com/skk-dev/ddskk.git'
$DdskkCommit = 'e8bf68b27021c29781dbfa6a8ef7b770565bdb5b'
$DictCommit = '0a164e6b990c5eb5b59eb7d8789f08865dc2f644'
$JisyoUrl = "https://raw.githubusercontent.com/skk-dev/dict/$DictCommit/SKK-JISYO.L"
$JisyoSha256 = 'c791f578d1b4040fce282db29bc22b2cc7ea46f83e269fab2e0fa779e2967e40'

# The source of what is bundled from the Emacs zip: Emacs itself and the
# MSYS2 packages its libgmp-10.dll and libwinpthread-1.dll come from.
# These must be the sources of the very same builds: when the Emacs zip
# changes, find the MSYS2 packages whose DLLs have the same hashes as the
# ones in the zip. GNU ships the same archives in
# emacs-31-deps-mingw-w64-src.zip (346 MB, so they are taken one by one).
$SourceArchives = @(
    @{ Name = "emacs-$EmacsVersion.tar.xz"
       Sha256 = '1da5790d9580c81932b5bf700633114468da7b3412d69faa767daebf974f4586'
       Urls = @("https://ftpmirror.gnu.org/emacs/emacs-$EmacsVersion.tar.xz",
                "https://ftp.gnu.org/gnu/emacs/emacs-$EmacsVersion.tar.xz") },
    @{ Name = 'mingw-w64-gmp-6.3.0-2.src.tar.zst'
       Sha256 = 'f288f944fd9609db220bcf6a8dd0703a5674eeb906ef35eb8485bb8192135994'
       Urls = @('https://repo.msys2.org/mingw/sources/mingw-w64-gmp-6.3.0-2.src.tar.zst') },
    @{ Name = 'mingw-w64-winpthreads-14.0.0.r59.g93753750c-1.src.tar.zst'
       Sha256 = '4ae09eacf72a2f8e869f1fb5f64ca4fd06bdf4a5d1f9ad23acc745c9f8b874e7'
       Urls = @('https://repo.msys2.org/mingw/sources/mingw-w64-winpthreads-14.0.0.r59.g93753750c-1.src.tar.zst') }
)

# What of Emacs ddskk-bridge needs (everything else is left out): emacs.exe
# without its debug information and the two DLLs it cannot start
# without; the dump (pdmp) and the natively compiled files it refers to;
# the byte-compiled Lisp of these directories; and the charset maps (the
# EUC-JP dictionary is decoded through them). The tests run against the
# result (see -NoSetup above).
# Besides what DDSKK itself needs, the directories after 'language' are
# for Lisp candidates and optional DDSKK features: calendar (dates,
# sunrise, moon phases, holidays) and calc for candidates that compute,
# leim\ja-dic for skk-search-ja-dic.
# The Lisp for the web and mail (url, net, mail, gnus) is left out on
# purpose: readings must not leave the PC, and DDSKK runs candidates
# that are Lisp, so ones from the network could run anything. Of net,
# only what open-network-stream needs is here, for a dictionary server on
# this PC (lisp\ddskk-bridge-network.el refuses others).
$EmacsDlls = @('libgmp-10.dll', 'libwinpthread-1.dll')
$EmacsLispDirs = @('.', 'emacs-lisp', 'international', 'language',
                   'calendar', 'calc', 'leim\ja-dic')
$EmacsLispFiles = @('net\network-stream.elc', 'net\nsm.elc', 'net\puny.elc')

$Root = Split-Path $PSScriptRoot -Parent

function Invoke-Native([string]$What) {
    if ($LASTEXITCODE -ne 0) { throw "$What failed (exit code $LASTEXITCODE)" }
}

function Get-Checked([string[]]$Urls, [string]$Sha256, [string]$Path) {
    if (-not (Test-Path -LiteralPath $Path)) {
        $tmp = "$Path.part"
        $ok = $false
        foreach ($url in $Urls) {
            Write-Host "Downloading $url"
            # curl.exe (Windows 10+): ftp.gnu.org refuses .NET's WebClient.
            & curl.exe -fsSL --retry 2 --connect-timeout 30 -o $tmp $url
            if ($LASTEXITCODE -eq 0) { $ok = $true; break }
        }
        if (-not $ok) { throw "Could not download $Path" }
        Move-Item -LiteralPath $tmp -Destination $Path -Force
    }
    $actual = (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLower()
    if ($actual -ne $Sha256) {
        throw "$Path has SHA-256 $actual, expected $Sha256 (delete it to download again)"
    }
}

function Copy-Dir([string]$From, [string]$To) {
    New-Item -ItemType Directory -Force -Path (Split-Path $To -Parent) | Out-Null
    Copy-Item -LiteralPath $From -Destination $To -Recurse -Force
}

Push-Location $Root
try {
    # --- Build ---
    cmd /c 'cargo build -q --release -p ddskk-bridge-tsf -p ddskk-bridge-launcher 2>&1'
    Invoke-Native 'cargo build (x64)'
    cmd /c 'cargo build -q --release --target i686-pc-windows-msvc -p ddskk-bridge-tsf 2>&1'
    Invoke-Native 'cargo build (x86)'
    $meta = & cargo metadata -q --format-version 1 --no-deps | ConvertFrom-Json
    Invoke-Native 'cargo metadata'
    $sysroot = (& rustc --print sysroot).Trim()
    Invoke-Native 'rustc --print sysroot'
} finally {
    Pop-Location
}
$Version = ($meta.packages | Where-Object { $_.name -eq 'ddskk-bridge-launcher' }).version
$release = Join-Path $meta.target_directory 'release'
$release32 = Join-Path $meta.target_directory 'i686-pc-windows-msvc\release'
$objcopy = Join-Path $sysroot 'lib\rustlib\x86_64-pc-windows-msvc\bin\llvm-objcopy.exe'
if (-not (Test-Path -LiteralPath $objcopy)) {
    throw "Not found: $objcopy (rustup component add llvm-tools)"
}

$Package = Join-Path $meta.target_directory 'package'
$Cache = Join-Path $Package 'cache'
# A fresh directory per run: files of an earlier run (or ones an
# application still holds open) never mix in.
$Stage = Join-Path $Package 'stage'
if (Test-Path -LiteralPath $Stage) { Remove-Item -LiteralPath $Stage -Recurse -Force }
New-Item -ItemType Directory -Force -Path $Cache, $Stage | Out-Null

# --- Inputs ---
$emacsZip = Join-Path $Cache "emacs-$EmacsVersion.zip"
Get-Checked $EmacsUrls $EmacsSha256 $emacsZip
$emacsFull = Join-Path $Cache "emacs-$EmacsVersion"
if (-not (Test-Path -LiteralPath (Join-Path $emacsFull 'bin\emacs.exe'))) {
    Write-Host "Extracting $emacsZip"
    New-Item -ItemType Directory -Force -Path $emacsFull | Out-Null
    # tar.exe (bsdtar, Windows 10+) is much faster than Expand-Archive.
    & tar.exe -xf $emacsZip -C $emacsFull
    Invoke-Native 'tar (Emacs)'
}
$jisyo = Join-Path $Cache "SKK-JISYO.L-$($DictCommit.Substring(0, 8))"
Get-Checked @($JisyoUrl) $JisyoSha256 $jisyo
$ddskkGit = Join-Path $Cache 'ddskk.git'
if (-not (Test-Path -LiteralPath $ddskkGit)) {
    & git init -q --bare $ddskkGit
    Invoke-Native 'git init'
}
# A commit id names its content, so this is as good as a hash check.
& git -C $ddskkGit cat-file -e "$DdskkCommit^{commit}" 2>$null
if ($LASTEXITCODE -ne 0) {
    & git -C $ddskkGit fetch -q --depth 1 $DdskkRepo $DdskkCommit
    Invoke-Native 'git fetch (DDSKK)'
}

if ($Sources) {
    # Fresh, so that a release never gets archives of an older Emacs.
    $sourcesDir = Join-Path $Package 'sources'
    if (Test-Path -LiteralPath $sourcesDir) { Remove-Item -LiteralPath $sourcesDir -Recurse -Force }
    New-Item -ItemType Directory -Force -Path $sourcesDir | Out-Null
    foreach ($a in $SourceArchives) {
        $path = Join-Path $Cache $a.Name
        Get-Checked $a.Urls $a.Sha256 $path
        Copy-Item -LiteralPath $path -Destination $sourcesDir
    }
}

# --- ddskk-bridge ---
$dlls = Join-Path $Stage 'bin'
New-Item -ItemType Directory -Force -Path $dlls | Out-Null
Copy-Item -LiteralPath (Join-Path $release 'ddskk-bridge-server.exe') -Destination $Stage
Copy-Item -LiteralPath (Join-Path $release 'ddskk_bridge_tsf.dll') -Destination (Join-Path $dlls 'ddskk_bridge_tsf64.dll')
Copy-Item -LiteralPath (Join-Path $release32 'ddskk_bridge_tsf.dll') -Destination (Join-Path $dlls 'ddskk_bridge_tsf32.dll')
# A fresh Windows has no Visual C++ Redistributable: the C runtime must be
# linked in (.cargo\config.toml), or regsvr32 cannot load the DLLs. The
# CI runners have the runtime installed, so check the imports here.
$objdump = Join-Path (Split-Path $objcopy -Parent) 'llvm-objdump.exe'
foreach ($bin in @((Join-Path $Stage 'ddskk-bridge-server.exe')) + (Get-ChildItem -LiteralPath $dlls -Filter '*.dll').FullName) {
    $imports = & $objdump -p $bin | Select-String 'DLL Name: (.*)' | ForEach-Object { $_.Matches[0].Groups[1].Value.Trim() }
    Invoke-Native "llvm-objdump ($bin)"
    $runtime = $imports | Where-Object { $_ -match '^(vcruntime|msvcp|api-ms-win-crt-)' }
    if ($runtime) { throw "$bin needs the Visual C++ runtime: $($runtime -join ', ')" }
}
New-Item -ItemType Directory -Force -Path (Join-Path $Stage 'lisp') | Out-Null
Copy-Item -Path (Join-Path $Root 'lisp\*.el') -Destination (Join-Path $Stage 'lisp')
New-Item -ItemType Directory -Force -Path (Join-Path $Stage 'dict') | Out-Null
Copy-Item -LiteralPath $jisyo -Destination (Join-Path $Stage 'dict\SKK-JISYO.L')
New-Item -ItemType Directory -Force -Path (Join-Path $Stage 'doc') | Out-Null
Copy-Item -LiteralPath (Join-Path $Root 'examples\user-init.el') -Destination (Join-Path $Stage 'doc\user-init-example.el')

# --- Emacs (trimmed) ---
$emacs = Join-Path $Stage 'emacs'
New-Item -ItemType Directory -Force -Path (Join-Path $emacs 'bin') | Out-Null
& $objcopy --strip-debug (Join-Path $emacsFull 'bin\emacs.exe') (Join-Path $emacs 'bin\emacs.exe')
Invoke-Native 'llvm-objcopy'
foreach ($dll in $EmacsDlls) {
    Copy-Item -LiteralPath (Join-Path $emacsFull "bin\$dll") -Destination (Join-Path $emacs 'bin')
}
$libexec = Get-ChildItem -Path (Join-Path $emacsFull "libexec\emacs\$EmacsVersion") -Directory | Select-Object -First 1
$pdmp = Get-ChildItem -LiteralPath $libexec.FullName -Filter 'emacs*.pdmp'
$pdmpDir = Join-Path $emacs "libexec\emacs\$EmacsVersion\$($libexec.Name)"
New-Item -ItemType Directory -Force -Path $pdmpDir | Out-Null
$pdmp | Copy-Item -Destination $pdmpDir
$eln = Get-ChildItem -Path (Join-Path $emacsFull "lib\emacs\$EmacsVersion\native-lisp") -Directory | Select-Object -First 1
Copy-Dir (Join-Path $eln.FullName 'preloaded') (Join-Path $emacs "lib\emacs\$EmacsVersion\native-lisp\$($eln.Name)\preloaded")
$share = "share\emacs\$EmacsVersion"
foreach ($dir in $EmacsLispDirs) {
    $to = Join-Path $emacs "$share\lisp\$dir"
    New-Item -ItemType Directory -Force -Path $to | Out-Null
    Copy-Item -Path (Join-Path $emacsFull "$share\lisp\$dir\*.elc") -Destination $to
}
foreach ($file in $EmacsLispFiles) {
    $to = Split-Path (Join-Path $emacs "$share\lisp\$file") -Parent
    New-Item -ItemType Directory -Force -Path $to | Out-Null
    Copy-Item -LiteralPath (Join-Path $emacsFull "$share\lisp\$file") -Destination $to
}
Copy-Item -LiteralPath (Join-Path $emacsFull "$share\lisp\subdirs.el") -Destination (Join-Path $emacs "$share\lisp")
Copy-Dir (Join-Path $emacsFull "$share\etc\charsets") (Join-Path $emacs "$share\etc\charsets")
Copy-Item -LiteralPath (Join-Path $emacsFull "$share\etc\COPYING") -Destination (Join-Path $emacs "$share\etc")

# --- DDSKK ---
$ddskk = Join-Path $Stage 'ddskk'
$archive = Join-Path $Package 'ddskk.tar'
& git -C $ddskkGit archive --format=tar -o $archive $DdskkCommit
Invoke-Native 'git archive (DDSKK)'
$ddskkAll = Join-Path $Package 'ddskk-src'
if (Test-Path -LiteralPath $ddskkAll) { Remove-Item -LiteralPath $ddskkAll -Recurse -Force }
New-Item -ItemType Directory -Force -Path $ddskkAll, $ddskk | Out-Null
& tar.exe -xf $archive -C $ddskkAll
Invoke-Native 'tar (DDSKK)'
Remove-Item -LiteralPath $archive
# The Lisp files are DDSKK itself (and their own source); the rest
# (manual, tutorial, build files) is not used by ddskk-bridge.
Copy-Item -Path (Join-Path $ddskkAll '*.el') -Destination $ddskk
Copy-Item -LiteralPath (Join-Path $ddskkAll 'LICENSE') -Destination $ddskk
Remove-Item -LiteralPath $ddskkAll -Recurse -Force
# Compiled with the full Emacs: optional DDSKK files may need libraries
# the trimmed one leaves out. Same Emacs version, so the .elc fit.
& (Join-Path $emacsFull 'bin\emacs.exe') -Q --batch -l (Join-Path $PSScriptRoot 'compile-ddskk.el') $ddskk 2>&1 |
    Where-Object { "$_" -match '^Not compiled|rror' } | ForEach-Object { Write-Host "$_" }
Invoke-Native 'compile DDSKK'

# --- Licenses and sources ---
$licenses = Join-Path $Stage 'licenses'
New-Item -ItemType Directory -Force -Path $licenses | Out-Null
Copy-Item -LiteralPath (Join-Path $Root 'LICENSE') -Destination (Join-Path $licenses 'ddskk-bridge-LICENSE.txt')
Copy-Item -LiteralPath (Join-Path $emacsFull "$share\etc\COPYING") -Destination (Join-Path $licenses 'Emacs-COPYING.txt')
Copy-Item -LiteralPath (Join-Path $ddskk 'LICENSE') -Destination (Join-Path $licenses 'DDSKK-LICENSE.txt')
# Licenses of the Rust crates compiled into the DLLs and the launcher.
Push-Location $Root
try {
    $full = & cargo metadata -q --format-version 1 --filter-platform x86_64-pc-windows-msvc | ConvertFrom-Json
    Invoke-Native 'cargo metadata (dependencies)'
} finally {
    Pop-Location
}
$crates = New-Object System.Collections.Generic.List[string]
foreach ($p in $full.packages | Sort-Object name, version) {
    if ($p.source -eq $null) { continue }  # our own crates
    $dir = Split-Path $p.manifest_path -Parent
    $files = Get-ChildItem -LiteralPath $dir -File |
        Where-Object { $_.Name -match '^(LICENSE|LICENCE|COPYING|NOTICE)' }
    $crates.Add("$($p.name) $($p.version): $($p.license)")
    foreach ($f in $files) {
        Copy-Item -LiteralPath $f.FullName -Destination (Join-Path $licenses "crate-$($p.name)-$($p.version)-$($f.Name).txt")
    }
}
$sourcesText = @"
ddskk-bridge $Version
https://github.com/frenzieddoll/ddskk-bridge (GPL-3.0-or-later)

This package contains the following free software. Each is
distributed under its own license (see the files in this folder).
Where the license asks for it (GPL), the complete corresponding
source code is available at the places below. The source archives of
GNU Emacs and the bundled libraries are attached to the same release
as setup.exe:
  https://github.com/frenzieddoll/ddskk-bridge/releases/tag/v$Version

GNU Emacs $EmacsVersion (GPL-3.0-or-later), from the official Windows build
  $EmacsUrl
  SHA-256 $EmacsSha256
  Only part of it is included (emacs\); nothing was changed except that
  the debug information was removed from emacs.exe.
  Source, and the sources of the bundled libraries (libgmp-10.dll and
  libwinpthread-1.dll, built by the MSYS2 project), with the places they
  were taken from:
$(($SourceArchives | ForEach-Object { "  $($_.Name)`r`n    $($_.Urls[-1])`r`n    SHA-256 $($_.Sha256)" }) -join "`r`n")

DDSKK (GPL-2.0-or-later), commit $DdskkCommit
  $DdskkRepo
  The Lisp files are included as source (ddskk\), with byte-compiled
  copies and a generated skk-autoloads.el.

SKK-JISYO.L (GPL-2.0-or-later), skk-dev/dict commit $DictCommit
  $JisyoUrl
  SHA-256 $JisyoSha256

Rust crates compiled into ddskk-bridge-server.exe and the TSF DLLs:
$(($crates | ForEach-Object { "  $_" }) -join "`r`n")
"@
Set-Content -LiteralPath (Join-Path $licenses 'SOURCES.txt') -Value $sourcesText -Encoding ASCII

$size = (Get-ChildItem -LiteralPath $Stage -Recurse -File | Measure-Object Length -Sum).Sum
Write-Host ("Staged ddskk-bridge {0} in {1} ({2:N1} MB)" -f $Version, $Stage, ($size / 1MB))
if ($NoSetup) { exit 0 }

# --- Installer ---
if (-not $Iscc) {
    $candidates = @(
        (Join-Path $env:LOCALAPPDATA 'Programs\Inno Setup 6\ISCC.exe'),
        (Join-Path ${env:ProgramFiles(x86)} 'Inno Setup 6\ISCC.exe'),
        (Join-Path $env:ProgramFiles 'Inno Setup 6\ISCC.exe')
    )
    $Iscc = $candidates | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if (-not $Iscc) { $Iscc = (Get-Command ISCC.exe -ErrorAction SilentlyContinue).Source }
    if (-not $Iscc) { throw 'Inno Setup 6 (ISCC.exe) not found; give -Iscc PATH or use -NoSetup' }
}
& $Iscc /Q "/DAppVersion=$Version" "/DStageDir=$Stage" "/O$Package" (Join-Path $PSScriptRoot 'ddskk-bridge.iss')
Invoke-Native 'ISCC'
Write-Host "Built $(Join-Path $Package "ddskk-bridge-$Version-setup.exe")"
