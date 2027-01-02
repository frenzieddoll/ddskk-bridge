#!/bin/sh
# 利用者向けの PKGBUILD（packaging/aur）を、ほぼ空の Arch Linux で試す。
# 使い方: tests/run-package-test.sh [BRANCH]
# 説明書（docs/linux.org）のとおりに GitHub の BRANCH（既定は develop）を取ってきて入れる。
#   1. 新しいコンテナで makepkg -si（ビルドに要るものの書き漏れがわかる）
#   2. もう1つの新しいコンテナに、できたパッケージだけを入れて打つ（動かすのに要るものの
#      書き漏れがわかる。1 のコンテナには、ビルドのために入れたものが残っている）
# この PC に入っているパッケージや設定は使わず、変えもしない。コンテナは終わると消える。
# 要るもの: podman（なければ docker）、fcitx5、cmake（打つためのプログラムを作る）。
# 取ってきたパッケージは、次のためにボリューム ddskk-bridge-pacman に残す。消すには:
#   podman volume rm ddskk-bridge-pacman
set -eu
[ $# -le 1 ] || { echo "usage: $0 [BRANCH]" >&2; exit 2; }
branch=${1:-develop}
root=$(cd "$(dirname "$0")/.." && pwd)
engine=$(command -v podman || command -v docker) ||
  { echo "$0: podman or docker is needed" >&2; exit 2; }
image=docker.io/library/archlinux:latest
build=$root/target/fcitx5
cmake -S "$root/crates/fcitx5/addon" -B "$build" >/dev/null 2>&1
cmake --build "$build" >/dev/null

shared=$(mktemp -d)
# コンテナの普通の利用者も読めるように。
chmod 755 "$shared"
trap 'rm -rf "$shared"' EXIT
cp "$build/ddskk-fcitx5-type" "$shared/type"
cat >"$shared/build.sh" <<'E1'
set -eu
pacman -Syu --noconfirm --needed base-devel git sudo >/dev/null
for p in emacs skk-jisyo fcitx5 rust cmake; do
  ! pacman -Q $p >/dev/null 2>&1 || { echo "FAIL  $p is there already"; exit 1; }
done
useradd -m builder
echo 'builder ALL=(ALL) NOPASSWD: ALL' >/etc/sudoers.d/builder
runuser -l builder -c "set -e
  git clone -q -b '$1' https://github.com/frenzieddoll/ddskk-bridge.git
  cd ddskk-bridge/packaging/aur
  # The PKGBUILD names develop.
  grep -q '#branch=develop' PKGBUILD
  sed -i 's|#branch=develop|#branch=$1|' PKGBUILD
  makepkg -si --noconfirm"
pacman -Q fcitx5-ddskk-bridge-git
cp /home/builder/ddskk-bridge/packaging/aur/*.pkg.tar.zst /shared/
E1
# 初めて使う人と同じ: 設定なし、大きな辞書。
printf '%s\t%s\n' \
  'abc' 'document: "abc"  preedit: ""' \
  'C-j Nihongo SPC' 'document: ""  preedit: "▼日本語"' \
  'C-j Nihongo SPC C-j' 'document: "日本語"  preedit: ""' \
  'C-j Nihongo SPC RET' 'document: "日本語\n"  preedit: ""' >"$shared/cases.txt"
cat >"$shared/use.sh" <<'E2'
set -eu
before=$(pacman -Qq | wc -l)
pacman -Syu --noconfirm >/dev/null
pacman -U --noconfirm /shared/*.pkg.tar.zst
echo "$(($(pacman -Qq | wc -l) - before)) packages came with it"
for p in git rust cmake; do
  ! pacman -Q $p >/dev/null 2>&1 || echo "note: $p came along"
done
useradd -m someone
runuser -l someone -c 'set -e
  export LANG=C.UTF-8 XDG_RUNTIME_DIR=$HOME/run
  mkdir -m 700 run
  timeout 100 /shared/type --script --reset "<escape> <escape> <escape> <escape> C-j l" /shared/cases.txt
  test -f .ddskk-bridge/user/init.el && echo "ok    the first init.el is made"'
E2
run() {
  "$engine" run --rm --init -v ddskk-bridge-pacman:/var/cache/pacman/pkg -v "$shared:/shared" "$image" sh "$@"
}
"$engine" pull -q "$image" >/dev/null
echo "[build: makepkg -si, $branch]"
run /shared/build.sh "$branch" || { echo "FAIL  makepkg -si"; exit 1; }
echo "[use: only the package]"
run /shared/use.sh || { echo "FAIL  the installed package"; exit 1; }
