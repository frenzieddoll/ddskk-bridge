#!/bin/sh
# ddskk-bridge の Elisp テスト（ERT）を実行する。
# 使い方: tests/run-tests.sh DDSKK_CHECKOUT_DIR [SKK_JISYO_L]
# SKK_JISYO_L を省略すると tests/fixtures/SKK-JISYO.test を使う。
# 一時ディレクトリを HOME にするので、実際の辞書には触れない。
set -eu
[ $# -ge 1 ] && [ $# -le 2 ] || {
  echo "usage: $0 DDSKK_CHECKOUT_DIR [SKK_JISYO_L]" >&2; exit 2; }
root=$(cd "$(dirname "$0")/.." && pwd)
. "$root/tests/test-home.sh"
setup_test_home "$root" "$@"
HOME=$home emacs -Q --batch \
  -L "$root/lisp" \
  -l "$root/lisp/ddskk-bridge-init.el" \
  -l "$root/tests/ddskk-bridge-init-test.el" \
  -l "$root/tests/ddskk-engine-test.el" \
  -l "$root/tests/ddskk-engine-document-test.el" \
  -l "$root/tests/ddskk-bridge-commands-test.el" \
  -l "$root/tests/ddskk-server-test.el" \
  -l "$root/tests/ddskk-bridge-jisyo-test.el" \
  -l "$root/tests/ddskk-dependencies-test.el" \
  -f ert-run-tests-batch-and-exit
