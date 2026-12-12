;;; ddskk-ime-init.el --- DDSKK settings for the ddskk-ime server Emacs  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  frenzieddoll
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; IME 専用 Emacs（emacs -Q ... -l ddskk-ime-init.el）が読み込む DDSKK 設定。
;; ~/.emacs.d/init.el の `leaf ddskk' を素の setq 等で書き直したもの。
;; 変数は通常の DDSKK 設定と同じで、本プロジェクト独自の辞書設定は持たない。
;;
;; 通常の Emacs との違い:
;; - skk-user-directory をサーバー専用にする。ユーザー辞書・バックアップ・
;;   record・study・init ファイルはすべてこの下になり、通常の Emacs と分かれる。
;; - DDSKK は git で固定したコミットのチェックアウトを load-path に追加する。
;; - isearch 用フック、find-file-hook での latin モード化、C-x j / C-\ は使わない。
;;   初期モード（ASCII）はサーバー側（ddskk-engine.el）が決める。
;;
;; 下の「環境ごとの設定」の 3 つのパスを各マシンに合わせて書き換える。

;;; Code:

;;;; 環境ごとの設定

;; DDSKK の git チェックアウト（固定コミット）。ccc.el / cdb.el も同梱されている。
(defconst ddskk-ime-ddskk-directory (expand-file-name "~/.ddskk-ime/ddskk"))

;; サーバー専用のユーザーディレクトリ。DDSKK の読み込み前に設定すること
;; （skk-jisyo 等の既定値はこの値から決まる）。
(setq skk-user-directory "~/.ddskk-ime/user")

;; 共有辞書（読み取り専用）。通常の Emacs と同じファイルを参照してよい。
;; SKK-JISYO.L は EUC-JP。skk-jisyo-code（ユーザー辞書に合わせて utf-8 になる）
;; が使われないよう、ファイルごとに文字コードを指定する。
(setq skk-large-jisyo '("~/.ddskk-ime/SKK-JISYO.L" . euc-jp))

;; DDSKK は skk-large-jisyo が文字列でないと「辞書がない」とみなし、
;; leim/ja-dic も検索してしまう（init.el では起きない）。
(setq skk-inhibit-ja-dic-search t)

;; 辞書サーバー（skkserv）は使わない。既定の "localhost" のままだと、辞書の
;; 候補を使い切ったときに skk-search-server が接続を試みる。Windows では
;; 待ち受けのないポートへの接続が失敗するまで約 4 秒かかり、その間キー処理が
;; 止まる（Linux ではすぐ失敗するので気付きにくい）。環境変数 SKKSERVER を
;; 設定した場合は、DDSKK がそちらを使う。
(setq skk-server-host nil)

;;;; 辞書

;; init.el と同じく、ユーザー辞書を最初に検索する辞書にも指定する。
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
        ("lo" nil "ぉ")

        ;; C-j（skk-kakutei-key）。DDSKK 標準の (skk-kakutei-key nil skk-kakutei)
        ;; を置き換える。日本語モードの C-j はキーマップではなくこの規則で処理
        ;; されるため、global-set-key だけでは効かない。
        ("\C-j" nil ddskk-ime-hiragana-set)))

;;;; DDSKK の読み込み

(add-to-list 'load-path ddskk-ime-ddskk-directory)

;; git チェックアウトには make で作られる skk-autoloads.el がないため、
;; なければ初回起動時に生成する（チェックアウト内に作られる）。
(let ((autoloads (expand-file-name "skk-autoloads.el" ddskk-ime-ddskk-directory)))
  (unless (file-exists-p autoloads)
    (loaddefs-generate ddskk-ime-ddskk-directory autoloads
                       nil "(provide 'skk-autoloads)\n"))
  ;; loaddefs-generate は生成中に skk.el を読み込むことがある（Windows で確認）。
  ;; そのとき skk.el の (require 'skk-autoloads nil 'noerror) はまだ無いファイルを
  ;; 黙って飛ばし、後の (require 'skk) も何もしないので、ここで明示的に読む。
  (load autoloads nil 'nomessage))

(require 'skk)

;; DDSKK はユーザー辞書と record ファイルを初めて作るとき、知らせるために
;; 3 秒ずつ待つ（skk-create-file の sit-for）。IME では最初の入力が止まるので、
;; メッセージなしで先に作っておく（ファイルモードは後で DDSKK が設定する）。
;; 初回起動ではユーザーディレクトリもまだないので作る。
(make-directory skk-user-directory t)
(skk-create-file (skk-jisyo))
(skk-create-file skk-record-file)

;;;; 入力モードの切り替え

;; init.el の my/skk-hiragana-set は skk-toggle-kana を呼ぶが、固定した
;; DDSKK には存在しない（init.el でも C-j は規則に隠されて呼ばれていない）。
(defun ddskk-ime-hiragana-set (&optional _arg)
  "Commit conversion; in katakana mode, also switch to hiragana mode."
  (interactive "P")
  (skk-kakutei)
  (when skk-katakana
    (skk-j-mode-on)))

;; IME として扱う制御キーは C-j / C-l / C-g のみ（C-g は DDSKK 標準）。
;; 日本語モードの C-j は上のローマ字規則、ASCII モードの C-j は DDSKK 標準の
;; skk-latin-mode-map（skk-kakutei でひらがなへ）が先に効く。
(global-set-key (kbd "C-j") #'ddskk-ime-hiragana-set)
(global-set-key (kbd "C-l") #'skk-latin-mode)
;; 辞書登録をミニバッファで行うとき用。
(define-key minibuffer-local-map (kbd "C-j") #'skk-kakutei)
(define-key minibuffer-local-map (kbd "C-l") #'skk-latin-mode)

;;;; 辞書の文字コード

(defun ddskk-ime-guess-jisyo-code (&optional file)
  "Detect the coding system of FILE."
  (let ((file (or file skk-initial-search-jisyo)))
    (when (and file (file-readable-p file))
      (with-temp-buffer
        (insert-file-contents file nil 0 2048)
        (if (eq (coding-system-base buffer-file-coding-system)
                'japanese-iso-8bit)
            'euc-jp
          'utf-8)))))

(defun ddskk-ime-ensure-jisyo-code ()
  "Set the dictionary coding system if necessary."
  (unless skk-jisyo-code
    (setq skk-jisyo-code (ddskk-ime-guess-jisyo-code))))

(add-hook 'skk-mode-hook #'ddskk-ime-ensure-jisyo-code)

;;;; ローマ字入力の正規化

(defun ddskk-ime-normalize-input (orig &rest args)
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

(advice-add 'skk-insert :around #'ddskk-ime-normalize-input)

(provide 'ddskk-ime-init)
;;; ddskk-ime-init.el ends here
