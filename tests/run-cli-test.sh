#!/bin/sh
# Rust CLI → Emacs サーバー → DDSKK の結合テスト。
# 使い方: tests/run-cli-test.sh DDSKK_CHECKOUT_DIR
# cargo build したあと、テスト用 HOME で ddskk-cli を実行して結果を確かめる。
set -eu
[ $# -eq 1 ] || { echo "usage: $0 DDSKK_CHECKOUT_DIR" >&2; exit 2; }
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root"
# HOME を変える前にビルドする（cargo / rustup は HOME 配下を使う）。
cargo build -q -p ddskk-bridge-cli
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

# ケースは TSF のテスト（tests\run-tsf-test.ps1）と共通。
tab=$(printf '\t')
check_cases() {
  while IFS="$tab" read -r keys expected; do
    case $keys in ''|'#'*) continue ;; esac
    check "$keys" "$expected"
  done < "$root/tests/fixtures/$1"
}
check_cases e2e-cases.txt
# routing（Rust の予測）とエンジンの判断が全キーで一致すること。
check_routing() {
  if HOME=$home "$cli" --lisp-dir "$root/lisp" --check-routing "$1" >"$home/out" 2>&1; then
    echo "ok    routing: $1"
  else
    echo "FAIL  routing: $1"; grep -E "MISMATCH|ddskk-cli:" "$home/out" | sed 's/^/  /'
    failures=$((failures + 1))
  fi
}
check_routings() {
  while IFS= read -r keys; do
    [ -n "$keys" ] && check_routing "$keys"
  done < "$root/tests/fixtures/$1"
  return 0
}
check_routings routing-sequences.txt

# IME が受け取るキーを個人設定で変えた場合。
cat "$root/tests/fixtures/keys-init.el" >> "$home/.ddskk-bridge/user/init.el"
check_cases keys-cases.txt
check_routings keys-routing-sequences.txt

# 設定の要る DDSKK の機能。機能ごとに個人設定と個人辞書を作り直す。
base=$home/.ddskk-bridge
while IFS= read -r line; do
  case $line in
    ''|'#'*) ;;
    '['*) echo "$line"
          rm -rf "$base/user" "$base/jisyo"; mkdir "$base/user" "$base/jisyo"
          echo ';;; -*- lexical-binding: t; -*-' > "$base/user/init.el" ;;
    'init: '*)  printf '%s\n' "${line#init: }" >> "$base/user/init.el" ;;
    'jisyo: '*) printf '%s\n' "${line#jisyo: }" >> "$base/user/jisyo" ;;
    'extra: '*) printf '%s\n' "${line#extra: }" >> "$base/jisyo/extra" ;;
    *) check "${line%%"$tab"*}" "${line#*"$tab"}" ;;
  esac
done < "$root/tests/fixtures/features-cases.txt"

[ "$failures" -eq 0 ]
