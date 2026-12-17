# Run the Elisp tests (ERT) on Windows; same as tests/run-tests.sh.
#   powershell -ExecutionPolicy Bypass -File tests\run-tests.ps1 DDSKK_DIR [SKK_JISYO_L] [-Emacs PATH]
# Without SKK_JISYO_L, tests/fixtures/SKK-JISYO.test is used.
param(
    [Parameter(Mandatory = $true)][string]$DdskkDir,
    [string]$Jisyo = '',
    [string]$Emacs = 'emacs'
)
. "$PSScriptRoot\test-home.ps1"
$Root = Split-Path $PSScriptRoot -Parent
$TestHome = New-TestHome $Root (Resolve-Path $DdskkDir).Path $Jisyo $Emacs
$oldHome = $env:HOME
try {
    $env:HOME = $TestHome
    & $Emacs -Q --batch `
        -L "$Root\lisp" `
        -l "$Root\lisp\ddskk-bridge-init.el" `
        -l "$Root\tests\ddskk-bridge-init-test.el" `
        -l "$Root\tests\ddskk-engine-test.el" `
        -l "$Root\tests\ddskk-engine-document-test.el" `
        -l "$Root\tests\ddskk-bridge-commands-test.el" `
        -l "$Root\tests\ddskk-server-test.el" `
        -l "$Root\tests\ddskk-bridge-jisyo-test.el" `
        -l "$Root\tests\ddskk-dependencies-test.el" `
        -f ert-run-tests-batch-and-exit
    $code = $LASTEXITCODE
} finally {
    $env:HOME = $oldHome
    Remove-TestHome $TestHome
}
exit $code
