#!/bin/sh
# 本物の入力欄（GTK・Qt）に、本物の fcitx5 を通して打ち込むテスト（Linux）。
# Windows の run-tsf-test.ps1 にあたる。
# 使い方: tests/run-desktop-test.sh [--show] [--gap MS] [--uinput] DDSKK_CHECKOUT_DIR [VIA...]
#   VIA: x11-gtk3 x11-gtk4 x11-qt6（X11 と、fcitx5 の GTK・Qt のモジュール）、
#        wayland-gtk3 wayland-gtk4 wayland-qt6（sway と、Wayland の入力の仕組み）。
#        既定は全部。sway がなければ、Wayland の分は飛ばす
#        current-gtk3 current-gtk4 current-qt6: 今いる Wayland の画面の中で（テスト用の
#        ewm など）。入力メソッドは1つしか動けないので、そこの fcitx5 は先に止める
#   --show  見えないところではなく、今のデスクトップのウィンドウの中で、1つずつ流す。打ち込まれる様子と候補一覧が見える
#   --uinput  current-* で、カーネルの仮想キーボードから打つ（ewm の中では、付けなくても）。
#           ewm は、Wayland の仮想キーボードのキーを入力メソッドに渡さないため。キーは表示中の
#           画面に届くので、終わるまで触らず、tty も切り替えない（切り替えると止まる）
# 別の X サーバー・D-Bus・fcitx5・Emacs・HOME を使うので、普段のものには触れず、
# 実行中もキーボードを使える。要るもの: fcitx5-gtk fcitx5-qt python-gobject
# python-pyqt6 gtk3 gtk4 libxtst xorg-server-xvfb（--show では xorg-xwayland）、
# Wayland の分には sway qt6-wayland（とビルドに wayland libxkbcommon）。
set -eu
show= gap= uinput=
while [ $# -gt 0 ]; do
  case $1 in
    --show) show=1 ;;
    --uinput) uinput=1 ;;
    --gap) gap=$2; shift ;;
    *) break ;;
  esac
  shift
done
[ $# -ge 1 ] || { echo "usage: $0 [--show] [--gap MS] [--uinput] DDSKK_CHECKOUT_DIR [VIA...]" >&2; exit 2; }
root=$(cd "$(dirname "$0")/.." && pwd)
ddskk=$1; shift
if [ $# -eq 0 ]; then
  set -- x11-gtk3 x11-gtk4 x11-qt6
  if command -v sway >/dev/null; then
    set -- "$@" wayland-gtk3 wayland-gtk4 wayland-qt6
  else
    echo "SKIP  wayland (sway is needed)"
  fi
fi
build=$root/target/fcitx5
cases=$root/tests/fixtures
cmake -S "$root/crates/fcitx5/addon" -B "$build" >/dev/null
cmake --build "$build" >/dev/null
case " $*" in
  *" wayland-"* | *" current-"*)
    # Wayland の仮想キーボード。
    protocol=$root/tests/desktop/virtual-keyboard-unstable-v1.xml
    wayland-scanner client-header "$protocol" "$build/virtual-keyboard-client.h"
    wayland-scanner private-code "$protocol" "$build/virtual-keyboard.c"
    # shellcheck disable=SC2046
    cc -Wall -Wextra -O1 -I "$build" -o "$build/test-keyboard" "$root/tests/desktop/keyboard.c" \
      "$build/virtual-keyboard.c" $(pkg-config --cflags --libs wayland-client xkbcommon) ;;
esac
. "$root/tests/test-home.sh"

# in_session VAR=VALUE... COMMAND...: $home と、それだけの D-Bus の中で動かす。
in_session() {
  env -u XDG_STATE_HOME -u XDG_CONFIG_HOME -u XDG_DATA_HOME -u FCITX_CONFIG_HOME -u FCITX_DATA_HOME \
    -u QT_QPA_PLATFORMTHEME -u GTK_USE_PORTAL -u GTK_IM_MODULE -u QT_IM_MODULE -u QT_IM_MODULES -u XMODIFIERS \
    HOME="$home" XDG_RUNTIME_DIR="$home/run" XDG_CURRENT_DESKTOP=test LANG=C.UTF-8 LC_ALL=C.UTF-8 \
    NO_AT_BRIDGE=1 GTK_A11Y=none \
    FCITX_ADDON_DIRS="$build:$(pkg-config --variable=libdir Fcitx5Core)/fcitx5" \
    FCITX_DATA_DIRS="$build:/usr/share/fcitx5" \
    DDSKK_BRIDGE_SERVER="$build/cargo/release/ddskk-bridge-server" DDSKK_BRIDGE_LISP="$root/lisp" \
    TYPE="$root/tests/desktop/type.py" KEYBOARD="$build/test-keyboard" LOG="$home/fcitx5.log" GAP="$gap" RESET="$reset" CASES="$files" \
    timeout 600 dbus-run-session --config-file="$home/dbus.conf" -- env "$@"
}

run_x11() {
  # 空いている番号は X サーバーが選ぶ。
  if [ -n "$show" ]; then
    Xwayland -geometry 820x620 -decorate -noreset -displayfd 3 3>"$home/display" 2>"$home/x.log" &
  else
    Xvfb -screen 0 820x620x24 -nolisten tcp -noreset -displayfd 3 3>"$home/display" 2>"$home/x.log" &
  fi
  pids=$!
  i=0
  while [ ! -s "$home/display" ]; do
    [ $i -lt 100 ] || { echo "FAIL  the X server starts"; cat "$home/x.log"; return 1; }
    sleep 0.1; i=$((i + 1))
  done
  in_session -u WAYLAND_DISPLAY DISPLAY=":$(cat "$home/display")" XDG_SESSION_TYPE=x11 XWAYLAND="$show" \
    GDK_BACKEND=x11 QT_QPA_PLATFORM=xcb GTK_IM_MODULE=fcitx QT_IM_MODULE=fcitx XMODIFIERS=@im=fcitx \
    sh "$home/type.sh" "$1"
}

run_wayland() {
  cat >"$home/sway.conf" <<C
xwayland disable
output * resolution 820x620
exec sh "$home/session.sh"
C
  cat >"$home/session.sh" <<C
result=0
GTK_IM_MODULE=wayland GDK_BACKEND=wayland QT_QPA_PLATFORM=wayland XDG_SESSION_TYPE=wayland \\
  sh "$home/type.sh" $1 >"$home/type.log" 2>&1 || result=\$?
echo \$result >"$home/result"
swaymsg exit
C
  backend=headless parent=
  if [ -n "$show" ]; then
    backend=wayland
    parent=$(display_path)
  fi
  in_session -u DISPLAY -u SWAYSOCK WAYLAND_DISPLAY="$parent" WLR_BACKENDS=$backend \
    WLR_LIBINPUT_NO_DEVICES=1 WLR_RENDERER=pixman \
    sway --config "$home/sway.conf" >"$home/sway.log" 2>&1 || :
  cat "$home/type.log" 2>/dev/null || tail -n 20 "$home/sway.log"
  return "$(cat "$home/result" 2>/dev/null || echo 1)"
}

run_current() {
  case ${XDG_CURRENT_DESKTOP:-} in *ewm*) uinput=1 ;; esac
  in_session -u DISPLAY WAYLAND_DISPLAY="$(display_path)" CHECK_FOCUS=1 UINPUT="$uinput" XDG_SESSION_TYPE=wayland \
    GTK_IM_MODULE=wayland GDK_BACKEND=wayland QT_QPA_PLATFORM=wayland sh "$home/type.sh" "$1"
}

# 今の Wayland の画面。XDG_RUNTIME_DIR を変えても見つかるように、絶対パスで。
display_path() {
  case $WAYLAND_DISPLAY in /*) echo "$WAYLAND_DISPLAY" ;; *) echo "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" ;; esac
}

# キーの間隔。Wayland（wlroots）は、アプリの状態が変わった直後に届いた確定を
# 捨てる。起動してすぐの変換は遅いので、人に打てない速さだとそれに当たる。
gap_of() {
  if [ -n "$gap" ]; then echo "$gap"
  elif [ -n "$show" ]; then echo 80
  else case $1 in wayland-*) echo 60 ;; *) echo 15 ;; esac
  fi
}

# run_via VIA SETTINGS: サブシェルで呼ぶ。SETTINGS は default か keys。
run_via() {
  via=$1 settings=$2 gap=$(gap_of "$1")
  setup_test_home "$root" "$ddskk"
  pids=
  trap 'for p in $pids; do kill "$p" 2>/dev/null || :; done; wait; rm -rf "$home"' EXIT
  mkdir -m 700 "$home/run"
  mkdir -p "$home/.config/fcitx5"
  # DDSKK だけを、いつも。切り替えのキーはアプリに渡す。
  cat >"$home/.config/fcitx5/profile" <<'P'
[Groups/0]
Name=Default
Default Layout=us
DefaultIM=ddskkbridge

[Groups/0/Items/0]
Name=ddskkbridge
Layout=

[GroupOrder]
0=Default
P
  cat >"$home/.config/fcitx5/config" <<'P'
[Hotkey]
TriggerKeys=
AltTriggerKeys=
EnumerateForwardKeys=
EnumerateBackwardKeys=
ActivateKeys=
DeactivateKeys=
[Behavior]
ActiveByDefault=True
P
  if [ "$settings" = keys ]; then
    cat "$cases/keys-init.el" >>"$home/.ddskk-bridge/user/init.el"
    reset="Escape4 <muhenkan>" files=$cases/keys-cases.txt
  else
    reset="Escape4 C-l" files=$cases/e2e-cases.txt
  fi
  reset=$(echo "$reset" | sed 's/Escape4/<escape> <escape> <escape> <escape>/')
  # サービスを自動で起動しない D-Bus（もう1つの fcitx5 やポータルが起動しないように）。
  cat >"$home/dbus.conf" <<'P'
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-Bus Bus Configuration 1.0//EN"
 "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>session</type>
  <listen>unix:tmpdir=/tmp</listen>
  <policy context="default">
    <allow send_destination="*" eavesdrop="true"/>
    <allow eavesdrop="true"/>
    <allow own="*"/>
  </policy>
</busconfig>
P
  # fcitx5 を動かして、入力欄に打ち込む。
  cat >"$home/type.sh" <<'P'
fcitx5 >"$LOG" 2>&1 & fcitx=$!
i=0
until fcitx5-remote >/dev/null 2>&1 || [ $i -ge 100 ]; do sleep 0.1; i=$((i + 1)); done
result=0
python3 "$TYPE" "$1" "$GAP" "$RESET" "$CASES" || result=$?
kill $fcitx; wait $fcitx || :
exit $result
P
  status=0
  case $via in
    x11-*) run_x11 "${via#x11-}" || status=$? ;;
    wayland-*) run_wayland "${via#wayland-}" || status=$? ;;
    current-*) run_current "${via#current-}" || status=$? ;;
  esac
  [ "$status" -eq 0 ] || { tail -n 20 "$home/fcitx5.log"; cat "$home/run/ddskk-bridge/emacs.log" 2>/dev/null | tail -n 5; }
  exit "$status"
}

out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT
failed=0 runs=
for via in "$@"; do
  case $via in x11-gtk3|x11-gtk4|x11-qt6|wayland-gtk3|wayland-gtk4|wayland-qt6) ;;
    current-gtk3|current-gtk4|current-qt6)
      [ -n "${WAYLAND_DISPLAY:-}" ] || { echo "$0: $via: no WAYLAND_DISPLAY" >&2; exit 2; }
      # キーはフォーカスのあるウィンドウに届くので、1つずつ。
      show=1 ;; *) echo "$0: unknown: $via" >&2; exit 2 ;; esac
  for settings in default keys; do
    if [ -n "$show" ]; then
      echo "[$via-$settings]"
      (run_via $via $settings) || { echo "FAIL  $via $settings"; failed=1; }
    else
      (run_via $via $settings) >"$out/$via-$settings" 2>&1 &
      runs="$runs $via-$settings:$!"
    fi
  done
done
for run in $runs; do
  result=0
  wait "${run#*:}" || result=$?
  echo "[${run%%:*}]"
  cat "$out/${run%%:*}"
  [ "$result" -eq 0 ] || { echo "FAIL  ${run%%:*} (exit code $result)"; failed=1; }
done
exit "$failed"
