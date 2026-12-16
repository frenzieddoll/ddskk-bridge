# Latency of keys sent to DDSKK, measured with ddskk-cli --bench.
# Usage (from the repository root):
#   powershell -ExecutionPolicy Bypass -File tests\run-bench.ps1 DDSKK_CHECKOUT_DIR SKK_JISYO_L [-Rounds 200] [-Emacs PATH] [-GcThreshold BYTES] [-LispDir PATH]
# A temporary HOME is used, so the real personal dictionary is not
# touched. Pass the real emacs.exe as -Emacs if `emacs` is a launcher
# shim (scoop): the shim leaves Emacs running when the CLI stops it.
# Emacs's garbage collections during the run are reported too (their
# number and pauses); -GcThreshold sets gc-cons-threshold for the run.
# -LispDir takes the Lisp files from elsewhere, to compare two versions.
param(
    [Parameter(Mandatory)][string]$DdskkDir,
    [Parameter(Mandatory)][string]$Jisyo,
    [int]$Rounds = 200,
    [string]$Emacs = 'emacs',
    [long]$GcThreshold = 0,
    [string]$LispDir
)
# 'Stop' would turn the CLI's stderr lines into errors.
$ErrorActionPreference = 'Continue'
$Root = Split-Path -Parent $PSScriptRoot
. (Join-Path $Root 'tests\test-home.ps1')
if (-not $LispDir) { $LispDir = Join-Path $Root 'lisp' }
$LispDir = (Resolve-Path $LispDir).Path
Push-Location $Root
try {
    cmd /c "cargo build -q --release -p ddskk-bridge-cli 2>&1"
    $meta = & cargo metadata -q --format-version 1 --no-deps | ConvertFrom-Json
} finally {
    Pop-Location
}
$cli = Join-Path $meta.target_directory 'release\ddskk-cli.exe'
$h = New-TestHome $Root (Resolve-Path $DdskkDir).Path (Resolve-Path $Jisyo).Path
try {
    $env:HOME = $h
    # Log every garbage collection's pause (post-gc-hook sees gc-elapsed
    # grow); a timer writes the log while the server waits for keys.
    $gcLog = Join-Path $h 'gc.txt'
    $setThreshold = ''
    if ($GcThreshold -gt 0) { $setThreshold = "(setq gc-cons-threshold $GcThreshold)" }
    Add-Content -LiteralPath (Join-Path $h '.ddskk-bridge\user\init.el') -Encoding ASCII -Value @"

;; Added by tests\run-bench.ps1.
$setThreshold
(defvar bench-gc-last gc-elapsed)
(defvar bench-gc-pauses nil)
(add-hook 'post-gc-hook
          (lambda ()
            (push (- gc-elapsed bench-gc-last) bench-gc-pauses)
            (setq bench-gc-last gc-elapsed)))
(run-with-timer 0.2 0.2
                (lambda ()
                  (let ((coding-system-for-write 'utf-8))
                    (write-region (format "%d %s
" gc-cons-threshold
                                          (mapconcat (lambda (s) (format "%.3f" (* 1000 s)))
                                                     (reverse bench-gc-pauses) " "))
                                  nil "$($gcLog -replace '\\', '/')" nil 'silent))))
"@
    # Through files, not a pipeline: PowerShell 5.1 waits on pipes that a
    # child of the CLI may still hold.
    $out = Join-Path $h 'bench-out.txt'
    $err = Join-Path $h 'bench-err.txt'
    $p = Start-Process -FilePath $cli -NoNewWindow -Wait -PassThru `
        -ArgumentList @('--emacs', $Emacs, '--lisp-dir', $LispDir, '--bench', $Rounds) `
        -RedirectStandardOutput $out -RedirectStandardError $err
    Get-Content $out -Encoding UTF8
    Get-Content $err -Encoding UTF8
    if (Test-Path -LiteralPath $gcLog) {
        $fields = (Get-Content -LiteralPath $gcLog -Raw).Trim() -split ' '
        $pauses = @($fields | Select-Object -Skip 1 | ForEach-Object { [double]$_ } | Sort-Object)
        if ($pauses.Count -gt 0) {
            $pct = { param($q) $pauses[[Math]::Min($pauses.Count - 1, [Math]::Ceiling($q * $pauses.Count) - 1)] }
            'garbage collections (gc-cons-threshold {0}): {1}, pause p50 {2:N2} ms, p95 {3:N2} ms, max {4:N2} ms, total {5:N0} ms' -f `
                $fields[0], $pauses.Count, (& $pct 0.5), (& $pct 0.95), $pauses[-1], ($pauses | Measure-Object -Sum).Sum
        } else {
            "no garbage collection (gc-cons-threshold $($fields[0]))"
        }
    }
    exit $p.ExitCode
} finally {
    Remove-TestHome $h
}
