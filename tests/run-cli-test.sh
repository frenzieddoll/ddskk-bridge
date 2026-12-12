#!/bin/sh
# Rust CLI → Emacs サーバー → DDSKK の結合テスト。
# 使い方: tests/run-cli-test.sh DDSKK_CHECKOUT_DIR
# cargo build したあと、テスト用 HOME で ddskk-cli を実行して結果を確かめる。
set -eu
[ $# -eq 1 ] || { echo "usage: $0 DDSKK_CHECKOUT_DIR" >&2; exit 2; }
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
# HOME を変える前にビルドする（cargo / rustup は HOME 配下を使う）。
cargo build -q -p ddskk-ime-cli
cli=$(cargo metadata -q --format-version 1 --no-deps |
      sed 's/.*"target_directory":"\([^"]*\)".*/\1/')/debug/ddskk-cli
. "$root/tests/test-home.sh"
setup_test_home "$root" "$1"

failures=0
check() {
  keys=$1 expected=$2
  out=$(HOME=$home "$cli" --lisp-dir "$root/lisp" "$keys" 2>/dev/null | tail -n 1)
  if [ "$out" = "$expected" ]; then
    echo "ok    $keys"
  else
    echo "FAIL  $keys"; echo "  expected: $expected"; echo "  actual:   $out"
    failures=$((failures + 1))
  fi
}

check "abc"                   'document: "abc"  preedit: ""'
check "C-j Kanji SPC RET"     'document: "漢字"  preedit: ""'
check "C-j KiNInaru"          'document: "気になる"  preedit: ""'
check "C-j Kanji SPC"         'document: ""  preedit: "▼漢字"'
check "C-j kalla C-l ok RET"  'document: "かっあok\n"  preedit: ""'
# ▽の読みの中は矢印・Delete で編集できる（外へは出ない）。▼での移動は何もしない。ESC は C-g。
check "C-j Kanji <left> <left> <delete>" 'document: ""  preedit: "▽かじ"'
check "C-j Kanji SPC <left> <up>" 'document: ""  preedit: "▼漢字"'
check "C-j Kanji SPC <escape>" 'document: ""  preedit: "▽かんじ"'
check "C-j Hoge SPC SPC C-l abc <left> <home> <delete>" 'document: ""  preedit: "▼ホゲ"  registration: [辞書登録] ほげ: |bc'
# 5 回目の SPC で候補一覧。選択キーで確定する（学習するので最後に置く）。
check "C-j Kanji SPC SPC SPC SPC SPC" 'document: ""  preedit: "▼"  list: A:寛治 S:莞爾 D:完爾 F:完治 J:官寺 K:換字 L:冠辞 [rest 1+]'
check "C-j Kanji SPC SPC SPC SPC SPC d" 'document: "完爾"  preedit: ""'
# 候補が尽きると辞書登録。登録欄で変換し、RET で登録して確定する（学習する）。
check "C-j Hoge SPC SPC Kanji SPC" 'document: ""  preedit: "▼ホゲ"  registration: [辞書登録] ほげ: ▼漢字|'
check "C-j Hoge SPC SPC Kanji SPC RET" 'document: "漢字"  preedit: ""'
# routing（Rust の予測）とエンジンの判断が全キーで一致すること。
check_routing() {
  if HOME=$home "$cli" --lisp-dir "$root/lisp" --check-routing "$1" >"$home/out" 2>&1; then
    echo "ok    routing: $1"
  else
    echo "FAIL  routing: $1"; grep -E "MISMATCH|ddskk-cli:" "$home/out" | sed 's/^/  /'
    failures=$((failures + 1))
  fi
}
while IFS= read -r keys; do
  [ -n "$keys" ] && check_routing "$keys"
done < "$root/tests/fixtures/routing-sequences.txt"

[ "$failures" -eq 0 ]
