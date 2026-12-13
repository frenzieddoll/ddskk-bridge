# Dot-sourced by tests\run-tsf-*.ps1. Starts a separate Emacs server for
# the IME, the way the launcher does, in a test HOME: LOCALAPPDATA points
# into it, so the DLL in this process's children connects to this server
# and not to the user's own.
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
    $env:DDSKK_IME_LISP = $LispDir
    $env:DDSKK_IME_EMACS = $Emacs
    $discovery = Join-Path $env:LOCALAPPDATA 'ddskk-ime\server.json'
    $server.Process = Start-Process -FilePath $Launcher -ArgumentList '--foreground' -PassThru
    $deadline = (Get-Date).AddSeconds(60)
    while (-not (Test-Path -LiteralPath $discovery)) {
        if ((Get-Date) -gt $deadline -or $server.Process.HasExited) {
            Get-Content (Join-Path $env:LOCALAPPDATA 'ddskk-ime\emacs.log') -ErrorAction SilentlyContinue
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
    if ($server.Process -and -not $server.Process.HasExited) {
        Stop-Process -Id $server.Process.Id -Force -ErrorAction SilentlyContinue
    }
    Start-Sleep -Milliseconds 500
    $env:HOME = $server.Saved.HOME
    $env:LOCALAPPDATA = $server.Saved.LOCALAPPDATA
    Remove-Item Env:DDSKK_IME_LISP, Env:DDSKK_IME_EMACS -ErrorAction SilentlyContinue
}
