#!/bin/sh
# ddskk-ime-init.el のスモークテスト。
# 使い方: tests/run-init-test.sh DDSKK_CHECKOUT_DIR SKK_JISYO_L
# 一時ディレクトリを HOME にして ~/.ddskk-ime/ を作るので、実際の辞書には触れない。
set -eu
[ $# -eq 2 ] || { echo "usage: $0 DDSKK_CHECKOUT_DIR SKK_JISYO_L" >&2; exit 2; }
root=$(cd "$(dirname "$0")/.." && pwd)
ddskk=$(cd "$1" && pwd)
jisyo_l=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
home=$(mktemp -d)
trap 'rm -rf "$home"' EXIT
mkdir -p "$home/.ddskk-ime/user"
ln -s "$ddskk" "$home/.ddskk-ime/ddskk"
ln -s "$jisyo_l" "$home/.ddskk-ime/SKK-JISYO.L"
HOME=$home emacs -Q --batch \
  -l "$root/lisp/ddskk-ime-init.el" \
  -l "$root/tests/ddskk-ime-init-test.el" \
  -f ert-run-tests-batch-and-exit
