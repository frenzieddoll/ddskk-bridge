# Record the demo GIFs (and MP4s) of DDSKK Bridge on Windows, unattended.
#
# For each demo: makes a throwaway HOME with the demo settings
# (examples\user-init.el + examples\demo-init.el + the demo's own lines)
# and dictionary, starts a separate launcher and Emacs for it on its own
# pipe (like tests\test-server.ps1: the user's own server, settings and
# dictionaries are not touched), opens Notepad in that environment,
# records its window with ffmpeg while examples\demo-keys.ahk types the
# demo, then closes Notepad and the server and encodes a GIF and an MP4.
#
# Usage (from the repository root, as the normal user, with DDSKK Bridge
# installed and the default input method):
#   powershell -ExecutionPolicy Bypass -File examples\record-demos.ps1 [-Demo basic,calendar] [-OutDir DIR]
#       [-Width 960] [-Height 560] [-Zoom 10] [-Fps 15] [-Keep] [-List]
# Needs ffmpeg and AutoHotkey v1.1 on PATH (scoop install ffmpeg
# autohotkey). Close Notepad first: a new Notepad would open as a tab of
# the running one, which talks to the user's own server. Do not type or
# click while it runs: the keys go to the focused window. Turn on "Do
# not disturb" so that no notification is recorded.
#
# Keep this file ASCII: Windows PowerShell 5.1 reads BOM-less UTF-8 as the
# ANSI code page.
param(
    [string[]]$Demo = @(),
    [string]$OutDir = '',
    [int]$Width = 960,
    [int]$Height = 560,
    # Ctrl+Plus presses in Notepad (10% each).
    [int]$Zoom = 10,
    [int]$Fps = 15,
    # Keep each demo's HOME (settings, dictionaries, emacs.log) and print it.
    [switch]$Keep,
    [switch]$List
)
$ErrorActionPreference = 'Stop'
$Root = Split-Path -Parent $PSScriptRoot
$Installed = Join-Path $env:ProgramFiles 'ddskk-bridge'

# name -> AutoHotkey label, extra lines of init.el (joined with
# newlines), and optionally the window width.
$Demos = [ordered]@{
    # Wider: Notepad does not wrap, and the longest line is 25 characters.
    'basic'        = @{ Label = 'Basic'; Width = 1120; Init = @() }
    'calendar'     = @{ Label = 'Calendar'; Init = @() }
    # 3#nitigo (3 days later) is in SKK-JISYO.lisp.
    'calc'         = @{ Label = 'Calc'; Init = @('(ddskk-bridge-add-jisyo "SKK-JISYO.lisp")') }
    'commands'     = @{ Label = 'Commands'; Init = @('(ddskk-bridge-add-jisyo "SKK-JISYO.bridge")') }
    'ask'          = @{ Label = 'Ask'; Init = @() }
    'emacs-keys'   = @{ Label = 'EmacsKeys'; Init = @('(ddskk-bridge-emacs-keys)') }
    # No katakana candidate: the reading then has none, and is registered.
    'registration' = @{ Label = 'Registration'; Init = @('(setq skk-search-katakana nil)') }
    'candidates'   = @{ Label = 'Candidates'; Init = @(
        '(setq skk-show-annotation t)',
        '(setq skk-annotation-delay 0.3)',
        '(setq skk-japanese-message-and-error t)') }
    # Wider: the notice that init.el changed is one long line.
    'settings'     = @{ Label = 'Settings'; Width = 1240; Init = @('(ddskk-bridge-add-jisyo "SKK-JISYO.bridge")') }
    'extensions'   = @{ Label = 'Extensions'; Init = @(
        "(require 'skk-hint)",
        "(setq skk-search-prog-list (cons '(skk-tankan-search 'skk-search-jisyo-file skk-large-jisyo 10000) skk-search-prog-list))",
        '(add-to-list (quote skk-rom-kana-rule-list) (quote ("@" nil "@")))',
        "(setq skk-search-prog-list (append skk-search-prog-list '((skk-search-lisp-symbol))))",
        '(setq skk-show-annotation t)',
        '(setq skk-annotation-delay 0.3)') }
}
if ($List) { $Demos.Keys; return }
# -File passes "a,b" as one string.
$Demo = @($Demo | ForEach-Object { $_ -split "," } | Where-Object { $_ })
if ($Demo.Count -eq 0) { $Demo = @($Demos.Keys) }
foreach ($d in $Demo) { if (-not $Demos.Contains($d)) { throw "unknown demo: $d (see -List)" } }
if (-not $OutDir) { $OutDir = Join-Path $Root 'target\demo' }
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$ffmpeg = (Get-Command ffmpeg).Source
$ahk = (Get-Command AutoHotkeyU64).Source
$keys = Join-Path $PSScriptRoot 'demo-keys.ahk'
$launcher = Join-Path $Installed 'ddskk-bridge-server.exe'
if (-not (Test-Path -LiteralPath $launcher)) { throw "DDSKK Bridge is not installed ($launcher)" }
if (Get-Process -Name Notepad -ErrorAction SilentlyContinue) {
    throw 'Close Notepad first: a new one would open in the running Notepad, which uses your own server.'
}

Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class DemoWin {
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
    [DllImport("user32.dll")] public static extern bool SetProcessDPIAware();
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr h, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("dwmapi.dll")] public static extern int DwmGetWindowAttribute(IntPtr h, int attr, out RECT r, int size);
    public static RECT Frame(IntPtr h) {
        RECT r; DwmGetWindowAttribute(h, 9, out r, Marshal.SizeOf(typeof(RECT))); return r;
    }
}
'@
[DemoWin]::SetProcessDPIAware() | Out-Null

function Invoke-Keys([string]$Label, [int]$NotepadPid, [string]$h) {
    $p = Start-Process -FilePath $ahk -ArgumentList @("`"$keys`"", $Label, $NotepadPid, "`"$h`"", $Zoom) -Wait -PassThru
    if ($p.ExitCode -ne 0) { throw "demo-keys.ahk $Label failed (exit code $($p.ExitCode))" }
}

function New-DemoHome([hashtable]$spec) {
    $h = Join-Path ([IO.Path]::GetTempPath()) ('ddskk-bridge-demo-' + [guid]::NewGuid())
    $base = Join-Path $h '.ddskk-bridge'
    New-Item -ItemType Directory -Path (Join-Path $base 'user'), (Join-Path $base 'jisyo'), (Join-Path $h 'localappdata') | Out-Null
    $init = [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'user-init.el')) + "`n" +
            [IO.File]::ReadAllText((Join-Path $PSScriptRoot 'demo-init.el')) + "`n" +
            ";; record-demos.ps1`n(setq ddskk-bridge-panel-font-percent 220)`n" +
            (($spec.Init | ForEach-Object { $_ + "`n" }) -join '')
    [IO.File]::WriteAllText((Join-Path $base 'user\init.el'), $init, (New-Object Text.UTF8Encoding $false))
    Copy-Item -LiteralPath (Join-Path $PSScriptRoot 'SKK-JISYO.demo') -Destination (Join-Path $base 'jisyo')
    return $h
}

# Start the launcher and Emacs for $h; the environment stays set for the
# Notepad started next (Restore-Environment puts it back).
function Start-DemoServer([string]$h) {
    $script:Saved = @{ HOME = $env:HOME; LOCALAPPDATA = $env:LOCALAPPDATA }
    $env:HOME = $h
    $env:LOCALAPPDATA = Join-Path $h 'localappdata'
    $env:DDSKK_BRIDGE_PIPE = '\\.\pipe\ddskk-bridge-demo-' + [guid]::NewGuid()
    $discovery = Join-Path $env:LOCALAPPDATA 'ddskk-bridge\server.json'
    # No redirection: with a standard output, the launcher writes what it
    # tells the user (/@version) there instead of showing a message box.
    $p = Start-Process -FilePath $launcher -ArgumentList '--foreground' -PassThru
    $deadline = (Get-Date).AddSeconds(120)
    while (-not (Test-Path -LiteralPath $discovery)) {
        if ((Get-Date) -gt $deadline -or $p.HasExited) { throw "the demo server did not start (see $h)" }
        Start-Sleep -Milliseconds 200
    }
    return $p
}

function Restore-Environment {
    if ($script:Saved) {
        $env:HOME = $script:Saved.HOME
        $env:LOCALAPPDATA = $script:Saved.LOCALAPPDATA
        $script:Saved = $null
    }
    Remove-Item Env:DDSKK_BRIDGE_PIPE -ErrorAction SilentlyContinue
}

# Stop the launcher started here and its Emacs (the one of now: a demo
# may restart Emacs). With --foreground, Emacs is not in its job.
function Stop-DemoServer($p, [string]$h) {
    $discovery = Join-Path $h 'localappdata\ddskk-bridge\server.json'
    if (Test-Path -LiteralPath $discovery) {
        $info = Get-Content -LiteralPath $discovery -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json -ErrorAction SilentlyContinue
        if ($info -and $info.pid) { Stop-Process -Id $info.pid -Force -ErrorAction SilentlyContinue }
    }
    if ($p -and -not $p.HasExited) { Stop-Process -Id $p.Id -Force -ErrorAction SilentlyContinue }
}

function Start-DemoNotepad {
    $before = (Get-Date).AddSeconds(-1)
    Start-Process -FilePath 'notepad.exe' | Out-Null
    $deadline = (Get-Date).AddSeconds(20)
    while ($true) {
        $np = Get-Process -Name Notepad -ErrorAction SilentlyContinue |
            Where-Object { $_.StartTime -gt $before -and $_.MainWindowHandle -ne [IntPtr]::Zero } |
            Select-Object -First 1
        if ($np) { return $np }
        if ((Get-Date) -gt $deadline) { throw 'Notepad did not open' }
        Start-Sleep -Milliseconds 200
    }
}

# Record the visible frame of window $hwnd into $raw until Stop-Recording.
function Start-Recording([IntPtr]$hwnd, [string]$raw) {
    $r = [DemoWin]::Frame($hwnd)
    $w = ($r.Right - $r.Left) -band -2
    $hh = ($r.Bottom - $r.Top) -band -2
    $si = New-Object Diagnostics.ProcessStartInfo
    $si.FileName = $ffmpeg
    $si.Arguments = "-hide_banner -loglevel error -y -f gdigrab -framerate $Fps -draw_mouse 0 " +
        "-offset_x $($r.Left) -offset_y $($r.Top) -video_size ${w}x${hh} -i desktop " +
        "-c:v libx264rgb -preset ultrafast -crf 0 `"$raw`""
    $si.UseShellExecute = $false
    $si.RedirectStandardInput = $true
    $si.CreateNoWindow = $true
    return [Diagnostics.Process]::Start($si)
}

function Stop-Recording($rec) {
    if ($rec -and -not $rec.HasExited) {
        $rec.StandardInput.Write('q')
        $rec.StandardInput.Close()
        if (-not $rec.WaitForExit(20000)) { Stop-Process -Id $rec.Id -Force }
    }
}

function Convert-Recording([string]$raw, [string]$name) {
    $gif = Join-Path $OutDir "$name.gif"
    $mp4 = Join-Path $OutDir "$name.mp4"
    $ErrorActionPreference = 'Continue'
    & $ffmpeg -hide_banner -loglevel error -y -i $raw -c:v libx264 -pix_fmt yuv420p -crf 20 `
        -movflags +faststart $mp4
    & $ffmpeg -hide_banner -loglevel error -y -i $raw -vf `
        "fps=12,split[a][b];[a]palettegen=stats_mode=diff[p];[b][p]paletteuse=dither=bayer:bayer_scale=5:diff_mode=rectangle" `
        -loop 0 $gif
    $ErrorActionPreference = 'Stop'
    foreach ($f in $gif, $mp4) {
        if (Test-Path -LiteralPath $f) { '{0}  {1:N1} MB' -f $f, ((Get-Item -LiteralPath $f).Length / 1MB) }
    }
}

foreach ($name in $Demo) {
    $spec = $Demos[$name]
    "== $name"
    $h = New-DemoHome $spec
    $server = $null
    $np = $null
    $rec = $null
    $raw = Join-Path $OutDir "$name.raw.mkv"
    try {
        $server = Start-DemoServer $h
        $np = Start-DemoNotepad
        Restore-Environment
        [DemoWin]::ShowWindow($np.MainWindowHandle, 9) | Out-Null   # SW_RESTORE
        $w = if ($spec.Width) { $spec.Width } else { $Width }
        [DemoWin]::SetWindowPos($np.MainWindowHandle, [IntPtr]::Zero, 40, 60, $w, $Height, 0x0040) | Out-Null
        Invoke-Keys 'Setup' $np.Id $h
        $rec = Start-Recording $np.MainWindowHandle $raw
        Start-Sleep -Milliseconds 800
        Invoke-Keys $spec.Label $np.Id $h
        Start-Sleep -Milliseconds 300
    } finally {
        Stop-Recording $rec
        Restore-Environment
        if ($np -and -not $np.HasExited) { Invoke-Keys 'Cleanup' $np.Id $h }
        Stop-DemoServer $server $h
    }
    if (Test-Path -LiteralPath $raw) {
        Convert-Recording $raw $name
        Remove-Item -LiteralPath $raw
    }
    if ($Keep) { "kept $h" }
    else { Remove-Item -LiteralPath $h -Recurse -Force -ErrorAction SilentlyContinue }
}
