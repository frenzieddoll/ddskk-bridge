;;; init --- DDSKK personal settings for ddskk-ime  -*- lexical-binding: t; -*-

;; ddskk-ime の個人設定の例（作者の ~/.emacs.d/init.el の leaf ddskk より）。
;; ~/.ddskk-ime/user/init（Windows では %USERPROFILE%\.ddskk-ime\user\init）
;; にコピーして使う。DDSKK 標準の `skk-init-file' なので、通常の DDSKK と同じ
;; 変数・関数で書ける。DDSKK が最初の skk-mode 起動時に読み込む。
;; 書き換えたら常駐 Emacs を再起動する（タスクマネージャーで emacs.exe を
;; 終了してから C-j）。
;;
;; IME として必要な設定（辞書の置き場所、C-j・C-l の扱い）は
;; ddskk-ime-init.el にあるので、ここには書かなくてよい。C-j は基本規則で
;; 割り当てているので、`skk-rom-kana-rule-list' を書き換えても消えない。

;;;; IME の画面（候補一覧・辞書登録）

;; フォント名（nil なら Windows のメッセージ用フォント）と、文字の大きさ
;; （Windows のメッセージ用フォントに対する百分率。50〜400、nil なら 150）。
;; (setq ddskk-ime-panel-font "BIZ UDGothic")
;; (setq ddskk-ime-panel-font-percent 175)

;;;; 辞書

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

(defun my/skk-guess-jisyo-code (&optional file)
  "Detect the coding system of FILE."
  (let ((file (or file skk-initial-search-jisyo)))
    (when (and file (file-readable-p file))
      (with-temp-buffer
        (insert-file-contents file nil 0 2048)
        (if (eq (coding-system-base buffer-file-coding-system)
                'japanese-iso-8bit)
            'euc-jp
          'utf-8)))))

(defun my/skk-ensure-jisyo-code ()
  "Set the dictionary coding system if necessary."
  (unless skk-jisyo-code
    (setq skk-jisyo-code (my/skk-guess-jisyo-code))))

(add-hook 'skk-mode-hook #'my/skk-ensure-jisyo-code)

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
