#!/bin/sh
# DDSKK を更新するときに、見直すところを報告する。
# 使い方: tests/check-ddskk.sh DDSKK_CHECKOUT_DIR
#   見直した後は UPDATE=1 tests/check-ddskk.sh DDSKK_CHECKOUT_DIR で記録する。
# 手順は docs の「DDSKK を更新するとき」（ddskk-bridge-engine-refactoring-plan.org）。
set -eu
[ $# -eq 1 ] || { echo "usage: $0 DDSKK_CHECKOUT_DIR" >&2; exit 2; }
root=$(cd "$(dirname "$0")/.." && pwd)
. "$root/tests/test-home.sh"
setup_test_home "$root" "$1"
HOME=$home emacs -Q --batch \
  -L "$root/lisp" \
  -l "$root/lisp/ddskk-bridge-init.el" \
  -l "$root/tests/ddskk-dependencies-test.el" \
  --eval '(kill-emacs (if (= (ddskk-dependencies-report) 0) 0 1))'
