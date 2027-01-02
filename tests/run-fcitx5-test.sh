#!/bin/sh
# fcitx5 のアドオンの結合テスト（fcitx5 → アドオン → Emacs サーバー → DDSKK）。
# 使い方: tests/run-fcitx5-test.sh DDSKK_CHECKOUT_DIR
# fcitx5 のテスト用フロントエンドがアプリの代わりをするので、デスクトップは要らない。
# 動いている fcitx5 にも、普段の設定・辞書にも触れない。
# ケースは TSF のテスト（run-tsf-test.ps1）と共通。次のものを、別々の HOME で同時に流す:
#   default   e2e-cases.txt と、fcitx5 だけのもの（フォーカス・メニュー・パネルなど）
#   stop      e2e-tsf-cases.txt（Emacs が止まる・再起動する）
#   keys      keys-cases.txt・keys-tsf-cases.txt（IME のキーを変えた設定）
#   password  e2e-password-cases.txt（パスワード欄）
#   featuresN features-cases.txt（設定の要る機能）。ケースごとに Emacs を起動し直すので、分けて流す
set -eu
[ $# -eq 1 ] || { echo "usage: $0 DDSKK_CHECKOUT_DIR" >&2; exit 2; }
root=$(cd "$(dirname "$0")/.." && pwd)
ddskk=$1
build=$root/target/fcitx5
cases=$root/tests/fixtures
# HOME を変える前にビルドする（cargo / rustup は HOME 配下を使う）。
cmake -S "$root/crates/fcitx5/addon" -B "$build" >/dev/null
cmake --build "$build"
. "$root/tests/test-home.sh"

limit=120
# run_type INIT ARGS...: INIT は個人設定に足すファイル。サブシェルで呼ぶ。
run_type() {
  setup_test_home "$root" "$ddskk"
  mkdir -m 700 "$home/run"
  # /@restart など。
  echo '(ddskk-bridge-add-jisyo "SKK-JISYO.bridge")' >> "$home/.ddskk-bridge/user/init.el"
  cat "$1" >> "$home/.ddskk-bridge/user/init.el"
  shift
  status=0
  # 長くかかるのは何かがおかしいとき。
  env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_STATE_HOME \
    -u XDG_CONFIG_HOME -u XDG_DATA_HOME -u FCITX_CONFIG_HOME -u FCITX_DATA_HOME HOME="$home" XDG_RUNTIME_DIR="$home/run" \
    DDSKK_BRIDGE_SERVER="$build/cargo/release/ddskk-bridge-server" \
    DDSKK_BRIDGE_LISP="$root/lisp" \
    timeout "$limit" "$build/ddskk-fcitx5-type" "$@" || status=$?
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
  [ "$status" -eq 0 ] || cat "$home/run/ddskk-bridge/emacs.log" || :
  exit "$status"
}

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
(run_type /dev/null "$cases/e2e-cases.txt") >"$out/default" 2>&1 & default=$!
(run_type /dev/null --script "$cases/e2e-tsf-cases.txt") >"$out/stop" 2>&1 & stop=$!
(run_type "$cases/keys-init.el" --script --reset "<escape> <escape> <escape> <escape> <muhenkan>" \
  "$cases/keys-cases.txt" "$cases/keys-tsf-cases.txt") >"$out/keys" 2>&1 & keys=$!
(run_type /dev/null --script --password "$cases/e2e-password-cases.txt") >"$out/password" 2>&1 & password=$!
runs="default:$default stop:$stop keys:$keys password:$password"
shards=$(($(nproc) / 4))
[ $shards -ge 4 ] || shards=4
[ $shards -le 8 ] || shards=8
i=0
while [ $i -lt $shards ]; do
  (limit=600; run_type /dev/null --features $i $shards "$cases/features-cases.txt") >"$out/features$i" 2>&1 &
  runs="$runs features$i:$!"
  i=$((i + 1))
done
failed=0
for run in $runs; do
  result=0
  wait "${run#*:}" || result=$?
  echo "[${run%%:*}]"
  cat "$out/${run%%:*}"
  [ "$result" -eq 0 ] || { echo "FAIL  ${run%%:*} (exit code $result)"; failed=1; }
done
exit "$failed"
