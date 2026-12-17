#!/bin/sh
# 各キーが、エンジンと本家の DDSKK で何をするかを TSV に書く（key-survey.el）。
# 使い方: tools/key-survey/key-survey.sh DDSKK のフォルダー 出力ファイル
set -eu
root=$(cd "$(dirname "$0")/../.." && pwd)
. "$root/tests/test-home.sh"
setup_test_home "$root" "$1"
# 既定の動きを見るので、個人設定は空にする。
: > "$home/.ddskk-bridge/user/init.el"
OUT=$(realpath -m "$2") HOME=$home emacs -Q --batch -L "$root/lisp" -L "$root/tests" \
  -l "$root/lisp/ddskk-bridge-init.el" -l "$root/tests/ddskk-engine-test.el" \
  -l "$root/tools/key-survey/key-survey.el" </dev/null 2>&1 | grep -v '^KEY ' | grep -i 'error' || true
wc -l < "$2"
