# Build the ddskk-bridge installer (setup.exe): the TSF DLLs (64- and
# 32-bit), the launcher, the Emacs Lisp files, DDSKK, the SKK dictionaries and a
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
$DictUrl = "https://raw.githubusercontent.com/skk-dev/dict/$DictCommit"
# The main dictionaries and what DDSKK's skk-get offers. Left out:
# mazegaki, for skk-mazegaki, which DDSKK does not include. setup.exe lets
# the user choose (ddskk-bridge.iss lists them too). Before adding one,
# check its license, and what the Lisp in it does: DDSKK runs it.
$Dictionaries = @(
    @{ Path = 'SKK-JISYO.L'
       Sha256 = 'c791f578d1b4040fce282db29bc22b2cc7ea46f83e269fab2e0fa779e2967e40'
       License = 'GPL-2.0-or-later' },
    @{ Path = 'SKK-JISYO.ML'
       Sha256 = 'c171229dd49c1c48a3be4e245d767b1c6580c16d8406a3652483429e9beaad98'
       License = 'GPL-2.0-or-later' },
    @{ Path = 'SKK-JISYO.M'
       Sha256 = 'b7758c1d8f89ee3dd98a059542ac5c4db076a818c64cc0bec13ad92a71ba925f'
       License = 'GPL-2.0-or-later' },
    @{ Path = 'SKK-JISYO.S'
       Sha256 = '9899d5a204bfd5e84d4bf3d52d52bcea724dadea7f5b416f2712a65411cb9285'
       License = 'GPL-2.0-or-later' },
    @{ Path = 'SKK-JISYO.lisp'
       Sha256 = '2302f15c96e8ee9348c5ace2a39cc15e95bc926b9b37d5c90f90f3ec944ef451'
       License = 'GPL-2.0-or-later' },
    @{ Path = 'SKK-JISYO.jinmei'
       Sha256 = '4da9ae6277170f9a3a493cfa1b529442a97585b648dddb0e6c4e4090f32c8224'
       License = 'GPL-2.0-or-later' },
    @{ Path = 'SKK-JISYO.fullname'
       Sha256 = 'b034502fe69b91aee8e68d93d82558136856ec6a4d8f2e92d153a6284363a8b3'
       License = 'GPL-2.0-or-later' },
    @{ Path = 'SKK-JISYO.propernoun'
       Sha256 = '1522693c2c7a009e159aed06c4d1d5ed07c7616903a53a947f505e96cc9db428'
       License = 'GPL-2.0-or-later' },
    @{ Path = 'SKK-JISYO.geo'
       Sha256 = '02499290a221703678e0bd07803980b6bcf8481149dc1f982f7ab512b327d078'
       License = 'GPL-2.0-or-later' },
    @{ Path = 'SKK-JISYO.station'
       Sha256 = '000708bf1b678c4b5365ebfa0415bfe72d29c0d7cdcca908880d2207fe4c34be'
       License = 'GPL-2.0-or-later' },
    @{ Path = 'SKK-JISYO.okinawa'
       Sha256 = '88faa23b60bb2ad56aff6a68b5827f783f27af78f8851ab90b33aca5fc239dfd'
       License = 'public domain' },
    @{ Path = 'SKK-JISYO.law'
       Sha256 = '11c674dfc8b106d12ba216e07fb8762e7d89df15a81fa79cc8e48984a6af03be'
       License = 'GPL-2.0-or-later' },
    @{ Path = 'SKK-JISYO.assoc'
       Sha256 = '251b607fcd345f438e112b2ec4f77835f4fbe728864af4dcaf8df3a5ba552b5d'
       License = 'GPL-2.0-or-later' },
    @{ Path = 'SKK-JISYO.pubdic+'
       Sha256 = '370238ae98bc2b8d8767281b9ada19f919cc87bd9b8a9209df2ac8cbb7440cc6'
       License = 'Pubdic+ license (permissive; see the file)' },
    @{ Path = 'SKK-JISYO.edict'
       Sha256 = '918635d016c958819a220d29d10440233d6ca3e3c6d225a30dc6cabd01b63cef'
       License = 'CC BY-SA 3.0, (C) EDRG; see the file' },
    @{ Path = 'zipcode/SKK-JISYO.zipcode'
       Sha256 = '0bffb758f22e4f0fbaa1f9cdcc0b623991ffae343ade26c0eafe93af958b99c4'
       License = 'public domain' },
    @{ Path = 'zipcode/SKK-JISYO.office.zipcode'
       Sha256 = '1d971b00163564565a659ac2335a9da410e8353f5ce3d81f3421d586046a24c1'
       License = 'public domain' },
    @{ Path = 'SKK-JISYO.JIS2'
       Sha256 = '3efd0c7b6fdbd2b8e1102863fff7537995e3982339164f28d7b98f1ffff9fa44'
       License = 'GPL-2.0-or-later' },
    @{ Path = 'SKK-JISYO.JIS2004'
       Sha256 = '5c90675fbacfd4046a44ae807cb47b1acaafff61be65c5c3372dadee2790fc13'
       License = 'GPL-2.0-or-later' },
    @{ Path = 'SKK-JISYO.JIS3_4'
       Sha256 = '356f6be023a19b8d9e0dc190ea69ba2ff49bbd149521d05db0b125debaa6a183'
       License = 'GPL-2.0-or-later' },
    @{ Path = 'SKK-JISYO.itaiji'
       Sha256 = '14999937504eac810742bcc6cc1f8f2adfb9fcbe90118f497d680848fd5b0f89'
       License = 'public domain' }
)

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
foreach ($d in $Dictionaries) {
    $d.Name = Split-Path $d.Path -Leaf
    $d.File = Join-Path $Cache "$($d.Name)-$($DictCommit.Substring(0, 8))"
    Get-Checked @("$DictUrl/$($d.Path)") $d.Sha256 $d.File
}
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
foreach ($d in $Dictionaries) {
    Copy-Item -LiteralPath $d.File -Destination (Join-Path $Stage "dict\$($d.Name)")
}
# ddskk-bridge's own: the IME's commands (lisp\ddskk-bridge-commands.el).
Copy-Item -LiteralPath (Join-Path $Root 'dict\SKK-JISYO.bridge') -Destination (Join-Path $Stage 'dict')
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

SKK dictionaries (dict\; the ones chosen at installation), unchanged from
skk-dev/dict commit $DictCommit
  Each file starts with its copyright notice and terms.
$(($Dictionaries | ForEach-Object { "  $($_.Name): $($_.License)`r`n    $DictUrl/$($_.Path)`r`n    SHA-256 $($_.Sha256)" }) -join "`r`n")
  SKK-JISYO.bridge is not one of them: it is part of ddskk-bridge.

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
