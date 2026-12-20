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
;; に読み込む。書き換えたら常駐 Emacs を再起動する（タスクバーの入力モード表示を
;; 右クリックし、「Emacs を再起動」）。設定画面は設けない。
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
;; 並ぶ ddskk と dict/SKK-JISYO.*）があればそれを、なければ ~/.ddskk-bridge の下の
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
(require 'ddskk-bridge-dictionaries
         (expand-file-name "ddskk-bridge-dictionaries"
                           (file-name-directory (or load-file-name buffer-file-name))))
(setq skk-large-jisyo (ddskk-bridge-dictionaries-base))

;; DDSKK は skk-large-jisyo が文字列でないと「辞書がない」とみなし、
;; leim/ja-dic も検索してしまう（init.el では起きない）。
(setq skk-inhibit-ja-dic-search t)

;; 辞書サーバー（skkserv）は使わない。既定の "localhost" のままだと、辞書の
;; 候補を使い切ったときに skk-search-server が接続を試みる。Windows では
;; 待ち受けのないポートへの接続が失敗するまで約 4 秒かかり、その間キー処理が
;; 止まる（Linux ではすぐ失敗するので気付きにくい）。環境変数 SKKSERVER を
;; 設定した場合は、DDSKK がそちらを使う。
(setq skk-server-host nil)

;; 常駐 Emacs は Windows のクリップボードに書かない。kill（登録の欄の
;; Ctrl+BS → M-DEL など）は Emacs の中の kill ring にだけ入れる。Windows 版の
;; Emacs はクリップボードへの書き込みを遅延レンダリングにし、中身はほかのアプリ
;; が読むときにウィンドウで渡すが、--batch の Emacs にはそのウィンドウがない。
;; クリップボードは空になり、読もうとしたアプリは待たされ、Emacs 自身も自分の
;; データとして読まなくなる（Ctrl+V で貼り付けられない）。
(setq select-enable-clipboard nil
      select-enable-primary nil
      interprogram-cut-function nil
      interprogram-paste-function nil)

;;;; DDSKK の読み込み

;; ネイティブコンパイル版の Emacs は、.elc を読み込むとその .eln を裏で作り
;; 始める（~/.emacs.d/eln-cache に書く）。常駐サーバーには不要な負荷なので止める。
(setq native-comp-jit-compilation nil)

;; この PC の外への接続を止める。DDSKK と個人設定より先に読む。
(require 'ddskk-bridge-network
         (expand-file-name "ddskk-bridge-network"
                           (file-name-directory (or load-file-name buffer-file-name))))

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

(require 'ddskk-bridge-keys
         (expand-file-name "ddskk-bridge-keys"
                           (file-name-directory (or load-file-name buffer-file-name))))
(require 'ddskk-bridge-study
         (expand-file-name "ddskk-bridge-study"
                           (file-name-directory (or load-file-name buffer-file-name))))
(require 'ddskk-bridge-frontend
         (expand-file-name "ddskk-bridge-frontend"
                           (file-name-directory (or load-file-name buffer-file-name))))
(require 'ddskk-bridge-commands
         (expand-file-name "ddskk-bridge-commands"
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

;; record（統計）は使わない。Emacs の終了時（kill-emacs-hook）にしか保存され
;; ず、見る画面もない。候補の順番の学習は個人辞書に入り、ddskk-server.el が
;; 更新のたびに保存する。study（文脈の学習）は、個人設定に (require 'skk-study)
;; と書いたときに使う（ddskk-bridge-study.el）。
(setq skk-keep-record nil)

;;;; 起動のたびにすること

;; インストーラーは、ここまでを読み込んだ Emacs を pdmp にする
;; （ddskk-bridge-dump.el）。pdmp から起動した Emacs は、このファイルを読まずに
;; `ddskk-bridge--start' だけを呼ぶので、利用者ごとのこと（パス、ファイル）は
;; ここに置く。

(defvar ddskk-bridge--dumping nil
  "Non-nil while this Emacs is being made into a pdmp.")

(defun ddskk-bridge--user-path-variables ()
  "Return DDSKK's variables whose default is a file in `skk-user-directory'."
  (let (symbols)
    (mapatoms
     (lambda (symbol)
       (let ((standard (get symbol 'standard-value)))
         (when (and standard
                    (not (eq symbol 'skk-user-directory))
                    (string-prefix-p "skk-" (symbol-name symbol))
                    (memq 'skk-user-directory (flatten-tree standard)))
           (push symbol symbols)))))
    symbols))

(defun ddskk-bridge--start ()
  "Do what each Emacs does when it starts, also one made from the pdmp."
  ;; pdmp から起動すると load-path は元に戻る。DDSKK は後からも読む。
  (add-to-list 'load-path ddskk-bridge-ddskk-directory)
  ;; DDSKK は読み込みのときに、個人辞書などの場所を skk-user-directory から
  ;; 決める。pdmp には pdmp を作った人の場所が入っているので、決め直す。
  (dolist (symbol (ddskk-bridge--user-path-variables))
    (set-default symbol (eval (car (get symbol 'standard-value)) t)))
  ;; DDSKK はユーザー辞書を初めて作るとき、知らせるために 3 秒待つ
  ;; （skk-create-file の sit-for）。IME では最初の入力が止まるので、
  ;; メッセージなしで先に作っておく（ファイルモードは後で DDSKK が設定する）。
  ;; 初回起動ではユーザーディレクトリもまだないので作る。
  (make-directory skk-user-directory t)
  (skk-create-file (skk-jisyo)))

(unless ddskk-bridge--dumping
  (ddskk-bridge--start))

;;;; 個人設定の間違いで入力できなくならないようにする

;; DDSKK は最初の `skk-mode' で個人設定（`skk-init-file'）を読む。そこで
;; エラーが起きると起動が途中で止まり、日本語入力に入れない。次のようにする:
;; - 読み込みのエラー: エラーの手前までの設定で動かす。
;; - 読めたが、値がおかしくて DDSKK が起動できない: 変数を個人設定の前に
;;   戻し、個人設定なしで起動し直す。
;; 理由は `ddskk-bridge-config-errors' に残し、ランチャーが利用者に見せる
;; （ddskk-server.el の config）。

(defvar ddskk-bridge-config-errors nil
  "Descriptions of what went wrong with the personal settings, in order.")

(defun ddskk-bridge--config-error (format &rest args)
  "Note a problem with the personal settings, also in the log.
FORMAT and ARGS are as for `format'."
  (let ((text (apply #'format format args)))
    (setq ddskk-bridge-config-errors
          (append ddskk-bridge-config-errors (list text)))
    ;; ログは UTF-8。日本語版 Windows の Emacs は、そのままでは CP932 で書く。
    (let ((locale-coding-system 'utf-8))
      (message "ddskk-bridge: %s" text))))

(defun ddskk-bridge--load-position ()
  "Return \"FILE:LINE\" of the form being loaded, or nil if unknown."
  (let ((buffer (car eval-buffer-list)))
    (when (and load-file-name (buffer-live-p buffer))
      (with-current-buffer buffer
        (save-excursion
          (save-restriction
            (widen)
            ;; 読み終えた式の後ろにいるので、式の先頭の行を答える。括弧が
            ;; 閉じていないときは式の前にいる（空白を飛ばす）。余分な閉じ
            ;; 括弧のときは、その直後にいる。
            (with-syntax-table emacs-lisp-mode-syntax-table
              (let ((parse-sexp-ignore-comments t))
                (condition-case nil
                    (backward-sexp)
                  (error (unless (eq (char-before) ?\))
                           (forward-comment (buffer-size)))))))
            (format "%s:%d" (abbreviate-file-name load-file-name)
                    (line-number-at-pos))))))))

(defvar ddskk-bridge--ignore-personal nil
  "Non-nil while DDSKK starts without the personal settings.")

(defun ddskk-bridge--personal-file ()
  "Return the name of the personal settings file, for messages."
  (let ((file (expand-file-name skk-init-file)))
    ;; DDSKK は拡張子なしで指定し、load が .el を先に探す。
    (abbreviate-file-name
     (if (file-exists-p (concat file ".el")) (concat file ".el") file))))

(defun ddskk-bridge--load-personal (load file &rest args)
  "Call LOAD with FILE and ARGS; survive errors in the personal settings."
  (cond
   ((not (equal file skk-init-file))
    (apply load file args))
   (ddskk-bridge--ignore-personal nil)
   (t
    (let (position)
      (condition-case err
          (handler-bind (((error quit)
                          (lambda (_)
                            (setq position (ddskk-bridge--load-position)))))
            (apply load file args))
        ((error quit)
         (ddskk-bridge--config-error
          "%s: %s\nこの行より前の設定だけで動いています。"
          (or position (ddskk-bridge--personal-file))
          (if (eq (car err) 'end-of-file)
              "括弧か文字列が閉じていません"
            (error-message-string err)))
         nil))))))

(defun ddskk-bridge--settings-snapshot ()
  "Return the default values of the variables personal settings change."
  (let (values)
    (mapatoms
     (lambda (symbol)
       (when (and (string-match-p "\\`\\(?:ddskk-bridge\\|skk\\)-[^-]" (symbol-name symbol))
                  (not (eq symbol 'ddskk-bridge-config-errors))
                  (default-boundp symbol))
         (push (cons symbol (default-value symbol)) values))))
    values))

(defvar ddskk-bridge-site-file (expand-file-name "site-start.el" ddskk-bridge-root)
  "Settings for every user of this installation, read before the personal ones.
Setup writes it for its options (as Emacs's site-start.el).  nil: none.")

(defun ddskk-bridge--load-site ()
  "Load `ddskk-bridge-site-file' if there is one."
  (when (and ddskk-bridge-site-file (file-exists-p ddskk-bridge-site-file))
    (condition-case err
        (load ddskk-bridge-site-file nil 'nomessage 'nosuffix)
      ((error quit)
       (ddskk-bridge--config-error "%s: %s" (abbreviate-file-name ddskk-bridge-site-file)
                                   (error-message-string err))))))

(defun ddskk-bridge--first-skk-mode (orig &rest args)
  "Start DDSKK: call ORIG with ARGS for the first time.
If that fails because of the personal settings, start without them."
  (advice-remove 'skk-mode #'ddskk-bridge--first-skk-mode)
  ;; インストールの設定は、個人設定より先に読む（個人設定で変えられる）。
  (ddskk-bridge--load-site)
  (setq ddskk-bridge--personal-read (ddskk-bridge--personal-state))
  (let ((snapshot (ddskk-bridge--settings-snapshot)))
    (advice-add 'load :around #'ddskk-bridge--load-personal)
    (unwind-protect
        (condition-case err
            (apply orig args)
          ((error quit)
           (ddskk-bridge--config-error
            "%s: 設定の値に問題があり、DDSKK を起動できませんでした: %s\n個人設定を使わずに動いています。"
            (ddskk-bridge--personal-file) (error-message-string err))
           (pcase-dolist (`(,symbol . ,value) snapshot)
             (unless (eq (default-value symbol) value)
               (set-default symbol value)))
           (ddskk-bridge-keys-reset)
           (ddskk-bridge-frontend-reset)
           (ddskk-bridge--load-site)
           (setq skk-mode nil)
           (kill-local-variable 'skk-rule-tree)
           (let ((ddskk-bridge--ignore-personal t))
             (apply orig args))))
      (advice-remove 'load #'ddskk-bridge--load-personal)))
  (ddskk-bridge-dictionaries-drop-unused)
  (ddskk-bridge-keys-finish)
  (ddskk-bridge-frontend-finish)
  (ddskk-bridge-network-finish)
  (ddskk-bridge-study-finish))

(advice-add 'skk-mode :around #'ddskk-bridge--first-skk-mode)

;;;; 個人設定を書き換えたとき

;; 個人設定は起動のときに 1 回だけ読む。書き換えたら、次に IME を使ったときに
;; 一度だけ、再起動すると反映すると知らせる。見るのは、フォーカスを受けたとき
;; と日本語入力に入ったとき（ddskk-server.el）だけで、ファイルの時刻を読む。

(defvar ddskk-bridge--personal-read nil
  "The personal settings file as read: (FILE MTIME HASH), FILE nil if none.
Nil until DDSKK starts.")

(defvar ddskk-bridge--personal-notice nil
  "The message telling that the personal settings changed, until shown.")

(defvar ddskk-bridge--personal-noticed nil
  "Non-nil once the change was noticed: it is told only once.")

(defun ddskk-bridge--personal-state (&optional known)
  "Return the state of the personal settings file, as (FILE MTIME HASH).
FILE is nil if there is none.  KNOWN is an earlier state: if the file
and its time are the same, its HASH is used instead of reading the file."
  (let* ((base (expand-file-name skk-init-file))
         (file (seq-find #'file-regular-p (list (concat base ".el") base)))
         (mtime (and file (file-attribute-modification-time (file-attributes file)))))
    (list file mtime
          (cond ((not file) nil)
                ((and (equal file (nth 0 known)) (equal mtime (nth 1 known)))
                 (nth 2 known))
                (t (with-temp-buffer
                     (set-buffer-multibyte nil)
                     (insert-file-contents-literally file)
                     (secure-hash 'sha256 (current-buffer))))))))

(defun ddskk-bridge-personal-check ()
  "Note if the personal settings changed since they were read.
The note is for `ddskk-bridge-personal-notice'.  Cheap when they did not:
it reads the file's time."
  (when (and ddskk-bridge--personal-read (not ddskk-bridge--personal-noticed))
    (let ((now (ddskk-bridge--personal-state ddskk-bridge--personal-read)))
      ;; 保存し直しただけ（中身が同じ）なら、時刻だけ覚え直す。
      (if (equal (nth 2 now) (nth 2 ddskk-bridge--personal-read))
          (setq ddskk-bridge--personal-read now)
        (setq ddskk-bridge--personal-noticed t
              ddskk-bridge--personal-notice
              (format "%s が変わりました。反映するには、入力モードの右クリックメニューで「Emacs を再起動」を選んでください。"
                      (file-name-nondirectory
                       (or (nth 0 now) (nth 0 ddskk-bridge--personal-read)
                           "init.el"))))))))

(defun ddskk-bridge-personal-notice ()
  "Return the message noted by `ddskk-bridge-personal-check', once."
  (prog1 ddskk-bridge--personal-notice
    (setq ddskk-bridge--personal-notice nil)))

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

;; 未確定がないときに IME が受け取るキーと、その割り当ては
;; ddskk-bridge-keys.el の keymap にある。ここは変換中（▽・▼）の C-j のため
;; （C-g は DDSKK 標準）。普通は上のローマ字規則で効くが、個人設定で
;; `skk-kakutei-key' を変えると規則が別のキーに移り、ここが要る。
(global-set-key (kbd "C-j") #'ddskk-bridge-hiragana-set)

(provide 'ddskk-bridge-init)
;;; ddskk-bridge-init.el ends here
