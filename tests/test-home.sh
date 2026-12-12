# tests/*.sh から読み込む。テスト用の HOME を作り、~/.ddskk-ime/ を用意する。
# 使い方: . tests/test-home.sh; setup_test_home ROOT DDSKK_DIR [SKK_JISYO_L]
# 実行後、$home にテスト用 HOME が入る（終了時に削除される）。

setup_test_home() {
  _root=$1
  _ddskk=$(cd "$2" && pwd)
  home=$(mktemp -d)
  trap 'rm -rf "$home"' EXIT
  mkdir -p "$home/.ddskk-ime/user"
  ln -s "$_ddskk" "$home/.ddskk-ime/ddskk"
  if [ -n "${3:-}" ]; then
    _jisyo=$(cd "$(dirname "$3")" && pwd)/$(basename "$3")
    ln -s "$_jisyo" "$home/.ddskk-ime/SKK-JISYO.L"
  else
    # テスト用辞書を EUC-JP に変換する（先頭のコメントは除く）。
    emacs -Q --batch --eval "
(with-temp-buffer
  (insert-file-contents \"$_root/tests/fixtures/SKK-JISYO.test\")
  (goto-char (point-min))
  (while (looking-at \";\") (forward-line))
  (delete-region (point-min) (point))
  (insert \";; okuri-ari entries.\n\")
  (let ((coding-system-for-write 'euc-jp-unix))
    (write-region nil nil \"$home/.ddskk-ime/SKK-JISYO.L\")))"
  fi
}
