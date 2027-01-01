#!/bin/sh
# 作業中のアドオン・ランチャー・Lisp をビルドして、それを使う環境でコマンドを動かす
# （Linux）。パッケージを入れ直さずに、fcitx5 を手で試すため。
# 使い方: tests/fcitx5-dev.sh COMMAND...
#   tests/fcitx5-dev.sh fcitx5 -rd             今のデスクトップの fcitx5 を置き換える
#   tests/fcitx5-dev.sh startw-test --fcitx5   テスト用の ewm（作者の dotfiles。別の tty で）
# 個人設定と個人辞書は、普段のもの（~/.ddskk-bridge/user）を使う。
set -eu
[ $# -ge 1 ] || { echo "usage: $0 COMMAND..." >&2; exit 2; }
root=$(cd "$(dirname "$0")/.." && pwd)
build=$root/target/fcitx5
[ -f "$root/target/ddskk/skk.el" ] || {
  echo "$0: no DDSKK in target/ddskk; run tests/run-all.sh once" >&2; exit 2; }
cmake -S "$root/crates/fcitx5/addon" -B "$build" >/dev/null
cmake --build "$build"
# インストールしたときと同じ並び。Lisp はコピーする（Emacs はリンクの先の隣を探す）。
dev=$build/dev
mkdir -p "$dev/dict"
rm -rf "$dev/lisp"
cp -rp "$root/lisp" "$dev/lisp"
ln -sfn "$root/target/ddskk" "$dev/ddskk"
ln -sfn "$root/dict/SKK-JISYO.bridge" "$dev/dict/SKK-JISYO.bridge"
ln -sfn /usr/share/skk/SKK-JISYO.L "$dev/dict/SKK-JISYO.L"
export FCITX_ADDON_DIRS="$build:$(pkg-config --variable=libdir Fcitx5Core)/fcitx5"
export FCITX_DATA_DIRS="$build:/usr/share/fcitx5"
export DDSKK_BRIDGE_SERVER="$build/cargo/release/ddskk-bridge-server"
export DDSKK_BRIDGE_LISP="$dev/lisp"
export DDSKK_BRIDGE_REPO="$root"
exec "$@"
