# tests/*.sh から読み込む。テスト用の HOME を作り、~/.ddskk-bridge/ を用意する。
# 使い方: . tests/test-home.sh; setup_test_home ROOT DDSKK_DIR [SKK_JISYO_L]
# 実行後、$home にテスト用 HOME が入る（終了時に削除される）。

setup_test_home() {
  _root=$1
  _ddskk=$(cd "$2" && pwd)
  home=$(mktemp -d)
  trap 'rm -rf "$home"' EXIT
  # 個人設定は作者の例（テストはそのローマ字規則などを前提にする）。
  # ユーザー辞書はまだないので、サーバーの設定が作る（初回起動）。
  mkdir -p "$home/.ddskk-bridge/user"
  cp "$_root/examples/user-init.el" "$home/.ddskk-bridge/user/init.el"
  ln -s "$_ddskk" "$home/.ddskk-bridge/ddskk"
  if [ -n "${3:-}" ]; then
    _jisyo=$(cd "$(dirname "$3")" && pwd)/$(basename "$3")
    ln -s "$_jisyo" "$home/.ddskk-bridge/SKK-JISYO.L"
  else
    # テスト用辞書を EUC-JP に変換する（先頭のコメントは除く）。
    emacs -Q --batch -l "$_root/tests/convert-jisyo.el" \
      "$_root/tests/fixtures/SKK-JISYO.test" "$home/.ddskk-bridge/SKK-JISYO.L"
  fi
}
