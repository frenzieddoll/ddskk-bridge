#!/bin/sh
# fcitx5 のアドオンの結合テスト（fcitx5 → アドオン → Emacs サーバー → DDSKK）。
# 使い方: tests/run-fcitx5-test.sh DDSKK_CHECKOUT_DIR
# fcitx5 のテスト用フロントエンドがアプリの代わりをするので、デスクトップは要らない。
# 動いている fcitx5 にも、普段の設定・辞書にも触れない。
set -eu
[ $# -eq 1 ] || { echo "usage: $0 DDSKK_CHECKOUT_DIR" >&2; exit 2; }
root=$(cd "$(dirname "$0")/.." && pwd)
build=$root/target/fcitx5
# HOME を変える前にビルドする（cargo / rustup は HOME 配下を使う）。
cmake -S "$root/crates/fcitx5/addon" -B "$build" >/dev/null
cmake --build "$build"
. "$root/tests/test-home.sh"
setup_test_home "$root" "$1"
mkdir -m 700 "$home/run"
# /@restart など。
echo '(ddskk-bridge-add-jisyo "SKK-JISYO.bridge")' >> "$home/.ddskk-bridge/user/init.el"
status=0
# 長くかかるのは何かがおかしいとき。
env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_STATE_HOME \
  -u XDG_CONFIG_HOME -u XDG_DATA_HOME -u FCITX_CONFIG_HOME -u FCITX_DATA_HOME HOME="$home" XDG_RUNTIME_DIR="$home/run" \
  DDSKK_BRIDGE_SERVER="$build/cargo/release/ddskk-bridge-server" \
  DDSKK_BRIDGE_LISP="$root/lisp" \
  timeout 120 "$build/ddskk-fcitx5-type" "$root/tests/fixtures/e2e-cases.txt" || status=$?

# アドオンの起動した Emacs は、fcitx5 と一緒に終わる。
i=0
while [ -e "$home/run/ddskk-bridge/server.json" ] && [ $i -lt 50 ]; do
  sleep 0.1; i=$((i + 1))
done
if [ -e "$home/run/ddskk-bridge/server.json" ]; then
  echo "FAIL  Emacs ends with fcitx5"; status=1
  pid=$(sed 's/.*"pid":\([0-9]*\).*/\1/' "$home/run/ddskk-bridge/server.json")
  kill "$pid" || :
else
  echo "ok    Emacs ends with fcitx5"
fi
[ "$status" -eq 0 ] || cat "$home/run/ddskk-bridge/emacs.log"
exit "$status"
