;;; ddskk-bridge-init.el --- DDSKK settings for the ddskk-bridge server Emacs  -*- lexical-binding: t; -*-

;; Copyright (C) 2026  frenzieddoll
;; SPDX-License-Identifier: GPL-3.0-or-later

;;; Commentary:

;; IME 専用 Emacs（emacs -Q ... -l ddskk-bridge-init.el）が読み込む DDSKK 設定。
;; ここには IME として必要な設定だけを置く。変数は通常の DDSKK 設定と同じで、
;; 本プロジェクト独自の設定形式は持たない。
;;
;; 個人の設定（ローマ字規則、変換の挙動、辞書の追加など）は DDSKK 標準の
;; `skk-init-file'、つまり ~/.ddskk-bridge/user/init.el（拡張子なしの init も可）に、通常の DDSKK と同じ
;; 書き方で書く。DDSKK が最初の skk-mode 起動時（ローマ字規則を組み立てる前）
;; に読み込む。書き換えたら常駐 Emacs を再起動する（ランチャーを再起動するか、
;; タスクマネージャーで emacs.exe を終了して C-j）。設定画面は設けない。
;; 例: examples/user-init.el
;;
;; 通常の Emacs との違い:
;; - skk-user-directory をサーバー専用にする。ユーザー辞書・バックアップ・
;;   record・study・init ファイルはすべてこの下になり、通常の Emacs と分かれる。
;; - DDSKK は git で固定したコミットのチェックアウトを load-path に追加する。
;; - isearch 用フック、find-file-hook での latin モード化、C-x j / C-\ は使わない。
;;   初期モード（ASCII）はサーバー側（ddskk-engine.el）が決める。
;;
;; DDSKK と共通辞書は、インストールしたもの（このファイルの lisp ディレクトリと
;; 並ぶ ddskk と dict/SKK-JISYO.L）があればそれを、なければ ~/.ddskk-bridge の下の
;; ものを使う（開発・テスト用）。

;;; Code:

;;;; 環境ごとの設定

;; ddskk-bridge のインストール先（lisp ディレクトリの親）。
(defconst ddskk-bridge-root
  (file-name-directory
   (directory-file-name
    (file-name-directory (or load-file-name buffer-file-name)))))

(defun ddskk-bridge--installed-or (installed fallback)
  "INSTALLED（ddskk-bridge-root からの相対パス）があればそれを、なければ FALLBACK。"
  (let ((path (expand-file-name installed ddskk-bridge-root)))
    (if (file-exists-p path) path (expand-file-name fallback))))

;; DDSKK（固定コミット）。ccc.el / cdb.el も同梱されている。
(defconst ddskk-bridge-ddskk-directory
  (ddskk-bridge--installed-or "ddskk" "~/.ddskk-bridge/ddskk"))

;; サーバー専用のユーザーディレクトリ。DDSKK の読み込み前に設定すること
;; （skk-jisyo 等の既定値はこの値から決まる）。
(setq skk-user-directory "~/.ddskk-bridge/user")

;; 個人辞書は UTF-8・改行 LF。Windows でも LF にしておくと、Linux の DDSKK や
;; diff・sort などとそのまま行き来できる（ddskk-bridge-jisyo.el でマージもできる）。
;; CRLF や EUC-JP の個人辞書は、DDSKK が初めて読む直前に utf-8-unix へ
;; 書き直す（下の `ddskk-bridge--normalize-jisyo'）。個人設定でほかの文字コードを
;; 指定した場合はそれに従い、書き直さない。
(setq skk-jisyo-code 'utf-8-unix)

;; 共有辞書（読み取り専用）。通常の Emacs と同じファイルを参照してよい。
;; SKK-JISYO.L は配布元のまま EUC-JP。skk-jisyo-code が使われないよう、
;; ファイルごとに文字コードを指定する。
(setq skk-large-jisyo
      (cons (ddskk-bridge--installed-or "dict/SKK-JISYO.L" "~/.ddskk-bridge/SKK-JISYO.L")
            'euc-jp))

;; DDSKK は skk-large-jisyo が文字列でないと「辞書がない」とみなし、
;; leim/ja-dic も検索してしまう（init.el では起きない）。
(setq skk-inhibit-ja-dic-search t)

;; 辞書サーバー（skkserv）は使わない。既定の "localhost" のままだと、辞書の
;; 候補を使い切ったときに skk-search-server が接続を試みる。Windows では
;; 待ち受けのないポートへの接続が失敗するまで約 4 秒かかり、その間キー処理が
;; 止まる（Linux ではすぐ失敗するので気付きにくい）。環境変数 SKKSERVER を
;; 設定した場合は、DDSKK がそちらを使う。
(setq skk-server-host nil)

;;;; DDSKK の読み込み

;; ネイティブコンパイル版の Emacs は、.elc を読み込むとその .eln を裏で作り
;; 始める（~/.emacs.d/eln-cache に書く）。常駐サーバーには不要な負荷なので止める。
(setq native-comp-jit-compilation nil)

(add-to-list 'load-path ddskk-bridge-ddskk-directory)

;; git チェックアウトには make で作られる skk-autoloads.el がないため、
;; なければ初回起動時に生成する（チェックアウト内に作られる）。
(let ((autoloads (expand-file-name "skk-autoloads.el" ddskk-bridge-ddskk-directory)))
  (unless (file-exists-p autoloads)
    (loaddefs-generate ddskk-bridge-ddskk-directory autoloads
                       nil "(provide 'skk-autoloads)\n"))
  ;; loaddefs-generate は生成中に skk.el を読み込むことがある（Windows で確認）。
  ;; そのとき skk.el の (require 'skk-autoloads nil 'noerror) はまだ無いファイルを
  ;; 黙って飛ばし、後の (require 'skk) も何もしないので、ここで明示的に読む。
  (load autoloads nil 'nomessage))

(require 'skk)

(require 'ddskk-bridge-jisyo
         (expand-file-name "ddskk-bridge-jisyo"
                           (file-name-directory (or load-file-name buffer-file-name))))

(defun ddskk-bridge--normalize-jisyo (file &rest _)
  "Before DDSKK first reads the personal dictionary FILE, fix its coding.
Only for a UTF-8 coding with explicit line ends (the default utf-8-unix):
a CRLF or EUC-JP file is rewritten, keeping the original as a backup."
  (let ((path (car-safe file)))
    (unless path (setq path file))
    (when (and (stringp path)
               (string= (expand-file-name path) (expand-file-name (skk-jisyo)))
               (not (get-buffer (concat " *" (file-name-nondirectory path) "*"))))
      (let ((code (skk-find-coding-system (if (consp file) (cdr file) (skk-jisyo t)))))
        (when (and (eq (coding-system-base code) 'utf-8)
                   (integerp (coding-system-eol-type code)))
          (ddskk-bridge-jisyo-normalize-file (expand-file-name path) code))))))

(advice-add 'skk-get-jisyo-buffer :before #'ddskk-bridge--normalize-jisyo)

;; record（統計）と study（学習）は使わない。どちらも Emacs の終了時
;; （kill-emacs-hook）にしか保存されず、常駐 Emacs はランチャーのジョブごと
;; 強制終了されるので残らない。候補の順番の学習は個人辞書に入り、
;; ddskk-server.el が更新のたびに保存する。
(setq skk-keep-record nil)

;; DDSKK はユーザー辞書を初めて作るとき、知らせるために 3 秒待つ
;; （skk-create-file の sit-for）。IME では最初の入力が止まるので、
;; メッセージなしで先に作っておく（ファイルモードは後で DDSKK が設定する）。
;; 初回起動ではユーザーディレクトリもまだないので作る。
(make-directory skk-user-directory t)
(skk-create-file (skk-jisyo))

;;;; 入力モードの切り替え

;; C-j は「確定し、カタカナならひらがなへ」。
(defun ddskk-bridge-hiragana-set (&optional _arg)
  "Commit conversion; in katakana mode, also switch to hiragana mode."
  (interactive "P")
  (skk-kakutei)
  (when skk-katakana
    (skk-j-mode-on)))

;; 日本語モードの C-j はキーマップではなく DDSKK 標準のローマ字規則
;; (skk-kakutei-key nil skk-kakutei) で処理されるので、その規則を置き換える。
;; 個人設定の `skk-rom-kana-rule-list' ではなく基本規則を変えるので、個人設定で
;; ローマ字規則を書き換えても消えない。
(setq skk-rom-kana-base-rule-list
      (mapcar (lambda (rule)
                (if (eq (nth 2 rule) 'skk-kakutei)
                    (list (car rule) nil 'ddskk-bridge-hiragana-set)
                  rule))
              skk-rom-kana-base-rule-list))

;; IME として扱う制御キーは C-j / C-l / C-g のみ（C-g は DDSKK 標準）。
;; ASCII モードの C-j は DDSKK 標準の skk-latin-mode-map（skk-kakutei で
;; ひらがなへ）が先に効く。
(global-set-key (kbd "C-j") #'ddskk-bridge-hiragana-set)
(global-set-key (kbd "C-l") #'skk-latin-mode)
;; 辞書登録をミニバッファで行うとき用。
(define-key minibuffer-local-map (kbd "C-j") #'skk-kakutei)
(define-key minibuffer-local-map (kbd "C-l") #'skk-latin-mode)

(provide 'ddskk-bridge-init)
;;; ddskk-bridge-init.el ends here
