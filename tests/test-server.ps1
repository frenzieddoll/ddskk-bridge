# Dot-sourced by tests\run-tsf-*.ps1. Starts a separate launcher and
# Emacs for the IME in a test HOME, on its own pipe (DDSKK_BRIDGE_PIPE): the
# DLL in this process's children connects to it and not to the user's
# own server. LOCALAPPDATA points into the test HOME (the discovery file
# and the Emacs log).
#   . "$PSScriptRoot\test-server.ps1"
#   $server = Start-TestServer $Launcher $TestHome $LispDir $Emacs
#   ...   (children started now see the test server)
#   Stop-TestServer $server
#
# Keep this file ASCII: Windows PowerShell 5.1 reads BOM-less UTF-8 as the
# ANSI code page.

function Start-TestServer([string]$Launcher, [string]$TestHome, [string]$LispDir, [string]$Emacs) {
    $server = @{ Saved = @{ HOME = $env:HOME; LOCALAPPDATA = $env:LOCALAPPDATA }; Process = $null; Info = $null }
    $env:HOME = $TestHome
    $env:LOCALAPPDATA = Join-Path $TestHome 'localappdata'
    $env:DDSKK_BRIDGE_LISP = $LispDir
    $env:DDSKK_BRIDGE_EMACS = $Emacs
    $env:DDSKK_BRIDGE_PIPE = '\\.\pipe\ddskk-bridge-test-' + [guid]::NewGuid()
    $discovery = Join-Path $env:LOCALAPPDATA 'ddskk-bridge\server.json'
    # The file of an earlier server in this HOME (the launcher removes it
    # too, but maybe after the wait below has seen it).
    Remove-Item -LiteralPath $discovery -Force -ErrorAction SilentlyContinue
    $server.Process = Start-Process -FilePath $Launcher -ArgumentList '--foreground' -PassThru
    $deadline = (Get-Date).AddSeconds(60)
    while (-not (Test-Path -LiteralPath $discovery)) {
        if ((Get-Date) -gt $deadline -or $server.Process.HasExited) {
            Get-Content (Join-Path $env:LOCALAPPDATA 'ddskk-bridge\emacs.log') -ErrorAction SilentlyContinue
            Stop-TestServer $server
            throw 'Emacs did not start'
        }
        Start-Sleep -Milliseconds 100
    }
    $server.Info = Get-Content -LiteralPath $discovery -Raw | ConvertFrom-Json
    return $server
}

function Stop-TestServer($server) {
    if (-not $server) { return }
    # With --foreground, Emacs is not in the launcher's job: stop both.
    if ($server.Info) { Stop-Process -Id $server.Info.pid -Force -ErrorAction SilentlyContinue }
    # And the one of now, if a test restarted Emacs (<restart-emacs>).
    $discovery = Join-Path $env:LOCALAPPDATA 'ddskk-bridge\server.json'
    if (Test-Path -LiteralPath $discovery) {
        $now = Get-Content -LiteralPath $discovery -Raw -ErrorAction SilentlyContinue | ConvertFrom-Json -ErrorAction SilentlyContinue
        if ($now -and $now.pid) { Stop-Process -Id $now.pid -Force -ErrorAction SilentlyContinue }
    }
    if ($server.Process -and -not $server.Process.HasExited) {
        Stop-Process -Id $server.Process.Id -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Milliseconds 500
    $env:HOME = $server.Saved.HOME
    $env:LOCALAPPDATA = $server.Saved.LOCALAPPDATA
    Remove-Item Env:DDSKK_BRIDGE_LISP, Env:DDSKK_BRIDGE_EMACS, Env:DDSKK_BRIDGE_PIPE -ErrorAction SilentlyContinue
}
