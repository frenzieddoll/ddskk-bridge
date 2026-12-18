;;; init.el --- DDSKK personal settings for ddskk-bridge  -*- lexical-binding: t; -*-

;; ddskk-bridge の個人設定の例（作者の ~/.emacs.d/init.el の leaf ddskk より）。
;; ~/.ddskk-bridge/user/init.el（Windows では %USERPROFILE%\.ddskk-bridge\user\init.el）
;; にコピーして使う。DDSKK 標準の `skk-init-file' なので、通常の DDSKK と同じ
;; 変数・関数で書ける。DDSKK が最初の skk-mode 起動時に読み込む。
;; 書き換えたら常駐 Emacs を再起動する（タスクバーの入力モード表示を
;; 右クリックし、「Emacs を再起動」）。
;;
;; IME として必要な設定（辞書の置き場所、C-j の扱い）は
;; ddskk-bridge-init.el にあるので、ここには書かなくてよい。C-j は基本規則で
;; 割り当てているので、`skk-rom-kana-rule-list' を書き換えても消えない。

;;;; IME の画面（候補一覧・辞書登録）

;; フォント名（nil なら Windows のメッセージ用フォント）と、文字の大きさ
;; （Windows のメッセージ用フォントに対する百分率。50〜400、nil なら 150）。
;; (setq ddskk-bridge-panel-font "BIZ UDGothic")
;; (setq ddskk-bridge-panel-font-percent 175)

;; 色は face で。使うのは文字色と背景色だけで、指定しない色は Windows の標準色。
;; (set-face-attribute 'ddskk-bridge-panel nil :foreground "gray90" :background "gray15")
;; (set-face-attribute 'ddskk-bridge-panel-key nil :foreground "SteelBlue")

;; DDSKK のメッセージを出しておく秒数（既定は 5。nil なら次のキーまで）。
;; (setq ddskk-bridge-message-timeout 10)
;; メッセージを日本語にする（DDSKK の変数。既定は英語）。
;; (setq skk-japanese-message-and-error t)

;; 候補の注釈を出す（DDSKK の変数。既定は出さない）と、出るまでの秒数。
;; (setq skk-show-annotation t)
;; (setq skk-annotation-delay 0.5)

;; タスクバーの表示文字（変えたいモードだけ、1文字で）。
;; モードは latin・hiragana・katakana・jisx0208-latin・abbrev。
;; (setq ddskk-bridge-mode-labels '((hiragana . "か") (latin . "_")))

;;;; IME を使わないアプリ

;; 実行ファイル名に一致する正規表現のリスト（大文字・小文字は区別しない）。
;; 関数は書けない（`recentf-exclude' とは違う）: Emacs が動いていないときにも、
;; ランチャーが判定するため。後方参照や \\s・\\c・\\_< も使えない。
;; (add-to-list 'ddskk-bridge-disabled-applications "mstsc")

;;;; IME が受け取るキー

;; C-l で ASCII 入力に戻る。下のローマ字規則に la などがあり、l だけでは
;; 次のキーを待つため。日本語入力（未確定がないとき）、変換中（▽・▼）、
;; ASCII 入力（何も変わらないが、アプリに渡さない）の 3 つに割り当てる。
(dolist (map (list ddskk-bridge-j-mode-map
                   ddskk-bridge-henkan-map
                   ddskk-bridge-latin-mode-map))
  (keymap-set map "C-l" #'skk-latin-mode))

;; 未確定がないときにアプリから受け取るキー（既定は C-j だけ）。
;; 例: 変換キーで日本語入力、無変換キーで ASCII 入力。
;; (keymap-set ddskk-bridge-latin-mode-map "<henkan>" #'ddskk-bridge-hiragana-set)
;; (keymap-set ddskk-bridge-j-mode-map "<muhenkan>" #'skk-latin-mode)
;; 変換中（▽・▼）だけのキーは ddskk-bridge-henkan-map に（既定は ESC で取消）。

;;;; 辞書

;; IME のコマンド（/@restart SPC RET で Emacs を再起動 など）。インストーラーで
;; 「bridge: IME のコマンド」を選んだときに使える。
;; (ddskk-bridge-add-jisyo "SKK-JISYO.bridge")

;; ユーザー辞書を最初に検索する辞書にも指定する。
(setq skk-initial-search-jisyo
      (expand-file-name "jisyo" skk-user-directory))

;;;; 基本動作

(setq skk-egg-like-newline               t
      skk-delete-implies-kakutei         t
      skk-henkan-strict-okuri-precedence t
      skk-search-katakana                t)

;;;; 変換タイミング

(setq skk-process-okuri-early nil
      skk-kakutei-early       t
      skk-auto-okuri-process  nil)

;;;; ローマ字変換ルール

(setq skk-rom-kana-rule-list
      '(;; 撥音・促音
        ("hh" "h" ("ッ" . "っ"))
        ("mm" "m" ("ン" . "ん"))
        ("ll" nil "っ")
        ("xn" nil "ん")
        ("xx" nil "っ")

        ;; 半角記号
        ("z," nil ",")
        ("z." nil ".")
        ("z[" nil "[")
        ("z]" nil "]")
        ("z-" nil "-")

        ;; 句読点・記号
        ("!"  nil "!")
        ("."  nil "。")
        (","  nil "、")
        (":"  nil ":")
        (";"  nil ";")
        ("?"  nil "?")
        ("@"  nil "@")
        ("\\" nil "\\")

        ;; 小書き文字
        ("la" nil "ぁ")
        ("li" nil "ぃ")
        ("lu" nil "ぅ")
        ("le" nil "ぇ")
        ("lo" nil "ぉ")))

;;;; 辞書の文字コード

;; 個人辞書は ddskk-bridge-init.el が utf-8-unix にしている（CRLF や EUC-JP の
;; 辞書は最初に読むときに直す）。通常の DDSKK のように中身から判別する設定は
;; 要らない。

;;;; ローマ字入力の正規化

(defun my/skk-normalize-input (orig &rest args)
  "Normalize uppercase vowels and X in okuri input.
Call ORIG with ARGS."
  (let ((last-command-event
         (cond
          ;; NI -> Ni
          ((and (equal skk-prefix "n")
                (memq last-command-event '(?A ?I ?U ?E ?O)))
           (downcase last-command-event))
          ;; Xn -> Nn in okuri input
          ((and (eq skk-henkan-mode 'on)
                (equal skk-prefix "")
                (eq last-command-event ?X))
           ?N)
          (t last-command-event))))
    (apply orig args)))

(advice-add 'skk-insert :around #'my/skk-normalize-input)

;;; init ends here
