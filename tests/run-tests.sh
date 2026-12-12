#!/bin/sh
# ddskk-ime の Elisp テスト（ERT）を実行する。
# 使い方: tests/run-tests.sh DDSKK_CHECKOUT_DIR [SKK_JISYO_L]
# SKK_JISYO_L を省略すると tests/fixtures/SKK-JISYO.test（を EUC-JP に変換したもの）を使う。
# 一時ディレクトリを HOME にして ~/.ddskk-ime/ を作るので、実際の辞書には触れない。
set -eu
[ $# -ge 1 ] && [ $# -le 2 ] || {
  echo "usage: $0 DDSKK_CHECKOUT_DIR [SKK_JISYO_L]" >&2; exit 2; }
root=$(cd "$(dirname "$0")/.." && pwd)
ddskk=$(cd "$1" && pwd)
home=$(mktemp -d)
trap 'rm -rf "$home"' EXIT
mkdir -p "$home/.ddskk-ime/user"
ln -s "$ddskk" "$home/.ddskk-ime/ddskk"
if [ $# -eq 2 ]; then
  jisyo_l=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
  ln -s "$jisyo_l" "$home/.ddskk-ime/SKK-JISYO.L"
else
  emacs -Q --batch --eval "
(with-temp-buffer
  (insert-file-contents \"$root/tests/fixtures/SKK-JISYO.test\")
  (goto-char (point-min))
  (while (looking-at \";\") (forward-line))
  (delete-region (point-min) (point))
  (insert \";; okuri-ari entries.\n\")
  (let ((coding-system-for-write 'euc-jp-unix))
    (write-region nil nil \"$home/.ddskk-ime/SKK-JISYO.L\")))"
fi
HOME=$home emacs -Q --batch \
  -L "$root/lisp" \
  -l "$root/lisp/ddskk-ime-init.el" \
  -l "$root/tests/ddskk-ime-init-test.el" \
  -l "$root/tests/ddskk-engine-test.el" \
  -f ert-run-tests-batch-and-exit
