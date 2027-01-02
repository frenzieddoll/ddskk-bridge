#!/bin/sh
# Linux でできるテストを全部流す（Windows は tests\run-all.ps1）。
# 使い方: tests/run-all.sh [--e2e] [--show] [--share] [DDSKK_CHECKOUT_DIR]
#   --e2e   fmt・clippy・cargo test を省く
#   --show  本物の入力欄のテストを、最後に、見えるウィンドウの中で1つずつ流す
#   --share 結果をリモート（origin）のブランチ test-results に送り、ほかの OS の結果を取ってくる
# DDSKK を渡さなければ、固定のコミットを target/ddskk に取ってくる。
# 互いに関係のないテストは同時に流し、終わりに一覧を出す。失敗したものの
# 出力は画面に、全部の出力は target/test-logs に残る。
# 結果は target/test-results/linux.txt にも書く。同じところに Windows の windows.txt が
# あれば（--share で取ってくる）、並べて比べる（docs/dev/development.org の「テスト」）。
# 普段の設定・辞書・動いている fcitx5 には触れない。
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
quick= show= share=
while [ $# -gt 0 ]; do
  case $1 in
    --e2e) quick=1 ;;
    --show) show=1 ;;
    --share) share=1 ;;
    *) break ;;
  esac
  shift
done
[ $# -le 1 ] || { echo "usage: $0 [--e2e] [--show] [--share] [DDSKK_CHECKOUT_DIR]" >&2; exit 2; }
case "${1:-}" in -*) echo "$0: unknown option $1" >&2; exit 2 ;; esac
command -v emacs >/dev/null || { echo "$0: emacs is not on PATH" >&2; exit 2; }

# build-package.ps1 のコミットが元。
commit=$(sed -n "s/^\$DdskkCommit = '\([0-9a-f]*\)'.*/\1/p" "$root/installer/build-package.ps1")
if [ $# -eq 1 ]; then
  ddskk=$(cd "$1" && pwd)
else
  ddskk=$root/target/ddskk
  if [ "$(git -C "$ddskk" rev-parse --show-toplevel 2>/dev/null)" != "$ddskk" ]; then
    git init -q "$ddskk"
  fi
  if [ "$(git -C "$ddskk" rev-parse -q --verify HEAD 2>/dev/null)" != "$commit" ]; then
    git -C "$ddskk" fetch -q --depth 1 https://github.com/skk-dev/ddskk.git "$commit"
    git -C "$ddskk" checkout -q "$commit"
  fi
fi
[ -f "$ddskk/skk.el" ] || { echo "$0: no DDSKK in $ddskk" >&2; exit 2; }
cd "$root"
logs=$root/target/test-logs
mkdir -p "$logs"
rm -f "$logs"/*.log "$logs"/*.result

# start NAME COMMAND...: 裏で流し、終了コードと秒数を残す。
names=
start() {
  name=$1; shift
  names="$names $name"
  (
    begin=$(date +%s); result=0
    "$@" >"$logs/$name.log" 2>&1 || result=$?
    echo "$result $(($(date +%s) - begin))" >"$logs/$name.result"
  ) &
}

# 同時に流すものがビルドを待ち合わないように、先に作る。
echo "building..."
cargo build -q -p ddskk-bridge-cli -p ddskk-bridge-test-report
cargo build -q --release -p ddskk-bridge-launcher
if command -v cmake >/dev/null && command -v fcitx5 >/dev/null; then
  cmake -S crates/fcitx5/addon -B target/fcitx5 >/dev/null 2>&1
  cmake --build target/fcitx5 >/dev/null 2>&1 || { cmake --build target/fcitx5; exit 1; }
fi
skipped=
start ert sh tests/run-tests.sh "$ddskk"
start cli sh tests/run-cli-test.sh "$ddskk"
start cli-dump sh tests/run-cli-test.sh "$ddskk" --dump
start merge sh tests/run-merge-test.sh "$ddskk"
if command -v cmake >/dev/null && command -v fcitx5 >/dev/null; then
  start fcitx5 sh tests/run-fcitx5-test.sh "$ddskk"
else
  skipped="$skipped fcitx5"
  echo "skip what it needs is not installed" >"$logs/fcitx5.result"
fi
if command -v Xvfb >/dev/null && command -v fcitx5 >/dev/null &&
   python3 -c 'import gi, PyQt6' 2>/dev/null; then
  [ -n "$show" ] || start desktop sh tests/run-desktop-test.sh "$ddskk"
else
  skipped="$skipped desktop" show=
  echo "skip what it needs is not installed" >"$logs/desktop.result"
fi
if [ -z "$quick" ]; then
  start fmt cargo fmt --all --check
  # cargo はビルドのロックを取り合うので、続けて流す。
  start rust sh -c 'cargo clippy --workspace --all-targets -- -D warnings && cargo test --workspace'
fi
echo "running:$names"
wait
if [ -n "$show" ]; then
  echo "running: desktop (in windows)"
  start desktop sh tests/run-desktop-test.sh --show "$ddskk"
  wait
fi

failed=
echo
for name in $names; do
  result=1 seconds=?
  [ -f "$logs/$name.result" ] && read -r result seconds <"$logs/$name.result"
  if [ "$result" = 0 ]; then
    word=ok
  else
    word=FAIL failed="$failed $name"
  fi
  printf '%-5s %-10s %4ss\n' "$word" "$name" "$seconds"
done
for name in $skipped; do
  printf '%-5s %-10s (see the top of tests/run-%s-test.sh for what it needs)\n' SKIP "$name" "$name"
done
grep -h '^SKIP' "$logs/desktop.log" 2>/dev/null || :
for name in $failed; do
  echo; echo "=== $name (target/test-logs/$name.log)"
  # 結合テストは失敗したケースだけ、ほかは終わりの方。
  grep -A 2 -E '^ *FAIL' "$logs/$name.log" || tail -n 40 "$logs/$name.log"
done

# 両方の OS で同じ形の結果。
results=$root/target/test-results
commit=$(git rev-parse --short HEAD 2>/dev/null || echo unknown)
[ -z "$(git status --porcelain --untracked-files=no 2>/dev/null)" ] || commit="$commit+"
cargo run -q -p ddskk-bridge-test-report -- collect --os linux --logs "$logs" \
  --fixtures tests/fixtures --out "$results/linux.txt" --info "commit=$commit" \
  --info "date=$(date +%Y-%m-%d)" --info "emacs=$(emacs --version | sed -n '1s/^GNU Emacs //p')"
shared=0
if [ -n "$share" ]; then
  echo
  cargo run -q -p ddskk-bridge-test-report -- share "$results/linux.txt" || shared=$?
fi
echo
set -- "$results/linux.txt"
[ ! -f "$results/windows.txt" ] || set -- "$@" "$results/windows.txt"
cargo run -q -p ddskk-bridge-test-report -- show "$@"
echo
echo "target/test-results/linux.txt"
[ -z "$failed" ] && [ "$shared" -eq 0 ]
