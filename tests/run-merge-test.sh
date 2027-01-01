#!/bin/sh
# ddskk-bridge-server --merge-jisyo FILE の結合テスト（Linux）。
# 使い方: tests/run-merge-test.sh DDSKK_CHECKOUT_DIR
# 動いている Emacs がなければ、取り込みのためだけに起動して終わらせること、
# あればそれを使って終わらせないこと、同時に頼んでも順に済むことを確かめる。
# Windows のものは run-merge-test.ps1 。普段の設定・辞書には触れない。
set -eu
[ $# -eq 1 ] || { echo "usage: $0 DDSKK_CHECKOUT_DIR" >&2; exit 2; }
root=$(cd "$(dirname "$0")/.." && pwd)
(cd "$root" && cargo build -q --release -p ddskk-bridge-launcher)
launcher=${CARGO_TARGET_DIR:-$root/target}/release/ddskk-bridge-server
. "$root/tests/test-home.sh"
setup_test_home "$root" "$1"
mkdir -m 700 "$home/run"
export HOME="$home" XDG_RUNTIME_DIR="$home/run" DDSKK_BRIDGE_LISP="$root/lisp"
unset XDG_STATE_HOME DDSKK_BRIDGE_EMACS
user=$home/.ddskk-bridge/user
info=$home/run/ddskk-bridge/server.json
server=
trap '[ -z "$server" ] || kill $(emacses) 2>/dev/null || :; rm -rf "$home"' EXIT

fail() {
  echo "FAIL  $*"
  cat "$home"/out* "$home/run/ddskk-bridge/emacs.log" 2>/dev/null || :
  exit 1
}
# このテストの Emacs（HOME で見分ける）。
emacses() {
  for p in /proc/[0-9]*; do
    [ "$(cat "$p/comm" 2>/dev/null)" != emacs ] && continue
    tr '\0' '\n' 2>/dev/null <"$p/environ" | grep -qx "HOME=$home" && echo "${p#/proc/}"
  done
  return 0
}
counts() { # FILE 見出し 候補
  grep -qx "新しい見出し: $2" "$1" && grep -qx "新しい候補: $3" "$1"
}
mine() { sed 's/\r*$/\r/' "$root/tests/fixtures/merge-mine.jisyo" > "$user/jisyo"; }

theirs=$home/theirs
tr -d '\r' < "$root/tests/fixtures/merge-theirs.jisyo" | iconv -f UTF-8 -t EUC-JP > "$theirs"
expected=$home/expected
tr -d '\r' < "$root/tests/fixtures/merge-expected.jisyo" > "$expected"

mine
"$launcher" --merge-jisyo "$theirs" > "$home/out" 2>&1 || fail "merge without Emacs"
counts "$home/out" 1 4 || fail "want 1 entry, 4 candidates"
cmp "$user/jisyo" "$expected" || fail "the merged dictionary"
echo "ok    merge without a running Emacs"
[ -z "$(emacses)" ] && [ ! -e "$info" ] || fail "its Emacs is left behind"
echo "ok    its Emacs ends, and nobody was told of it"

"$launcher" --merge-jisyo "$home/missing" > "$home/out" 2>&1 && fail "a missing file was merged"
echo "ok    a missing file fails"

# 2 つの取り込みと、普段の起動を同時に。
mine
"$launcher" --merge-jisyo "$theirs" > "$home/out1" 2>&1 & a=$!
"$launcher" --merge-jisyo "$theirs" > "$home/out2" 2>&1 & b=$!
wait $a || fail "one of two merges"
wait $b || fail "one of two merges"
{ counts "$home/out1" 1 4 && counts "$home/out2" 0 0; } ||
  { counts "$home/out1" 0 0 && counts "$home/out2" 1 4; } || fail "two merges at once"
cmp "$user/jisyo" "$expected" || fail "the dictionary after two merges"
[ -z "$(emacses)" ] || fail "an Emacs is left behind"
echo "ok    two merges at once take turns"

mine
"$launcher" --foreground > "$home/out3" 2>&1 & server=$!
"$launcher" --merge-jisyo "$theirs" > "$home/out" 2>&1 || fail "merge while Emacs starts"
counts "$home/out" 1 4 || fail "want 1 entry, 4 candidates"
i=0
while [ ! -e "$info" ] && kill -0 $server 2>/dev/null && [ $i -lt 100 ]; do
  sleep 0.1; i=$((i + 1))
done
# 取り込みが先にロックを取ると、起動は譲って終わる（アドオンはやり直す）。
if [ ! -e "$info" ]; then
  wait $server || fail "starting during a merge"
  "$launcher" --foreground > "$home/out3" 2>&1 & server=$!
  while [ ! -e "$info" ] && [ $i -lt 200 ]; do sleep 0.1; i=$((i + 1)); done
fi
before=$(cat "$info") || fail "no Emacs"
"$launcher" --merge-jisyo "$theirs" > "$home/out" 2>&1 || fail "merge with a running Emacs"
counts "$home/out" 0 0 || fail "merging again added something"
[ "$(cat "$info")" = "$before" ] && [ "$(emacses | wc -l)" -eq 1 ] || fail "the running Emacs was replaced"
cmp "$user/jisyo" "$expected" || fail "the dictionary of the running Emacs"
echo "ok    a running Emacs does the merge and stays"
kill $(emacses); wait $server || :
server=
echo "0 failures"
